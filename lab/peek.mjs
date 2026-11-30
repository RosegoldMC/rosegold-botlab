import { existsSync, mkdirSync, readFileSync, unlinkSync, writeFileSync } from "node:fs";
import { dirname, join, resolve } from "node:path";
import { fileURLToPath } from "node:url";

const root = resolve(dirname(fileURLToPath(import.meta.url)), "..");
const index = process.argv.indexOf("--lane");
const names = { haiku: 0, sonnet: 1, luna: 2, terra: 3, sol: 4, opus: 5, "terra-b": 6, reference: 7, grok: 7 };
const arg = index > 0 ? process.argv[index + 1] ?? "" : "";
const lane = String(names[arg.toLowerCase()] ?? arg.toLowerCase().replace(/^lane/, ""));
if (!/^[0-7]$/.test(lane)) {
  console.error("usage: bin/peek --lane <haiku|sonnet|luna|terra|sol|opus|terra-b|reference|grok|0-7>  (exit 0: prints PNG path; 1: lane not running; 3: not ready yet, retry)");
  process.exit(2);
}
const dir = join(root, "tmp", "lanes", lane);
const fail = message => {
  console.error(`peek: ${message}`);
  process.exit(1);
};
const later = message => {
  console.error(`peek: ${message}; retry in a few seconds`);
  process.exit(3);
};
const readJson = name => {
  try {
    return JSON.parse(readFileSync(join(dir, name), "utf8"));
  } catch {
    return null;
  }
};
const alive = pid => {
  try {
    process.kill(pid, 0);
    return true;
  } catch (error) {
    return error.code === "EPERM";
  }
};

const notRunning = `lane ${arg} is not running a verify; start bin/verify <challenge> --lane ${arg} --start first`;
const status = readJson("status.json");
const before = ["reserving", "reserved", "linting", "building", "resetting", "waiting for join", "viewer pairing"];
if (!status || !alive(status.pid) || ![...before, "running", "judging"].includes(status.phase)) fail(notRunning);
if (status.phase === "judging") fail(`lane ${arg} bot run is over and the verify is judging; read the verdict with bin/verify --wait`);
const attempt = status.attempt_id ? ` (attempt ${status.attempt_id})` : "";
const eye = readJson("eye.json");
const eyeAlive = eye && alive(eye.pid) && eye.state !== "stopped" && Date.now() - eye.updated <= 5000;
if (before.includes(status.phase)) later(`lane ${arg} verify is ${status.phase}${attempt}`);
if (!eyeAlive) later(`lane ${arg} viewer session is not up yet${attempt}`);
if (eye.state !== "connected") later(`lane ${arg} viewer is ${eye.state}${eye.status ? ` (${eye.status})` : ""}`);

const peek = join(dir, "peek");
mkdirSync(peek, { recursive: true });
const stamp = new Date().toISOString().replace(/[-:]/g, "").replace(/\..*/, "");
const id = `peek-${stamp}-${process.pid}`;
const out = join(peek, `${id}.png`);
writeFileSync(join(peek, `${id}.req`), JSON.stringify({ out, fallback: false }));
const deadline = Date.now() + 25000;
while (Date.now() < deadline) {
  if (existsSync(join(peek, `${id}.ok`))) {
    const answer = JSON.parse(readFileSync(join(peek, `${id}.ok`), "utf8"));
    unlinkSync(join(peek, `${id}.ok`));
    console.log(answer.path);
    process.exit(0);
  }
  if (existsSync(join(peek, `${id}.err`))) {
    const answer = JSON.parse(readFileSync(join(peek, `${id}.err`), "utf8"));
    unlinkSync(join(peek, `${id}.err`));
    console.error(`peek: ${answer.error}; retry in a few seconds`);
    process.exit(3);
  }
  await new Promise(done => setTimeout(done, 200));
}
try { unlinkSync(join(peek, `${id}.req`)); } catch {}
console.error("peek: no screenshot within 25s; the viewer may be reconnecting, retry");
process.exit(3);
