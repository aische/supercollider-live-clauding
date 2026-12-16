// song/fx/space.scd — Ndef(\space): the shared reverb, a send effect.
// Reads the part channels and returns only the wet signal; the dry parts reach
// the master on their own. Per-part send levels below; the last factor is the
// return level.

Ndef(\space, {
    var in = (Ndef.ar(\drums, 2) * 1)
        + (Ndef.ar(\bass, 2) * 1)
        + (Ndef.ar(\harmony, 2) * 1)
        + (Ndef.ar(\melody, 2) * 1);
    FreeVerb2.ar(in[0], in[1], 1, 0.85, 0.5) * 0.3
});
