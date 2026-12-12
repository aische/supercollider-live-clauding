# AI-assisted SuperCollider live coding

Make music by talking to Claude while it plays. SuperCollider runs four looping
parts (drums, bass, harmony, melody). Claude edits the pattern files, and each
saved change slots into the running music on the next bar line. Nothing stops
and nothing drifts out of time.

```
you ──► Claude edits patterns/melody.scd ──► scripts/reload.py notices
     ──► OSC /ai/reload "melody" ──► main.scd swaps Pdef(\melody) at the next bar
```

Demo: https://www.youtube.com/watch?v=FddENTB2Tpg

## Requirements

- SuperCollider 3.13 or newer
- Python 3 (standard library only)
- VS Code or Cursor
- Claude Code (or another coding agent that reads `CLAUDE.md`)

## Installation

1. Clone the repository.
2. Project root: `main.scd` finds its own folder automatically. If that fails
   (it says so in the post window), set `projectRoot` at the top of
   `main.scd` to the absolute path of this folder.
3. Open `main.scd` in the SuperCollider IDE, click anywhere inside the outer
   parentheses and press Cmd-Enter (Ctrl-Enter on Linux/Windows).
   Alternatively, run it from a terminal: `sclang main.scd`.
4. In a terminal in this folder, start the watcher:
   ```
   python3 scripts/reload.py
   ```

## Usage

- **Start:** evaluate `main.scd` (the music starts on the next bar), then start
  the watcher.
- **Change the music:** open Claude Code in this folder and describe what you
  want. Claude reads `CLAUDE.md` and `song.md`, edits the relevant file in
  `patterns/`, and the watcher reloads it. The watcher prints SuperCollider's
  answer, e.g. `melody: loaded by SuperCollider, takes effect at the next bar
line (beat 132.0)`, or the error if the file was rejected. A rejected file
  changes nothing; the previous version keeps playing.
- **Edit by hand:** just save a pattern file. Same path.
- **Change the song's direction:** edit `song.md` (mood, key, ideas). Claude
  uses it as its brief.
- **Tempo:** change `bpm` in `main.scd` and evaluate it again. Re-evaluating is
  safe: it reuses the clock and players and only reloads files that changed.
- **Check state:** `python3 scripts/reload.py --status` shows each part's last
  reload result. `python3 scripts/reload.py --once bass` reloads one part by
  hand.
- **Stop:** Cmd-. (Ctrl-.) in SuperCollider stops everything; evaluate
  `main.scd` again to restart. Ctrl-C stops the watcher.

Example prompts:

- "Make the melody more sparse, mysterious and unpredictable. Use longer notes
  and more pauses. Keep the existing instrument and don't change anything else."
- "Give the bass more movement, but keep it on the chord roots on the downbeat."
- "Change the harmony to something darker."
- "Make the drums more organic: vary the hat velocities and add ghost notes."
- "Introduce more tension: let the melody drift chromatically every few bars."
- "Make the whole composition more minimal."

## How it stays in time

- One shared `TempoClock` (`~aiClock`, 110 BPM) runs all four `Pdef`s. It is
  created once and never recreated by a reload.
- Each `Pdef` has `quant = 4`, so new versions start on a bar line. On its own,
  a `Pdef` only notices a new version when its current note ends, so an 8-beat
  chord would delay the change by a bar. `main.scd` wraps every part so it
  checks at every bar line, which makes the change land on the next one.
- A reload only swaps the pattern inside the running `Pdef`. Other parts never
  stop. Notes already sounding finish their own envelopes.
- Before going live, each file is evaluated in isolation and dry-run (16
  bars). Syntax errors, runtime errors and unknown instruments are reported and
  the old version keeps playing.

## Testing

```
python3 tests/live_swap_test.py            # ~1 minute, muted
python3 tests/live_swap_test.py --audible  # hear it
```

Runs the real `main.scd` and watcher against a private SuperCollider server
(its own port, so an open SuperCollider session is not disturbed). While the
music plays, the test edits the files like Claude would: it replaces the
melody, swaps the harmony mid-chord, saves three broken files, evaluates
`main.scd` a second time, and swaps the melody again. It then checks that
every swap landed exactly on the next bar line and that the other parts never
missed a beat. It also checks that the clock and players stayed the same
objects, no sounding note was cut short, every bar was audible, and the watcher
sent exactly one request per edit.

## Troubleshooting

**Server does not boot.** Read the post window. Common causes: another
`scsynth` already uses port 57110 (`Server.killAll` then re-evaluate), or the
audio device's sample rate doesn't match the input device's (set
`Server.default.options.inDevice`/`outDevice`, or
`Server.default.options.numInputBusChannels = 0`).

**No sound.** Check the post window for `[ai] playing at 110 BPM`. Check the
system output device and volume, and that `s.volume` is not muted. Evaluate
`Pdef(\melody).isPlaying` to confirm. After Cmd-. everything is stopped:
evaluate `main.scd` again.

**Reload messages not received.** `main.scd` prints the port it listens on.
It must be 57120 unless you start the watcher with that port
(`python3 scripts/reload.py --port 57121`). Another running sclang, such as a
second IDE window, may own 57120. Test with
`python3 scripts/reload.py --status`: "no reply" means the watcher is not
reaching SuperCollider.

**Watcher doesn't detect changes.** It only watches `patterns/drums.scd`,
`bass.scd`, `harmony.scd` and `melody.scd`. Run it from this repository (it
locates `patterns/` relative to itself). It polls every 0.1 s and waits for
0.3 s of quiet before reloading. Saving identical content again is skipped
on purpose.

**Pattern syntax errors.** The watcher prints `NOT loaded` with a reason, the
post window shows the line and column, and the music keeps playing the last
good version. Fix the file and save again.
