# Races

A race runs several builders on the same challenge at once, one lane each, with
one shared race log. `/bakeoff` automates all of it (see [bake-offs](bakeoff.md)).
This page covers the pieces, which also work by hand.

## Setting up lanes

```sh
bin/race-setup <run> <out-dir> <lane=builder>...
bin/race-setup 20260101-120000 tmp/bakeoff/20260101-120000 haiku=haiku sonnet=sonnet opus=opus
```

`lane` is a slot number, `lane0` to `lane7`, or a [lane alias](lanes.md#identity).
`builder` becomes the lane's `BUILDER` and names the lane's worktree; it must
be unique in the run. Race-setup:

- starts the server if needed and checks that its version is `MC_VERSION`
  (default 26.1)
- refuses if a lane directory already exists, or if a slot or builder repeats
- copies `HEAD` (committed files only) into `<repo>-race/<run>/<slot>-<builder>/`
  for each lane (`RACE_ROOT` changes the parent, but `/bakeoff` and
  `bin/builder-prompt` assume the default), runs `shards install` there,
  copies `node_modules`, and fills the lane's start square into each
  `PROMPT.md`
- builds the verifier and linter in each lane, then deletes the harness
  sources: everything under `lab/` except the viewer scripts, everything under
  `challenges/` except `PROMPT.md` files, and `spec/`
- gives each lane its own Git repository holding only that snapshot, so a
  builder's history shows nothing of the original repo
- runs `--check-world` on every lane
- writes `<out-dir>/manifest.json` with the botlab SHA, the core and facade
  versions from `shard.lock`, and each lane's slot, builder, path and preflight
  result

It prints a JSON summary and exits 1 if any step or preflight fails. Commit
your changes before a race; uncommitted work is not copied.

## The race log

Point every lane at one absolute `RACE_LOG`. Each verify attempt appends JSON
lines under a file lock: a `started` row at reservation and a `completed` or
`interrupted` row at the end. Every row has `ts`, `event`, `attempt_id`,
`run_id`, `lane`, `builder`, `name` (the lane label) and `reverify`. `started`
rows add the attempt or check number, and `completed` rows add `pass`,
`duration_s` and `reasons`.

```sh
bin/race tmp/bakeoff/<run>/race.jsonl
```

ranks lanes by the time from their first row to the builder's own first PASS. A
re-verify pass never counts toward a rank. Builder attempts and independent
checks (passes/completed) are separate columns, and unfinished lanes come after
the finishers with their last failure. Without an argument it reads `RACE_LOG`
or `tmp/race.jsonl`.

## Racing by hand

This is the flow `/bakeoff` automates, run by you or by a Claude Code session
using named teammates.

1. Set up the lanes, with the output directory where `bin/builder-prompt`
   expects the race log:

   ```sh
   run=$(date -u +%Y%m%d-%H%M%S)
   bin/race-setup $run tmp/bakeoff/$run haiku=haiku sonnet=sonnet
   ```

2. Render one builder prompt per lane from
   [`lab/harness-prompt.md`](../lab/harness-prompt.md):

   ```sh
   skill=$(ls -d "${CLAUDE_CONFIG_DIR:-$HOME/.claude}"/plugins/cache/rosegold-skills/rosegold-skills/*/skills/build-bot | sort -V | tail -1)
   bin/builder-prompt --run $run --lane 0 --id haiku --name Haiku --skill-dir "$skill" > tmp/bakeoff/$run/prompt-0.md
   ```

   `--id` must match the builder given to race-setup. Paths must not contain
   whitespace, and the rendered prompt assumes the default lane grid and race
   directory. The prompt tells the
   builder its worktree, how to lint and type-check for free, how to start and
   wait for a verify with `RUN_ID`, `BUILDER`, `RACE_LOG` and
   `ATTEMPT_LIMIT` set, how to read verdicts and frames, and what it may and
   may not touch. `--attempts` (8), `--round`, `--rounds` (3) and `--feedback`
   fill the rest; `--race-log` overrides the log path. The skill directory can
   be any copy of the rosegold-skills `build-bot` skill.

3. Give each prompt to one builder. In Claude Code, ask the session to spawn
   one named agent per lane with the rendered prompt as its entire task and the
   model you want; the agents work in parallel and report back. Any other
   coding agent that can run shell commands works the same way.

4. When a builder reports, check its work yourself with a re-verify, which is
   not charged to the builder:

   ```sh
   log=$PWD/tmp/bakeoff/$run/race.jsonl
   cd ../rosegold-botlab-race/$run/0-haiku     # <repo>-race/<run>/<slot>-<builder>
   RUN_ID=$run BUILDER=haiku RACE_LOG=$log bin/verify tree_farm --lane 0 --reverify
   ```

5. For another round, render the prompt with `--round 2 --feedback "<the
   failed verdict>"` and hand it to the same lane.

## Watching

A rosegold-viewer instance serves one paired browser at a time; each new
pairing ends the previous one. So each verify run holds a single headless
viewer session, the "eye" (`lab/snap.mjs --session`). The eye saves
`tmp/lanes/<N>/frames/NNN.png` every `--frames` seconds, the `mid.png` and
`done.png` shots, and `bin/peek` requests, and refreshes `tmp/lanes/<N>/live.jpg`
about once a second. Nothing else pairs with a lane's viewer during a run.
Opening the viewer URL by hand cuts off the eye, which then tries to pair
again.

`tmp/lanes/<N>/eye.json` holds the eye's state (`starting`, `pairing`,
`connected`, `reconnecting`, `stopped`) and a heartbeat. If the viewer is
reconnecting when verify asks for `mid` or `done`, it saves the last live frame
as a `.jpg` instead and records its age in `screenshot_notes`.

