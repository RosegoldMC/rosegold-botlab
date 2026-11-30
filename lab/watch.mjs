import { chromium } from "playwright";
import { execFileSync } from "node:child_process";
import { existsSync, readdirSync, readFileSync, statSync } from "node:fs";
import { join, resolve } from "node:path";

const usage = "usage: bin/watch <race-worktrees-dir> [--race-log race.jsonl] [--lanes haiku,sonnet,...] [--arrange [--workspace 8]] [--screenshot out.png]";
const root = process.argv[2] && !process.argv[2].startsWith("--") && resolve(process.argv[2]);
if (!root) {
  console.error(usage);
  process.exit(2);
}
const option = (name, fallback) => {
  const index = process.argv.indexOf(name);
  return index > 0 ? process.argv[index + 1] : fallback;
};
const names = { haiku: 0, sonnet: 1, luna: 2, terra: 3, sol: 4, opus: 5, "terra-b": 6, reference: 7, grok: 7 };
const laneFilter = option("--lanes", null)?.split(",").map(value => String(names[value.toLowerCase()] ?? value));
const raceLog = option("--race-log", null);
const workspace = option("--workspace", "8");
const arrange = process.argv.includes("--arrange") && !process.argv.includes("--no-arrange");
const screenshot = option("--screenshot", null);
const i3msg = process.env.I3_MSG ?? "i3-msg";
const TITLE = "Rosegold race watch";
const STALE_MS = 3000;
const sleep = ms => new Promise(done => setTimeout(done, ms));
const log = message => console.log(`[watch] ${message}`);

function i3(...args) {
  if (!arrange) return null;
  try {
    return execFileSync(i3msg, args, { encoding: "utf8", timeout: 5000 });
  } catch (error) {
    log(`i3-msg ${args.join(" ")} failed: ${error.message.split("\n")[0]}`);
    return null;
  }
}

function ourWindow() {
  const text = i3("-t", "get_tree");
  const spaces = i3("-t", "get_workspaces");
  if (!text) return null;
  const wsRect = spaces ? Object.fromEntries(JSON.parse(spaces).map(ws => [ws.name, ws.rect])) : {};
  let found = null;
  const walk = (node, ws) => {
    if (node.type === "workspace") ws = node.name;
    const mine = node.window && (node.name ?? "").includes(TITLE);
    if (node.window && (mine || (!found && node.window_class === "Google Chrome for Testing"))) {
      const area = wsRect[ws];
      const covers = area && node.rect && node.rect.width >= area.width && node.rect.height >= area.height - 40;
      found = { ws, focused: !!node.focused, fullscreen: node.fullscreen_mode === 1 || !!covers && ws === workspace };
    }
    for (const child of [...(node.nodes ?? []), ...(node.floating_nodes ?? [])]) walk(child, ws);
  };
  walk(JSON.parse(text), null);
  return found;
}

// i3 commands act on the focused window, so only issue them when the tree says ours is focused.
async function place() {
  let win = ourWindow();
  if (!win) return false;
  if (win.ws !== workspace && win.focused) {
    i3("move", "container", "to", "workspace", workspace);
    await sleep(200);
    i3("workspace", workspace);
    await sleep(300);
    win = ourWindow();
  }
  if (win?.ws === workspace && !win.fullscreen && win.focused) {
    i3("fullscreen", "enable");
    await sleep(300);
    win = ourWindow();
  }
  return !!win && win.ws === workspace && win.fullscreen;
}

const displayName = builder => {
  const author = (builder && builder !== "?" ? builder : "reference").toLowerCase()
    .replace(/-(worker|scout|reviewer|architect|fixer)$/, "").replace(/-/g, "_").replace(/[^a-z0-9_]/g, "") || "reference";
  return author.split("_").filter(Boolean).map(word => word[0].toUpperCase() + word.slice(1)).join(" ");
};

const readJson = file => {
  try {
    return JSON.parse(readFileSync(file, "utf8"));
  } catch {
    return null;
  }
};
const mtimeOf = file => {
  try {
    return statSync(file).mtimeMs;
  } catch {
    return null;
  }
};

function discoverLanes() {
  if (!existsSync(root)) return [];
  const found = [];
  for (const entry of readdirSync(root).sort((a, b) => parseInt(a) - parseInt(b))) {
    const match = /^(\d+)-(.+)$/.exec(entry);
    if (!match) continue;
    if (laneFilter && !laneFilter.includes(match[1])) continue;
    found.push({ slot: match[1], builder: match[2], dir: join(root, entry) });
  }
  if (laneFilter) {
    for (const slot of laneFilter) {
      if (!found.some(lane => lane.slot === slot)) found.push({ slot, builder: "?", dir: null });
    }
    found.sort((a, b) => Number(a.slot) - Number(b.slot));
  }
  return found;
}

