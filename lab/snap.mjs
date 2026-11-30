import { chromium } from "playwright";
import { copyFileSync, existsSync, mkdirSync, readdirSync, readFileSync, renameSync, statSync, unlinkSync, writeFileSync } from "node:fs";
import { join } from "node:path";

const secret = process.env.SNAP_SECRET;
const launchArgs = ["--use-angle=swiftshader", "--enable-unsafe-swiftshader", "--ignore-gpu-blocklist"];
const sleep = ms => new Promise(done => setTimeout(done, ms));
const statusOf = page => page.textContent("#feed-status", { timeout: 1000 }).catch(() => null);

async function pair(page, url, timeout) {
  await page.goto(url, { waitUntil: "load", timeout: 15000 });
  const webgl2 = await page.evaluate(() => !!document.createElement("canvas").getContext("webgl2"));
  if (!webgl2) throw new Error("WebGL2 unavailable in headless Chromium");
  await page.fill("#secret", secret);
  await page.click("#connect");
  await page.waitForFunction(
    () => document.querySelector("#feed-status")?.textContent === "Connected"
      && document.querySelector("#renderer-status")?.hidden,
    null,
    { timeout },
  ).catch(async error => {
    throw new Error(`viewer not ready (feed-status: ${await statusOf(page) ?? "?"}): ${error.message.split("\n")[0]}`);
  });
}

async function oneShot([url, out, settleArg]) {
  const browser = await chromium.launch({ args: launchArgs });
  try {
    const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
    await pair(page, url, 20000);
    await page.waitForTimeout(Number(settleArg ?? 4000));
    await page.screenshot({ path: out });
    console.log(JSON.stringify({ ok: true, out }));
  } catch (error) {
    console.log(JSON.stringify({ ok: false, error: String(error.message ?? error) }));
    process.exitCode = 1;
  } finally {
    await browser.close();
  }
}

async function session([dir, url, framesArg]) {
  const frameEvery = Number(framesArg ?? 10) * 1000;
  const framesDir = join(dir, "frames");
  const peekDir = join(dir, "peek");
  const livePath = join(dir, "live.jpg");
  mkdirSync(framesDir, { recursive: true });
  mkdirSync(peekDir, { recursive: true });
  const note = message => console.log(`${new Date().toISOString()} ${message}`);
  const eye = { state: "starting", status: null, frames: 0, error: null, liveAt: null };
  let ready = false;
  let stopping = false;
  const heartbeat = () => {
    const path = join(dir, "eye.json");
    writeFileSync(`${path}.tmp`, JSON.stringify({ pid: process.pid, url, ...eye, ready, updated: Date.now() }));
    renameSync(`${path}.tmp`, path);
  };
  const setState = state => {
    if (eye.state !== state) note(`state: ${state}`);
    eye.state = state;
    heartbeat();
  };
  heartbeat();
  const beat = setInterval(heartbeat, 500);
  process.on("SIGTERM", () => { stopping = true; });
  process.on("SIGINT", () => { stopping = true; });

  const browser = await chromium.launch({ args: launchArgs });
  const page = await browser.newPage({ viewport: { width: 1280, height: 720 } });
  const shot = async (path, options = {}) => {
    const type = path.endsWith(".jpg") ? "jpeg" : "png";
    const tmp = path.replace(/\.(\w+)$/, ".partial.$1");
    await page.screenshot({ path: tmp, type, ...options });
    renameSync(tmp, path);
  };

  let serving = false;
  const serve = async () => {
    if (serving) return;
    serving = true;
    try {
      for (const name of readdirSync(peekDir).filter(name => name.endsWith(".req"))) {
        const request = join(peekDir, name);
        const id = name.slice(0, -4);
        let spec;
        try {
          spec = JSON.parse(readFileSync(request, "utf8"));
        } catch {
          spec = { out: readFileSync(request, "utf8").trim(), fallback: false };
        }
        const age = Date.now() - statSync(request).mtimeMs;
        const answer = (suffix, body) => {
          writeFileSync(join(peekDir, `${id}.${suffix}`), JSON.stringify(body));
          unlinkSync(request);
        };
        if (ready) {
          await shot(spec.out);
          answer("ok", { path: spec.out });
        } else if (spec.fallback && age > 3000 && eye.liveAt && existsSync(livePath)) {
          const out = spec.out.replace(/\.\w+$/, ".jpg");
          copyFileSync(livePath, out);
          answer("ok", { path: out, stale_s: Math.round((Date.now() - eye.liveAt) / 100) / 10, reason: `viewer ${eye.state}` });
        } else if (age > 20000) {
          answer("err", { error: `viewer ${eye.state} (feed-status: ${eye.status ?? "?"}${eye.error ? `; ${eye.error}` : ""})` });
        }
      }
    } catch (error) {
      eye.error = String(error.message ?? error).split("\n")[0];
    } finally {
      serving = false;
    }
  };
  const requests = setInterval(serve, 250);

  let paired = false;
  let lastPair = 0;
  let badSince = null;
  let readyAt = null;
  let lastFrame = 0;
  let lastLive = 0;
  let lastStatus;
  while (!stopping) {
    eye.status = paired ? await statusOf(page) : null;
    if (eye.status !== lastStatus) {
      note(`feed-status: ${eye.status ?? "(not paired)"}`);
      lastStatus = eye.status;
    }
    const connected = eye.status === "Connected";
    if (connected) badSince = null;
    else {
      badSince ??= Date.now();
      readyAt = null;
      ready = false;
      if (paired) setState("reconnecting");
    }
    if (!paired || (!connected && Date.now() - badSince > 3000 && Date.now() - lastPair > 5000)) {
      lastPair = Date.now();
      setState("pairing");
      try {
        note(`pairing with ${url}`);
        await pair(page, url, 20000);
        paired = true;
        eye.status = "Connected";
        eye.error = null;
        badSince = null;
        note("paired");
      } catch (error) {
        eye.error = String(error.message ?? error).split("\n")[0];
        note(`pairing failed: ${eye.error}`);
        setState(paired ? "reconnecting" : "starting");
      }
    }
    if (eye.status === "Connected") {
      readyAt ??= Date.now() + 3000;
      if (Date.now() >= readyAt && !ready) {
        ready = true;
        setState("connected");
      }
    }
    try {
      if (ready && Date.now() - lastLive >= 250) {
        await shot(livePath, { quality: 60 });
        lastLive = Date.now();
        eye.liveAt = lastLive;
      }
      if (ready && frameEvery > 0 && Date.now() - lastFrame >= frameEvery) {
        lastFrame = Date.now();
        await shot(join(framesDir, `${String(eye.frames + 1).padStart(3, "0")}.png`));
        eye.frames += 1;
      }
    } catch (error) {
      eye.error = String(error.message ?? error).split("\n")[0];
    }
    await sleep(250);
  }
  clearInterval(requests);
  ready = false;
  await browser.close().catch(() => {});
  if (existsSync(livePath)) unlinkSync(livePath);
  clearInterval(beat);
  setState("stopped");
}

const args = process.argv.slice(2);
if (!secret || (args[0] === "--session" ? args.length < 3 : args.length < 2)) {
  console.error("usage: SNAP_SECRET=<secret> node lab/snap.mjs <viewer-url> <out.png> [settle-ms]");
  console.error("       SNAP_SECRET=<secret> node lab/snap.mjs --session <lane-dir> <viewer-url> [frame-seconds]");
  process.exit(2);
}
if (args[0] === "--session") await session(args.slice(1));
else await oneShot(args);