### bin/peek

```sh
bin/peek --lane <name>
```

asks the running eye for a fresh frame and prints the PNG path. Run it in the
lane's worktree. It exits 1 when the lane has no running verify, and 3 (retry
shortly) while verify is building, resetting, waiting for the bot to join or
pairing the viewer, or while the eye is reconnecting.

### bin/watch

```sh
bin/watch <race-dir> [--race-log race.jsonl] [--lanes haiku,sonnet] [--screenshot out.png]
```

opens one headed browser window with a tile per lane for worktrees named
`<slot>-<builder>/` in `<race-dir>`. By default it shows every lane it finds;
`--lanes` limits it to some slots or aliases. Each tile shows the lane's
`live.jpg` at about one frame per second, so it never competes with the eye
for the viewer, with the lane's name, attempt number, state and elapsed time.
`--race-log` adds the last verdict from the race log. `--screenshot` saves one
image of the window after a few seconds and exits. Ctrl-C closes it.

On macOS with the i3wm-osx window manager, `--arrange` moves the window to a
workspace (`--workspace`, default 8) and makes it fullscreen. It checks focus
before moving the window, but before its own window title shows up it can
mistake another Playwright Chromium window for its own. `I3_MSG` sets the path to
`i3-msg`. Start it from an ordinary focused window: an app that takes focus
back makes i3wm-osx switch away during the launch and lose the new window.

## Bench

```sh
bin/bench <race-dir> <out-dir> [--runs 3] [--lanes 0,1,5]
bin/bench <race-dir> <out-dir> --summary
```

runs each lane's final bot again from a fresh reset, as re-verifies, so it
never spends a builder's budget. Lanes run in parallel, runs within a lane one
after another, about 5 minutes per run. It writes `<out-dir>/bench.jsonl` and
prints a table per lane: runs, passes, runs with every tree cut, logs cut,
median, best and worst GO-to-DONE seconds, and wasted axe durability. Only
passing runs count toward the times.

Bench uses the verifier built at race setup, so it measures the harness as it
was for the race. To bench an oracle fix, set up a new race.

## Cost

```sh
python3 lab/cost.py <workflow-transcript-dir>... [--prices lab/prices.json] [--json]
```

estimates API cost per lane from a Claude Code workflow run's `agent-*.jsonl`
transcripts. Several directories (for example a late lane run separately) are
merged by lane, and the table labels each lane with its source directory.
Builder agents are labelled `build:L<slot>:<id>:r<round>`; `reverify:` and
`diagnose:` agents count as that lane's overhead, and everything else as shared
overhead. Messages are counted once per message id. Prices, their sources and
the dates they were checked are in [`lab/prices.json`](../lab/prices.json); a
model without a price shows its tokens and cost `n/a`. Update the prices before
relying on the numbers.
