# Known issues

Limits found while running the lab, with the versions pinned in `shard.yml`.

## rosegold-viewer

- One browser per viewer. Each pairing cancels the previous session, so a
  second browser evicts the first. This is why verify funnels every frame
  through one headless session per lane and `bin/watch` shows `live.jpg`
  instead of connecting to the viewer.
- Glass panes render as a flat pink strip.
- A log face seen at close range renders as scrambled brown and grey squares.
  Logs look right from a distance.

## Blind digging

A facade bot cannot see whether a block broke. Two traps show up repeatedly in
bake-offs:

- Digging again at a cell whose log already broke sends the ray on into
  whatever lies behind it, such as the dirt under a trunk. Re-dig only when
  something independent shows the target is still there, and aim so that the
  space past the target is harmless.
- Digging for a fixed number of ticks is flaky under load. Use
  `dig_until_wear` with the block name, and confirm progress through an
  independent signal such as an item count or stepping into the cleared cell.
  `place_until_used` gives the same kind of cue for placing.

The facade's [agent guide](https://github.com/RosegoldMC/civmc.cr/blob/main/guide/agents.md)
documents both helpers and what their cues do and do not prove.

## Harness

- Lane chunks stay force-loaded after a run, because neighbouring lanes can
  share chunks.
- Only `tree_farm` is wired into the harness (see
  [adding a challenge](challenges.md#wiring)).
- i3wm-osx can lose the first window a newly launched app opens, and windows
  adopted while focus-follow switches workspaces. If `bin/watch --arrange`
  loses its window, start it again from an ordinary focused window.
