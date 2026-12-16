// tests/live_swap_test.scd — end-to-end acceptance test (no Python).
//
//   sclang tests/live_swap_test.scd              # muted
//   sclang tests/live_swap_test.scd audible      # hear it
//   sclang tests/live_swap_test.scd keep         # keep the temp folder
//
// Copies main.scd and the fixture song (tests/fixture, independent of song/) to
// a temporary folder, boots a private test server, runs main.scd unchanged,
// edits song files on a musical timeline, then checks that every swap landed on
// the next bar line and that other parts never drifted. Also adds a part, an
// instrument and an insert effect in one batch (like a git checkout) and
// deletes them again. Takes about a minute. Exit code 0 = pass, 1 = fail, 2 = setup error.

(
var argv = thisProcess.argv;
var muted = argv.includes("audible").not and: { argv.includes("--audible").not };
var keep = argv.includes("keep") or: { argv.includes("--keep") };
var testsDir = thisProcess.nowExecutingPath.dirname;
var project = testsDir.dirname;
var work = Platform.defaultTempDir +/+ "ai-sc-test-" ++ Date.getDate.rawSeconds.round.asInteger ++ "-" ++ rrand(1000, 9999);
var root = work +/+ "project";
var songDir = root +/+ "song";
var patternsDir = songDir +/+ "patterns";
var fixture = testsDir +/+ "fixture";
var port = 57100 + rrand(0, 800);
var parts = [\drums, \bass, \harmony, \melody];
var eps = 1e-6;
var rejectedVersions = [97, 98, 99];

var events = List[];
var reloads = List[];
var meters = List[];
var nodeGo = IdentityDictionary.new;
var nodeEnd = IdentityDictionary.new;
var instPeaks = IdentityDictionary.new;
var startClock, startPlayers, reevalBeat, readyAt, tempo;
var failures = 0;
var bassOnceOk = false;
var batchBeat, removeBeat, insertAfterAdd, insertAfterRemove, extraSynthStatus, brokenStatus;

// Run bin/sc in the background (sclang must stay free to answer it); its output
// and exit code go to work/<name>.txt.
var scShell = { |args, name|
    "cd % && bash bin/sc % > % 2>&1; echo \"exit $?\" >> %".format(root.shellQuote, args,
        (work +/+ name ++ ".txt").shellQuote, (work +/+ name ++ ".txt").shellQuote).unixCmd;
};
var scResult = { |name| var path = work +/+ name ++ ".txt"; if(File.exists(path)) { File.readAllString(path) } { "" } };

var fmt = { |x| if(x.isNumber) { x.asFloat.asStringPrec(15) } { x.asString } };

var melodyV2 =
"// test version 2
Pdef(\\melody,
    Pbind(
        \\instrument, \\aiTone, \\scale, Scale.minor, \\root, 9, \\octave, 6,
        \\degree, Pseq([0, 4, 2, 7], inf),
        \\dur, Pseq([1.5, 1, 1.5], inf),
        \\amp, 0.05, \\release, 1, \\aiVersion, 2
    )
);
";
var melodyV3 =
"// test version 3
Pdef(\\melody,
    Pbind(
        \\instrument, \\aiTone, \\scale, Scale.minor, \\root, 9, \\octave, 6,
        \\degree, Pseq([7, 6, 4], inf),
        \\dur, Pseq([1.5, 1, 1.5], inf),
        \\amp, 0.05, \\release, 1, \\aiVersion, 3
    )
);
";
var melodyV4 =
"// test version 4
Pdef(\\melody,
    Pbind(
        \\instrument, \\aiTone, \\scale, Scale.minor, \\root, 9, \\octave, 6,
        \\degree, Pseq([2, 4, 9, 7], inf),
        \\dur, Pseq([1.5, 1, 1.5], inf),
        \\amp, 0.05, \\release, 1, \\aiVersion, 4
    )
);
";
var harmonyV2 =
"// test version 2
Pdef(\\harmony,
    Pbind(
        \\instrument, \\aiTone, \\scale, Scale.minor, \\root, 9, \\octave, 4,
        \\degree, Pseq([[0, 2, 4], [-2, 0, 2]], inf),
        \\dur, 8, \\legato, 1, \\amp, 0.03, \\attack, 1, \\release, 3,
        \\aiVersion, 2
    )
);
";
var melodySyntax =
"Pdef(\\melody, Pbind(\\degree, Pseq([0, 1, 2], inf), \\dur, 1, \\aiVersion, 97)
";
var melodyRuntime =
"Pdef(\\melody, Pbind(\\instrument, \\aiTone, \\degree, Pfunc { nil + 1 }, \\dur, 1, \\aiVersion, 98));
";
var melodyUnknown =
"Pdef(\\melody, Pbind(\\instrument, \\aiFlute, \\degree, 0, \\dur, 1, \\aiVersion, 99));
";

// Added in one batch at beat 81.5 (like a git checkout), deleted at 97.5.
// The pattern is written before the instrument it uses: the engine must apply
// synths before patterns regardless of write order.
var extraPattern =
"Pdef(\\extra, Pbind(\\instrument, \\aiTestBlip, \\degree, 0, \\dur, 1, \\amp, 0.03));
";
var extraSynth =
"SynthDef(\\aiTestBlip, { |out = 0, freq = 880, amp = 0.05|
    var env = EnvGen.kr(Env.perc(0.001, 0.1), doneAction: Done.freeSelf);
    Out.ar(out, SinOsc.ar(freq ! 2) * env * amp);
}).add;
";
var melodyInsert =
"Ndef(\\melody)[10] = \\filter -> { |in| in * 0.5 };
";
var brokenFx =
"Ndef(\\broken, { SinOsc.ar(440 ! 2) * 0.01 );
";

