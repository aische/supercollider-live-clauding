# AI-assisted SuperCollider live coding

Make music by talking to Claude while it plays. SuperCollider plays the song in
`song/`. Claude edits, adds and deletes the song's files, and each saved change
slots into the running music on the next bar line. Nothing stops and nothing
drifts out of time.

```
you ──► Claude edits song/patterns/melody.scd ──► main.scd notices the save
     ──► dry-run + swap Pdef(\melody) at the next bar
```

Demo: https://www.youtube.com/watch?v=FddENTB2Tpg

## Requirements

- SuperCollider 3.13 or newer
- VS Code or Cursor
- Claude Code (or another coding agent that reads `CLAUDE.md`)

## Layout

```
main.scd              the engine (same for every song)
bin/sc                talk to the running engine
.claude/              Claude Code hooks and permissions
CLAUDE.md             rules for Claude (same for every song)
song/                 the song: everything here changes while you play
  song.md             creative brief
  tempo.txt           tempo in BPM
  synths/*.scd        instruments (SynthDefs)
  fx/*.scd            effects and routing (Ndefs)
  patterns/*.scd      parts: <name>.scd defines Pdef(\<name>)
tests/                end-to-end test with its own fixture song
```

The engine makes no assumptions about the song: any number of parts,
instruments and effects. Every part plays into its own channel,
`Ndef(\<part>)`, which goes to the master output (with a limiter). Effects are
Ndefs: a send effect reads part channels (`Ndef.ar(\bass, 2)`), an insert is a
`\filter` slot on a part's channel. See `CLAUDE.md` for examples.

## Songs and branches

`song/` on `main` is the starting point. For a new song, make a branch
`song/<name>` from `main` and play. Commit the song to its branch if you want
to keep it, or throw the branch away.

The engine only looks at what is on disk in `song/`: adding a file starts it,
changing it reloads it, deleting it stops it. So `git checkout`,
`git stash apply` or `git restore` while the music plays swap the song live,
on the next bar line. Many files changing at once are applied as one batch,
instruments and effects before the parts that use them.

## Installation

1. Clone the repository.
2. Audio output: `outDevice` at the top of `main.scd` is `nil` (the system
   default). To record through BlackHole, swap it for the commented
   `"BlackHole 2ch"` line before starting.
3. Open `main.scd` in the SuperCollider IDE, click anywhere inside the outer
   parentheses and press Cmd-Enter (Ctrl-Enter on Linux/Windows).
   Alternatively, run it from a terminal: `sclang main.scd`.

`main.scd` finds its own folder automatically. If that fails (it says so in
the post window), set `projectRoot` at the top of `main.scd`.

## Usage

- **Start:** evaluate `main.scd` (the music starts on the next bar).
- **Change the music:** open Claude Code in this folder and describe what you
  want. Claude reads `CLAUDE.md` and `song/song.md`, edits the relevant files
  in `song/`, and SuperCollider reloads them. A rejected file changes nothing;
  the previous version keeps playing.
- **Edit by hand:** just save a file in `song/`. Same path.
- **Tempo:** save a new BPM in `song/tempo.txt`; it changes at the next bar line.
- **Check state:** read `status.txt`, one line per song file. Parts and
  effects should show `ok` and `playing`.
- **Stop:** Cmd-. (Ctrl-.) in SuperCollider stops everything; evaluate
  `main.scd` again to restart.

Example prompts:

- "Make the melody more sparse, mysterious and unpredictable. Use longer notes
  and more pauses. Keep the existing instrument and don't change anything else."
- "Give the bass more movement, but keep it on the chord roots on the downbeat."
- "Add a dotted-eighth echo on the melody."
- "Put some distortion on the bass."
- "Add a second, slower-moving bass layer."
- "Make the whole composition more minimal."

## A whole session in four prompts

You don't need to open SuperCollider yourself. In a new Claude Code
conversation in this folder:

1. **"start the sound"**: Claude checks that SuperCollider isn't already
   running, starts `sclang main.scd` in the background and waits until the
   music plays.
