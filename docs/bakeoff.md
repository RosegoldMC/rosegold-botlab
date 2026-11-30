# Bake-offs

A bake-off races several models on one challenge and scores them. It runs in
Claude Code: the [`/bakeoff` skill](../.claude/skills/bakeoff/SKILL.md) makes
the session the coordinator, and the coordinator runs
[`lab/bakeoff.js`](../lab/bakeoff.js) as a workflow of subagents.

## Before the first run

- Install the requirements from the [README](../README.md#requirements) and run
  `shards install` and `npm ci`.
- Start Docker. The workflow starts the lab server itself.
- Install the rosegold-skills plugin, which provides the `build-bot` skill every
  builder reads:

  ```
  /plugin marketplace add RosegoldMC/rosegold-skills
  /plugin install rosegold-skills@rosegold-skills
  ```

  The coordinator uses the installed version recorded in
  `~/.claude/plugins/installed_plugins.json` (under `CLAUDE_CONFIG_DIR` if
  set), falling back to the newest cached copy, and says which it picked.
  Pass `skill-dir=/path/to/build-bot` to use another copy.
- Commit any local changes. Lanes are copied from `HEAD`.
- Keep the repo at a path without spaces, and leave `RACE_ROOT` and the lane
  grid variables unset. The workflow builds shell commands from these paths and
  assumes the default grid.
- Start Claude Code in the repo root. Builders inherit the session's project
  instructions, so starting elsewhere gives them the wrong ones.

## Running

```
/bakeoff [challenge] [name=agent-type[@model] ...] [skill-dir=PATH]
```

With no arguments it races these lanes on `tree_farm`:

| Lane | Slot | Agent type | Model |
|---|---|---|---|
| haiku | 0 | general-purpose | haiku |
| sonnet | 1 | general-purpose | sonnet |
| opus | 5 | general-purpose | opus |

`general-purpose` is built into Claude Code, so the defaults need no custom
agents. Lane arguments replace the default set:

```
/bakeoff tree_farm haiku=general-purpose@haiku opus=general-purpose@opus
/bakeoff tree_farm sonnet=general-purpose@sonnet terra-b=general-purpose@sonnet
```

A lane name that is a [lane alias](lanes.md#identity) gets that slot; any other
name gets the lowest free slot. The name is also the lane's id: it names the
worktree and the bot (`sonnet_1`), so it must be unique in the run. Two lanes
can use the same model under different names.

### Other models

Any agent type your Claude Code setup provides can build a lane, including
agents that route to another provider:

```
/bakeoff tree_farm opus=general-purpose@opus sol=my-gpt-agent grok=my-grok-agent
```

Those agent types are yours to define (in `.claude/agents/` or
`~/.claude/agents/`) along with whatever routing they need; this repo does not
ship them. The coordinator stops if a named agent type does not exist.
`lab/prices.json` has prices for some non-Claude models so `lab/cost.py` can
estimate their cost.

The support agents default to Claude models too: a Haiku helper for setup,
re-verifies and evidence probes, an Opus diagnoser, and a Sonnet scorecard
writer. The workflow takes `helper`, `diagnoser` and `scorer` arguments
(`{agentType, model}`) to change them; ask the coordinator to pass them.

## What happens

1. **Setup.** A helper runs `bin/race-setup`, which starts the server and builds
   one sanitized worktree per lane in `<repo>-race/<run>/` (see
   [setting up lanes](races.md#setting-up-lanes)). Each lane gets a world check
   before the race starts.
2. **Race.** Each lane's builder gets a prompt with its worktree, the task
   prompt, the build-bot skill, the verify commands and a budget of 8 verify
   runs across all rounds. Builders work alone in their own worktree, lint and
   type-check for free, run `bin/verify --start` and `--wait`, and read the
   verdict, bot log and frames after each run. They may edit only `src/` and
   the `shard.yml` target.
3. **Independent re-verify.** After each builder round, a helper re-runs verify
   with `--reverify` on the lane's current source. It is free for the builder.
   The check counts only if the start output, lane status, verdict, exit code
   and race log row all name the same attempt, and the verdict's source hash
   matches the hash taken before the check started. A lost wait is resumed on
   the same attempt. A lane without an independent pass gets another round,
   up to 3, with the failed verdict as feedback.
4. **Diagnose.** For every lane with a result, an Opus agent reads the lane's
   source, Git diff, race log rows, bot log, frames, the task prompt and the
   builder transcripts. It decides whether the passing round was genuine,
   looks for rule breaks (reading harness sources, hard-coded coordinates, lint
   evasion, editing `lib/` or `lab/`, reading files outside the lane), classifies
   any failure (`missing_doc`, `missing_or_unsafe_api`, `harness_bug`,
   `model_capability`, `environment`), and proposes upstream fixes with the
   current doc text they would change.
5. **Score.** A Sonnet agent writes the scorecard. A lane is official only with
   a valid independent pass and a clean diagnosis of the passing round.
   Official lanes rank by launch to PASS: from the builder's own start time to
   the passing re-verify. If any official lane lacks the builder's start time,
   all official lanes rank by when the passing re-verify finished instead.

A lane whose builder wrote no source, or whose re-verify hit a harness error or
was invalid twice, is `no_result`. It is not diagnosed or ranked, and it is
reported separately; it does not count as a model failure.

After the workflow, the coordinator:

- adds `lab/cost.py`'s estimated API cost and agent time per lane to the
  scorecard
- runs `bin/bench` once on every lane that passed, if any did and adds GO-to-DONE time and
  reliability
- reports standings, diagnoses and the prioritized upstream fixes, without
  applying any of them
- leaves the race worktrees in place

## Watching

```sh
bin/race tmp/bakeoff/<run>/race.jsonl
bin/watch <repo>-race/<run> --race-log tmp/bakeoff/<run>/race.jsonl
```

`/workflows` in Claude Code shows the agents. See [watching](races.md#watching).

## Outputs

Everything for a run is in `tmp/bakeoff/<run>/`:

| File | Contents |
|---|---|
| `manifest.json` | botlab SHA, Minecraft version, core and facade versions, lanes |
| `preflight-<slot>.json` | each lane's world check |
| `harness-<slot>-<id>.log` | the lane's harness build |
| `race.jsonl` | every attempt and re-verify |
| `scorecard.md` | standings, per-lane diagnoses, upstream fixes, cost, bench |
| `bench.jsonl` | bench runs |

Lane worktrees, with their sources, verdicts, frames and attempt archives, stay
in `<repo>-race/<run>/<slot>-<id>/`. Delete that directory when you are done.
Workflow transcripts are under Claude Code's own project directory
(`~/.claude/projects/...`); the coordinator passes their location to the
diagnoser and to `lab/cost.py`.

## Costs

A bake-off runs one builder per lane for up to 3 rounds, plus a helper per
check, an Opus diagnosis per lane and a scorecard. Start with one or two
lanes to see what a run costs on your account; the scorecard reports estimates
from the transcripts.

## Late lanes

To add a lane to a finished run, set it up with
`bin/race-setup <run> tmp/bakeoff/<run>/late <lane=id>` (same run id, its own
output directory so the first manifest is kept), then ask the coordinator to
run the workflow for that lane with `skipSetup: true`, `manifest` pointing at
the new `manifest.json`, `raceLog` set to the run's `race.jsonl`, and
`late: true`. A late run writes `scorecard-late.md`; the coordinator then
rebuilds one `scorecard.md` from all runs.
