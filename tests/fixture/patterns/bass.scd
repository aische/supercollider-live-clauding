// song/patterns/bass.scd — owns Pdef(\bass) and nothing else.
// Warm, repetitive, deep. Follows the harmony: one 8-beat cell per chord
// (root, root, fifth), chords Am7 - Fmaj7 - Dm7 - Em7.
// Key: A minor -> \root, 9 with \scale, Scale.minor. Degrees: 0=A 1=B 2=C 3=D 4=E 5=F 6=G.

Pdef(\bass,
    Pbind(
        \instrument, \aiTone,
        \scale, Scale.minor,
        \root, 9,
        \octave, 3,
        \degree, Pseq([
             0,  0, 4,   // A  A  E
            -2, -2, 2,   // F  F  C
            -4, -4, 0,   // D  D  A
            -3, -3, 1    // E  E  B
        ], inf),
        \dur, Pseq([3, 1, 4], inf),
        \legato, Pseq([0.9, 0.5, 0.85], inf),
        \amp, Pseq([0.24, 0.15, 0.2], inf),
        \attack, 0.02,
        \release, 0.4,
        \cutoff, 650,
        \rq, 0.8
    )
);