function readRaceLog() {
  const bySlot = new Map();
  if (!raceLog || !existsSync(raceLog)) return bySlot;
  for (const line of readFileSync(raceLog, "utf8").split("\n")) {
    if (!line.trim()) continue;
    let entry;
    try {
      entry = JSON.parse(line);
    } catch {
      continue;
    }
    const slot = String(entry.lane);
    const list = bySlot.get(slot) ?? [];
    list.push(entry);
    bySlot.set(slot, list);
  }
  return bySlot;
}

const firstSeen = new Map();
const sent = new Map();

function laneState(lane, entries, now) {
  const base = lane.dir && join(lane.dir, "tmp", "lanes", lane.slot);
  const eye = base && readJson(join(base, "eye.json"));
  const verdict = base && readJson(join(base, "verdict.json"));
  const liveFile = base && join(base, "live.jpg");
  const liveMtime = liveFile && mtimeOf(liveFile);
  const last = entries?.at(-1);
  const eyeAlive = !!eye && eye.state !== "stopped" && now - eye.updated < 5000;
  const running = eyeAlive || (liveMtime !== null && now - liveMtime < STALE_MS);
  const started = entries?.[0]?.started ? Date.parse(entries[0].started) : null;
  if (!firstSeen.has(lane.slot) && (running || last)) firstSeen.set(lane.slot, started ?? now);
  const start = started ?? firstSeen.get(lane.slot) ?? null;
  const attempt = running ? (last?.attempt ?? 0) + 1 : last?.attempt ?? null;

  let state = "waiting";
  let detail = "";
  if (running) {
    state = "running";
  } else if (last) {
    state = last.pass ? "PASS" : "FAIL";
    detail = last.reasons?.[0] ?? "";
  } else if (verdict) {
    state = verdict.pass ? "PASS" : "FAIL";
    detail = Object.entries(verdict.checks ?? {}).find(([, ok]) => !ok)?.[0] ?? "";
  }
  const lastVerdict = last ? `${last.pass ? "PASS" : "FAIL"}${last.reasons?.[0] ? `: ${last.reasons[0]}` : ""}`
    : verdict ? `${verdict.pass ? "PASS" : "FAIL"}` : "";
  return {
    slot: lane.slot,
    name: displayName(lane.builder),
    state,
    detail: detail.slice(0, 160),
    lastVerdict: lastVerdict.slice(0, 160),
    attempt,
    elapsed: start ? Math.max(0, Math.round((now - start) / 1000)) : null,
    liveFile: liveMtime ? liveFile : null,
    liveMtime,
    age: liveMtime ? now - liveMtime : null,
  };
}

