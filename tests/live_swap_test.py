#!/usr/bin/env python3
"""End-to-end acceptance test: replace running Pdefs at bar boundaries.

    python3 tests/live_swap_test.py            # muted (sound is measured, not heard)
    python3 tests/live_swap_test.py --audible  # hear it

Copies the project to a temporary folder, starts sclang on tests/harness.scd
(which runs the unchanged main.scd on a private test server), starts the real
scripts/reload.py watcher, and then edits pattern files the way an AI would
while the music plays:

  1. melody  -> new version       must swap on the next bar line
  2. harmony -> new version       (mid-chord) must swap on the next bar line,
                                  old chord must ring out
  3. melody  -> syntax error      must be rejected, old version keeps playing
  4. melody  -> runtime error     must be rejected, old version keeps playing
  5. melody  -> unknown synth     must be rejected, old version keeps playing
  6. melody  -> another version   must swap on the next bar line
  7. main.scd evaluated again     must not duplicate players or OSC handlers
  8. melody  -> another version   must swap on the next bar line, reported once

Edits are timed to musical positions (from the clock's beat count) so the
harmony swap always lands in the middle of a sounding 8-beat chord.

Throughout, the parts that were not edited must keep playing exactly on their
grid, the clock and the players must stay the same objects, and no sounding
note may be cut short. Takes about a minute. Standard library only.
"""

import argparse
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time
from collections import defaultdict

HERE = os.path.dirname(os.path.abspath(__file__))
PROJECT = os.path.dirname(HERE)
SCLANG_CANDIDATES = [
    "/Applications/SuperCollider.app/Contents/MacOS/sclang",
    "/Applications/SuperCollider/SuperCollider.app/Contents/MacOS/sclang",
    "sclang",
]
EPS = 1e-6

MELODY_V2 = """// test version 2
Pdef(\\melody,
    Pbind(
        \\instrument, \\aiTone, \\scale, Scale.minor, \\root, 9, \\octave, 6,
        \\degree, Pseq([0, 4, 2, 7], inf),
        \\dur, Pseq([1.5, 1, 1.5], inf),
        \\amp, 0.05, \\release, 1, \\aiVersion, 2
    )
);
"""

def melody_version(number, degrees):
    return MELODY_V2.replace("version 2", "version %d" % number) \
        .replace("\\aiVersion, 2", "\\aiVersion, %d" % number) \
        .replace("Pseq([0, 4, 2, 7], inf)", "Pseq(%s, inf)" % degrees)


MELODY_V3 = melody_version(3, "[7, 6, 4]")
MELODY_V4 = melody_version(4, "[2, 4, 9, 7]")

HARMONY_V2 = """// test version 2
Pdef(\\harmony,
    Pbind(
        \\instrument, \\aiTone, \\scale, Scale.minor, \\root, 9, \\octave, 4,
        \\degree, Pseq([[0, 2, 4], [-2, 0, 2]], inf),
        \\dur, 8, \\legato, 1, \\amp, 0.03, \\attack, 1, \\release, 3,
        \\aiVersion, 2
    )
);
"""

MELODY_SYNTAX_ERROR = """Pdef(\\melody, Pbind(\\degree, Pseq([0, 1, 2], inf), \\dur, 1, \\aiVersion, 97)
"""
MELODY_RUNTIME_ERROR = """Pdef(\\melody, Pbind(\\instrument, \\aiTone, \\degree, Pfunc { nil + 1 }, \\dur, 1, \\aiVersion, 98));
"""
MELODY_UNKNOWN_SYNTH = """Pdef(\\melody, Pbind(\\instrument, \\aiFlute, \\degree, 0, \\dur, 1, \\aiVersion, 99));
"""
REJECTED_VERSIONS = (97, 98, 99)


# --- small helpers ----------------------------------------------------------------

def find_sclang():
    for candidate in SCLANG_CANDIDATES:
        path = shutil.which(candidate) if os.sep not in candidate else candidate
        if path and os.path.exists(path):
            return path
    return None


def free_udp_port():
    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return sock.getsockname()[1]


def wait_for(path, timeout, proc=None):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        if os.path.exists(path):
            return True
        if proc is not None and proc.poll() is not None:
            return False
        time.sleep(0.05)
    return False


