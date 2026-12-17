# CLAUDE.md

This repository is a live-coding instrument. SuperCollider is playing the song
**while you edit it**. Every file you save in `song/` is reloaded into the
running music within about a second and takes effect on the next bar line.
Treat each save as a live change in front of an audience.

**Before any musical change, read `song/song.md`.** It is the creative brief:
tempo, key, chords, the character of each part, and the direction to follow.
If the user changes the song's direction (key, mood, tempo, ideas), update
`song/song.md` too.

## Engine and song

The repository has two halves:

- **The engine** (`main.scd`, `bin/`, `.claude/`, this file, `README.md`, `tests/`) is the same for
  every song. It makes no assumptions about the song: any number of parts,
  instruments and effects.
- **The song** (`song/`) is everything musical. Each song starts from the
  state of `song/` on `main` (the starting point) and changes freely: edit,
  add and delete files as the music needs.

Every song lives on its own branch, `song/<name>`, made from `main`. During a
song, change only `song/`. Change the engine only when the user asks for an
engine change.

```
main.scd                 the engine: server, clock, file watcher, reload, routing.
                         Started once by the user.
bin/sc                   talk to the running engine (eval code, wait for a reload)
.claude/                 hooks: song context per prompt, load result after edits
song/song.md             creative brief (read first)
song/tempo.txt           tempo in BPM
song/synths/*.scd        instruments (SynthDefs); header comments list their arguments
song/fx/*.scd            effects and routing (Ndefs)
song/patterns/*.scd      parts: <name>.scd defines Pdef(\<name>)
status.txt               result of the last load of every song file (written by main.scd)
tests/                   end-to-end test with its own fixture song
```

Flow: you save `song/patterns/melody.scd` → `main.scd` notices the change →
loads the file, dry-runs the pattern, and swaps it into the running
`Pdef(\melody)` at the next bar line. The other parts, the clock and any
sounding notes are untouched. If the file has an error, nothing changes and
the previous version keeps playing.

Adding a file starts it (a new part, instrument or effect), deleting a file
stops it. Several files saved together are applied as one batch, in the order
tempo, synths, fx, patterns, so a new instrument or effect is in place before
the part that uses it. The user may switch git branches or apply stashes while
the music plays: the engine reloads whatever changed. Do not run git commands
that change files in `song/` (checkout, stash, reset) unless asked: they change
the music.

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
  sclang holds 57120). The file watcher and `bin/sc` don't need it.
- A sclang started from a terminal can't be re-evaluated with Cmd-Enter.
  Everything in `song/` still changes live; only a change to main.scd itself
  needs a restart there, or main.scd opened in the IDE instead.

## Stopping the sound

Only when the user asks ("stop the sound"). How depends on who started it:

- **Started in this conversation** (your background task): stop that task.
  The server (scsynth) quits with sclang.
- **Started elsewhere** (the SuperCollider IDE, a terminal, an earlier
  conversation): find it with `pgrep -lf sclang`. If the IDE is open
  (`pgrep -x SuperCollider`), its sclang is the IDE's interpreter: don't kill
  it, ask the user to press Cmd-. in the IDE. Otherwise end that sclang with
  `kill <pid>`.

