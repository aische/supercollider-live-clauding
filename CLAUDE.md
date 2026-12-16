# CLAUDE.md

This repository is a live-coding instrument. SuperCollider is playing the song
**while you edit it**. Every pattern file you save is reloaded into the running
music within about a second and takes effect on the next bar line. Treat each
save as a live change in front of an audience.

**Before any musical change, read `song.md`.** It is the creative brief: tempo,
key, chords, the character of each part, and the direction to follow. If the
user changes the song's direction (key, mood, tempo, ideas), update `song.md`
too.

## Architecture

```
song.md                  creative brief (read first)
main.scd                 infrastructure: server, clock, file watcher, reload, OSC.
                         Started once by the user.
synths/instruments.scd   SynthDefs: \aiTone, \aiKick, \aiHat (+ \aiReverb master effect)
patterns/drums.scd       Pdef(\drums)    <- you normally edit these four files
patterns/bass.scd        Pdef(\bass)
patterns/harmony.scd     Pdef(\harmony)
patterns/melody.scd      Pdef(\melody)
tempo.txt                tempo in BPM (watched: saving it changes the running tempo)
status.txt               last reload result per part + tempo + synths (written by main.scd)
tests/                   end-to-end test (sclang tests/live_swap_test.scd)
```

Flow: you save `patterns/melody.scd` → `main.scd` notices the change → loads
the file, dry-runs the pattern, and swaps it into the running `Pdef(\melody)`
at the next bar line. The other parts, the clock and any sounding notes are
untouched. If the file has an error, nothing changes and the previous version
keeps playing.

## Starting the sound

The user normally starts main.scd in the SuperCollider IDE. When asked to
start it yourself, first check that it isn't already running
(`pgrep -lf sclang`), then run it in the background from the project root:

```
/Applications/SuperCollider.app/Contents/MacOS/sclang main.scd
```

- It is ready when it prints `[ai] playing at N BPM` and
  `[ai] status: .../status.txt; OSC /ai/reload on port N`. Then check
  `status.txt`.
- Audio goes to `outDevice` in main.scd: `nil` (the system default output),
  or `"BlackHole 2ch"` via the commented line next to it, for recording (then
  BlackHole must be routed to an output to hear it). There are no input
  channels, so a mismatched input sample rate doesn't stop the server from
  booting.
- The OSC port is 57120, or 57121 when the SuperCollider IDE is open (its own
  sclang holds 57120). The file watcher doesn't need it.
- A sclang started from a terminal can't be re-evaluated with Cmd-Enter. Tempo
  and instrument changes still work live (`tempo.txt` and
  `synths/instruments.scd` are watched, see below). Only a change to main.scd
  itself needs a restart there, or main.scd opened in the IDE instead.

## Never restart SuperCollider

If at all possible, never restart SuperCollider: no `Cmd-.`, no server
reboot, no quitting or relaunching sclang, and don't ask the user to do so.
Almost everything can be changed while the music keeps playing:

- Pattern changes: save the file (see above).
- Tempo: write the new BPM into `tempo.txt` and save. The running clock
  switches at the next bar line; the server, players and phrases keep
  running. This needs nothing from the user and works however main.scd was
  started, so never suggest a restart or a re-evaluation for a tempo change.
  Check the `tempo` row in `status.txt`, and update the tempo in `song.md`.
- Instruments: edit `synths/instruments.scd` and save. It is watched like the
  pattern files: the SynthDefs are replaced in place and new notes use the new
  sound (sounding notes finish with the old one). A change to `\aiReverb`
  replaces the running reverb. Check the `synths` row in `status.txt`.

A restart is only needed for things that take effect at server boot, such as
the audio output device (`outDevice`). Say so explicitly and let the user
decide before suggesting one.

## How to make a change

