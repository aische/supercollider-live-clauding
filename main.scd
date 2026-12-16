// main.scd — starts the whole environment.
//
// Evaluate the whole file: put the cursor anywhere inside the outer parentheses
// and press Cmd-Enter (Ctrl-Enter on Linux/Windows). Or run `sclang main.scd`.
//
// It boots the server, loads synths/instruments.scd, creates one shared
// TempoClock, loads the four pattern files and starts them on the same bar,
// then watches patterns/*.scd and reloads any that change. It also watches
// tempo.txt: saving a new BPM there changes the running clock's tempo at the
// next bar line, without re-evaluating this file. It also watches
// synths/instruments.scd: saving it re-adds the SynthDefs, and new notes use the
// new sounds. Optional OSC /ai/reload and /ai/status remain for external tools.
//
// Evaluating it again is safe: the clock, the Pdef players, the reverb, the
// file watcher and the OSC handlers are reused, not duplicated. Cmd-. stops
// everything; evaluate this file again to restart.
//
// The song's musical identity lives in song.md and the pattern files, not here.

(
var projectRoot = nil;   // set to "/absolute/path/to/project" if auto-detection fails
var bpm = 110;           // fallback only: the tempo is read from tempo.txt
var beatsPerBar = 4;     // 4/4; pattern changes take effect on the next bar line
var parts = [\drums, \bass, \harmony, \melody];
var watchInterval = 0.1; // how often to poll pattern files (seconds)
var watchSettle = 0.3;   // file must stay unchanged this long before reloading
var outDevice = nil;               // audio output device name; nil = system default.
// var outDevice = "BlackHole 2ch";   // record via BlackHole (route BlackHole to an output to hear it)
                                   // Takes effect when the server boots (reboot to change).
var server = Server.default;

projectRoot = projectRoot ?? { thisProcess.nowExecutingPath !? { |path| path.dirname } };
// `sclang main.scd` reports a relative path; make it absolute.
if(projectRoot.notNil and: { projectRoot.beginsWith("/").not } and: { projectRoot.findRegexp("^[A-Za-z]:").isEmpty }) {
    projectRoot = if(projectRoot == ".") { File.getcwd } { File.getcwd +/+ projectRoot };
};
if(projectRoot.isNil or: { File.exists(projectRoot +/+ "patterns").not }) {
    Error("main.scd: project folder not found. Set projectRoot at the top of main.scd.").throw;
};

~aiRoot = projectRoot;
~aiParts = parts;
~aiBeatsPerBar = beatsPerBar;
~aiWatchSettle = watchSettle;
~aiStatus = ~aiStatus ?? { IdentityDictionary.new };        // last reload result per part
~aiPlayingCode = ~aiPlayingCode ?? { IdentityDictionary.new };  // file text each part is playing
~aiWatchSig = ~aiWatchSig ?? { IdentityDictionary.new };       // last seen (mtime, size) per part
~aiWatchPending = ~aiWatchPending ?? { IdentityDictionary.new }; // part -> elapsedTime of latest change
~aiTempoPath = projectRoot +/+ "tempo.txt";
// ~aiTempoStatus: last tempo.txt result, (ok:, bpm:, message:, time:)
~aiSynthsPath = projectRoot +/+ "synths" +/+ "instruments.scd";
// ~aiSynthsStatus: last instruments.scd result, (ok:, message:, time:)
// ~aiSynthsCode: text of the instruments.scd version last loaded

// ---------------------------------------------------------------------------
// Tempo. tempo.txt holds the BPM as a number; lines starting with // or # are
// comments. Returns [bpmOrNil, errorOrNil].
~aiReadTempo = {
    var text, match, value;
    if(File.exists(~aiTempoPath).not) {
        [nil, "tempo.txt not found"]
    } {
        text = File.readAllString(~aiTempoPath).split($\n).reject { |line|
            var t = line.stripWhiteSpace;
            t.beginsWith("//") or: { t.beginsWith("#") }
        }.join(" ");
        match = text.findRegexp("[0-9]+(\\.[0-9]+)?");
        value = match.notEmpty.if { match[0][1].asFloat };
        case
        { value.isNil } { [nil, "tempo.txt contains no number"] }
        { value < 20 or: { value > 300 } } { [nil, "tempo % BPM is out of range (20-300)".format(value)] }
        { [value, nil] }
    }
};

// Apply tempo.txt to the running clock at the next bar line. On an invalid
// file nothing changes. Records the result in status.txt (row "tempo").
~aiReloadTempo = {
    var result = ~aiReadTempo.(), newBpm = result[0], error = result[1], at, msg;
    if(error.notNil) {
        msg = "% (tempo unchanged)".format(error);
        "[ai] ERROR reloading tempo: %".format(msg).postln;
        ~aiTempoStatus = (ok: false, bpm: ~aiClock.tempo * 60, message: msg, time: Main.elapsedTime);
    } {
        at = ~aiClock.nextTimeOnGrid(~aiBeatsPerBar);
        ~aiClock.schedAbs(at, { ~aiClock.tempo = newBpm / 60; nil });
        msg = "% BPM from the next bar line (beat %)".format(newBpm, at);
        "[ai] tempo: %".format(msg).postln;
        ~aiTempoStatus = (ok: true, bpm: newBpm, message: msg, time: Main.elapsedTime);
    };
    ~aiTempoSig = ~aiFileSig.(~aiTempoPath);
    ~aiWriteStatus.();
};

// ---------------------------------------------------------------------------
// Instruments. Evaluates synths/instruments.scd, which re-adds its SynthDefs:
// notes started after that use the new definitions, sounding notes finish with
// the old ones. A file with an error changes nothing. If \aiReverb changed, the
// running reverb is replaced by one built from the new definition.
// Records the result in status.txt (row "synths"). Returns true on success.
~aiSynthBytes = {
    var bytes = IdentityDictionary.new;
    SynthDescLib.global.synthDescs.keysValuesDo { |name, desc|
        desc.def !? { |def| bytes[name] = try { def.asBytes } };
    };
    bytes
};
~aiReloadSynths = {
    var before = ~aiSynthBytes.(), after, error, code, changed, added, msg, ok;
    code = File.exists(~aiSynthsPath).if { File.readAllString(~aiSynthsPath) };
    error = ~aiEvalStaged.(~aiSynthsPath)[0];
    ok = error.isNil;
    if(ok) {
        after = ~aiSynthBytes.();
        added = after.keys.reject { |k| before[k].notNil }.asArray.sort;
        changed = after.keys.select { |k| before[k].notNil and: { before[k] != after[k] } }.asArray.sort;
        if(changed.includes(\aiReverb) and: { ~aiReverb.notNil } and: { ~aiReverb.isPlaying }) {
            ~aiReverb = Synth.replace(~aiReverb, \aiReverb);
            NodeWatcher.register(~aiReverb, true);
        };
        msg = case
            { added.isEmpty and: { changed.isEmpty } } { "no SynthDef changed" }
            { [
                changed.notEmpty.if { "changed: " ++ changed.join(", ") },
                added.notEmpty.if { "new: " ++ added.join(", ") }
            ].reject(_.isNil).join("; ") ++ " (new notes use them)" };
        ~aiSynthsCode = code;
        "[ai] instruments reloaded: %".format(msg).postln;
    } {
        msg = "% (instruments unchanged)".format(error);
        "[ai] ERROR reloading instruments: %".format(msg).postln;
    };
    ~aiSynthsStatus = (ok: ok, message: msg, time: Main.elapsedTime);
    ~aiSynthsSig = ~aiFileSig.(~aiSynthsPath);
    ~aiWriteStatus.();
    ok
};

// ---------------------------------------------------------------------------
// Evaluate a .scd file without letting it touch the live Pdefs.
// While the file runs, Pdef.all is swapped for an empty dictionary, so
// `Pdef(\melody, ...)` inside the file defines a staged copy. Returns
// [errorStringOrNil, stagedPdefs, sourceCode].
~aiEvalStaged = { |path|
    var code, func, error, live = Pdef.all, staged = IdentityDictionary.new;
    if(File.exists(path).not) {
        error = "file not found: %".format(path);
    } {
        code = File.readAllString(path);
        func = code.compile;   // on a syntax error the compiler posts details and returns nil
        if(func.isNil) {
            error = "syntax error in % (details in the SuperCollider post window)".format(path.basename);
        } {
            Pdef.all = staged;
            error = try { func.value; nil } { |err| "error evaluating %: %".format(path.basename, err.errorString) };
            Pdef.all = live;
        };
    };
    [error, staged, code]
};

// Dry-run a pattern before it goes live: pull up to 16 bars of events and
// check they can actually be played. Returns [errorOrNil, warningOrNil].
~aiCheckPattern = { |pattern|
    var stream, event, count = 0, beats = 0, ended = false, error, warning;
    error = try {
        stream = pattern.asStream;
        while { count < 256 and: { beats < (16 * beatsPerBar) } and: { ended.not } } {
            event = stream.next(Event.default);
            if(event.isNil) {
                ended = true;
            } {
                if(event.isKindOf(Event).not) {
                    Error("pattern produced % instead of an event (use Pbind)".format(event)).throw;
                };
                if(event.isRest.not and: { (event[\type] ? \note) == \note }) {
                    if(SynthDescLib.global.at(event[\instrument] ? \default).isNil) {
                        Error("unknown instrument %".format(event[\instrument].asCompileString)).throw;
                    };
                    event.use { ~freq.value; ~amp.value; ~sustain.value };
                };
                beats = beats + event.delta;
                count = count + 1;
            };
        };
        nil
    } { |err| err.errorString };
    case
    { error.notNil } { }
    { count == 0 } { error = "pattern produced no events" }
    { beats <= 0 } { error = "pattern does not advance in time (check \\dur)" }
    { ended } { warning = "pattern ends after % beats; the part will then fall silent (use inf repeats to loop)".format(beats.round(0.01)) };
    [error, warning]
};

// Make sure a pattern change can take effect exactly on the next bar line.
// A Pdef only notices a new source when its current stream asks for its next
// event, so a long note (an 8-beat chord, say) would otherwise delay the change
// by a bar or more. This wrapper shortens the *wait* (\delta) of any event that
// crosses a bar line and fills the remainder with rests, so the stream is asked
// for a new event at every bar line. Note lengths (\sustain) are unchanged.
~aiBarSync = { |pattern|
    var bar = beatsPerBar;
    Prout { |inval|
        var stream = pattern.asStream, event, delta, now, toBar, eps = 1e-6;
        while { (event = stream.next(inval)).notNil } {
            delta = event.delta;
            now = thisThread.beats;
            toBar = (now + eps).roundUp(bar) - now;
            if(delta > (toBar + eps)) {
                inval = event.put(\delta, toBar).yield;
                delta = delta - toBar;
                while { delta > eps } {
                    inval = Event.silent(min(delta, bar), inval).yield;
                    delta = delta - bar;
                };
            } {
                inval = event.yield;
            };
        };
        inval
    }
};

// ---------------------------------------------------------------------------
// File signature used by the watcher: mtime + size (avoids missing same-second
// rewrites that change length). Returns nil if the file is missing.
~aiFileSig = { |path|
    if(File.exists(path).not) {
        nil
    } {
        try { [File.mtime(path), File.fileSize(path)] } { nil }
    }
};

// Write status.txt so an agent can verify reloads without talking OSC.
// One line per part: name  state  playing|stopped  age_s  message
~aiWriteStatus = {
    File.use(~aiRoot +/+ "status.txt", "w", { |f|
        ~aiParts.do { |name|
            var st = ~aiStatus[name];
            var state = if(st.isNil) { "unknown" } { if(st[\ok]) { "ok" } { "error" } };
            var playing = if(Pdef(name).isPlaying) { "playing" } { "stopped" };
            var age = st !? { (Main.elapsedTime - st[\time]).round(0.1) } ? -1;
            var message = st !? { st[\message] } ? "";
            f.write("%\t%\t%\t%\t%\n".format(name, state, playing, age, message));
        };
        // Tempo row: tempo  ok|error  <bpm>bpm  age_s  message
        ~aiTempoStatus !? { |st|
            f.write("tempo\t%\t%bpm\t%\t%\n".format(
                if(st[\ok]) { "ok" } { "error" }, st[\bpm].round(0.01),
                (Main.elapsedTime - st[\time]).round(0.1), st[\message]));
        };
        // Instruments row: synths  ok|error  loaded  age_s  message
        ~aiSynthsStatus !? { |st|
            f.write("synths\t%\tloaded\t%\t%\n".format(
                if(st[\ok]) { "ok" } { "error" },
                (Main.elapsedTime - st[\time]).round(0.1), st[\message]));
        };
    });
};

// Seed the watcher so the files already loaded do not look like new edits.
~aiWatchSeed = {
    ~aiParts.do { |name|
        var path = ~aiRoot +/+ "patterns" +/+ name ++ ".scd";
        ~aiWatchSig[name] = ~aiFileSig.(path);
        ~aiWatchPending.removeAt(name);
    };
    ~aiTempoSig = ~aiFileSig.(~aiTempoPath);
    ~aiTempoPending = nil;
    ~aiSynthsSig = ~aiFileSig.(~aiSynthsPath);
    ~aiSynthsPending = nil;
};

// Poll patterns/*.scd; after settle, reload any whose content changed.
~aiStartWatcher = {
    SkipJack.stop("aiWatch");
    ~aiWatchSeed.();
    SkipJack({
        var now = Main.elapsedTime;
        ~aiParts.do { |name|
            var path = ~aiRoot +/+ "patterns" +/+ name ++ ".scd";
            var sig = ~aiFileSig.(path);
            if(sig.isNil) {
                if(~aiWatchSig[name].notNil) {
                    ~aiWatchSig[name] = nil;
                    ~aiWatchPending.removeAt(name);
                    "[ai] missing: patterns/%.scd (not reloading)".format(name).postln;
                };
            } {
                if(sig != ~aiWatchSig[name]) {
                    if(~aiWatchPending[name].isNil) {
                        "[ai] changed: patterns/%.scd".format(name).postln;
                    };
                    ~aiWatchSig[name] = sig;
                    ~aiWatchPending[name] = now;
                };
            };
        };
        ~aiWatchPending.keys.asArray.do { |name|
            var path, code;
            if(now - ~aiWatchPending[name] >= ~aiWatchSettle) {
                ~aiWatchPending.removeAt(name);
                path = ~aiRoot +/+ "patterns" +/+ name ++ ".scd";
                if(File.exists(path)) {
                    code = File.readAllString(path);
                    if(code == ~aiPlayingCode[name]) {
                        "[ai] %: content identical to the version already loaded, skipped".format(name).postln;
                    } {
                        ~reloadPattern.(name);
                    };
                };
            };
        };
        // tempo.txt: same change detection and settle time as the patterns.
        ~aiFileSig.(~aiTempoPath) !? { |sig|
            if(sig != ~aiTempoSig) {
                if(~aiTempoPending.isNil) { "[ai] changed: tempo.txt".postln };
                ~aiTempoSig = sig;
                ~aiTempoPending = now;
            };
        };
        if(~aiTempoPending.notNil and: { now - ~aiTempoPending >= ~aiWatchSettle }) {
            ~aiTempoPending = nil;
            ~aiReloadTempo.();
        };
        // synths/instruments.scd: same detection; identical content is skipped.
        ~aiFileSig.(~aiSynthsPath) !? { |sig|
            if(sig != ~aiSynthsSig) {
                if(~aiSynthsPending.isNil) { "[ai] changed: synths/instruments.scd".postln };
                ~aiSynthsSig = sig;
                ~aiSynthsPending = now;
            };
        };
        if(~aiSynthsPending.notNil and: { now - ~aiSynthsPending >= ~aiWatchSettle }) {
            ~aiSynthsPending = nil;
            if(File.readAllString(~aiSynthsPath) == ~aiSynthsCode) {
                "[ai] instruments: content identical to the version already loaded, skipped".postln;
            } {
                ~aiReloadSynths.();
            };
        };
    }, watchInterval, false, "aiWatch");
};

// ---------------------------------------------------------------------------
// Reload one part from its file. The new pattern replaces the old one on the
// next bar line; the player, the clock and the other parts are left alone, and
// notes already sounding finish normally. A file that fails to load changes
// nothing: the previous version keeps playing.
// Returns true on success. If replyAddr is given, the result is sent back as
// /ai/reloaded <name> <"ok"|"error"> <message>.
// skipUnchanged: leave a playing part alone if its file text is identical to
// what it is playing (so re-evaluating main.scd does not restart every phrase).
~reloadPattern = { |name, replyAddr, autoPlay = true, skipUnchanged = false, notify = true|
    var key = name.asString.asSymbol, path, result, staged, source, check, extra, msg, ok = false;
    block { |done|
        if(~aiParts.includes(key).not) {
            msg = "unknown pattern name '%' (expected one of: %)".format(name, ~aiParts.join(", "));
            done.value;
        };
        path = ~aiRoot +/+ "patterns" +/+ key ++ ".scd";
        if(skipUnchanged and: { Pdef(key).isPlaying } and: { File.exists(path) }
            and: { ~aiPlayingCode[key] == File.readAllString(path) }) {
            ok = true;
            msg = "unchanged, still playing";
            done.value;
        };
        // Notify listeners (tests/harness) that a real reload attempt started.
        // Not sent for skipUnchanged or the silent initial load.
        if(notify) { NetAddr.localAddr.sendMsg('/ai/reloadNotice', key) };
        result = ~aiEvalStaged.(path);
        msg = result[0];
        staged = result[1];
        if(msg.notNil) { done.value };
        source = staged[key] !? { |pdef| pdef.source };
        if(source.isNil) {
            msg = "% must define Pdef(\\%, <pattern>)".format(path.basename, key);
            done.value;
        };
        check = ~aiCheckPattern.(source);
        msg = check[0];
        if(msg.notNil) { done.value };

        // Go live. Pdef(key).quant makes the swap wait for the next bar line.
        Pdef(key).quant = beatsPerBar;
        Pdef(key).clock = ~aiClock;
        Pdef(key).source = ~aiBarSync.(source);
        ~aiPlayingCode[key] = result[2];
        // Keep the watcher in sync so it does not reload the same content again.
        ~aiWatchSig[key] = ~aiFileSig.(path);
        ~aiWatchPending.removeAt(key);
        if(autoPlay and: { Pdef(key).isPlaying.not }) {
            Pdef(key).play(~aiClock, quant: beatsPerBar);
        };
        ok = true;
        msg = "takes effect at the next bar line (beat %)".format(~aiClock.nextTimeOnGrid(beatsPerBar));
        extra = staged.keys.reject { |k| k == key };
        if(extra.notEmpty) {
            msg = msg ++ "; ignored other Pdefs defined in this file: %".format(extra.asArray.join(", "));
        };
        check[1] !? { |warning| msg = msg ++ "; WARNING: " ++ warning };
    };
    if(ok) {
        "[ai] reloaded %: %".format(key, msg).postln;
    } {
        "[ai] ERROR reloading %: % (still playing the previous version)".format(key, msg).postln;
    };
    if(~aiParts.includes(key)) {
        ~aiStatus[key] = (ok: ok, message: msg, time: Main.elapsedTime);
        ~aiWriteStatus.();
    };
    replyAddr !? { |addr| addr.sendMsg('/ai/reloaded', key, if(ok) { "ok" } { "error" }, msg) };
    ok
};

// ---------------------------------------------------------------------------
server.options.outDevice = outDevice;
// No audio input is used. Disabling it avoids "mismatched sample rates" when the
// output device (e.g. BlackHole at 44.1 kHz) differs from the mic (48 kHz).
server.options.numInputBusChannels = 0;
if(server.serverRunning and: { outDevice.notNil }) {
    "[ai] note: server already running; outDevice % applies after a reboot.".format(outDevice).postln;
};
server.waitForBoot {
    var error, clockIsNew = false, tempoResult;

    error = ~aiEvalStaged.(~aiSynthsPath)[0];
    if(error.notNil) {
        "[ai] ERROR loading instruments: %. Nothing started.".format(error).postln;
    } {
        ~aiSynthsCode = File.readAllString(~aiSynthsPath);
        ~aiSynthsStatus = (ok: true, message: "loaded at start", time: Main.elapsedTime);
        server.sync;

        // Tempo comes from tempo.txt; main.scd's bpm is only the fallback.
        tempoResult = ~aiReadTempo.();
        if(tempoResult[1].isNil) {
            bpm = tempoResult[0];
        } {
            "[ai] WARNING: %; using % BPM from main.scd".format(tempoResult[1], bpm).postln;
        };

        // Master reverb: one instance, after all voices.
        if(~aiReverb.isNil or: { ~aiReverb.isPlaying.not }) {
            ~aiReverb = Synth.tail(server.defaultGroup, \aiReverb);
            NodeWatcher.register(~aiReverb, true);
        };

        // The one shared clock. Reused if it is still running.
        if(~aiClock.isNil or: { ~aiClock.isRunning.not }) {
            ~aiClock = TempoClock(bpm / 60);
            clockIsNew = true;
        } {
            ~aiClock.tempo = bpm / 60;
        };
        ~aiTempoStatus = (ok: tempoResult[1].isNil, bpm: bpm, time: Main.elapsedTime,
            message: tempoResult[1] !? { |e| "%; using main.scd fallback".format(e) } ? "from tempo.txt");

        // Players left over from a stopped clock (after Cmd-.) are reset so they
        // restart on the new one.
        if(clockIsNew) { parts.do { |name| Pdef(name).stop } };

        // Load every part first, then start them together on the next bar line.
        parts.do { |name| ~reloadPattern.(name, nil, false, true, false) };
        parts.do { |name|
            Pdef(name).clock = ~aiClock;
            Pdef(name).quant = beatsPerBar;
            if(Pdef(name).isPlaying.not) { Pdef(name).play(~aiClock, quant: beatsPerBar) };
        };
        ~aiWriteStatus.();
        ~aiStartWatcher.();

        // Optional OSC for external tools. OSCdef replaces handlers with the same
        // key, so re-evaluating this file never stacks duplicates.
        OSCdef(\aiReload, { |msg, time, addr|
            ~reloadPattern.(msg[1], addr);
        }, '/ai/reload');

        OSCdef(\aiStatus, { |msg, time, addr|
            ~aiParts.do { |name|
                var st = ~aiStatus[name];
                addr.sendMsg('/ai/status', name,
                    if(st.isNil) { "unknown" } { if(st[\ok]) { "ok" } { "error" } },
                    st !? { st[\message] } ? "",
                    st !? { (Main.elapsedTime - st[\time]).round(0.1) } ? -1,
                    Pdef(name).isPlaying.binaryValue);
            };
        }, '/ai/status');

        "[ai] playing at % BPM; parts: %".format(bpm, parts.join(", ")).postln;
        "[ai] watching %/patterns (settle % s)".format(~aiRoot, ~aiWatchSettle).postln;
        "[ai] status: %/status.txt; OSC /ai/reload on port %".format(~aiRoot, NetAddr.langPort).postln;
    };
};
)