const PAGE = `<!doctype html><meta charset="utf-8"><title>${TITLE}</title>
<style>
  html,body{margin:0;height:100%;background:#111;color:#f8f8f2;font:14px system-ui,sans-serif;overflow:hidden}
  #grid{display:grid;width:100vw;height:100vh;gap:4px;padding:4px;box-sizing:border-box;align-items:center;justify-items:center}
  .cell{width:100%;height:100%;display:flex;align-items:center;justify-content:center;min-width:0;min-height:0}
  .tile{position:relative;aspect-ratio:16/9;max-width:100%;max-height:100%;width:100%;background:#1e1f29;overflow:hidden;border:2px solid #333}
  .tile img{position:absolute;inset:0;width:100%;height:100%;object-fit:cover;display:block}
  .tile.waiting img,.tile.PASS img,.tile.FAIL img{filter:brightness(.45)}
  .tile.stale img{filter:brightness(.7) grayscale(.5)}
  .tile.running{border-color:#50fa7b}.tile.PASS{border-color:#50fa7b}.tile.FAIL{border-color:#ff5555}.tile.waiting{border-color:#6272a4}
  .cap{position:absolute;left:0;right:0;bottom:0;display:flex;gap:.6em;align-items:baseline;padding:.3em .6em;background:rgba(0,0,0,.72);white-space:nowrap;overflow:hidden}
  .cap b{font-size:1.15em}.cap .st{font-weight:700}.cap .rs{overflow:hidden;text-overflow:ellipsis;opacity:.85;flex:1}.cap .tm{margin-left:auto;font-variant-numeric:tabular-nums}
  .running .st{color:#50fa7b}.PASS .st{color:#50fa7b}.FAIL .st{color:#ff5555}.waiting .st{color:#8be9fd}
  .badge{position:absolute;top:.4em;right:.5em;background:#ffb86c;color:#000;padding:.1em .5em;border-radius:3px;font-size:.85em;display:none}
  .stale .badge{display:block}
  .empty{position:absolute;inset:0;display:grid;place-items:center;color:#6272a4;font-size:1.4em}
  #none{display:grid;place-items:center;height:100vh;color:#6272a4;font-size:24px}
</style><div id="grid"></div><div id="none">waiting for lanes</div>
<script>
  const grid = document.getElementById("grid"), none = document.getElementById("none");
  const tiles = new Map();
  const fmt = s => s == null ? "--:--" : Math.floor(s / 60) + ":" + String(s % 60).padStart(2, "0");
  function tile(slot) {
    let t = tiles.get(slot);
    if (t) return t;
    const cell = document.createElement("div");
    cell.className = "cell";
    cell.innerHTML = '<div class="tile"><img alt=""><div class="empty">no frame yet</div><div class="badge">stale</div><div class="cap"><b class="nm"></b><span class="at"></span><span class="st"></span><span class="rs"></span><span class="tm"></span></div></div>';
    t = { cell, el: cell.firstChild, q: s => cell.querySelector(s) };
    tiles.set(slot, t);
    return t;
  }
  window.setLanes = lanes => {
    none.style.display = lanes.length ? "none" : "grid";
    const cols = Math.max(1, Math.ceil(Math.sqrt(lanes.length)));
    const rows = Math.max(1, Math.ceil(lanes.length / cols));
    grid.style.gridTemplateColumns = "repeat(" + cols + ",1fr)";
    grid.style.gridTemplateRows = "repeat(" + rows + ",1fr)";
    const keep = new Set(lanes.map(l => l.slot));
    for (const [slot, t] of tiles) if (!keep.has(slot)) { t.cell.remove(); tiles.delete(slot); }
    lanes.forEach((l, i) => {
      const t = tile(l.slot);
      if (grid.children[i] !== t.cell) grid.insertBefore(t.cell, grid.children[i] ?? null);
      const stale = l.age != null && l.age > ${STALE_MS} && l.state === "running";
      t.el.className = "tile " + l.state + (stale ? " stale" : "");
      t.q(".nm").textContent = l.name;
      t.q(".at").textContent = l.attempt != null ? "#" + l.attempt : "";
      t.q(".st").textContent = l.state;
      t.q(".rs").textContent = l.state === "running" ? "" : (l.state === "waiting" ? l.lastVerdict && "last " + l.lastVerdict : l.detail);
      t.q(".tm").textContent = fmt(l.elapsed);
      t.q(".badge").textContent = l.age != null ? "stale " + Math.round(l.age / 1000) + "s" : "stale";
    });
  };
  window.setFrame = (slot, src) => {
    const t = tiles.get(slot);
    if (!t) return;
    t.q("img").src = src;
    const empty = t.q(".empty");
    if (empty) empty.remove();
  };
</script>`;

i3("workspace", workspace);
const browser = await chromium.launch({ headless: false });
const shutdown = async () => {
  await browser.close().catch(() => {});
  process.exit(0);
};
process.on("SIGINT", shutdown);
process.on("SIGTERM", shutdown);
browser.on("disconnected", () => process.exit(0));

const context = await browser.newContext({ viewport: null });
const page = await context.newPage();
await page.setContent(PAGE);
log(`watching ${root}${raceLog ? ` with ${raceLog}` : " (no --race-log; verdicts come from lane files)"}; Ctrl-C to stop`);

if (arrange) {
  await sleep(800);
  for (let i = 0; i < 6 && !(await place()); i++) await sleep(300);
}

if (screenshot) {
  setTimeout(async () => {
    await page.screenshot({ path: screenshot }).catch(() => {});
    log(`screenshot written to ${screenshot}`);
    await shutdown();
  }, 4000);
}

let lastPlace = 0;
let lastLog = 0;
let entriesCache = new Map();
for (;;) {
  try {
    const now = Date.now();
    if (now - lastLog > 1000) {
      entriesCache = readRaceLog();
      lastLog = now;
    }
    const lanes = discoverLanes().map(lane => laneState(lane, entriesCache.get(lane.slot), now));
    await page.evaluate(data => window.setLanes(data), lanes.map(({ liveFile, liveMtime, ...rest }) => rest));
    for (const lane of lanes) {
      if (!lane.liveFile || sent.get(lane.slot) === lane.liveMtime) continue;
      sent.set(lane.slot, lane.liveMtime);
      let bytes;
      try {
        bytes = readFileSync(lane.liveFile);
      } catch {
        continue;
      }
      await page.evaluate(([slot, src]) => window.setFrame(slot, src), [lane.slot, `data:image/jpeg;base64,${bytes.toString("base64")}`]);
    }
    if (arrange && now - lastPlace > 4000) {
      lastPlace = now;
      if (!(await place())) log(`could not place window on workspace ${workspace}`);
    }
  } catch (error) {
    if (/closed|Target/.test(error.message)) process.exit(0);
    log(error.message.split("\n")[0]);
  }
  await sleep(200);
}