def write_like_an_editor(path, text):
    """Write in two chunks with a pause, to exercise the watcher's settle time."""
    half = len(text) // 2
    with open(path, "w") as handle:
        handle.write(text[:half])
        handle.flush()
        time.sleep(0.1)
        handle.write(text[half:])


def next_bar(beat):
    return (int((beat + EPS) // 4) + 1) * 4


# --- results ------------------------------------------------------------------------

class Results:
    def __init__(self, path):
        self.flags = {}
        self.events = []      # (part, version, beat, instrument, [ids], sustain_beats, release_s, logical_s)
        self.reloads = []     # (beat, name)
        self.nodes = {}       # id -> (go, end)
        self.meters = []      # (beat, amp)
        self.inst = {}
        with open(path) as handle:
            for line in handle:
                f = line.split()
                if not f:
                    continue
                kind = f[0]
                if kind == "event":
                    ids = [] if f[5] == "-" else [int(x) for x in f[5].split("|")]
                    self.events.append((f[1], int(f[2]), float(f[3]), f[4], ids, float(f[6]), float(f[7]),
                                        float(f[8])))
                elif kind == "reload":
                    self.reloads.append((float(f[1]), f[2]))
                elif kind == "node":
                    self.nodes[int(f[1])] = (float(f[2]), float(f[3]))
                elif kind == "meter":
                    self.meters.append((float(f[1]), float(f[2])))
                elif kind == "inst":
                    self.inst[f[1]] = float(f[2])
                else:
                    self.flags[kind] = " ".join(f[1:])

    def onsets(self, part, version=None):
        return sorted(e[2] for e in self.events if e[0] == part and (version is None or e[1] == version))


class Checker:
    def __init__(self):
        self.failures = 0

    def check(self, ok, label, detail=""):
        mark = "PASS" if ok else "FAIL"
        print("  [%s] %s%s" % (mark, label, (" — " + detail) if detail else ""))
        if not ok:
            self.failures += 1
        return ok


def follows_cycle(onsets, cycle, start_index=None):
    """True if consecutive onset gaps repeat `cycle` (in some rotation)."""
    gaps = [b - a for a, b in zip(onsets, onsets[1:])]
    if not gaps:
        return False
    for rotation in range(len(cycle)):
        if all(abs(g - cycle[(rotation + i) % len(cycle)]) < 1e-4 for i, g in enumerate(gaps)):
            return True
    return False


# --- the test -----------------------------------------------------------------------

def run(audible, keep):
    sclang = find_sclang()
    if not sclang:
        print("sclang not found; cannot run the runtime test.")
        return 2

    work = tempfile.mkdtemp(prefix="ai-sc-test-")
    root = os.path.join(work, "project")
    os.makedirs(root)
    shutil.copy(os.path.join(PROJECT, "main.scd"), root)
    for folder in ("synths", "patterns", "scripts"):
        shutil.copytree(os.path.join(PROJECT, folder), os.path.join(root, folder))
    patterns = os.path.join(root, "patterns")
    server_port = free_udp_port()

    print("work dir: %s" % work)
    sc_log = open(os.path.join(work, "sclang.log"), "w")
    sc = subprocess.Popen([sclang, os.path.join(HERE, "harness.scd"), root, work, str(server_port),
                           "0" if audible else "1"],
                          stdout=sc_log, stderr=subprocess.STDOUT, cwd=work)
    watcher = None
    try:
        if not wait_for(os.path.join(work, "ready"), 60, sc):
            print("SuperCollider did not become ready; see %s/sclang.log" % work)
            return 2
        info = dict(line.split() for line in open(os.path.join(work, "ready")) if line.strip())
        tempo = float(info["tempo"])
        ready_beat, ready_epoch = float(info["beat"]), float(info["epoch"])
        print("sclang on port %s, tempo %.4f beats/s, bar %.2fs" % (info["langport"], tempo, 4 / tempo))

        def sleep_until_beat(beat):
            delay = ready_epoch + (beat - ready_beat) / tempo - time.time()
            if delay > 0:
                time.sleep(delay)

        watch_log = open(os.path.join(work, "watcher.log"), "w")
        watcher = subprocess.Popen([sys.executable, os.path.join(root, "scripts", "reload.py"),
                                    "--port", info["langport"]],
                                   stdout=watch_log, stderr=subprocess.STDOUT)

        # (beat to act at, part, new text, label). The watcher needs ~0.5 s
        # (about one beat) to settle, so requests arrive ~1.3 beats into a bar.
        # Harmony chords start every 8 beats (0, 8, ... 32, 40), so the harmony
        # request lands in beat 34-35 and its bar line, 36, is mid-chord.
        steps = [
            (17.5, "melody", MELODY_V2, "melody v2"),
            (33.5, "harmony", HARMONY_V2, "harmony v2 (mid-chord)"),
            (45.5, "melody", MELODY_SYNTAX_ERROR, "melody with a syntax error"),
            (50.5, "melody", MELODY_RUNTIME_ERROR, "melody with a runtime error"),
            (55.5, "melody", MELODY_UNKNOWN_SYNTH, "melody with an unknown instrument"),
            (61.5, "melody", MELODY_V3, "melody v3"),
            (69.5, None, None, "evaluate main.scd again"),
            (77.5, "melody", MELODY_V4, "melody v4"),
        ]
        for beat, part, text, label in steps:
            sleep_until_beat(beat)
            print("beat %5.1f  %s" % (beat, label))
            if part is None:
                open(os.path.join(work, "reeval"), "w").close()
            else:
                write_like_an_editor(os.path.join(patterns, part + ".scd"), text)
        sleep_until_beat(88)

        # The one-shot modes Claude can use to check its own edit.
        reload_py = [sys.executable, os.path.join(root, "scripts", "reload.py"), "--port", info["langport"]]
        cli = {
            "status": subprocess.run(reload_py + ["--status"], capture_output=True, text=True, timeout=10),
            "once": subprocess.run(reload_py + ["--once", "bass"], capture_output=True, text=True, timeout=10),
        }
        sleep_until_beat(96)

        open(os.path.join(work, "stop"), "w").close()
        if not wait_for(os.path.join(work, "results.txt"), 20, sc):
            print("no results from SuperCollider; see %s/sclang.log" % work)
            return 2
        sc.wait(timeout=15)
    finally:
        if watcher:
            watcher.terminate()
            watcher.wait(timeout=5)
        if sc.poll() is None:
            sc.terminate()
            try:
                sc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                sc.kill()
        sc_log.close()

    ok = analyse(Results(os.path.join(work, "results.txt")),
                 open(os.path.join(work, "watcher.log")).read(), tempo, cli)
    if keep or not ok:
        print("logs kept in %s" % work)
    else:
        shutil.rmtree(work, ignore_errors=True)
    return 0 if ok else 1


def analyse(r, watcher_log, tempo, cli):
    c = Checker()
    reloads = {}
    for beat, name in r.reloads:
        reloads.setdefault(name, []).append(beat)

    print("\nStartup")
    starts = {p: (r.onsets(p) or [None])[0] for p in ("bass", "harmony")}
    start = starts["bass"]
    c.check(start is not None and abs(start % 4) < EPS and starts["harmony"] == start,
            "bass and harmony start together on a bar line", "beats %s" % starts)
    drum_first = (r.onsets("drums") or [None])[0]
    c.check(drum_first is not None and start is not None and drum_first >= start - EPS and drum_first < start + 4,
            "drums start in the first bar", "first drum event at beat %s" % drum_first)

    end_beat = max(e[2] for e in r.events)
    melody_reloads = reloads.get("melody", [])
    harmony_reloads = reloads.get("harmony", [])
    melody_reloads, bass_reloads = melody_reloads, reloads.get("bass", [])
    c.check(len(melody_reloads) == 6 and len(harmony_reloads) == 1 and len(bass_reloads) == 1,
            "SuperCollider received exactly one /ai/reload per edit",
            "melody %d (expected 6), harmony %d (expected 1), bass via --once %d (expected 1)"
            % (len(melody_reloads), len(harmony_reloads), len(bass_reloads)))
    if len(melody_reloads) != 6 or len(harmony_reloads) != 1:
        return False

    swaps = [
        ("melody", 1, 2, melody_reloads[0]),
        ("harmony", 1, 2, harmony_reloads[0]),
        ("melody", 2, 3, melody_reloads[4]),
        ("melody", 3, 4, melody_reloads[5]),
    ]
    boundaries = []
    for part, old, new, requested in swaps:
        print("\nSwap: %s v%d -> v%d (request arrived at beat %.3f)" % (part, old, new, requested))
        expected = next_bar(requested)
        if part == "harmony":
            c.check(expected % 8 == 4, "the bar line falls in the middle of a sounding 8-beat chord",
                    "bar line at beat %s" % expected)
            ringing = [n for e in r.events if e[0] == "harmony" and e[1] == old and e[2] < expected
                       and e[2] + e[5] > expected for n in e[4]]
            c.check(bool(ringing), "old chord is still held at the swap (a plain Pdef would swap a bar late)",
                    "%d chord notes held" % len(ringing))
        boundaries.append(expected)
        new_on = r.onsets(part, new)
        old_on = r.onsets(part, old)
        c.check(bool(new_on) and abs(new_on[0] - expected) < EPS,
                "new version starts on the next bar line",
                "first v%d event at beat %s, next bar line %s" % (new, new_on[0] if new_on else None, expected))
        c.check(bool(old_on) and old_on[-1] < expected - EPS,
                "old version plays nothing after the bar line",
                "last v%d event at beat %s" % (old, old_on[-1] if old_on else None))
        # every other part keeps sounding across the swap
        for other in ("drums", "bass", "harmony", "melody"):
            if other == part:
                continue
            # two bars either side: harmony plays one chord per 8 beats
            around = [b for b in r.onsets(other) if expected - 8 - EPS <= b < expected + 8 - EPS]
            c.check(any(b < expected for b in around) and any(b >= expected - EPS for b in around),
                    "%s keeps playing through the swap" % other,
                    "%d events in the two bars before and after" % len(around))

    print("\nParts that were not edited stay on their grid")
    reeval = float(r.flags.get("reeval_beat", -1))
    c.check(reeval > 0, "main.scd was evaluated a second time mid-performance", "at beat %.2f" % reeval)
    # (until the explicit `reload.py --once bass` at the end, which restarts its phrase)
    once_bar = next_bar(bass_reloads[0]) if bass_reloads else float("inf")
    bass = [b for b in r.onsets("bass") if b < once_bar - EPS]
    c.check(follows_cycle(bass, [3, 1, 4]) and bass[-1] > boundaries[-1],
            "bass: every note exactly on its 3-1-4 rhythm through all the other edits",
            "%d notes, beats %.1f..%.1f" % (len(bass), bass[0], bass[-1]))
    harmony_v1 = r.onsets("harmony", 1)
    harmony_v2 = r.onsets("harmony", 2)
    c.check(follows_cycle(harmony_v1, [8]) and follows_cycle(harmony_v2, [8]),
            "harmony: a chord every 8 beats before and after its own swap",
            "v1 %s, v2 %s" % (harmony_v1, harmony_v2))
    melody_v2 = r.onsets("melody", 2)
    c.check(follows_cycle(melody_v2, [1.5, 1, 1.5]) and melody_v2[-1] >= boundaries[2] - 1.5 - EPS,
            "melody v2: uninterrupted through the harmony swap and the three rejected edits",
            "%d notes, beats %.1f..%.1f" % (len(melody_v2), melody_v2[0], melody_v2[-1]))
    melody_v3 = r.onsets("melody", 3)
    c.check(follows_cycle(melody_v3, [1.5, 1, 1.5]) and melody_v3[0] < reeval < melody_v3[-1],
            "melody v3: phrase not restarted by evaluating main.scd again",
            "%d notes, beats %.1f..%.1f" % (len(melody_v3), melody_v3[0], melody_v3[-1]))
    drum_bars = {int((b + EPS) // 4) for b in r.onsets("drums")}
    all_bars = set(range(int(start // 4), int(end_beat // 4)))
    c.check(all_bars <= drum_bars, "drums: at least one hit in every bar",
            "missing bars: %s" % sorted(all_bars - drum_bars))
    c.check(not any(e[1] in REJECTED_VERSIONS for e in r.events), "rejected edits never played")

    print("\nClock and players")
    c.check(r.flags.get("clock_same") == "true", "the shared TempoClock is the same object throughout")
    c.check(r.flags.get("clock_running") == "true" and abs(float(r.flags["clock_tempo"]) - 110 / 60) < 1e-9,
            "clock still running at 110 BPM")
    c.check(r.flags.get("players_same") == "true", "no Pdef player was recreated")

    doubled = defaultdict(int)
    for part, version, beat, instrument, *_ in r.events:
        doubled[(part, round(beat, 4), instrument)] += 1
    doubled = [k for k, n in doubled.items() if n > 1]
    c.check(not doubled, "no part ever played two events at once (no duplicate players)",
            "duplicates: %s" % doubled[:5] if doubled else "")
    c.check(r.flags.get("playing") == "true", "all four parts still playing at the end")

    print("\nSounding notes are not cut off")
    # Lifetime = when the server reported the node's end, minus when the note was
    # scheduled to start (logical time + latency). sclang can only read /n_end
    # late, never early, so a busy interpreter cannot fake a cut-off note.
    latency = float(r.flags.get("latency", 0.2))
    short, crossing = [], 0
    for part, version, beat, instrument, ids, sustain, release, logical in r.events:
        if instrument != "aiTone":
            continue
        expected_life = sustain / tempo + release
        for node in ids:
            go, end = r.nodes.get(node, (None, -1))
            if go is None or end < 0:
                continue
            life = end - (logical + latency)
            if life < expected_life - 0.03:
                short.append((part, beat, node, round(life, 3), round(expected_life, 3)))
            start_beat, end_beat_note = beat, beat + (sustain + release * tempo)
            if any(start_beat < b - EPS and end_beat_note > b + EPS for b in boundaries):
                crossing += 1
    c.check(not short, "every note lived its full length (sustain + release)",
            "%d cut short: %s" % (len(short), short[:5]) if short else "")
    c.check(crossing > 0, "some notes were sounding across a swap and still finished normally",
            "%d such notes" % crossing)

    print("\nSound")
    level_bars = defaultdict(float)
    for beat, amp in r.meters:
        level_bars[int(beat // 4)] = max(level_bars[int(beat // 4)], amp)
    quiet = [b for b in all_bars if level_bars.get(b, 0) < 0.01]
    c.check(not quiet, "output is audible in every bar", "quiet bars: %s" % quiet)
    for name in ("aiTone", "aiKick", "aiHat"):
        c.check(r.inst.get(name, 0) > 0.01, "%s makes sound on its own" % name, "level %.3f" % r.inst.get(name, 0))

    print("\nWatcher")
    requests = watcher_log.count("reload requested")
    c.check(requests == 7, "one reload request per edit despite two-chunk writes", "%d requests" % requests)
    c.check(watcher_log.count("loaded by SuperCollider") == 4 and watcher_log.count("NOT loaded") == 3,
            "SuperCollider answered each request once: 4 good edits loaded, 3 bad ones rejected",
            "even after main.scd was evaluated twice")
    for line in watcher_log.splitlines():
        if "NOT loaded" in line:
            print("      " + line.strip())
    status = cli["status"]
    rows = [line.split()[:3] for line in status.stdout.splitlines() if line.strip()]
    c.check(status.returncode == 0 and sorted(row[0] for row in rows) == ["bass", "drums", "harmony", "melody"]
            and all(row[1:] == ["ok", "playing"] for row in rows),
            "reload.py --status reports all four parts ok and playing")
    for line in status.stdout.splitlines():
        print("      " + line)
    once = cli["once"]
    c.check(once.returncode == 0 and "loaded by SuperCollider" in once.stdout,
            "reload.py --once bass gets a confirmation", once.stdout.strip().splitlines()[-1] if once.stdout else "")
    c.check(r.onsets("bass")[-1] > next_bar(bass_reloads[0]) if bass_reloads else False,
            "bass keeps playing after the --once reload")

    print("\n%s: %d check(s) failed" % ("FAILED" if c.failures else "ALL PASSED", c.failures)
          if c.failures else "\nALL PASSED")
    return c.failures == 0


def main():
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("--audible", action="store_true", help="do not mute the test server")
    parser.add_argument("--keep", action="store_true", help="keep the temporary folder with logs")
    options = parser.parse_args()
    return run(options.audible, options.keep)


if __name__ == "__main__":
    sys.exit(main())
