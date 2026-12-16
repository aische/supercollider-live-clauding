// main.scd — the engine. Boots the server, runs one shared clock, and keeps the
// running music in sync with the song folder.
//
// Evaluate the whole file: put the cursor anywhere inside the outer parentheses
// and press Cmd-Enter (Ctrl-Enter on Linux/Windows). Or run `sclang main.scd`.
//
// Everything musical lives in song/ and is reloaded live when it changes on disk:
//
//   song/tempo.txt        tempo in BPM; changes at the next bar line
//   song/synths/*.scd     SynthDefs; notes started after a change use the new ones
//   song/fx/*.scd         effects and routing (Ndefs); change at the next bar line
//                         with a crossfade
//   song/patterns/*.scd   parts: <name>.scd defines Pdef(\<name>); swaps in at the
//                         next bar line
//
// The engine makes no assumptions about the song: any number of parts,
// instruments and effects. Adding a file starts it, changing it reloads it,
// deleting it stops it. Many files may change at once (git checkout, git stash
// apply): they are applied together, in the order tempo, synths, fx, patterns.
//
// Routing: every part plays into its own channel, Ndef(\<part>), which goes to
// the master output. An effect is an Ndef that reads channels with
// Ndef.ar(\<part>, 2) and also goes to the master (a send), or a \filter slot on
// a part's channel (an insert). The master output has a limiter.
//
// A file that fails to load changes nothing: the previous version keeps
// playing. Results are written to status.txt.
//
// Evaluating this file again is safe: the clock, the players, the channels and
// the watcher are reused, and only files that changed are reloaded. Cmd-. stops
// everything; evaluate this file again to restart.

