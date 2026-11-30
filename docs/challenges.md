# Adding a challenge

A challenge is a directory under `challenges/`:

```
challenges/<name>/
  PROMPT.md     the task, as a builder sees it
  fixture.cr    builds and resets a lane, prepares the player
  oracle.cr     judges the lane after the bot exits
```

The bot for a challenge is always `src/<name>.cr`. `bin/race-setup` deletes
`fixture.cr` and `oracle.cr` from race lanes and keeps `PROMPT.md`, so put
nothing in the prompt directory that a builder should not see, and nothing in
the fixture or oracle that a builder needs.

Today the harness has one challenge, `tree_farm`, and several places call it by
name. A second challenge needs the changes listed under
[wiring](#wiring) as well as its own files. Use `challenges/tree_farm/` as the
template.

## PROMPT.md

Write the task the way a player would ask for it: what is in the world, where
the bot starts, what it has, and what done looks like. State every fact the bot
needs, because a facade bot cannot look around. Keep lab mechanics out of the
prompt; the harness prompt ([`lab/harness-prompt.md`](../lab/harness-prompt.md)
and the builder prompt in `lab/bakeoff.js`) adds the join, go-file, viewer and
`DONE` handshake.

`{{START}}` is replaced with the lane's start square in each race lane, by
`bin/race-setup` and `bin/builder-prompt`. Both compute it as
`(slot % 2) * 32 + 2, -60, (slot / 2) * 13 + 4`, which matches the tree farm's
start. A challenge with a different start needs those two formulas changed.

## fixture.cr

The tree farm's fixture defines a `TreeFarm` module with:

- `Layout.new(lane)`: every coordinate the challenge uses, derived from
  `Lab.origin(lane)`. It includes the lane `box` that resets clear and the
  oracle scans, a `to_json` that becomes the lane's `layout.json`
  (`LAYOUT_FILE` for the bot), and `expected`, the cells a reset must produce.
- `reset_world(admin, layout)`: force-loads the area, removes entities, builds
  the ground and the structures, checks the result with `verify_world`, and
  summons the lane label.
- `prepare_player(admin, layout, player)`: sets survival, clears and fills the
  inventory, clears effects, heals, and teleports the bot to the start.
- `cleanup(admin, layout)`: clears the box and dropped items after a run.

`Lab::Admin` in [`lab/admin.cr`](../lab/admin.cr) is the op account that does
the work. It has `fill`, `setblock`, `forceload`, `kill`, `kill_items`,
`give`, `clear`, `tp`, `gamemode`, `block_name`, `wait_loaded`, `wait_until`,
`count`, `position`, and `chat` and `command` for anything else. Prefer
`fill` and `setblock`, which wait until the world matches.

Keep a lane inside its own grid cell: 32 blocks along X and 13 along Z with the
default spacing, from `Lab.origin(lane)`. Lanes run side by side, and a reset
that reaches into a neighbour breaks that lane's run.

## oracle.cr

`judge(admin, layout)` reads the world through the admin account and returns a
judgement with `pass` and a hash of named checks. Every failed check name
becomes a verdict reason, so name checks for what went wrong
(`saplings_planted`, `beam_intact`). Wait for the area to load first
(`admin.wait_loaded(layout.box)`) and treat unloaded cells as failures.

Judge only the end state. Judge everything the prompt asks for, including what
must not change, such as the walkways in the tree farm.

## Lint

[`lab/lint.cr`](../lab/lint.cr) applies to every challenge. Add rules there
when a challenge opens a new way to cheat, for example a new admin command
(`ADMIN_COMMANDS`), a forbidden API (`CODE_RULES`), or a new environment
variable the bot may read (`ALLOWED_ENV`, which must match what
`lab/verify.cr` passes). Add a case to `spec/lint_spec.cr` for each new rule.

## Wiring

These places name `tree_farm` or `TreeFarm` and need a dispatch on the
challenge name:

- `lab/verify.cr`: requires `challenges/tree_farm/oracle`, accepts only
  `tree_farm` as the challenge argument, calls `TreeFarm.reset_world`,
  `prepare_player`, `judge` and `cleanup`, and computes tree-farm verdict fields
  (`logs_cut`, `axe_damage`, `wasted_durability`). `--check-world` also checks
  tree-farm cells.
- `bin/race-setup`: runs `bin/verify tree_farm --check-world` as the preflight,
  and fills `{{START}}` with the tree-farm start.
- `bin/builder-prompt`: the same `{{START}}` formula.
- `lab/harness-prompt.md`: tells the builder to add a `tree_farm` target.
- `lab/bakeoff.js`: the builder prompt's self-check line is tree-farm advice.
  The challenge itself is an argument (`/bakeoff <name>`).
- `bin/bench`: runs `tree_farm` and reports logs cut and axe wear.

## Checking a new challenge

1. `crystal build --no-codegen lab/verify.cr` and `crystal spec`.
2. With the server up, `bin/verify <name> --check-world --lane 0` until it
   prints `WORLD OK`, then on the other slots you plan to use.
3. Write a reference bot in `src/<name>.cr` and run `bin/verify <name> --lane 0`
   a few times. It should pass every time; flaky passes usually mean the oracle
   or the reset is racing the world.
4. Run a failing bot (one that exits at once) and check that the verdict names
   the right checks.
5. Run a bake-off with one or two lanes, then read the diagnoses for harness
   bugs and prompt gaps.
