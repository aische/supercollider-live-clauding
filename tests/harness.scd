// tests/harness.scd — run by tests/live_swap_test.py, not by hand.
//
//   sclang tests/harness.scd <projectRoot> <workDir> <serverPort> <muted 0|1>
//
// Boots a private test server (its own port, so a SuperCollider IDE that is
// already running is not touched), runs <projectRoot>/main.scd unchanged, and
// records what actually happens: every played event (part, version, beat, node
// IDs), every node start/end reported by the server, reload arrival times, the
// output level, and clock/player identities. Writes <workDir>/results.txt when
// <workDir>/stop appears, then quits.

(
var argv = thisProcess.argv;
var root = argv[0], work = argv[1], port = argv[2].asInteger, muted = argv[3] == "1";
var parts = [\drums, \bass, \harmony, \melody];
var events = List[], reloads = List[], meters = List[], nodeGo = IdentityDictionary.new, nodeEnd = IdentityDictionary.new;
var instPeaks = IdentityDictionary.new;
var fmt = { |x| if(x.isNumber) { x.asFloat.asStringPrec(15) } { x.asString } };
var writeFile = { |name, text| File.use(work +/+ name, "w", { |f| f.write(text) }) };
var startClock, startPlayers, reevalBeat;

Server.default = Server(\aiTest, NetAddr("127.0.0.1", port));
s = Server.default;
s.options.numInputBusChannels = 0;   // no microphone access needed
s.latency = 0.2;

// Observe every played event of every part. The callback lives in each Pdef's
// environment (set before main.scd runs), so the pattern files stay untouched.
parts.do { |name|
    Pdef(name).set(\callback, { |ev|
        var ids = ev[\id];
        ids = if(ids.isNil) { [] } { ids.asArray };
        // thisThread.seconds is the event's logical time; the server starts the
        // note s.latency later. Used to measure note lifetimes from the
        // scheduled start, independent of when sclang happens to read /n_go.
        if(ev.isRest.not) { events.add([name, ev[\aiVersion] ? 1, thisThread.beats, ev[\instrument],
            ids, ev.use { ~sustain.value }, ev[\release] ? 0.8, thisThread.seconds]) };
    });
};

OSCFunc({ |msg| nodeGo[msg[1]] = Main.elapsedTime }, '/n_go', s.addr).permanent_(true);
OSCFunc({ |msg| nodeEnd[msg[1]] = Main.elapsedTime }, '/n_end', s.addr).permanent_(true);
OSCFunc({ |msg| ~aiClock !? { reloads.add([~aiClock.beats, msg[1]]) } }, '/ai/reload').permanent_(true);
OSCFunc({ |msg| ~aiClock !? { meters.add([~aiClock.beats, msg[3]]) } }, '/aiTestMeter', s.addr).permanent_(true);
OSCFunc({ |msg| instPeaks[msg[2]] = max(instPeaks[msg[2]] ? 0, msg[3]) }, '/aiTestInst', s.addr).permanent_(true);

thisProcess.interpreter.executeFile(root +/+ "main.scd");

Routine {
    var readyAt;

    // wait until main.scd has started all four players
    while { ~aiClock.isNil or: { parts.any { |n| Pdef(n).isPlaying.not } } } { 0.02.wait };

    SynthDef(\aiTestMeter, {
        ReplaceOut.ar(0, In.ar(0, 2) * (1 - \mute.kr(0)));   // optional mute after metering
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
    writeFile.("ready", "langport %\ntempo %\nbeat %\nepoch %\n".format(NetAddr.langPort,
        fmt.(~aiClock.tempo), fmt.(readyAt), fmt.(Date.getDate.rawSeconds)));

    while { File.exists(work +/+ "stop").not } {
        // The driver asks for main.scd to be evaluated a second time, as a user
        // might do by accident; it must not duplicate players or OSC handlers.
        if(File.exists(work +/+ "reeval") and: { reevalBeat.isNil }) {
            reevalBeat = ~aiClock.beats;
            thisProcess.interpreter.executeFile(root +/+ "main.scd");
        };
        0.02.wait;
    };

    // Each instrument on its own, into a private bus, to prove it makes sound.
    [\aiTone, \aiKick, \aiHat].do { |def, i|
        var tap = Synth.tail(RootNode(s), \aiTestInstTap, [\bus, 64, \which, i]);
        var voice = Synth.head(s.defaultGroup, def, [\out, 64, \freq, 220, \amp, 0.2]);
        0.4.wait;
        if(def == \aiTone) { voice.set(\gate, 0) };
        0.3.wait;
        tap.free;
    };
    0.3.wait;

    writeFile.("results.txt", String.streamContents { |out|
        out << "clock_same " << (~aiClock === startClock) << "\n";
        out << "clock_running " << ~aiClock.isRunning << "\n";
        out << "clock_tempo " << fmt.(~aiClock.tempo) << "\n";
        out << "players_same " << parts.collect { |n, i| Pdef(n).player === startPlayers[i] }.every(_ == true) << "\n";
        out << "playing " << parts.collect { |n| Pdef(n).isPlaying }.every(_ == true) << "\n";
        out << "latency " << fmt.(s.latency) << "\n";
        out << "reeval_beat " << fmt.(reevalBeat ? -1) << "\n";
        out << "ready_beat " << fmt.(startClock.notNil.if({ readyAt }, { -1 })) << "\n";
        events.do { |e|
            out << "event " << e[0] << " " << e[1] << " " << fmt.(e[2]) << " " << e[3] << " "
            << (if(e[4].isEmpty) { "-" } { e[4].collect(_.asString).join("|") }) << " " << fmt.(e[5]) << " " << fmt.(e[6])
            << " " << fmt.(e[7]) << "\n";
        };
        reloads.do { |r| out << "reload " << fmt.(r[0]) << " " << r[1] << "\n" };
        nodeGo.keysValuesDo { |id, t| out << "node " << id << " " << fmt.(t) << " " << fmt.(nodeEnd[id] ? -1) << "\n" };
        meters.do { |m| out << "meter " << fmt.(m[0]) << " " << fmt.(m[1]) << "\n" };
        [\aiTone, \aiKick, \aiHat].do { |def, i| out << "inst " << def << " " << fmt.(instPeaks[i] ? 0) << "\n" };
        parts.do { |n| var st = ~aiStatus[n]; out << "status " << n << " " << (st !? { st[\ok] }) << "\n" };
    });
    s.quit;
    1.wait;
    0.exit;
}.play(AppClock);
)
