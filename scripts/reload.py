#!/usr/bin/env python3
"""Watch the four pattern files and ask SuperCollider to reload them over OSC.

    python3 scripts/reload.py                 # watch patterns/ until Ctrl-C
    python3 scripts/reload.py --once melody   # reload one part now, print the result
    python3 scripts/reload.py --status        # show the last reload result of every part

Sends   /ai/reload <name>   to sclang (default 127.0.0.1:57120).
main.scd answers with /ai/reloaded <name> <"ok"|"error"> <message>; the watcher
prints that answer, so "ok" here means SuperCollider really loaded the file.

Standard library only. Never writes to any file.
"""

import argparse
import hashlib
import os
import select
import socket
import struct
import sys
import time

PARTS = ("drums", "bass", "harmony", "melody")
PATTERN_DIR = os.path.join(os.path.dirname(os.path.abspath(__file__)), os.pardir, "patterns")
PATTERN_DIR = os.path.abspath(PATTERN_DIR)


# --- minimal OSC encoding/decoding ---------------------------------------------

def _osc_string(text):
    data = text.encode("utf-8") + b"\0"
    return data + b"\0" * (-len(data) % 4)


def osc_message(address, *args):
    tags, payload = ",", b""
    for arg in args:
        if isinstance(arg, str):
            tags += "s"
            payload += _osc_string(arg)
        elif isinstance(arg, int):
            tags += "i"
            payload += struct.pack(">i", arg)
        elif isinstance(arg, float):
            tags += "f"
            payload += struct.pack(">f", arg)
        else:
            raise TypeError("unsupported OSC argument: %r" % (arg,))
    return _osc_string(address) + _osc_string(tags) + payload


def _read_osc_string(data, pos):
    end = data.index(b"\0", pos)
    text = data[pos:end].decode("utf-8", "replace")
    return text, end + 1 + (-(end + 1 - pos) % 4)


def parse_osc(data):
    """Return (address, args) for a plain OSC message; None for anything else."""
    try:
        address, pos = _read_osc_string(data, 0)
        if address.startswith("#"):  # bundles: not used by main.scd
            return None
        tags, pos = _read_osc_string(data, pos)
        args = []
        for tag in tags[1:]:
            if tag == "s":
                value, pos = _read_osc_string(data, pos)
            elif tag == "i":
                value = struct.unpack(">i", data[pos:pos + 4])[0]
                pos += 4
            elif tag == "f":
                value = struct.unpack(">f", data[pos:pos + 4])[0]
                pos += 4
            else:
                return address, args  # unknown type: stop parsing, keep what we have
            args.append(value)
        return address, args
    except (ValueError, struct.error):
        return None


# --- helpers ---------------------------------------------------------------------

def stamp():
    return time.strftime("%H:%M:%S")


def log(text):
    print("%s  %s" % (stamp(), text), flush=True)


def pattern_path(part):
    return os.path.join(PATTERN_DIR, part + ".scd")


def file_signature(path):
    try:
        st = os.stat(path)
    except FileNotFoundError:
        return None
    return (st.st_mtime_ns, st.st_size)


def file_hash(path):
    try:
        with open(path, "rb") as handle:
            return hashlib.sha1(handle.read()).hexdigest()
    except FileNotFoundError:
        return None


def make_socket():
    sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
    sock.bind(("", 0))  # any free port; sclang replies to it
    return sock


def receive(sock, timeout):
    """Yield (address, args) for OSC messages arriving within `timeout` seconds."""
    deadline = time.monotonic() + timeout
    while True:
        remaining = deadline - time.monotonic()
        if remaining <= 0:
            return
        ready, _, _ = select.select([sock], [], [], remaining)
        if not ready:
            return
        try:
            data, _ = sock.recvfrom(65536)
        except OSError:  # e.g. ICMP "port unreachable" when sclang isn't running
            continue
        message = parse_osc(data)
        if message:
            yield message


def describe_reply(args):
    name, status, message = (list(args) + ["?", "?", ""])[:3]
    if status == "ok":
        return "%s: loaded by SuperCollider, %s" % (name, message)
    return "%s: NOT loaded, %s" % (name, message)


