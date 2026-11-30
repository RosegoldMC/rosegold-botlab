# Lanes and the server

## The server

`bin/server` wraps `docker compose` for the `itzg/minecraft-server` container in
[`docker-compose.yml`](../docker-compose.yml).

```
bin/server up          # start and wait until healthy
bin/server down
bin/server status      # container state and health; exits 1 when stopped
bin/server version     # the running server's Minecraft version
bin/server logs [docker compose logs options]
bin/server rcon <command>
```

The server is a flat world in offline mode, bound to
`127.0.0.1:${LAB_PORT:-25565}`, with its data in `server/data/`. Startup
gamerules stop random ticks, time, weather and mob spawning, so saplings cannot
grow before judging. `bin/server up` installs [`server/ops.json`](../server/ops.json),
which makes the harness accounts `labadmin0` to `labadmin7` operators.

`MC_VERSION` picks the Minecraft version (default 26.1). An existing world
cannot be downgraded, so move `server/data` aside before switching to an older
version. `bin/race-setup` refuses to run when the server's version differs from
`MC_VERSION`.

Run one server and point every checkout and race worktree at it. The Compose
project is named `rosegold-botlab`, so `bin/server status` in any checkout sees
the same container.

`bin/server` reads `.env` if present. To run the server on another machine, set
`LAB_REMOTE=user@host`: `up` copies the Compose file there, starts it over SSH,
and opens a tunnel so the server still appears at `127.0.0.1:${LAB_PORT}`.
`LAB_REMOTE_DIR` (default `rosegold-botlab-server`) and `LAB_REMOTE_PORT`
(default 25575) set the remote directory and port. `bin/server tunnel` reopens
the tunnel.

## Identity

A lane has a slot (0-7) and a builder. The slot picks the coordinates, the
admin account, the viewer port, the lock and the `tmp/lanes/<slot>/` directory.
The builder comes from `BUILDER` and sets:

- the floating label above the lane (`haiku` shows `Haiku`, `terra-b` shows
  `Terra B`)
- the bot's username, `<builder>_<slot>` (`haiku_0`), with the builder part
  lowercased, cleaned to letters, digits and `_`, and cut to 13 characters
- the name in the race log and in `bin/watch`

A trailing `-worker`, `-scout`, `-reviewer`, `-architect` or `-fixer` is
dropped from the label and username. With `BUILDER` unset or `reference`, the
lane shows `Reference` and the bot joins as `reference_<slot>`.

`--lane` accepts a slot number, `lane0` to `lane7`, or these fixed aliases:

| Alias | Slot |
|---|---|
| haiku | 0 |
| sonnet | 1 |
| luna | 2 |
| terra | 3 |
| sol | 4 |
| opus | 5 |
| terra-b | 6 |
| reference, grok | 7 |

The aliases are only names for slots. Any builder can run on any slot.

## Geometry

Slot N has its origin at `((N % 2) * 32, -60, (N / 2) * 13)`. Lanes sit in a
two-column grid so the whole farm fits one overhead view. Each lane box is 29
blocks along X and 13 along Z, touching its Z neighbour. `LAB_LANE_COLUMNS`
(default 2), `LAB_COLUMN_SPACING` (32) and `LAB_LANE_SPACING` (13) change the
grid for manual verify runs; every concurrent run must use the same values.
Race prompts (`bin/race-setup`, `bin/builder-prompt`) assume the default grid
when they fill in the start square, so leave these unset for races.

The tree farm in each lane sits at the floor layer (y=-61):

- 3 rows of 5 oaks along +X, 4 blocks apart in Z. Trunks are 5 logs tall,
  every 4 blocks, the first 4 blocks from the entry walkway.
- The rows are glass-pane walkways with a dirt block under each trunk.
- An entry walkway and a far walkway run along Z and join the rows' ends; the
  far one is 4 blocks past the last trunk.
- The box is dug out to y=-63 around the walkways. Each reset builds its own
  ground: a bedrock catch floor at y=-64, and bedrock, dirt and grass from the
  box's ends one block further out along X. A bot that falls lands 3 blocks down, unharmed, whatever the world
  terrain is.
- A reset removes every non-player entity in the box (old labels, dropped
  items) and summons a `text_display` label with the lane's name 10 blocks
  above the entry walkway.
- The bot starts on the entry walkway at the first row, at
  `(origin.x + 2, -60, origin.z + 4)`, facing east. It gets an iron axe, 32
  oak saplings and 16 bread.

The oracle fails a lane with any log left in the box, any dirt block without a
sapling, or any walkway cell changed (`beam_intact`).

Lane chunks stay force-loaded after a run because neighbouring lanes can share
chunks.

## Per-lane resources

- op account `labadmin<N>`, parked as a spectator 40 blocks above its lane
- viewer port `25600 + N`
- a lock at `/tmp/rosegold-botlab-lane<N>.lock` (`LAB_LOCK_DIR` moves it) that
  refuses a second run of the same lane from any checkout
- files in `tmp/lanes/<N>/`: `status.json`, `verdict.json`, `layout.json`,
  `bot`, `bot.log`, `mid.png`, `done.png`, `frames/`, `peek/`, `live.jpg`,
  `eye.json`, `eye.log`, `attempts/`

## Joining to inspect

Join with a Minecraft 26.1 client at `127.0.0.1:25565`. The server is in
offline mode, so any username works. To fly over the lanes without touching
them, make yourself a spectator:

```sh
bin/server rcon "gamemode spectator <name>"
bin/server rcon "op <name>"                   # only if you need commands
```

Stay out of lanes while bots run. A player standing in a lane can block a
bot's ray or path. Spectators do not block, but keep clear of the lane boxes
anyway, since verify resets them.

To see several lanes at once, spectate from the west, looking along the rows:

- slots 0-3: `bin/server rcon "tp <name> -35 -40 38 -90 15"`
- all 8 slots: `bin/server rcon "tp <name> -65 -35 78 -90 15"`

These spots come from the geometry and may need adjusting in a client.
