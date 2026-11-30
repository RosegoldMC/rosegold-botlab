# Contributor guidance

rosegold-botlab is a test harness for bots built on
[rosegold-civmc](https://github.com/RosegoldMC/civmc.cr). The README is the
front page; detailed behavior lives in `docs/`. Update both when behavior
changes, and check claims against the code.

- `src/` is facade-only. Bots there must never require core `rosegold`, read
  the world, or use raw client access. Read the
  [CivMC rules](https://github.com/RosegoldMC/civmc.cr/blob/main/server-rules/civmc.md)
  before changing what a bot observes or does.
- The lab (`lab/`, `challenges/`, `bin/`) is the harness. It may use core
  `rosegold` and op accounts to build and judge lanes.
- `src/bot.cr` must stay harmless. Examples run only when invoked, with
  caller-supplied inputs.
- Automated checks never connect to a server. Only `bin/verify` talks to the
  local lab server.
- No credentials, personal paths, private hosts, or real-server coordinates in
  the tree.

Checks after a change:

```sh
crystal tool format --check
crystal spec
shards build
crystal build --no-codegen examples/elevator.cr
crystal build --no-codegen examples/xp.cr
crystal build --no-codegen lab/verify.cr
crystal build --no-codegen lab/race_main.cr
```

After a harness change, run `bin/verify tree_farm --check-world --lane 0` and a
reference bot against a live lab server.