var copyTree = {
    File.mkdir(work);
    File.mkdir(root);
    File.mkdir(songDir);
    File.copy(project +/+ "main.scd", root +/+ "main.scd");
    File.mkdir(root +/+ "bin");
    File.copy(project +/+ "bin" +/+ "sc", root +/+ "bin" +/+ "sc");
    File.copy(fixture +/+ "tempo.txt", songDir +/+ "tempo.txt");
    ["synths", "fx", "patterns"].do { |folder|
        File.mkdir(songDir +/+ folder);
        (fixture +/+ folder +/+ "*.scd").pathMatch.do { |path|
            File.copy(path, songDir +/+ folder +/+ path.basename);
        };
    };
};

var writeNow = { |path, text| File.use(path, "w", { |f| f.write(text) }) };

var writeLikeEditor = { |path, text|
    var half = (text.size / 2).asInteger.max(1);
    File.use(path, "w", { |f| f.write(text.copyRange(0, half - 1)) });
    0.1.wait;
    File.use(path, "w", { |f| f.write(text) });
};

var waitUntilBeat = { |beat|
    while { ~aiClock.beats < beat } { 0.01.wait };
};

var nextBar = { |beat|
    ((beat + eps).div(4) + 1) * 4
};

var check = { |ok, label, detail|
    var mark = if(ok) { "PASS" } { "FAIL" };
    var extra = if(detail.notNil and: { detail.asString.size > 0 }) { " — " ++ detail } { "" };
    "  [%] %".format(mark, label ++ extra).postln;
    if(ok.not) { failures = failures + 1 };
    ok
};

var onsets = { |part, version|
    var list = events.select { |e|
        (e[0] == part) and: { version.isNil or: { e[1] == version } }
    }.collect(_[2]).sort;
    list
};

var followsCycle = { |beats, cycle|
    var gaps, ok = false;
    if(beats.size < 2) {
        false
    } {
        gaps = beats.differentiate.drop(1);
        cycle.size.do { |rotation|
            if(ok.not) {
                ok = gaps.size.collect { |i|
                    abs(gaps[i] - cycle.wrapAt(rotation + i)) < 1e-4
                }.every(_ == true);
            };
        };
        ok
    }
};

