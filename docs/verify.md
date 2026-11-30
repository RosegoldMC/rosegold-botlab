# Verify, verdicts and attempts

`bin/verify` is the only way a bot gets judged. It builds the harness on first
use (into `tmp/lab-verify`) and rebuilds it when a Crystal file under `lab/` or
`challenges/` changes.

```
bin/verify <challenge> --lane <name> [--keep] [--timeout SECONDS] [--frames SECONDS]
bin/verify <challenge> --lane <name> --start
bin/verify <challenge> --lane <name> --wait [--max SECONDS]
bin/verify <challenge> --lane <name> --check-world
bin/verify --help
```

`--lane` takes a slot 0-7, `lane0`-`lane7`, or a lane alias (see
[lanes](lanes.md#identity)).

| Option | Default | Meaning |
|---|---|---|
| `--keep` | off | Leave the lane as the bot left it. Otherwise it is cleared after judging. |
| `--timeout` | 900 | Bot wall-clock limit in seconds, counted from the go signal. |
| `--frames` | 10 | Save a viewer frame this often, in seconds; 0 disables frames. |
| `--start` | | Reserve an attempt, run it detached, print `attempt <id>` and exit 0. |
| `--wait` | | Block until the lane's current attempt ends. |
| `--max` | 540 | How long `--wait` blocks before giving up for now. |
| `--reverify` | off | An independent re-run, not counted against the attempt budget. `LAB_REVERIFY=1` does the same. |
| `--check-world` | | Reset the lane and check it against the fixture without running a bot. |

## What a run does

1. Reserves an attempt and snapshots `src/` into the attempt's archive.
2. Lints the `.cr` files under `src/` (see [lint](#lint)).
3. Builds `src/<challenge>.cr` from that snapshot.
4. Resets the lane with the fixture and writes the lane's layout JSON.
5. Starts the bot and waits up to 2 minutes for it to join.
6. Gives the bot its items, puts it on the start square, and creates the go
   file.
7. Watches the bot through its viewer, saving frames, until it exits or times
   out.
8. Judges the lane with the oracle, then clears it unless `--keep` is set.

## Exit codes

| Code | Meaning |
|---|---|
| 0 | PASS |
| 1 | FAIL: the verdict JSON, then attempts left and evidence paths, then `FAIL: <reasons>`. From `--wait`, exit 1 without those lines is an error: the attempt ended without a matching verdict. |
| 2 | The harness could not run: server down, lane busy, bad arguments, or the run did not start. |
| 3 | `REFUSED: attempt budget used`. |
| 4 | `--wait` only: `STILL RUNNING attempt <id> phase <phase>`. Call it again. |

## The bot contract

Verify runs the bot with these environment variables. Lint rejects any other
environment read.

| Variable | Value |
|---|---|
| `SERVER_ADDRESS` | The lab server: `LAB_SERVER` if set, else `127.0.0.1:${LAB_PORT:-25565}`. |
| `BOT_NAME` | The offline username to join with. Pass it as `offline: ENV["BOT_NAME"]` on the `Bot.new` line. |
| `GO_FILE` | A path. Wait for it to exist (up to 2 minutes) before moving. |
| `VIEWER_PORT` | `25600 + slot`. Call `bot.start_viewer(port: ...)` with it. |
| `VIEWER_HOLD_SECONDS` | 20. After `DONE`, keep the viewer up this long, then stop it. |
| `LAYOUT_FILE` | The lane's layout JSON. A bot may read it; the task prompt already says everything it needs. |

The bot prints `DONE` on its own line when finished, then disconnects and exits
0. A bot that exits without `DONE`, exits non-zero, or runs past `--timeout`
fails.

Verify also passes `ROSEGOLD_VIEWER_SECRET`, the viewer's pairing secret. The
facade reads it in-process, so the bot process could technically read it too.
Lint rejects code that mentions it, and the bake-off diagnosis treats reading it
as a rule break. A copy is kept in `tmp/lanes/<slot>/viewer_secret` for
debugging; opening the viewer with it cuts off verify's own frame recorder (see
[watching](races.md#watching)).

## Lint

`lab/lint.cr` scans every `.cr` file under `src/` and fails the attempt on any
hit. The one exception is the starter `src/bot.cr`, which joins online on
purpose for real use: it is skipped unless another file under `src/` requires
it. It rejects:

- requiring core `rosegold` (or any `rosegold/...` file), and relative
  requires that leave `src/`
- `Rosegold::Bot`, `Rosegold::Client`, reopening or aliasing `Rosegold`,
  `.client`, `.world`, and world or entity queries such as `block_at`
- admin commands in strings (`/fill`, `/tp`, `/give` and so on)
- references to `lab/`, `tmp/`, fixtures, oracles, `labadmin` or `lab_lane`
- subprocesses and sockets
- a `Bot.new` call without `offline: ENV["BOT_NAME"]`, so a lab bot can never
  fall back to an online login with the host's cached account
- environment reads other than the variables above, and reading the viewer
  secret

Run it without spending an attempt:

```sh
crystal build lab/lint.cr -o tmp/lint && tmp/lint     # checks ./src
```

Race lanes ship a prebuilt `tmp/lint`.

## The verdict

Verify prints one JSON line and then `PASS` or `FAIL: <reasons>`. The same JSON
is in `tmp/lanes/<slot>/verdict.json`. Useful fields:

- `pass`, `reasons`, `summary`
- `checks`: `lint`, `compile`, `fixture`, `joined`, `finished`,
  `done_signal`, `bot_exit`, `oracle`, and the oracle's own checks
  (`lane_loaded`, `no_logs_in_box`, `saplings_planted`, `beam_intact` for the
  tree farm). `checks.harness` is false when the harness itself failed.
- `logs_remaining`, `saplings_missing`, `beam_damaged`, `leaves_remaining`,
  `logs_cut`
- `axe_present`, `axe_damage`, `wasted_durability` (axe damage beyond one
  point per log cut)
- `run_s`: seconds from the go signal to `DONE`, or to the bot's exit when it
  printed no `DONE`; null when the bot never got the go signal
- `bot_log`, `bot_log_tail`, `frames` (`dir`, `count`, `every_s`),
  `screenshots`, `screenshot_errors`, `screenshot_notes`
- `evidence_quality` (`good`, `degraded` or `none`), `evidence_issues`, and
  `viewer` (time to first connection, downtime after connecting, reconnects,
  mid-shot tries)
- `attempt_id`, `run_id`, `builder`, `slot`, `reverify`, `src_sha256`,
  `attempts_used`, `attempt_limit`

A pass with `evidence_quality` `none` (the viewer never connected, so there are
no frames) is still a pass, but verify prints `WARNING: no viewer frames; the
bot must call start_viewer on VIEWER_PORT` to stderr after the verdict.

Failure reasons are short. A failed build reports the first compiler error with
its location. A bot that dies before `DONE` reports `crashed: <last exception
line>`. A screenshot that fails is recorded and does not affect the verdict.

## Attempts and the budget

Each run is an attempt. Under the race log's lock, verify counts the lane's
builder attempts for the same `RUN_ID` and appends a `started` row, or refuses
with exit 3 once the count reaches `ATTEMPT_LIMIT` (default 8). Re-verifies are
neither counted nor refused. An attempt that ends without a verdict (verify was
killed) is recorded as `interrupted` and is not charged.

`--start` and `--wait` split a run in two so an agent's shell timeout cannot
kill it. `--start` reserves the attempt and launches it detached from the
caller's session. `--wait` blocks until the lane's current attempt ends and then
prints the verdict as a foreground run would. If the attempt is still running
when `--max` runs out, it prints `STILL RUNNING` and exits 4.

`tmp/lanes/<slot>/status.json` holds the current attempt's `attempt_id`,
`run_id`, `builder`, `pid`, `started_at`, `src_sha256` and `phase`
(`reserved`, `linting`, `building`, `resetting`, `waiting for join`,
`viewer pairing`, `running`, `judging`, then `finished`, `interrupted` or
`refused`). `verdict.json` reads `{"status":"running",...}` from reservation
until the final verdict replaces it.

## Archives

Every attempt is archived to `tmp/lanes/<slot>/attempts/<n>/`:

- `src/`, the snapshot taken at reservation. The bot is built from it, and
  `src_sha256` is its hash.
- `bot.log`, `layout.json`, `eye.log`, `frames/`, the mid and done shots
- `verify.log` for detached runs
- `result.json`, the final verdict, saved before it is published so a crash
  mid-publication can be replayed
- `verdict.json`, with paths relative to the attempt directory

The lane's `tmp/lanes/<slot>/verdict.json` points into the same attempt
directory, so neither copy goes stale when the next attempt starts.

## World check

`bin/verify tree_farm --check-world --lane <slot>` resets the lane and checks it
without a bot: the catch floor, the walkways, the trunks, the canopy, the
label, that the written layout JSON matches the fixture, and that every cell in
it matches the world. It prints one JSON report and then `WORLD OK` (exit 0) or
`WORLD FAIL` (exit 1). `bin/race-setup` runs it on every lane before a race.

## Environment

| Variable | Default | Effect |
|---|---|---|
| `RUN_ID` | none | Groups attempts for the budget and the race log. |
| `BUILDER` | `reference` | Who wrote the bot; sets the lane label and bot username. |
| `ATTEMPT_LIMIT` | 8 | Builder attempts per lane per run. |
| `RACE_LOG` | `tmp/race.jsonl` | Where attempt rows go. Use one absolute path for every lane of a race. |
| `LAB_REVERIFY` | unset | `1` marks a re-verify. |
| `LAB_PORT` | 25565 | Server port on 127.0.0.1. |
| `LAB_SERVER` | unset | Full `host:port` of the server, overriding `LAB_PORT`. |
| `LAB_LOCK_DIR` | `/tmp` | Where per-lane locks live. |