2. **"make it sound like acid house"**: Claude rewrites the song while it
   plays: tempo, new instruments, new parts and effects, and `song/song.md`.
   Each file slots in on the next bar line.
3. **"add a break"**: Claude changes the parts that are involved, for example
   dropping the drums and bass for a few bars, and the music keeps running.
4. **"stop the sound"**: Claude stops the SuperCollider it started. (If you
   started it in the SuperCollider IDE, Claude asks you to press Cmd-. there
   instead.)

Make a song branch first (`git checkout -b song/acid`) if you want to keep the
starting point on `main` untouched; commit on that branch to keep the result.
A SuperCollider started from Claude runs from a terminal, so Cmd-Enter in the
IDE doesn't reach it. Everything in `song/` still changes live.

## bin/sc and hooks

```
bin/sc eval '~aiClock.tempo * 60'    evaluate code in the running sclang
bin/sc wait song/patterns/bass.scd   wait until a saved file is applied, print its status
bin/sc status                        print status.txt
```

`bin/sc` is a bash script that talks to `main.scd` through files in `run/`
(no OSC, no other dependencies). The Claude Code hooks in `.claude/` use it:

- every prompt gets the branch, the engine state, `status.txt` and
  `song/song.md`, so Claude doesn't have to read them first;
- after Claude edits a file in `song/`, the hook waits until the engine has
  applied it (about 0.4 s) and reports the result back to Claude;
- on a `song/...` branch, Claude asks before editing engine files.

The hooks need `jq`, which comes with macOS.

## How it stays in time

- One shared `TempoClock` (`~aiClock`) runs every `Pdef`. It is created once
  and never recreated by a reload.
- Each `Pdef` has `quant = 4`, so new versions start on a bar line. On its own,
  a `Pdef` only notices a new version when its current note ends, so an 8-beat
  chord would delay the change by a bar. `main.scd` wraps every part so it
  checks at every bar line, which makes the change land on the next one.
- A reload only swaps the pattern inside the running `Pdef`. Other parts never
  stop. Notes already sounding finish their own envelopes.
- Before going live, each pattern is evaluated in isolation and dry-run (16
  bars). Syntax errors, runtime errors and unknown instruments are reported and
  the old version keeps playing.
- Effects change on the next bar line with a short crossfade.

## Testing

```
sclang tests/live_swap_test.scd           # ~1 minute, muted
sclang tests/live_swap_test.scd audible  # hear it
sclang tests/live_swap_test.scd keep     # keep the temp folder with logs
```

Runs the real `main.scd` with the fixture song in `tests/fixture` against a
private SuperCollider server (its own port, so an open SuperCollider session
is not disturbed). While the music plays, the test edits the files like Claude
would: it replaces the melody, swaps the harmony mid-chord, saves three broken
files, evaluates `main.scd` a second time, swaps the melody again, adds a new
part together with its instrument and an insert effect in one batch, and
deletes them again. It then checks that every swap landed exactly on the next
bar line and that the other parts never missed a beat, that the clock and
players stayed the same objects, that no sounding note was cut short, and that
every bar was audible.

## Troubleshooting

**Server does not boot.** Read the post window. Common causes: another
`scsynth` already uses port 57110 (`Server.killAll` then re-evaluate), or the
audio device's sample rate doesn't match the input device's.

**No sound.** Check the post window for `[ai] playing at N BPM`. Check the
system output device and volume (or BlackHole's routing if `outDevice` is
BlackHole), and that `s.volume` is not muted. After Cmd-. everything is
stopped: evaluate `main.scd` again.

**Saves do not reload.** Confirm `main.scd` is running and the post window
shows `[ai] watching .../song`. Only `song/tempo.txt` and `*.scd` files in
`song/synths`, `song/fx` and `song/patterns` are watched. Saving identical
content again is skipped on purpose. Changes are applied ~0.3 s after the last
write.

**Syntax errors.** The post window prints `ERROR` with a reason, `status.txt`
shows `error`, and the music keeps playing the last good version. Fix the file
and save again. Line and column details for syntax errors are only in the
SuperCollider post window.