Then check that nothing is left (`pgrep -lf "sclang|scsynth"`). A leftover
scsynth without its sclang would hold port 57110 at the next start: end it
with `kill <pid>` too (not while the IDE is open: it may be the IDE's). Stopping is the user's
decision: "Never restart SuperCollider" below is about not stopping the music
for a change.

## Never restart SuperCollider

If at all possible, never restart SuperCollider: no `Cmd-.`, no server
reboot, no quitting or relaunching sclang, and don't ask the user to do so.
Everything in `song/` changes while the music keeps playing, including the
tempo (`song/tempo.txt`), instruments and effects. Never suggest a restart or
a re-evaluation for any of these.

A restart is only needed for things that take effect at server boot, such as
the audio output device (`outDevice`), or for a change to main.scd when it
was started from a terminal. Say so explicitly and let the user decide before
suggesting one.

## How to make a change

1. Every prompt already contains the branch, the engine's state, `status.txt`
   and `song/song.md` (added by a hook), so don't read them again. Read the
   file(s) involved. Don't read main.scd for a musical change: this file says
   everything needed.
2. Edit only the file(s) the request is about. "Change the melody" means
   `song/patterns/melody.scd` and nothing else. Touch several files only when
   the request is about several parts (e.g. "change the key", "make everything
   sparser").
3. Prefer focused edits over rewrites. Keep what the user didn't ask to change.
4. Verify it loaded: after you save a file in `song/`, a hook waits until the
   engine has applied it and adds the result ("Engine: applied." or "Engine:
   NOT applied", with the file's status line). That is the verification; no
   need to sleep or read `status.txt`. Without the hook (e.g. several files
   written by a script), run `bin/sc wait <files>`. Don't run the tests for a
   musical change.

`status.txt` has one tab-separated line per song file:
`id  ok|error  state  age  message`, for example

```
tempo               ok   110bpm    12.3  110 BPM from the next bar line (beat 96.0)
synths/instruments  ok   loaded    60.1  new: aiHat, aiKick, aiTone (new notes use them)
fx/space            ok   playing   60.1  takes effect at the next bar line (beat 0.0), crossfade 0.5 s
patterns/bass       ok   playing    1.2  takes effect at the next bar line (beat 104.0)
```

Parts and effects should show `ok` and `playing`; a deleted file shows
`removed`. `age` is the seconds since that file was last loaded (a just-saved
file shows a small value). If a line shows `error`, read the message, fix the
file, and save again: the music kept playing the previous version meanwhile.
For a syntax error the details (line, column) are only in the SuperCollider
post window (or sclang's output if it runs in a terminal), so re-read your
edit carefully: unbalanced brackets and missing commas are the usual cause.

## Parts: `song/patterns/<name>.scd`

Each file contains exactly one statement, `Pdef(\<name>, <pattern>);`, named
after the file (lowercase letter first, then letters, digits, `_`). A new file
is a new part: it starts on the next bar line. Deleting the file stops the
part at the next bar line.

A pattern file must never:

- call `.play`, `.stop`, `.quant_`, `.clock_` or anything else on a Pdef;
- boot/quit the server, create a `TempoClock`, or touch `~aiClock`;
- define another part's Pdef (it would be ignored), SynthDefs, OSC handlers,
  or `~` variables.

Inside the pattern:

- **Loop forever.** Top-level `Pseq`/`Prand`/`Pwrand`/... use `inf` repeats.
  A finite pattern ends and that part falls silent.
- **Instruments:** any SynthDef from `song/synths/` (their header comments
  list the arguments). Unknown names are rejected, so a new instrument must be
  in `song/synths/` before or together with the pattern that uses it.
- **Key:** pitched parts use the scale and root given in `song/song.md`
  (`\scale` and `\root`) and `\degree` (0-based scale steps) with `\octave`.
  When the key changes, change it in every pitched part and in `song/song.md`.
- **Rests:** `Rest()` as a value (e.g. in `\amp` or `\degree`), or
  `\dur, Rest(2)`. Weighted rests via `Pwrand([0.06, Rest()], [0.6, 0.4], inf)`
  are the simplest way to make a part sparser.
- **Time is in beats** (4 per bar). Keep repeating cells a whole number of bars
  long (e.g. `[3, 1, 4]` = 2 bars) so parts stay aligned with each other and
  with the chord changes. Parts that share a chord cycle (see `song/song.md`)
  change together if the progression changes.
- **Levels:** keep `\amp` near the values already in the song's patterns for
  the same instrument. A master limiter catches peaks, but loud parts squash
  everything else.
- **Note length** is `\dur * \legato` beats.
- **Routing:** notes play into the part's channel, `Ndef(\<name>)` (see
  below). Don't set `\out` or `\group` unless you deliberately route notes
  elsewhere.
- Useful patterns: `Pseq`, `Prand`, `Pxrand`, `Pwrand`, `Pwhite`, `Pbrown`,
  `Pn`, `Pstutter`/`Pdup`, `Ppar` (several layers in one part), `Plazy`,
  `Pfunc`. Chords: an array of degrees, e.g. `[0, 2, 4]`.

## Instruments: `song/synths/*.scd`

Any number of files, each containing `SynthDef(...).add;` statements. Saving
re-adds the SynthDefs: notes started after that use the new sound, sounding
notes finish with the old one. The `synths/<file>` line in `status.txt` names
the SynthDefs that changed or are new.

- Write stereo to `out` (`Out.ar(out, ...)` with 2 channels) and give every
  voice an envelope with `doneAction: Done.freeSelf`, so notes free themselves.
- Keep new instruments at levels comparable to the existing ones.
- Document the arguments in the file's header comment.
- If an instrument's arguments change, update the patterns that use it in the
  same change.
- Deleting a file leaves its SynthDefs loaded; patterns still using them keep
  working until the next restart.

## Effects and routing: `song/fx/<name>.scd`

Every part plays into its own channel, `Ndef(\<part>)`: a stereo bus that goes
to the master output. Effects are Ndefs. An fx file changes only the Ndef
named after the file, and the change lands on the next bar line with a short
crossfade.

**Send effect** (reverb, delay; returns only the wet signal): a file with a new
name defines an Ndef that reads part channels with `Ndef.ar(\<part>, 2)` and
returns stereo. The engine plays it to the master. Send amounts and the return
level are plain factors:

```
// song/fx/echo.scd
Ndef(\echo, {
    var in = (Ndef.ar(\melody, 2) * 0.6) + (Ndef.ar(\harmony, 2) * 0.2);
    CombL.ar(in, 1, 0.75 * 60 / 110, 4) * 0.4   // dotted eighth at 110 BPM
});
```

**Insert effect** (distortion, filter on one part): a file named after the part
puts `\filter` slots on that part's channel. Slots run in index order; sends
read the channel after its inserts:

```
// song/fx/bass.scd
Ndef(\bass)[10] = \filter -> { |in| (in * 3).tanh * 0.4 };
Ndef(\bass)[20] = \filter -> { |in| RLPF.ar(in, 900, 0.3) };
```

- A part's own channel has no source: never write `Ndef(\<part>, ...)` for a
  part, only `\filter` slots from index 1 up.
- The running Ndef always matches the file: a slot that is no longer in the
  file is removed. Deleting the file removes the inserts (for a part) or fades
  the effect out.
- To change an effect's crossfade, set `Ndef(\<name>).fadeTime = 2;` before
  the source in the same file.
- Every Ndef should return 2 channels.
- Parts' levels are `\amp` in the patterns. An effect's level is a factor in
  its function.
- Tempo-synced times: compute from the tempo in `song/tempo.txt`, e.g.
  `0.75 * 60 / 110` for a dotted eighth at 110 BPM.

## Tempo: `song/tempo.txt`

The BPM as a number (20-300). Saving changes the running tempo at the next
bar line; the server, players and phrases keep running. Check the `tempo` row
in `status.txt` (on `error` the tempo did not change), and update the tempo
in `song/song.md`.

## Talking to the running engine: `bin/sc`

```
bin/sc eval '<code>'     evaluate code in the running sclang: "-> result" or "ERROR: ..."
bin/sc wait [file ...]   wait until these song files are applied; print their status lines
bin/sc status            print status.txt
```

Exit code 0 is ok, 1 an error in the answer, 3 main.scd is not running.

Use `eval` for questions about the running state
(`bin/sc eval 'Pdef(\bass).isPlaying'`, `bin/sc eval '~aiClock.beats'`) and
for things that should not last, such as trying an effect setting by ear
(`bin/sc eval 'Ndef(\space).fadeTime = 4'`). Anything that should stay part of
the song goes into its files: the song is what is in `song/`, and a branch
only remembers files. In particular, change the tempo in `song/tempo.txt`,
not with `eval`.

## Hooks (`.claude/`)

- Every prompt gets the branch, the engine's state, `status.txt` and
  `song/song.md`.
- After an edit in `song/`, the load result is reported back (see above).
- On a song branch (`song/...`), editing an engine file (anything outside
  `song/` and `.notes/`) asks the user first.

## How synchronization is preserved (do not break)

- One `TempoClock` (`~aiClock`), created once in `main.scd`, never recreated
  by a reload.
- Each Pdef has `quant = 4` and is wrapped by `~aiBarSync`, so a new pattern
  always starts on the next bar line, even while an 8-beat chord is held.
- Reloads replace the Pdef's source only; the player keeps running and
  already-sounding notes finish their own envelopes.
- Notes play in a group before every channel and effect, so inserts and sends
  always process the current notes.

## SuperCollider conventions

- Symbols use backslash: `\degree`. Key/value pairs in `Pbind` are separated by
  commas, and the last pair has no trailing comma.
- Comment with `//`. Keep a short header comment in each song file describing
  its current character.
- A pattern file's `Pdef(\<name>, ...)` is its only top-level statement; end
  it with `;`.