(
var projectRoot = nil;   // set to "/absolute/path/to/project" if auto-detection fails
var bpm = 110;           // fallback only: the tempo is read from song/tempo.txt
var beatsPerBar = 4;     // 4/4; changes take effect on the next bar line
var watchInterval = 0.1; // how often to poll song/ (seconds)
var watchSettle = 0.3;   // song/ must stay unchanged this long before changes are applied
var fxFadeTime = 0.5;    // default crossfade (seconds) when an effect changes
var outDevice = nil;               // audio output device name; nil = system default.
// var outDevice = "BlackHole 2ch";   // record via BlackHole (route BlackHole to an output to hear it)
                                   // Takes effect when the server boots (reboot to change).
var server = Server.default;
var fresh;

projectRoot = projectRoot ?? { thisProcess.nowExecutingPath !? { |path| path.dirname } };
// `sclang main.scd` reports a relative path; make it absolute.
if(projectRoot.notNil and: { projectRoot.beginsWith("/").not } and: { projectRoot.findRegexp("^[A-Za-z]:").isEmpty }) {
    projectRoot = if(projectRoot == ".") { File.getcwd } { File.getcwd +/+ projectRoot };
};
if(projectRoot.isNil or: { File.exists(projectRoot +/+ "song").not }) {
    Error("main.scd: project folder not found. Set projectRoot at the top of main.scd.").throw;
};

~aiRoot = projectRoot;
~aiSong = projectRoot +/+ "song";
~aiTempoPath = ~aiSong +/+ "tempo.txt";
~aiKinds = [\tempo, \synths, \fx, \patterns];   // also the order changes are applied in
~aiBeatsPerBar = beatsPerBar;
~aiWatchSettle = watchSettle;
~aiFxFade = fxFadeTime;

// A first start, or a restart after Cmd-. (which stops the clock): start clean.
fresh = ~aiClock.isNil or: { ~aiClock.isRunning.not };
if(fresh) {
    ~aiStrips.do { |name| Pdef(name).stop };
    ((~aiStrips ? []).asArray ++ (~aiFxNames ? []).asArray).do { |name| Ndef(name).clear };
    ~aiStrips = nil;
    ~aiFxNames = nil;
    ~aiLoaded = nil;
    ~aiStatus = nil;
};
~aiStatus = ~aiStatus ?? { Dictionary.new };   // id ("patterns/bass") -> (ok:, state:, message:, time:)
~aiLoaded = ~aiLoaded ?? { Dictionary.new };   // path -> file text currently applied
~aiSig = ~aiSig ?? { Dictionary.new };         // path -> [mtime, size] last seen by the watcher
~aiPending = Set.new;                          // paths changed since the last batch
~aiStrips = ~aiStrips ?? { IdentitySet.new };  // parts that have a channel, Ndef(\<part>)
~aiFxNames = ~aiFxNames ?? { IdentitySet.new };
~aiNotesRef = ~aiNotesRef ?? { Ref.new };      // the group all notes play in

// ---------------------------------------------------------------------------
// Files

~aiKindOf = { |path|
    if(path == ~aiTempoPath) { \tempo } { path.dirname.basename.asSymbol }
};
~aiId = { |path|   // "tempo", "synths/instruments", "fx/space", "patterns/bass"
    if(path == ~aiTempoPath) { "tempo" } { path.dirname.basename ++ "/" ++ path.basename.splitext[0] }
};
~aiName = { |path| path.basename.splitext[0].asSymbol };
~aiValidName = { |name| name.asString.findRegexp("^[a-z][A-Za-z0-9_]*$").notEmpty };

// File signature used by the watcher: mtime + size (avoids missing same-second
// rewrites that change length). nil if the file is missing.
~aiFileSig = { |path|
    if(File.exists(path).not) { nil } { try { [File.mtime(path), File.fileSize(path)] } { nil } }
};

// Every watched file that exists: path -> signature.
~aiScan = {
    var files = Dictionary.new;
    [\synths, \fx, \patterns].do { |kind|
        (~aiSong +/+ kind.asString +/+ "*.scd").pathMatch.do { |path| files[path] = ~aiFileSig.(path) };
    };
    ~aiFileSig.(~aiTempoPath) !? { |sig| files[~aiTempoPath] = sig };
    files
};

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

// ---------------------------------------------------------------------------
// Status: status.txt, one line per file: id  ok|error  state  age_s  message

~aiSetStatus = { |id, ok, state, message|
    ~aiStatus[id] = (ok: ok, state: state, message: message, time: Main.elapsedTime);
};

~aiStateOf = { |id, st|
    var kind = id.split($/)[0].asSymbol, name = id.split($/).last.asSymbol;
    st[\state] ?? {
        switch(kind,
            \patterns, { if(Pdef(name).isPlaying) { "playing" } { "stopped" } },
            \fx, { if(Ndef(name).isMonitoring) { "playing" } { "stopped" } },
            \synths, { "loaded" },
            { "-" }
        )
    }
};

~aiWriteStatus = {
    var rank = { |id| ~aiKinds.indexOf(id.split($/)[0].asSymbol) ? 9 };
    var ids = ~aiStatus.keys.asArray.sort { |a, b|
        if(rank.(a) == rank.(b)) { a <= b } { rank.(a) < rank.(b) }
    };
    File.use(~aiRoot +/+ "status.txt", "w", { |f|
        ids.do { |id|
            var st = ~aiStatus[id];
            f.write("%\t%\t%\t%\t%\n".format(id, if(st[\ok]) { "ok" } { "error" },
                ~aiStateOf.(id, st), (Main.elapsedTime - st[\time]).round(0.1), st[\message]));
        };
    });
};

// ---------------------------------------------------------------------------
// Tempo. tempo.txt holds the BPM as a number; lines starting with // or # are
// comments. Returns [bpmOrNil, errorOrNil].

~aiReadTempo = {
    var text, match, value;
    if(File.exists(~aiTempoPath).not) {
        [nil, "song/tempo.txt not found"]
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

// Apply tempo.txt to the running clock at the next bar line. On an invalid or
// missing file nothing changes.
~aiLoadTempo = {
    var result = ~aiReadTempo.(), newBpm = result[0], error = result[1], at, msg;
    if(error.notNil) {
        msg = "% (tempo unchanged)".format(error);
        "[ai] ERROR tempo: %".format(msg).postln;
        ~aiSetStatus.("tempo", false, "%bpm".format((~aiClock.tempo * 60).round(0.01)), msg);
    } {
        at = ~aiClock.nextTimeOnGrid(~aiBeatsPerBar);
        ~aiClock.schedAbs(at, { ~aiClock.tempo = newBpm / 60; nil });
        msg = "% BPM from the next bar line (beat %)".format(newBpm, at);
        "[ai] tempo: %".format(msg).postln;
        ~aiSetStatus.("tempo", true, "%bpm".format(newBpm.round(0.01)), msg);
    };
    if(File.exists(~aiTempoPath)) { ~aiLoaded[~aiTempoPath] = File.readAllString(~aiTempoPath) };
    error.isNil
};

// ---------------------------------------------------------------------------
// Instruments: evaluate a synths file, which (re-)adds its SynthDefs. Notes
// started after that use the new definitions; sounding notes finish with the
// old ones. A file with an error changes nothing.

~aiSynthBytes = {
    var bytes = IdentityDictionary.new;
    SynthDescLib.global.synthDescs.keysValuesDo { |name, desc|
        desc.def !? { |def| bytes[name] = try { def.asBytes } };
    };
    bytes
};

~aiLoadSynths = { |path|
    var id = ~aiId.(path), before = ~aiSynthBytes.(), after, result, changed, added, msg, ok;
    result = ~aiEvalStaged.(path);
    ok = result[0].isNil;
    if(ok) {
        after = ~aiSynthBytes.();
        added = after.keys.reject { |k| before[k].notNil }.reject { |k| k.asString.beginsWith("temp__") }.asArray.sort;
        changed = after.keys.select { |k| before[k].notNil and: { before[k] != after[k] } }.asArray.sort;
        msg = case
            { added.isEmpty and: { changed.isEmpty } } { "no SynthDef changed" }
            { [
                changed.notEmpty.if { "changed: " ++ changed.join(", ") },
                added.notEmpty.if { "new: " ++ added.join(", ") }
            ].reject(_.isNil).join("; ") ++ " (new notes use them)" };
        ~aiLoaded[path] = result[2];
        "[ai] %: %".format(id, msg).postln;
    } {
        msg = "% (instruments unchanged)".format(result[0]);
        "[ai] ERROR %: %".format(id, msg).postln;
    };
    ~aiSetStatus.(id, ok, nil, msg);
    ok
};

~aiRemoveSynths = { |path|
    ~aiLoaded.removeAt(path);
    ~aiSetStatus.(~aiId.(path), true, "removed", "file deleted; its SynthDefs stay loaded");
};

// ---------------------------------------------------------------------------
// Channels and effects.
//
// Each part plays into its own channel: Ndef(\<part>), a 2-channel audio bus
// that is monitored to the master output. Notes play in a group at the head of
// the server, so they run before every channel and effect; a \filter slot on a
// channel (an insert) therefore processes the part's notes, and an effect that
// reads the channel (Ndef.ar) gets the signal after its inserts.

~aiStrip = { |name|
    var proxy = Ndef(name);
    ~aiStrips.add(name);
    proxy.clock = ~aiClock;
    proxy.quant = ~aiBeatsPerBar;
    if(proxy.isNeutral) { proxy.mold(2, \audio) };
    if(proxy.isMonitoring.not) { proxy.play(out: 0) };
    proxy
};

// Evaluate an fx file. fx/<name>.scd may only change Ndef(\<name>): either its
// source (an effect), or, if <name> is a part, \filter slots on the part's
// channel (inserts). Slots the file set before but no longer sets are removed,
// so the running Ndef always matches the file.
~aiLoadFx = { |path|
    var name = ~aiName.(path), id = ~aiId.(path), proxy, before, result, stale, msg, ok = false;
    block { |done|
        if(~aiValidName.(name).not) {
            msg = "file name must start with a lowercase letter and contain only letters, digits and _";
            done.value;
        };
        proxy = Ndef(name);
        proxy.clock = ~aiClock;
        proxy.quant = ~aiBeatsPerBar;
        proxy.fadeTime = ~aiFxFade;
        before = proxy.objects.indices.collect { |i| [i, proxy.objects[i]] };
        result = ~aiEvalStaged.(path);
        msg = result[0];
        if(msg.notNil) { done.value };
        stale = before.select { |pair| proxy.objects[pair[0]] === pair[1] }.collect(_[0]);
        stale.do { |i| proxy[i] = nil };
        if(proxy.isNeutral) {
            msg = "% does not define Ndef(\\%, ...)".format(path.basename, name);
            done.value;
        };
        if(proxy.isMonitoring.not) { proxy.play(out: 0) };
        ~aiFxNames.add(name);
        ~aiLoaded[path] = result[2];
        ok = true;
        msg = "takes effect at the next bar line (beat %), crossfade % s".format(
            ~aiClock.nextTimeOnGrid(~aiBeatsPerBar), proxy.fadeTime);
        if(stale.notEmpty) { msg = msg ++ "; removed slots no longer in the file: %".format(stale) };
    };
    if(ok) {
        "[ai] %: %".format(id, msg).postln;
    } {
        "[ai] ERROR %: % (still playing the previous version)".format(id, msg).postln;
    };
    ~aiSetStatus.(id, ok, nil, msg);
    ok
};

~aiRemoveFx = { |path|
    var name = ~aiName.(path), id = ~aiId.(path), proxy = Ndef(name), msg;
    ~aiLoaded.removeAt(path);
    ~aiFxNames.remove(name);
    if(~aiStrips.includes(name)) {
        proxy.objects.indices.copy.do { |i| proxy[i] = nil };
        msg = "file deleted: inserts removed from the % channel".format(name);
    } {
        proxy.end(proxy.fadeTime);
        msg = "file deleted: the effect fades out";
    };
    "[ai] %: %".format(id, msg).postln;
    ~aiSetStatus.(id, true, "removed", msg);
};

// ---------------------------------------------------------------------------
// Patterns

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

// Wrap a part's pattern for live use:
// - Routing: notes go to the part's channel, Ndef(\<name>), and play in the
//   notes group, unless the pattern sets \out or \group itself.
// - Bar sync: a Pdef only notices a new source when its current stream asks for
//   its next event, so a long note (an 8-beat chord, say) would delay a change
//   by a bar or more. This shortens the *wait* (\delta) of any event that
//   crosses a bar line and fills the remainder with rests, so the stream is
//   asked for a new event at every bar line. Note lengths (\sustain) are kept.
~aiBarSync = { |pattern, name|
    var bar = beatsPerBar, strip = Ndef(name), notes = ~aiNotesRef;
    Prout { |inval|
        var stream = pattern.asStream, event, delta, now, toBar, eps = 1e-6;
        while { (event = stream.next(inval)).notNil } {
            if(event[\out].isNil) { event[\out] = strip.index };
            if(event[\group].isNil) { event[\group] = notes.value.nodeID };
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

// Load a part from song/patterns/<name>.scd. The new pattern replaces the old
// one on the next bar line; the player, the clock and the other parts are left
// alone, and notes already sounding finish normally. A file that fails to load
// changes nothing: the previous version keeps playing. Returns true on success.
~aiLoadPattern = { |path, autoPlay = true, notify = true|
    var name = ~aiName.(path), id = ~aiId.(path), result, staged, source, check, extra, msg, ok = false;
    block { |done|
        if(~aiValidName.(name).not) {
            msg = "file name must start with a lowercase letter and contain only letters, digits and _";
            done.value;
        };
        // Notify listeners (tests) that a real reload attempt started.
        if(notify) { NetAddr.localAddr.sendMsg('/ai/reloadNotice', name) };
        result = ~aiEvalStaged.(path);
        msg = result[0];
        staged = result[1];
        if(msg.notNil) { done.value };
        source = staged[name] !? { |pdef| pdef.source };
        if(source.isNil) {
            msg = "% must define Pdef(\\%, <pattern>)".format(path.basename, name);
            done.value;
        };
        check = ~aiCheckPattern.(source);
        msg = check[0];
        if(msg.notNil) { done.value };

        // Go live. Pdef(name).quant makes the swap wait for the next bar line.
        ~aiStrip.(name);
        Pdef(name).quant = beatsPerBar;
        Pdef(name).clock = ~aiClock;
        Pdef(name).source = ~aiBarSync.(source, name);
        ~aiLoaded[path] = result[2];
        if(autoPlay and: { Pdef(name).isPlaying.not }) {
            Pdef(name).play(~aiClock, quant: beatsPerBar);
        };
        ok = true;
        msg = "takes effect at the next bar line (beat %)".format(~aiClock.nextTimeOnGrid(beatsPerBar));
        extra = staged.keys.reject { |k| k == name };
        if(extra.notEmpty) {
            msg = msg ++ "; ignored other Pdefs defined in this file: %".format(extra.asArray.join(", "));
        };
        check[1] !? { |warning| msg = msg ++ "; WARNING: " ++ warning };
    };
    if(ok) {
        "[ai] %: %".format(id, msg).postln;
    } {
        "[ai] ERROR %: % (still playing the previous version)".format(id, msg).postln;
    };
    ~aiSetStatus.(id, ok, nil, msg);
    ok
};

// A deleted part stops just before the next bar line; its sounding notes finish.
~aiRemovePattern = { |path|
    var name = ~aiName.(path), id = ~aiId.(path), at, msg = "file deleted";
    ~aiLoaded.removeAt(path);
    if(Pdef(name).isPlaying) {
        at = ~aiClock.nextTimeOnGrid(beatsPerBar);
        ~aiClock.schedAbs(at - 0.001, {
            if(~aiLoaded[path].isNil) { Pdef(name).stop; ~aiWriteStatus.() };
            nil
        });
        msg = "file deleted: the part stops at the next bar line (beat %)".format(at);
    };
    "[ai] %: %".format(id, msg).postln;
    ~aiSetStatus.(id, true, "removed", msg);
};

// ---------------------------------------------------------------------------
// Apply a set of changed files (added, changed or deleted) in the order tempo,
// synths, fx, patterns, so a new instrument or effect is in place before the
// part that uses it. Files whose text is identical to what is already applied
// are skipped unless force is true. initial: loading at start (parts are not
// started one by one, and no reload notices are sent).
~aiApply = { |paths, force = false, initial = false|
    var list = List[];
    ~aiKinds.do { |kind| list.addAll(paths.asArray.select { |p| ~aiKindOf.(p) == kind }.sort) };
    list.do { |path|
        var kind = ~aiKindOf.(path), id = ~aiId.(path), code, active;
        if(File.exists(path).not) {
            switch(kind,
                \tempo, { ~aiLoadTempo.() },
                \synths, { ~aiRemoveSynths.(path) },
                \fx, { ~aiRemoveFx.(path) },
                \patterns, { ~aiRemovePattern.(path) }
            );
        } {
            code = File.readAllString(path);
            active = switch(kind,
                \patterns, { Pdef(~aiName.(path)).isPlaying or: { initial } },
                \fx, { Ndef(~aiName.(path)).isMonitoring },
                { true }
            );
            if(force.not and: { active } and: { code == ~aiLoaded[path] }) {
                if(initial.not) { "[ai] %: identical to the version already loaded, skipped".format(id).postln };
                ~aiStatus[id] !? { |st|
                    if(st[\ok].not) { ~aiSetStatus.(id, true, nil, "unchanged: identical to the version already loaded") };
                };
            } {
                switch(kind,
                    \tempo, { ~aiLoadTempo.() },
                    \synths, { ~aiLoadSynths.(path) },
                    \fx, { ~aiLoadFx.(path) },
                    \patterns, { ~aiLoadPattern.(path, initial.not, initial.not) }
                );
            };
        };
    };
    ~aiWriteStatus.();
};

// Poll song/. A batch of changes is applied once nothing has changed for
// watchSettle seconds, so a half-written file or a checkout in progress is
// never loaded.
~aiStartWatcher = {
    SkipJack.stop("aiWatch");
    ~aiSig = ~aiScan.();
    ~aiPending = Set.new;
    SkipJack({
        var now = Main.elapsedTime, files, batch;
        try {
            files = ~aiScan.();
            files.keysValuesDo { |path, sig|
                if(sig != ~aiSig[path]) {
                    if(~aiPending.includes(path).not) { "[ai] changed: %".format(~aiId.(path)).postln };
                    ~aiPending.add(path);
                    ~aiLastChange = now;
                };
            };
            ~aiSig.keys.do { |path|
                if(files[path].isNil) {
                    if(~aiPending.includes(path).not) { "[ai] deleted: %".format(~aiId.(path)).postln };
                    ~aiPending.add(path);
                    ~aiLastChange = now;
                };
            };
            ~aiSig = files;
            if(~aiPending.notEmpty and: { now - ~aiLastChange >= ~aiWatchSettle }) {
                batch = ~aiPending;
                ~aiPending = Set.new;
                ~aiApply.(batch);
            };
        } { |err|
            "[ai] watcher error: %".format(err.errorString).postln;
        };
    }, watchInterval, false, "aiWatch");
};

// Reload one part (or any song file given as "fx/space", "synths/instruments",
// "tempo") on request, even if unchanged. Used by OSC /ai/reload.
~reloadPattern = { |name, replyAddr|
    var key = name.asString, path, id, st;
    path = case
        { key == "tempo" } { ~aiTempoPath }
        { key.includes($/) } { ~aiSong +/+ key ++ ".scd" }
        { ~aiSong +/+ "patterns" +/+ key ++ ".scd" };
    id = ~aiId.(path);
    if(File.exists(path)) {
        ~aiApply.([path], true);
    } {
        ~aiSetStatus.(id, false, nil, "file not found: %".format(path));
        ~aiWriteStatus.();
    };
    st = ~aiStatus[id];
    replyAddr !? { |addr| addr.sendMsg('/ai/reloaded', key, if(st[\ok]) { "ok" } { "error" }, st[\message]) };
    st[\ok]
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
    var files = ~aiScan.(), tempoResult, gone, parts;

    // Master: a limiter on the main output, after everything else.
    SynthDef(\aiMaster, { |out = 0, level = 0.9|
        ReplaceOut.ar(out, Limiter.ar(In.ar(out, 2), level));
    }).add;

    // Tempo comes from song/tempo.txt; main.scd's bpm is only the fallback.
    tempoResult = ~aiReadTempo.();
    if(tempoResult[1].isNil) {
        bpm = tempoResult[0];
    } {
        "[ai] WARNING: %; using % BPM from main.scd".format(tempoResult[1], bpm).postln;
    };
    if(File.exists(~aiTempoPath)) { ~aiLoaded[~aiTempoPath] = File.readAllString(~aiTempoPath) };
    ~aiSetStatus.("tempo", tempoResult[1].isNil, "%bpm".format(bpm),
        tempoResult[1] !? { |e| "%; using main.scd fallback".format(e) } ? "from song/tempo.txt");

    // Instruments first, so every part's instruments are known.
    ~aiApply.(files.keys.select { |p| ~aiKindOf.(p) == \synths }, false, true);
    server.sync;

    // The group all notes play in (before every channel and effect), and the master.
    if(~aiNotes.isNil or: { ~aiNotes.isPlaying.not }) {
        ~aiNotes = Group.head(RootNode(server));
        NodeWatcher.register(~aiNotes, true);
    };
    ~aiNotesRef.value = ~aiNotes;
    // An older version of this engine ran a master reverb synth; it is now song/fx.
    ~aiReverb !? { |old| if(old.isPlaying) { old.free } };
    ~aiReverb = nil;
    if(~aiMaster.isNil or: { ~aiMaster.isPlaying.not }) {
        ~aiMaster = Synth.tail(RootNode(server), \aiMaster);
        NodeWatcher.register(~aiMaster, true);
    };

    // The one shared clock. Reused if it is still running.
    if(fresh) {
        ~aiClock = TempoClock(bpm / 60);
    } {
        ~aiClock.tempo = bpm / 60;
    };

    // Effects, then parts. Files that disappeared since the last evaluation are
    // removed. Parts are loaded first and then started together on the next bar.
    gone = ~aiLoaded.keys.reject { |p| files[p].notNil or: { p == ~aiTempoPath } };
    ~aiApply.(gone ++ files.keys.select { |p| [\fx, \patterns].includes(~aiKindOf.(p)) }, false, true);
    parts = files.keys.select { |p| ~aiKindOf.(p) == \patterns and: { ~aiLoaded[p].notNil } }
        .collect { |p| ~aiName.(p) }.asArray.sort;
    parts.do { |name|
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
        ~aiStatus.keysValuesDo { |id, st|
            addr.sendMsg('/ai/status', id, if(st[\ok]) { "ok" } { "error" },
                ~aiStateOf.(id, st), st[\message], (Main.elapsedTime - st[\time]).round(0.1));
        };
    }, '/ai/status');

    "[ai] playing at % BPM; parts: %".format(bpm, parts.join(", ")).postln;
    "[ai] watching %".format(~aiSong).postln;
    "[ai] status: %/status.txt; OSC /ai/reload on port %".format(~aiRoot, NetAddr.langPort).postln;
};
)
