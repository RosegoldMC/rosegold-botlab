---
name: bakeoff
description: Race builder models (default Claude Haiku, Sonnet and Opus) to write a lab challenge bot from its task prompt, verify each independently against the local lab server, diagnose every lane, and write a scorecard. Use when the user runs /bakeoff or asks to race models on a botlab challenge.
argument-hint: "[challenge] [name=agent-type[@model] ...] [skill-dir=PATH]"
disable-model-invocation: true
---

Running this skill is the user's opt-in to a multi-agent workflow.

0. Preconditions. Stop and say what is missing if any of these fail; do not work around them.
   - The session's working directory is the botlab repo root (it contains `lab/bakeoff.js`,
     `bin/verify` and `challenges/`). Do not `cd` and continue, because builders would inherit the
     wrong project instructions. The repo path must not contain whitespace.
   - `RACE_ROOT` and the `LAB_LANE_*`/`LAB_COLUMN_SPACING` grid variables are unset; the workflow
     assumes the default race directory and lane grid.
   - `lib/` and `node_modules/` exist (`shards install`, `npm ci`), and Docker is running.
   - The build-bot skill from the rosegold-skills plugin is installed. Use the `skill-dir=PATH`
     argument if given. Otherwise read the `rosegold-skills@rosegold-skills` entries in
     `${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/installed_plugins.json`, take the one whose `projectPath`
     is this repo, else the `user` scope one, and use `<installPath>/skills/build-bot`; if that file does not say, fall back to the newest cached copy,
     `ls -d ${CLAUDE_CONFIG_DIR:-~/.claude}/plugins/cache/rosegold-skills/rosegold-skills/*/skills/build-bot | sort -V | tail -1`,
     and tell the user which version you picked. Use an absolute path. The directory must contain `SKILL.md` and
     `references/blind-farming.md`. If it is missing, tell the user to run
     `/plugin marketplace add RosegoldMC/rosegold-skills` and
     `/plugin install rosegold-skills@rosegold-skills`, then restart the session.
1. Parse arguments: challenge (default `tree_farm`), then lane overrides of the form
   `name=agent-type` or `name=agent-type@model`. Any override replaces the whole default lane set.
   Default lanes, which need only Claude Code's built-in agent types:
   `haiku=general-purpose@haiku sonnet=general-purpose@sonnet opus=general-purpose@opus`.
   Other agent types (for example a project or user agent that routes to another provider) work the
   same way, `name=my-agent`, but only if the user has defined them. Check that
   `challenges/<challenge>/PROMPT.md` exists and every agent type is available. If one is missing,
   say so and stop; do not substitute.
   Each name maps to a slot through the fixed aliases in `lab/names.cr`: haiku 0, sonnet 1, luna 2,
   terra 3, sol 4, opus 5, terra-b 6, reference or grok 7. Give a name that is not an alias the
   lowest free slot. Slots run 0-7, so a run has at most eight lanes.
   A lane is `{lane: <slot>, name, builder: <agent type>, model?, id?}`. `id` defaults to the name;
   it is the `BUILDER` value, names the worktree and decides the bot's username, and it must be
   unique per run. To run two lanes of one model, give each a distinct slot and name (for example
   `opus=general-purpose@opus terra-b=general-purpose@opus`).
2. Pick a run id from the current UTC time, `YYYYMMDD-HHMMSS`. Output dir:
   `<repo root>/tmp/bakeoff/<run>`.
3. Call Workflow with `scriptPath` = this repo's `lab/bakeoff.js` and
   `args` = `{challenge, run, root: <repo root>, out: <output dir>, skillDir: <build-bot dir>, lanes: [...], rounds: 3, attempts: 8, transcriptDir: <workflows dir>}`.
   `transcriptDir` is `~/.claude/projects/<project>/<session>/subagents/workflows` for this session
   (the parent of the run's `wf_*` directory; the diagnoser finds the run by journal label).
   Optional args:
   - `helper`, `diagnoser`, `scorer`: `{agentType?, model?}` for the support agents (defaults
     `{model: "haiku"}`, `{model: "opus"}`, `{model: "sonnet"}`).
   - `skipSetup` with `manifest` for existing sanitized lane snapshots (each needs its own `.git`
     directory, `tmp/lint`, `tmp/lab-verify`, a manifest entry with its slot, builder, path and
     `preflight_ok` true, and a `preflight-<slot>.json` reporting `check_world` and `ok` true for the
     same slot, or the run stops).
   - `raceLog` to share one race log, and `late: true` for a late lane run, which writes
     `scorecard-late.md`.
4. Tell the user how to watch: `bin/race <out>/race.jsonl` for standings, `/workflows` for agents,
   and `bin/watch <repo>-race/<run> --race-log <out>/race.jsonl` for a live window of every lane.
   Builders start a verify with `--start` and block on `--wait`; the harness's independent re-verify
   uses the same pair and is not charged to a lane's budget. A check counts only when its start output,
   status, verdict, exit code and race row name the same attempt of the lane's slot, and the verdict's
   `src_sha256` matches the source hash taken before it started. A lost wait is resumed on the same
   attempt rather than restarted. A lane whose builder wrote no source, whose re-verify hits a harness
   error twice, or whose re-verify is invalid twice, is `no_result` (not a model failure) and is not diagnosed.
   Ranking uses each lane's `official` field alone.
5. If the workflow returned an `error` (setup failed), report it with the setup notes and stop here.
   When it completes, report the standings, each lane's outcome and diagnosis, and the
   prioritized upstream fixes from `<out>/scorecard.md`. Do not apply fixes; the user approves
   them first. Leave the race worktrees in place for inspection and say where they are
   (under `<repo>-race/<run>/`); remove them only when asked.
   Then run `python3 lab/cost.py <transcript dir>...` with every workflow directory of the run
   (the main run and any late-lane runs; they merge by lane) and append its table
   (estimated API cost per lane: builder, verification/diagnosis overhead, total; plus build and race agent time per lane,
   which is not launch to PASS; that comes from the workflow's `launch_to_pass_s`) to the scorecard.
6. Speed and reliability: skip this step if no lane passed (an empty `--lanes` would bench every lane).
   Otherwise, once the workflow completes, run `bin/bench <repo>-race/<run> <out> --runs 1 --lanes <slots that passed>`
   in the background (lanes run in parallel, about 5 minutes per run). Each run resets the lane, starts the bot
   from the same square and records GO-to-DONE time and whether every log was cut. Append the summary
   (`bin/bench ... --summary`) to the scorecard and report it alongside cost and time.
7. Consolidate. If any lane ran in a separate workflow (a late lane with `skipSetup` and a shared `raceLog`),
   regenerate one scorecard at `<out>/scorecard.md` from all workflow outputs: each workflow's returned
   lane data, the shared race log, cost.py over all transcript directories, and the bench summary.
   Label late lanes "late" and take their diagnoses from the workflow that ran them. Do not leave a
   one-lane scorecard as the only record.
8. Charts, if the user asks for them: tokens, cost, time (builder agent time and launch to PASS), and
   quality (official pass, builder attempts, bench speed and reliability, and wasted axe durability per
   run). Use `lab/cost.py --json`, the verdicts and the bench summary as the data; label no_result and
   late lanes, and leave a measure blank where it was not audited.