var analyse = {
    var reloadMap = IdentityDictionary.new;
    var melodyReloads, harmonyReloads, bassReloads;
    var starts, start, drumFirst, endBeat, swaps, boundaries;
    var reeval, onceBar, bassBeats, harmonyV1, harmonyV2, melodyV2On, melodyV3On;
    var drumBars, allBars, doubled, latency, short, crossing;
    var levelBars, quiet, statusText, statusRows, fileReloads;

    reloads.do { |r|
        var name = r[1].asSymbol;
        reloadMap[name] = reloadMap[name] ?? { List[] };
        reloadMap[name].add(r[0]);
    };
    melodyReloads = reloadMap[\melody] ? List[];
    harmonyReloads = reloadMap[\harmony] ? List[];
    bassReloads = reloadMap[\bass] ? List[];

    "".postln;
    "Startup".postln;
    starts = (bass: onsets.(\bass).first, harmony: onsets.(\harmony).first);
    start = starts[\bass];
    check.(
        start.notNil and: { abs(start % 4) < eps } and: { starts[\harmony] == start },
        "bass and harmony start together on a bar line",
        "beats %".format(starts)
    );
    drumFirst = onsets.(\drums).first;
    check.(
        drumFirst.notNil and: { start.notNil } and: { drumFirst >= (start - eps) } and: { drumFirst < (start + 4) },
        "drums start in the first bar",
        "first drum event at beat %".format(drumFirst)
    );

    endBeat = events.collect(_[2]).maxItem ? 0;
    check.(
        (melodyReloads.size == 6) and: { harmonyReloads.size == 1 } and: { bassReloads.size == 1 },
        "SuperCollider attempted exactly one reload per edit",
        "melody % (expected 6), harmony % (expected 1), bass via OSC % (expected 1)".format(
            melodyReloads.size, harmonyReloads.size, bassReloads.size)
    );
    if((melodyReloads.size != 6) or: { harmonyReloads.size != 1 }) {
        ^false
    };

    swaps = [
        [\melody, 1, 2, melodyReloads[0]],
        [\harmony, 1, 2, harmonyReloads[0]],
        [\melody, 2, 3, melodyReloads[4]],
        [\melody, 3, 4, melodyReloads[5]]
    ];
    boundaries = List[];
    swaps.do { |row|
        var part = row[0], old = row[1], new = row[2], requested = row[3];
        var expected = nextBar.(requested);
        var newOn, oldOn, ringing;
        "".postln;
        "Swap: % v% -> v% (request arrived at beat %)".format(part, old, new, requested.round(0.001)).postln;
        if(part == \harmony) {
            check.(expected % 8 == 4, "the bar line falls in the middle of a sounding 8-beat chord",
                "bar line at beat %".format(expected));
            ringing = events.select { |e|
                (e[0] == \harmony) and: { e[1] == old } and: { e[2] < expected } and: { (e[2] + e[5]) > expected }
            }.collect({ |e| e[4] }).flat;
            check.(ringing.notEmpty, "old chord is still held at the swap (a plain Pdef would swap a bar late)",
                "% chord notes held".format(ringing.size));
        };
        boundaries.add(expected);
        newOn = onsets.(part, new);
        oldOn = onsets.(part, old);
        check.(newOn.notEmpty and: { abs(newOn.first - expected) < eps },
            "new version starts on the next bar line",
            "first v% event at beat %, next bar line %".format(new, newOn.first, expected));
        check.(oldOn.notEmpty and: { oldOn.last < (expected - eps) },
            "old version plays nothing after the bar line",
            "last v% event at beat %".format(old, oldOn.last));
        parts.do { |other|
            var around;
            if(other != part) {
                around = onsets.(other).select { |b| (b >= (expected - 8 - eps)) and: { b < (expected + 8 - eps) } };
                check.(
                    around.any { |b| b < expected } and: { around.any { |b| b >= (expected - eps) } },
                    "% keeps playing through the swap".format(other),
                    "% events in the two bars before and after".format(around.size)
                );
            };
        };
    };

    "".postln;
    "Parts that were not edited stay on their grid".postln;
    reeval = reevalBeat ? -1;
    check.(reeval > 0, "main.scd was evaluated a second time mid-performance", "at beat %".format(reeval.round(0.01)));
    onceBar = if(bassReloads.notEmpty) { nextBar.(bassReloads.first) } { inf };
    bassBeats = onsets.(\bass).select { |b| b < (onceBar - eps) };
    check.(
        followsCycle.(bassBeats, [3, 1, 4]) and: { bassBeats.last > boundaries.last },
        "bass: every note exactly on its 3-1-4 rhythm through all the other edits",
        "% notes, beats %..%".format(bassBeats.size, bassBeats.first.round(0.1), bassBeats.last.round(0.1))
    );
    harmonyV1 = onsets.(\harmony, 1);
    harmonyV2 = onsets.(\harmony, 2);
    check.(followsCycle.(harmonyV1, [8]) and: { followsCycle.(harmonyV2, [8]) },
        "harmony: a chord every 8 beats before and after its own swap",
        "v1 %, v2 %".format(harmonyV1, harmonyV2));
    melodyV2On = onsets.(\melody, 2);
    check.(
        followsCycle.(melodyV2On, [1.5, 1, 1.5]) and: { melodyV2On.last >= (boundaries[2] - 1.5 - eps) },
        "melody v2: uninterrupted through the harmony swap and the three rejected edits",
        "% notes, beats %..%".format(melodyV2On.size, melodyV2On.first.round(0.1), melodyV2On.last.round(0.1))
    );
    melodyV3On = onsets.(\melody, 3);
    check.(
        followsCycle.(melodyV3On, [1.5, 1, 1.5]) and: { melodyV3On.first < reeval } and: { reeval < melodyV3On.last },
        "melody v3: phrase not restarted by evaluating main.scd again",
        "% notes, beats %..%".format(melodyV3On.size, melodyV3On.first.round(0.1), melodyV3On.last.round(0.1))
    );
    drumBars = IdentitySet.new;
    onsets.(\drums).do { |b| drumBars.add((b + eps).div(4)) };
    allBars = IdentitySet.new;
    block {
        var b = start.div(4);
        var last = endBeat.div(4);
        while { b < last } {
            allBars.add(b);
            b = b + 1;
        };
    };
    check.(allBars.every { |b| drumBars.includes(b) }, "drums: at least one hit in every bar",
        "missing bars: %".format(allBars.select { |b| drumBars.includes(b).not }.asArray.sort));
    check.(events.any { |e| rejectedVersions.includes(e[1]) }.not, "rejected edits never played");

    "".postln;
    "Clock and players".postln;
    check.(~aiClock === startClock, "the shared TempoClock is the same object throughout");
    check.(~aiClock.isRunning and: { abs(~aiClock.tempo - (110 / 60)) < 1e-9 },
        "clock still running at 110 BPM");
    check.(parts.collect { |n, i| Pdef(n).player === startPlayers[i] }.every(_ == true),
        "no Pdef player was recreated");
    doubled = Dictionary.new;
    events.do { |e|
        var key = [e[0], e[2].round(0.0001), e[3]];
        doubled[key] = (doubled[key] ? 0) + 1;
    };
    doubled = doubled.select { |n| n > 1 }.keys.asArray;
    check.(doubled.isEmpty, "no part ever played two events at once (no duplicate players)",
        if(doubled.notEmpty) { "duplicates: %".format(doubled.copyRange(0, (doubled.size - 1).min(4))) } { "" });
    check.(parts.collect { |n| Pdef(n).isPlaying }.every(_ == true), "all four parts still playing at the end");

    "".postln;
    "Sounding notes are not cut off".postln;
    latency = s.latency;
    short = List[];
    crossing = 0;
    events.do { |e|
        var part = e[0], beat = e[2], instrument = e[3], ids = e[4], sustain = e[5], release = e[6], logical = e[7];
        var expectedLife, startBeat, endBeatNote;
        if(instrument == \aiTone) {
            expectedLife = (sustain / tempo) + release;
            ids.do { |node|
                var go = nodeGo[node], end = nodeEnd[node] ? -1, life;
                if(go.notNil and: { end >= 0 }) {
                    life = end - (logical + latency);
                    if(life < (expectedLife - 0.03)) {
                        short.add([part, beat, node, life.round(0.001), expectedLife.round(0.001)]);
                    };
                };
            };
            startBeat = beat;
            endBeatNote = beat + (sustain + (release * tempo));
            if(boundaries.any { |b| (startBeat < (b - eps)) and: { endBeatNote > (b + eps) } }) {
                crossing = crossing + 1;
            };
        };
    };
    check.(short.isEmpty, "every note lived its full length (sustain + release)",
        if(short.notEmpty) { "% cut short: %".format(short.size, short.copyRange(0, (short.size - 1).min(4))) } { "" });
    check.(crossing > 0, "some notes were sounding across a swap and still finished normally",
        "% such notes".format(crossing));

    "".postln;
    "Sound".postln;
    levelBars = Dictionary.new;
    meters.do { |m|
        var bar = m[0].div(4);
        levelBars[bar] = max(levelBars[bar] ? 0, m[1]);
    };
    quiet = allBars.asArray.select { |b| (levelBars[b] ? 0) < 0.01 }.sort;
    check.(quiet.isEmpty, "output is audible in every bar", "quiet bars: %".format(quiet));
    [\aiTone, \aiKick, \aiHat].do { |name, i|
        check.((instPeaks[i] ? 0) > 0.01, "% makes sound on its own".format(name),
            "level %".format((instPeaks[i] ? 0).round(0.001)));
    };

    "".postln;
    "File watcher and status".postln;
    fileReloads = melodyReloads.size + harmonyReloads.size;
    check.(fileReloads == 7, "one reload attempt per edit despite two-chunk writes",
        "% file-driven attempts".format(fileReloads));
    statusText = File.readAllString(root +/+ "status.txt");
    statusRows = Dictionary.new;
    statusText.split($\n).do { |line|
        var fields = line.split($\t);
        if(fields.size >= 3) { statusRows[fields[0].asSymbol] = fields };
    };
    check.(
        parts.every { |p|
            var row = statusRows[("patterns/" ++ p).asSymbol];
            row.notNil and: { row[1] == "ok" } and: { row[2] == "playing" }
        },
        "status.txt reports all four parts ok and playing"
    );
    check.(
        [\tempo, 'synths/instruments', 'fx/space'].every { |id|
            statusRows[id].notNil and: { statusRows[id][1] == "ok" }
        },
        "status.txt reports tempo, instruments and the reverb ok"
    );
    statusRows.keys.asArray.sort.do { |id|
        ("      " ++ statusRows[id].keep(5).join("\t")).postln;
    };
    check.(bassOnceOk, "OSC /ai/reload bass gets a confirmation");
    check.(
        onsets.(\bass).last > nextBar.(bassReloads.first),
        "bass keeps playing after the OSC reload"
    );

    "".postln;
    "Batch add and delete (like a git checkout)".postln;
    block {
        var extraOn = onsets.(\extra), notice = (reloadMap[\extra] ? []).first, stopBar;
        check.(notice.notNil and: { extraOn.notEmpty } and: { abs(extraOn.first - nextBar.(notice)) < eps },
            "new part starts on the next bar line, with an instrument from the same batch",
            "first event at beat %, batch applied at beat %".format(extraOn.first, notice));
        check.(extraSynthStatus.notNil and: { extraSynthStatus[\ok] }
            and: { extraSynthStatus[\message].contains("new: aiTestBlip") },
            "the new instrument file is reported", extraSynthStatus !? { |st| st[\message] });
        check.(insertAfterAdd == [10], "the insert effect is on the melody channel",
            "slots %".format(insertAfterAdd));
        stopBar = removeBeat !? { |b| nextBar.(b) };
        check.(stopBar.notNil and: { extraOn.last < (stopBar - eps) } and: { extraOn.last >= (stopBar - 1 - eps) },
            "deleted part plays up to the next bar line and then stops",
            "last event at beat %, deletion applied at beat %".format(extraOn.last, removeBeat));
        check.(Pdef(\extra).isPlaying.not, "deleted part is stopped");
        check.(insertAfterRemove == [], "deleting the fx file removes the insert",
            "slots %".format(insertAfterRemove));
        check.(statusRows['patterns/extra'].notNil and: { statusRows['patterns/extra'][2] == "removed" },
            "status.txt reports the deleted part as removed");
        check.(brokenStatus.notNil and: { brokenStatus[\ok].not },
            "a broken fx file is reported as an error", brokenStatus !? { |st| st[\message] });
    };

    "".postln;
    "bin/sc".postln;
    block {
        var evalOk = scResult.("sc_eval"), evalError = scResult.("sc_eval_error");
        var waitOk = scResult.("sc_wait"), waitError = scResult.("sc_wait_error");
        var show = { |text| text.replace("\n", " | ").replace("\t", " ") };
        check.(evalOk == "-> 110.0\nexit 0\n", "eval returns the result", show.(evalOk));
        check.(evalError.beginsWith("ERROR: Message '+' not understood") and: { evalError.endsWith("exit 1\n") },
            "eval returns the error", show.(evalError));
        check.(["patterns/extra\tok", "synths/extra\tok", "fx/melody\tok"].every { |row| waitOk.contains(row) }
            and: { waitOk.endsWith("exit 0\n") },
            "wait returns once the batch is applied, with its status lines", show.(waitOk));
        check.(waitError.contains("fx/broken\terror") and: { waitError.endsWith("exit 1\n") },
            "wait reports a file that failed to load", show.(waitError));
    };

    "".postln;
    if(failures > 0) {
        "FAILED: % check(s) failed".format(failures).postln;
        false
    } {
        "ALL PASSED".postln;
        true
    }
};