1. Read `song.md`, then the pattern file(s) involved.
2. Edit only the file(s) the request is about. "Change the melody" means
   `patterns/melody.scd` and nothing else. Touch several files only when the
   request is about several parts (e.g. "change the key", "make everything
   sparser").
3. Prefer focused edits over rewrites. Keep what the user didn't ask to change.
4. Verify it loaded (main.scd must be running). Read `status.txt`, one
   tab-separated line per part: `name  ok|error  playing|stopped  age  message`.
   Every part should show `ok` and `playing`. `age` is the seconds since the
   part was last reloaded, measured when the file was written (a just-edited
   part shows a small value), and the message names the beat the change takes
   effect on. If it shows `error`, read the message, fix the file, and save
   again: the music kept playing the previous version meanwhile. For a syntax
   error the details (line, column) are only in the SuperCollider post window
   (or sclang's output if it runs in a terminal), so re-read your edit
   carefully: unbalanced brackets and missing commas are the usual cause.
   After a tempo change, the last line is
   `tempo  ok|error  <bpm>bpm  age  message`; on `error` (no number, or outside
   20-300) the tempo did not change.

## Rules for pattern files

Each file contains exactly one statement: `Pdef(\name, <pattern>);` for its own
name. It must never:

- call `.play`, `.stop`, `.quant_`, `.clock_` or anything else on a Pdef;
- boot/quit the server, create a `TempoClock`, or touch `~aiClock`;
- define another part's Pdef (it would be ignored anyway), SynthDefs, OSC
  handlers, or `~` variables.

Inside the pattern:

- **Loop forever.** Top-level `Pseq`/`Prand`/`Pwrand`/... use `inf` repeats.
  A finite pattern ends and that part falls silent.
- **Instruments:** any SynthDef defined in `synths/instruments.scd`
  (currently `\aiTone`, `\aiKick`, `\aiHat`). Unknown names are rejected, so
  a new instrument must be loaded (main.scd re-evaluated) before a pattern
  that uses it is saved.
- **Key:** pitched parts set `\scale, Scale.minor, \root, 9` (A minor) and use
  `\degree` (0-based scale steps: 0=A 1=B 2=C 3=D 4=E 5=F 6=G, 7=A an octave
  up, negative goes down) with `\octave`. Change these only when the song's
  key changes, and then in all three pitched files and in `song.md`.
- **Rests:** `Rest()` as a value (e.g. in `\amp` or `\degree`), or
  `\dur, Rest(2)`. Weighted rests via `Pwrand([0.06, Rest()], [0.6, 0.4], inf)`
  are the simplest way to make a part sparser.
- **Time is in beats** (4 per bar). Keep repeating cells a whole number of bars
  long (e.g. `[3, 1, 4]` = 2 bars) so parts stay aligned with each other and
  with the chord changes. The bass and harmony share the 8-bar chord cycle
  described in `song.md`; change them together if the progression changes.
- **Levels:** keep `\amp` near the current values (kick ~0.4, hats ≤ 0.1, bass
  ~0.2, chords ~0.035 per voice, melody ~0.06). A master limiter catches
  peaks but loud parts will squash everything else.
- **Note length** is `\dur * \legato` beats; `\attack` and `\release` (seconds)
  shape `\aiTone`. Other useful `\aiTone` keys: `\cutoff` (Hz, brightness),
  `\rq` (resonance, lower = more), `\detune`, `\pan`. `\aiKick`: `\tune`,
  `\decay`, `\punch`, `\click`. `\aiHat`: `\decay`, `\tone`.
- Useful patterns: `Pseq`, `Prand`, `Pxrand`, `Pwrand`, `Pwhite`, `Pbrown`,
  `Pn`, `Pstutter`/`Pdup`, `Ppar` (several layers in one part, as in drums),
  `Plazy`, `Pfunc`. Chords: an array of degrees, e.g. `[0, 2, 4]`.

## Files you normally do not modify

- `main.scd`: clock, file watcher, reload logic. Changes here only apply when
  the user re-evaluates it by hand. Its `bpm` is only a fallback for when
  `tempo.txt` is missing or invalid; change the tempo in `tempo.txt`.
- `tests/`: infrastructure.

## Changing and adding instruments

Changing the instruments in `synths/instruments.scd` and adding new ones is
allowed. Saving the file loads them into the running music (no restart, no
re-evaluation).

- If an instrument's arguments change, update the patterns that use it in the
  same change. Keep `\aiReverb` (the master effect) in place.
- To add an instrument: define it, save, check the `synths` row in
  `status.txt` (on error nothing changes; syntax details are only in the post
  window / sclang output), and only then save the pattern that uses it.
- Keep new instruments at levels comparable to the existing ones, and give
  them an envelope with `doneAction: Done.freeSelf` (as the existing ones do)
  so notes free themselves.

## How synchronization is preserved (do not break)

- One `TempoClock` (`~aiClock`), created once in `main.scd`, never recreated
  by a reload.
- Each Pdef has `quant = 4` and is wrapped by `~aiBarSync`, so a new pattern
  always starts on the next bar line, even while an 8-beat chord is held.
- Reloads replace the Pdef's source only; the player keeps running and
  already-sounding notes finish their own envelopes.

## SuperCollider conventions

- Symbols use backslash: `\degree`. Key/value pairs in `Pbind` are separated by
  commas, and the last pair has no trailing comma.
- Comment with `//`. Keep a short header comment in each pattern file
  describing the part's current character.
- `Pdef(\melody, ...)` is the only top-level statement; end it with `;`.
