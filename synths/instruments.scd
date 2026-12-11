// synths/instruments.scd
//
// Instrument definitions. Loaded by main.scd before any pattern starts.
// Pattern files refer to these by name; keep the names stable:
//
//   \aiTone    melodic voice (bass, chords, melody). Gated: note length follows \dur * \legato.
//   \aiKick    synthesized kick drum.
//   \aiHat     filtered-noise hi-hat.
//   \aiReverb  master reverb + limiter (one instance, started by main.scd; not for patterns).
//
// Every voice frees itself when its envelope finishes (Done.freeSelf).

SynthDef(\aiTone, { |out = 0, freq = 440, amp = 0.1, gate = 1, pan = 0,
    attack = 0.01, release = 0.8, cutoff = 2400, rq = 0.6, detune = 0.004|
    var env, sig;
    env = EnvGen.kr(Env.asr(attack, 1, release, -4), gate, doneAction: Done.freeSelf);
    sig = (Saw.ar(freq * (1 - detune)) + Saw.ar(freq * (1 + detune))) * 0.25
        + (SinOsc.ar(freq) * 0.6)
        + (SinOsc.ar(freq * 0.5) * 0.15);
    // filter opens a little with the envelope
    sig = RLPF.ar(sig, (cutoff * (0.6 + (0.4 * env))).clip(40, 18000), rq);
    Out.ar(out, Pan2.ar(LeakDC.ar(sig) * env * amp, pan));
}).add;

// Kick: `tune` is the resting pitch. (The control is deliberately not called
// `freq`, so the pattern's default pitch does not change the drum.)
SynthDef(\aiKick, { |out = 0, amp = 0.4, tune = 48, punch = 3.5, decay = 0.45, click = 0.25, pan = 0|
    var pitchEnv, ampEnv, sig;
    pitchEnv = EnvGen.kr(Env([punch, 1], [0.07], -5));
    ampEnv = EnvGen.kr(Env.perc(0.002, decay, 1, -5), doneAction: Done.freeSelf);
    sig = SinOsc.ar(tune * pitchEnv, 0.5pi);
    sig = sig + (HPF.ar(WhiteNoise.ar, 1800) * EnvGen.kr(Env.perc(0.0005, 0.012)) * click);
    sig = (sig * 1.3).tanh;
    Out.ar(out, Pan2.ar(sig * ampEnv * amp, pan));
}).add;

// Hat: `tone` is the high-pass cutoff; longer `decay` gives an open hat.
SynthDef(\aiHat, { |out = 0, amp = 0.1, decay = 0.06, tone = 8000, pan = 0|
    var env, sig;
    env = EnvGen.kr(Env.perc(0.001, decay, 1, -6), doneAction: Done.freeSelf);
    sig = HPF.ar(WhiteNoise.ar, tone) + (BPF.ar(WhiteNoise.ar, (tone * 1.3).min(18000), 0.3) * 0.6);
    Out.ar(out, Pan2.ar(sig * env * amp, pan));
}).add;

// Master effect: reads the main output, adds reverb, limits. main.scd runs one
// instance at the tail of the default group, after all voices.
SynthDef(\aiReverb, { |out = 0, mix = 0.3, room = 0.85, damp = 0.5|
    var dry, wet;
    dry = In.ar(out, 2);
    wet = FreeVerb2.ar(dry[0], dry[1], 1, room, damp);
    ReplaceOut.ar(out, Limiter.ar(dry + (wet * mix), 0.9));
}).add;
