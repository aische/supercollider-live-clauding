// song/patterns/melody.scd — owns Pdef(\melody) and nothing else.
// Delicate and unpredictable: higher register, many rests, uneven note lengths,
// now and then a short falling phrase instead of a single note.
// Key: A minor -> \root, 9 with \scale, Scale.minor. Degrees: 0=A 1=B 2=C 3=D 4=E 5=F 6=G.

Pdef(\melody,
    Pbind(
        \instrument, \aiTone,
        \scale, Scale.minor,
        \root, 9,
        \octave, 5,
        \degree, Pwrand([
            Pxrand([2, 4, 6, 7, 9, 11], 1),   // single note: C5 E5 G5 A5 C6 E6
            Pseq([9, 8, 7, 4])                // rare falling phrase: C6 B5 A5 E5
        ], [0.9, 0.1], inf),
        \dur, Pwrand([1, 1.5, 2, 3, 4], [0.2, 0.3, 0.25, 0.15, 0.1], inf),
        \amp, Pwrand([0.06, 0.04, Rest()], [0.4, 0.25, 0.35], inf),
        \legato, Pwhite(0.6, 1.1),
        \attack, 0.04,
        \release, 1.8,
        \cutoff, 3200,
        \pan, Pwhite(-0.5, 0.5)
    )
);