// --- setup ------------------------------------------------------------------------

if(File.exists(project +/+ "main.scd").not) {
    "live_swap_test: project root not found at %".format(project).error;
    2.exit;
};

copyTree.();
"work dir: %".format(work).postln;

Server.default = Server(\aiTest, NetAddr("127.0.0.1", port));
s = Server.default;
s.options.numInputBusChannels = 0;
s.latency = 0.2;

(parts ++ [\extra]).do { |name|
    Pdef(name).set(\callback, { |ev|
        var ids = ev[\id];
        ids = if(ids.isNil) { [] } { ids.asArray };
        if(ev.isRest.not) {
            events.add([name, ev[\aiVersion] ? 1, thisThread.beats, ev[\instrument],
                ids, ev.use { ~sustain.value }, ev[\release] ? 0.8, thisThread.seconds]);
        };
    });
};

OSCFunc({ |msg| nodeGo[msg[1]] = Main.elapsedTime }, '/n_go', s.addr).permanent_(true);
OSCFunc({ |msg| nodeEnd[msg[1]] = Main.elapsedTime }, '/n_end', s.addr).permanent_(true);
OSCFunc({ |msg| ~aiClock !? { reloads.add([~aiClock.beats, msg[1]]) } }, '/ai/reloadNotice').permanent_(true);
OSCFunc({ |msg| ~aiClock !? { meters.add([~aiClock.beats, msg[3]]) } }, '/aiTestMeter', s.addr).permanent_(true);
OSCFunc({ |msg| instPeaks[msg[2]] = max(instPeaks[msg[2]] ? 0, msg[3]) }, '/aiTestInst', s.addr).permanent_(true);