# --- modes -----------------------------------------------------------------------

def watch(sock, target, settle, interval):
    seen = {part: file_signature(pattern_path(part)) for part in PARTS}
    pending = {}        # part -> monotonic time of the latest change
    sent_hash = {}      # part -> content hash of the last reload request
    loaded_hash = {}    # part -> content hash SuperCollider confirmed as loaded

    log("watching %s (%s) -> %s:%d" % (PATTERN_DIR, ", ".join(p + ".scd" for p in PARTS), *target))
    for part in PARTS:
        if seen[part] is None:
            log("missing: patterns/%s.scd (will reload it when it appears)" % part)

    while True:
        now = time.monotonic()
        for part in PARTS:
            signature = file_signature(pattern_path(part))
            if signature == seen[part]:
                continue
            seen[part] = signature
            if signature is None:
                pending.pop(part, None)
                log("missing: patterns/%s.scd (not reloading)" % part)
                continue
            if part not in pending:
                log("changed: patterns/%s.scd" % part)
            pending[part] = now  # restart the settle timer on every write

        for part, changed_at in list(pending.items()):
            if now - changed_at < settle:
                continue
            del pending[part]
            digest = file_hash(pattern_path(part))
            if digest is None:
                continue
            if digest == loaded_hash.get(part):
                log("%s: content identical to the version already loaded, skipped" % part)
                continue
            sock.sendto(osc_message("/ai/reload", part), target)
            sent_hash[part] = digest
            log("reload requested: /ai/reload \"%s\"" % part)

        for address, args in receive(sock, interval):
            if address == "/ai/reloaded" and args:
                part = args[0]
                if len(args) > 1 and args[1] == "ok" and part in sent_hash:
                    loaded_hash[part] = sent_hash[part]
                log(describe_reply(args))


def once(sock, target, part, timeout):
    sock.sendto(osc_message("/ai/reload", part), target)
    log("reload requested: /ai/reload \"%s\"" % part)
    for address, args in receive(sock, timeout):
        if address == "/ai/reloaded":
            log(describe_reply(args))
            return 0 if len(args) > 1 and args[1] == "ok" else 1
    log("no reply from SuperCollider at %s:%d. Is main.scd running?" % target)
    return 2


def status(sock, target, timeout):
    sock.sendto(osc_message("/ai/status"), target)
    replies = {}
    for address, args in receive(sock, timeout):
        if address == "/ai/status" and len(args) >= 5:
            replies[args[0]] = args
            if len(replies) == len(PARTS):
                break
    if not replies:
        print("no reply from SuperCollider at %s:%d. Is main.scd running?" % target)
        return 2
    failed = False
    for part in PARTS:
        if part not in replies:
            print("%-8s no answer" % part)
            failed = True
            continue
        _, state, message, age, playing = replies[part][:5]
        when = "" if age < 0 else " (%.1fs ago)" % age
        print("%-8s %-7s %-11s%s %s" % (part, state, "playing" if playing else "NOT playing", when, message))
        failed = failed or state != "ok" or not playing
    return 1 if failed else 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--host", default="127.0.0.1", help="sclang host (default 127.0.0.1)")
    parser.add_argument("--port", type=int, default=57120, help="sclang port (default 57120)")
    parser.add_argument("--settle", type=float, default=0.3,
                        help="seconds a file must stay unchanged before reloading (default 0.3)")
    parser.add_argument("--interval", type=float, default=0.1, help="polling interval in seconds (default 0.1)")
    parser.add_argument("--once", metavar="PART", choices=PARTS, help="reload one part and exit")
    parser.add_argument("--status", action="store_true", help="print each part's last reload result and exit")
    options = parser.parse_args()

    target = (options.host, options.port)
    sock = make_socket()
    try:
        if options.once:
            return once(sock, target, options.once, timeout=3.0)
        if options.status:
            return status(sock, target, timeout=2.0)
        watch(sock, target, options.settle, options.interval)
    except KeyboardInterrupt:
        print()
        log("watcher stopped")
    return 0


if __name__ == "__main__":
    sys.exit(main())
