// song/patterns/drums.scd — owns Pdef(\drums) and nothing else.
// Sparse, understated percussion: a kick figure per bar plus a light hat on eighths.
// Unpitched, so no key/scale here.

Pdef(\drums,
    Ppar([
        // Kick: one bar at a time, picked from a few figures (each adds up to 4 beats).
        Pbind(
            \instrument, \aiKick,
            \dur, Pwrand([
                Pseq([4]),               // just the downbeat
                Pseq([2.5, 1.5]),        // 1 . . . . + . .
                Pseq([3, 0.5, 0.5]),     // 1 . . . . . 4 +
                Pseq([Rest(2), 2])       // empty first half: let the bar breathe
            ], [0.45, 0.3, 0.15, 0.1], inf),
            \amp, Pwhite(0.32, 0.42),
            \decay, Pwhite(0.35, 0.55)
        ),
        // Hats: off-beats mostly, on-beats rarely; occasional longer (open) hat.
        Pbind(
            \instrument, \aiHat,
            \dur, 0.5,
            \amp, Pseq([
                Pwrand([Rest(), 0.035], [0.75, 0.25]),         // on the beat
                Pwrand([0.07, 0.045, Rest()], [0.5, 0.3, 0.2]) // off the beat
            ], inf),
            \decay, Pwrand([0.05, 0.08, 0.3], [0.6, 0.3, 0.1], inf),
            \tone, Pwhite(6500, 9500),
            \pan, Pwhite(-0.4, 0.4)
        )
    ])
);