thisProcess.interpreter.executeFile(root +/+ "main.scd");

Routine {
    var ok, steps, deadline;

    deadline = Main.elapsedTime + 60;
    while {
        (~aiClock.isNil or: { parts.any { |n| Pdef(n).isPlaying.not } }) and: { Main.elapsedTime < deadline }
    } { 0.02.wait };
    if(~aiClock.isNil or: { parts.any { |n| Pdef(n).isPlaying.not } }) {
        "SuperCollider did not become ready (server port %)".format(port).error;
        2.exit;
    };

    SynthDef(\aiTestMeter, {
        ReplaceOut.ar(0, In.ar(0, 2) * (1 - \mute.kr(0)));
    }).add;
    SynthDef(\aiTestMeterTap, {
        var sig = In.ar(0, 2);
        SendReply.kr(Impulse.kr(20), '/aiTestMeter', Amplitude.kr(sig.abs.sum, 0.001, 0.05));
    }).add;
    SynthDef(\aiTestInstTap, { |bus = 64, which = 0|
        SendReply.kr(Impulse.kr(50), '/aiTestInst', Amplitude.kr(In.ar(bus, 2).abs.sum, 0.001, 0.05), which);
    }).add;
    s.sync;
    Synth.after(s.defaultGroup, \aiTestMeterTap);
    Synth.tail(RootNode(s), \aiTestMeter, [\mute, muted.binaryValue]);
    s.sync;

    startClock = ~aiClock;
    startPlayers = parts.collect { |n| Pdef(n).player };
    readyAt = ~aiClock.beats;
    tempo = ~aiClock.tempo;
    "sclang on port %, tempo % beats/s, bar %s".format(
        NetAddr.langPort, tempo.round(0.0001), (4 / tempo).round(0.01)).postln;
    scShell.("eval '~aiClock.tempo * 60'", "sc_eval");
    scShell.("eval 'nil + 1'", "sc_eval_error");

    steps = [
        [17.5, \melody, melodyV2, "melody v2"],
        [33.5, \harmony, harmonyV2, "harmony v2 (mid-chord)"],
        [45.5, \melody, melodySyntax, "melody with a syntax error"],
        [50.5, \melody, melodyRuntime, "melody with a runtime error"],
        [55.5, \melody, melodyUnknown, "melody with an unknown instrument"],
        [61.5, \melody, melodyV3, "melody v3"],
        [69.5, nil, nil, "evaluate main.scd again"],
        [77.5, \melody, melodyV4, "melody v4"]
    ];
    steps.do { |step|
        var beat = step[0], part = step[1], text = step[2], label = step[3];
        waitUntilBeat.(beat);
        "beat %  %".format(beat.asString.padLeft(5, " "), label).postln;
        if(part.isNil) {
            reevalBeat = ~aiClock.beats;
            thisProcess.interpreter.executeFile(root +/+ "main.scd");
        } {
            writeLikeEditor.(patternsDir +/+ part ++ ".scd", text);
        };
    };

    // One batch, like a checkout: a new part (written first), the instrument it
    // uses, and an insert effect on the melody channel.
    waitUntilBeat.(81.5);
    "beat  81.5  batch: new part + new instrument + melody insert".postln;
    batchBeat = ~aiClock.beats;
    writeNow.(patternsDir +/+ "extra.scd", extraPattern);
    writeNow.(songDir +/+ "synths" +/+ "extra.scd", extraSynth);
    writeNow.(songDir +/+ "fx" +/+ "melody.scd", melodyInsert);
    scShell.("wait song/patterns/extra.scd song/synths/extra.scd song/fx/melody.scd", "sc_wait");
    while { ~aiStatus["patterns/extra"].isNil and: { ~aiClock.beats < 86 } } { 0.01.wait };
    0.1.wait;
    extraSynthStatus = ~aiStatus["synths/extra"].copy;
    insertAfterAdd = Ndef(\melody).objects.indices.copy;  // copy: indices is the live array

    waitUntilBeat.(88);
    // Force-reload bass over OSC to exercise /ai/reload.
    block { |break|
        var reply;
        var osc = OSCFunc({ |msg|
            reply = msg;
            if((msg[1].asString == "bass") and: { msg[2].asString == "ok" }) { bassOnceOk = true };
        }, '/ai/reloaded');
        NetAddr.localAddr.sendMsg('/ai/reload', "bass");
        while { reply.isNil and: { ~aiClock.beats < 94 } } { 0.01.wait };
        osc.free;
    };

    // Delete the batch again, and add a broken effect.
    waitUntilBeat.(97.5);
    "beat  97.5  delete the batch; add a broken fx file".postln;
    File.delete(patternsDir +/+ "extra.scd");
    File.delete(songDir +/+ "synths" +/+ "extra.scd");
    File.delete(songDir +/+ "fx" +/+ "melody.scd");
    writeNow.(songDir +/+ "fx" +/+ "broken.scd", brokenFx);
    scShell.("wait song/fx/broken.scd", "sc_wait_error");
    while {
        (~aiStatus["patterns/extra"] !? { |st| st[\state] } != "removed") and: { ~aiClock.beats < 102 }
    } { 0.01.wait };
    removeBeat = ~aiClock.beats;
    0.1.wait;
    insertAfterRemove = Ndef(\melody).objects.indices.copy;  // copy: indices is the live array
    brokenStatus = ~aiStatus["fx/broken"].copy;

    waitUntilBeat.(106);

    // Instrument solos into a private bus.
    [\aiTone, \aiKick, \aiHat].do { |def, i|
        var tap = Synth.tail(RootNode(s), \aiTestInstTap, [\bus, 64, \which, i]);
        var voice = Synth.head(s.defaultGroup, def, [\out, 64, \freq, 220, \amp, 0.2]);
        0.4.wait;
        if(def == \aiTone) { voice.set(\gate, 0) };
        0.3.wait;
        tap.free;
    };
    0.3.wait;

    ok = analyse.();
    if(keep or: { ok.not }) {
        "logs kept in %".format(work).postln;
    } {
        ("rm -rf " ++ work.shellQuote).systemCmd;
    };
    s.quit;
    1.wait;
    if(ok) { 0.exit } { 1.exit };
}.play(AppClock);
)
