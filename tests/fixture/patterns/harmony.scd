// song/patterns/harmony.scd — owns Pdef(\harmony) and nothing else.
// Slow, sustained atmospheric chords, two bars each, quiet.
// Key: A minor -> \root, 9 with \scale, Scale.minor. Degrees: 0=A 1=B 2=C 3=D 4=E 5=F 6=G.

Pdef(\harmony,
    Pbind(
        \instrument, \aiTone,
        \scale, Scale.minor,
        \root, 9,
        \octave, 4,
        \degree, Pseq([
            [ 0,  2, 4, 6],   // Am7    A3 C4 E4 G4
            [-2,  0, 2, 4],   // Fmaj7  F3 A3 C4 E4
            [-4, -2, 0, 2],   // Dm7    D3 F3 A3 C4
            [-3, -1, 1, 3]    // Em7    E3 G3 B3 D4
        ], inf),
        \dur, 8,
        \legato, 1,
        \amp, 0.035,
        \attack, 1.5,
        \release, 3,
        \cutoff, 1300,
        \detune, 0.006,
        \pan, [-0.45, -0.15, 0.15, 0.45]   // spread the chord tones
    )
);
