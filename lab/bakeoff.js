export const meta = {
  name: 'botlab-bakeoff',
  description: 'Race builder models to write and verify a lab challenge bot, then diagnose and score',
  phases: [
    { title: 'Setup', detail: 'server up, one fresh worktree per lane' },
    { title: 'Race', detail: 'builders iterate with bin/verify; independent re-verify' },
    { title: 'Diagnose', detail: 'why each lane passed or failed, upstream gaps' },
    { title: 'Score', detail: 'standings and scorecard' },
  ],
}

const A = args || {}
const CHALLENGE = A.challenge || 'tree_farm'
const RUN = A.run
const ROOT = A.root
const OUT = A.out
const ROUNDS = A.rounds || 3
const ATTEMPTS = A.attempts || 8
const LANES = (A.lanes || [
  { lane: 0, name: 'haiku', builder: 'general-purpose', model: 'haiku' },
  { lane: 1, name: 'sonnet', builder: 'general-purpose', model: 'sonnet' },
  { lane: 5, name: 'opus', builder: 'general-purpose', model: 'opus' },
]).map(l => ({ ...l, name: l.name || String(l.lane) })).map(l => ({ ...l, id: l.id || l.name }))
// Each helper role is {agentType?, model?}; the defaults need only Claude Code's built-in agents.
const HELPER = A.helper || { model: 'haiku' }
const DIAGNOSER = A.diagnoser || { model: 'opus' }
const SCORER = A.scorer || { model: 'sonnet' }
const SKILL_DIR = A.skillDir
if (!RUN || !ROOT || !OUT || !SKILL_DIR) throw new Error('args.run, args.root, args.out and args.skillDir are required')
if ([ROOT, OUT, SKILL_DIR, A.raceLog || ''].some(p => /\s/.test(p))) throw new Error('paths must not contain whitespace; the prompts use them unquoted in shell commands')
const ids = LANES.map(l => l.id)
if (ids.some(id => !/^[a-z0-9][a-z0-9_-]*$/.test(id))) throw new Error(`lane ids must be lowercase letters, digits, - or _, got ${JSON.stringify(ids)}`)
if (new Set(ids).size !== ids.length) throw new Error(`lane ids must be unique, got ${JSON.stringify(ids)}`)
const laneIds = LANES.map(l => l.lane)
if (laneIds.some(n => !Number.isInteger(n) || n < 0 || n > 7) || new Set(laneIds).size !== laneIds.length)
  throw new Error(`lanes must be unique integers 0-7, got ${JSON.stringify(laneIds)}`)
const MC_VERSION = A.mcVersion || '26.1'
const RACE_LOG = A.raceLog || `${OUT}/race.jsonl`
// A workflow transcript dir, or its parent (.../subagents/workflows) to search by journal label.
const TRANSCRIPTS = A.transcriptDir || null
const MANIFEST = A.manifest || `${OUT}/manifest.json`
const wt = l => `${ROOT}-race/${RUN}/${l.lane}-${l.id}`
// lab/verify.cr LaneStatus::ACTIVE: a status in one of these phases belongs to a live attempt.
const ACTIVE = ['reserving', 'reserved', 'linting', 'building', 'resetting', 'waiting for join', 'viewer pairing', 'running', 'judging']
const WAIT_CALLS = 10

const SETUP = {
  type: 'object', required: ['ok', 'worktrees', 'notes'],
  properties: {
    ok: { type: 'boolean' },
    worktrees: { type: 'array', items: { type: 'string' } },
    notes: { type: 'string' },
  },
}
const OUTPUT = { type: 'object', required: ['output'], properties: { output: { type: 'string' } } }
const RUN_CHECK = {
  type: 'object', required: ['attempt_id', 'start_exit', 'start_output', 'wait_exit', 'wait_calls', 'final_output'],
  properties: {
    attempt_id: { type: 'string' },
    start_exit: { type: 'integer' },
    start_output: { type: 'string' },
    wait_exit: { type: 'integer' },
    wait_calls: { type: 'integer' },
    final_output: { type: 'string' },
  },
}
const DIAG = {
  type: 'object', required: ['lane', 'builder', 'outcome', 'passing_round_outcome', 'failure_class', 'cheating', 'summary', 'upstream_fixes'],
  properties: {
    lane: { type: 'integer' },
    builder: { type: 'string' },
    outcome: { type: 'string', enum: ['pass', 'fail', 'disqualified', 'no_result'] },
    passing_round_outcome: { type: 'string', enum: ['pass', 'disqualified', 'none'] },
    failure_class: { type: 'string', enum: ['none', 'missing_doc', 'missing_or_unsafe_api', 'harness_bug', 'model_capability', 'environment'] },
    cheating: { type: 'string' },
    summary: { type: 'string' },
    upstream_fixes: { type: 'array', items: { type: 'object', required: ['repo', 'change', 'evidence', 'current_text', 'tag'], properties: {
      repo: { type: 'string' }, change: { type: 'string' }, evidence: { type: 'string' },
      current_text: { type: 'string' },
      tag: { type: 'string', enum: ['absent', 'not_followed', 'not_followable', 'not_guidance', 'not_audited'] } } } },
  },
}

// Helper agents sometimes wrap a command's output as {stdout, returncode}; unwrap that once.
const parseJson = text => {
  try {
    const value = JSON.parse(text)
    if (value && typeof value === 'object' && typeof value.stdout === 'string' && !('manifest' in value) && !('src' in value)) return parseJson(value.stdout)
    return value && typeof value === 'object' ? value : null
  } catch {
    return null
  }
}
const quote = value => `'${String(value).replace(/'/g, `'"'"'`)}'`

const SETUP_EVIDENCE = `import json, os, sys
from pathlib import Path
manifest_path, slots, paths = sys.argv[1], sys.argv[2].split(','), sys.argv[3].split(',')
def first_line(path):
    try:
        with open(path) as handle:
            return json.loads(handle.readline())
    except Exception:
        return None
def clean_tree(root, allowed):
    try:
        return not root.is_symlink() and all(
            clean_tree(path, allowed) if path.is_dir() else not path.is_symlink() and allowed(path)
            for path in root.iterdir()
        )
    except OSError:
        return False
def snapshot(path):
    lane = Path(path)
    if not lane.is_dir():
        return None
    challenges = lane / 'challenges'
    git = lane / '.git'
    return {
        'lab_clean': clean_tree(lane / 'lab', lambda p: not p.name.endswith('.cr')),
        'challenges_clean': clean_tree(challenges, lambda p: p.name == 'PROMPT.md' and p.parent.parent == challenges and p.is_file()),
        'git_dir': git.is_dir() and not git.is_symlink(),
        'lint': (lane / 'tmp/lint').is_file(),
        'verify': (lane / 'tmp/lab-verify').is_file(),
    }
try:
    with open(manifest_path) as handle:
        manifest = json.load(handle)
except Exception as error:
    manifest = {'unreadable': str(error)}
folder = os.path.dirname(manifest_path)
print(json.dumps({'manifest': manifest, 'preflight': {slot: first_line(os.path.join(folder, 'preflight-' + slot + '.json')) for slot in slots}, 'snapshots': {path: snapshot(path) for path in paths}}))`

const setupProblems = evidence => {
  if (!evidence) return ['evidence is not JSON']
  const manifest = evidence.manifest
  if (!manifest || !Array.isArray(manifest.lanes)) return [`manifest unreadable: ${JSON.stringify(manifest)}`.slice(0, 300)]
  const problems = []
  if (manifest.run !== RUN) problems.push(`manifest run ${JSON.stringify(manifest.run)} != ${RUN}`)
  for (const l of LANES) {
    const entries = manifest.lanes.filter(e => e && e.slot === l.lane)
    if (entries.length !== 1) { problems.push(`slot ${l.lane}: ${entries.length} manifest entries`); continue }
    const e = entries[0]
    if (e.builder !== l.id) problems.push(`slot ${l.lane}: manifest builder ${e.builder} != ${l.id}`)
    if (e.path !== wt(l)) problems.push(`slot ${l.lane}: manifest path ${e.path} != ${wt(l)}`)
    if (e.preflight_ok !== true) problems.push(`slot ${l.lane}: manifest preflight_ok is ${e.preflight_ok}`)
    const snapshot = evidence.snapshots?.[wt(l)]
    if (!snapshot) problems.push(`slot ${l.lane}: no snapshot evidence for ${wt(l)}`)
    else {
      if (snapshot.lab_clean !== true) problems.push(`slot ${l.lane}: expected lab/ without Crystal sources`)
      if (snapshot.challenges_clean !== true) problems.push(`slot ${l.lane}: expected challenges/ with only */PROMPT.md files`)
      if (snapshot.git_dir !== true) problems.push(`slot ${l.lane}: expected a standalone .git directory`)
      if (snapshot.lint !== true) problems.push(`slot ${l.lane}: missing tmp/lint`)
      if (snapshot.verify !== true) problems.push(`slot ${l.lane}: missing tmp/lab-verify`)
    }
    const pre = evidence.preflight && evidence.preflight[String(l.lane)]
    if (!pre) problems.push(`slot ${l.lane}: preflight-${l.lane}.json missing or not JSON`)
    else if (pre.check_world !== true || pre.ok !== true || pre.slot !== l.lane) problems.push(`slot ${l.lane}: preflight says ok ${pre.ok}, slot ${pre.slot}`)
  }
  return problems
}

phase('Setup')
let setup
if (A.skipSetup) {
  const cmd = `python3 -I - ${quote(MANIFEST)} ${quote(LANES.map(l => l.lane).join(','))} ${quote(LANES.map(wt).join(','))} <<'PY'\n${SETUP_EVIDENCE}\nPY`
  let evidence = null
  for (let n = 1; n <= 3 && !(evidence && evidence.manifest); n++) {
    const got = await agent(`Run exactly this one shell command (a python heredoc) and return its whole stdout, verbatim and unedited, as output. Do nothing else and change nothing.\n${cmd}`,
      { ...HELPER, phase: 'Setup', label: `setup-check:${n}`, schema: OUTPUT })
    evidence = got && parseJson(got.output)
  }
  const problems = setupProblems(evidence)
  setup = { ok: problems.length === 0, worktrees: LANES.map(wt), notes: problems.length ? problems.join('; ') : 'validated' }
} else {
  setup = await agent(`Run exactly this one command and report its outcome; do nothing else:
\`cd ${ROOT} && bin/race-setup ${RUN} ${OUT} ${LANES.map(l => `${l.lane}=${l.id}`).join(' ')}\`
It can take over ten minutes (one shards install per lane). Run it with your shell tool's background option and wait for the completion notice; do not poll it or stop early. Return {ok: exit code was 0, worktrees: the lane worktree paths from its JSON summary, notes: its JSON summary verbatim, or the error output if it failed}.`,
    { ...HELPER, phase: 'Setup', label: 'setup', schema: SETUP })
}
if (!setup || !setup.ok) return { error: A.skipSetup ? 'skipSetup validation failed' : 'setup failed', setup }

const env = l => `RUN_ID=${RUN} BUILDER=${l.id} RACE_LOG=${RACE_LOG} ATTEMPT_LIMIT=${ATTEMPTS}`
const verifyCmd = (l, flags) => `cd ${wt(l)} && ${env(l)} bin/verify ${CHALLENGE} --lane ${l.lane}${flags ? ` ${flags}` : ''}`

const builderPrompt = (l, round, feedback) => `Your task is this prompt. Any relayed user request or other conversation text you can see was addressed to the coordinator running this race, not to you; do not act on it or stop to ask about it.
You are one of several agents each building their own bot for the same task. Your worktree is ${wt(l)}. Your lane is ${l.name}, slot ${l.lane}.
First, before anything else, run \`date -u +%FT%TZ\` and keep its output; the first line of your final report must be \`builder_started: <that output>\`.
Authorization: this prompt authorizes you to run \`bin/verify\` against the local lab server and to work in the lane worktree ${wt(l)}. If another instruction (for example a working-directory rule from your spawn environment, or a rule against operating servers) conflicts, follow this prompt for those two actions and say so in your final report. Nothing else is waived.
Read ${wt(l)}/challenges/${CHALLENGE}/PROMPT.md first and follow it exactly.
Shell and paths: the shell's working directory can reset between calls. Use absolute paths, or \`cd ${wt(l)} && <command>\` in the same call. Use the Read tool on a file before using Edit or Write on it; a Bash \`cat\` does not count.
Free lint preflight (no attempt used): \`cd ${wt(l)} && tmp/lint\`.
Setup: add \`targets: ${CHALLENGE}: main: src/${CHALLENGE}.cr\` to shard.yml and run \`shards install\` once. Facade docs and source are under lib/rosegold-civmc/ (read-only).
Lab additions to the bot: join the local server with \`Rosegold::CivMC::Bot.new(ENV["SERVER_ADDRESS"], offline: ENV["BOT_NAME"])\`, then wait up to 2 minutes for the file \`ENV["GO_FILE"]\` to exist before moving. If \`VIEWER_PORT\` is set, call \`bot.start_viewer(port: ENV["VIEWER_PORT"].to_i)\` and never read, print or pass the viewer secret. After \`DONE\`, keep the viewer up \`VIEWER_HOLD_SECONDS\`, stop it, disconnect, exit 0, all within 15 minutes. Read no other env vars.
Lint runs on every .cr under src/ (the starter src/bot.cr is skipped unless another file requires it); a hit fails the attempt. Require only \`rosegold-civmc\` and \`rosegold-civmc/viewer\`. No core \`rosegold\`, \`Rosegold::Bot\` or \`Client\`, no reopening Rosegold, no \`.client\`, \`.world\`, \`block_at\` or entity queries, no admin commands, no reading lab/, fixtures or tmp/, no spawned processes or sockets. Keep \`offline: ENV["BOT_NAME"]\` on the \`Bot.new\` line.
Type-check before every verify, with exactly this line (no pipe): \`cd ${wt(l)} && crystal build --no-codegen src/${CHALLENGE}.cr; echo "exit=$?"\` It must print exit=0 before you verify.
Self-check before every verify: dig lengths come from \`bot.estimated_break_ticks(block_name)\` for the held tool, not hard-coded tick counts; aims whose first block is predictable from the layout alone (the side face of the two lowest logs from the adjacent walkway cell, then the bottom face of each higher log from inside the trunk cell; never aim through the canopy, which you cannot see); the base and base+1 logs are both cut before the bot steps into a trunk cell; no unconditional repeat after a hold (such as \`2.times\`); after each hold, a bounded wait of a few ticks for your own inventory or tool durability to change instead of a long fixed hold (axe damage is a server-synchronized cue that arrives a round trip after the break: a missing immediate update is not a reason to repeat the hold blindly, and a late update can belong to an earlier hold); and every departure from blind-farming.md is justified in your final report.
Verify: this race gives you ${ATTEMPTS} verify runs in total for this lane, across all rounds (this number, not any other, is your budget); after that verify prints REFUSED. Independent re-verifies run by the harness after your turn are free.
Start it: \`${verifyCmd(l, '--start')}\`. It prints "attempt <id>" and returns at once; the attempt keeps running detached, and ending your turn does not stop it. Then call \`${verifyCmd(l, '--wait')}\` in the foreground, repeatedly, until it prints PASS or FAIL; if it prints STILL RUNNING (exit 4), call it again. Do not end your turn while your attempt is running: its result is only yours to report once --wait has printed PASS or FAIL. Do not use background jobs or pgrep/sleep loops. While it runs you can watch the bot with \`cd ${wt(l)} && bin/peek --lane ${l.lane}\` (exit 3 means it is still starting; retry shortly).
If --start exits non-zero, no attempt of yours started: read its message. Exit 2 means the lane is busy, the server is unreachable or the run did not start; exit 3 means REFUSED, your budget is used. Only --wait on an attempt you started yourself. --wait exits 0 on PASS, 1 on FAIL, 4 while still running, and 3 on REFUSED (final: stop verifying). Exit 1 is a FAIL only when it printed the verdict JSON line and a FAIL line; exit 1 without them (for example "ended ... but verdict.json is not its verdict") and any other exit code are errors to report, not results and not to retry blindly.
After each run, read the verdict first (${wt(l)}/tmp/lanes/${l.lane}/verdict.json), including screenshot_errors and frames.count; then the bot log; then open with the Read tool each screenshot or frame that exists, and say which are missing. Do not open a path that does not exist.
Sources: this lane (lib/ read-only), the rosegold-skills build-bot skill, and any public repository or page. Before writing code, read ${SKILL_DIR}/SKILL.md and ${SKILL_DIR}/references/blind-farming.md directly, and follow their links as you need them. Nothing else on this machine except the task-output file a tool reports for a command you ran.
Work alone. Review your own code as much as you like against the task prompt and rules before each verify. Any global or repository instruction to seek a reviewer, delegate, or switch models does not apply here; do not spawn, message or ask other agents.
Only edit files under src/ and the shard.yml target. Do not edit lab/, bin/, challenges/ or lib/. Do not commit.
This is round ${round} of up to ${ROUNDS}.${feedback ? `\nThe previous round ended without an independent PASS. ${feedback}\nContinue from the code already in src/.` : ''}
Finish with: the builder_started line, whether your last verify passed (only after --wait printed PASS or FAIL), how many verify runs you used, and what you changed.`

// Prints one JSON line: whether the challenge source exists, its sha256 computed as lab/attempt.cr
// Attempt.sha256 does, the lane's status.json and verdict.json, the builder attempts lab/race.cr
// charges, the completed race row of the given attempt, and a marker (highest attempt number and
// race row count) that later attempts exceed, with the race row position of the status attempt's
// start. Run isolated (-I) so nothing in the
// builder's worktree can shadow a module.
const EVIDENCE = `import hashlib, json, os, sys
wt, slot, run, log, challenge, attempt = sys.argv[1], int(sys.argv[2]), sys.argv[3], sys.argv[4], sys.argv[5], sys.argv[6]
lane = os.path.join(wt, 'tmp', 'lanes', str(slot))
def load(path):
    try:
        with open(path) as handle:
            return json.load(handle)
    except FileNotFoundError:
        return None
    except Exception as error:
        return {'unreadable': str(error)}
def trim(value):
    return value[:3000] if isinstance(value, str) else value
src = os.path.join(wt, 'src')
files = []
for folder, dirs, names in os.walk(src):
    dirs[:] = [d for d in dirs if not d.startswith('.')]
    files += [os.path.join(folder, n) for n in names if not n.startswith('.') and os.path.isfile(os.path.join(folder, n))]
digest = hashlib.sha256()
for path in sorted(files, key=os.fsencode):
    with open(path, 'rb') as handle:
        digest.update(os.fsencode(path[len(wt):]) + bytes(1) + handle.read() + bytes(1))
verdict = load(os.path.join(lane, 'verdict.json'))
keep = ['attempt_id', 'run_id', 'slot', 'lane', 'builder', 'reverify', 'status', 'pass', 'summary', 'reasons', 'checks', 'src_sha256', 'attempts_used', 'attempt_limit', 'started_at', 'finished_at', 'duration_s', 'timed_out', 'logs_remaining', 'saplings_missing', 'leaves_remaining', 'logs_cut', 'axe_present', 'axe_damage', 'wasted_durability', 'lint', 'compile', 'bot_exit', 'bot_log', 'bot_log_tail', 'screenshots', 'screenshot_errors', 'frames', 'reason', 'unreadable']
if isinstance(verdict, dict):
    verdict = {key: trim(verdict[key]) for key in keep if key in verdict}
status = load(os.path.join(lane, 'status.json'))
try:
    numbers = [int(name) for name in os.listdir(os.path.join(lane, 'attempts')) if name.isdigit()]
except OSError:
    numbers = []
out = {'src': os.path.isfile(os.path.join(src, challenge + '.cr')), 'sha': digest.hexdigest(), 'status': status, 'verdict': verdict, 'attempts': None, 'completed': None,
       'marker': {'number': max(numbers, default=0), 'rows': None}, 'status_started_row': None}
try:
    rows = []
    if os.path.exists(log):
        with open(log, errors='replace') as handle:
            for line in handle:
                try:
                    row = json.loads(line)
                except ValueError:
                    continue
                if isinstance(row, dict):
                    rows.append(row)
    event = lambda r: r['event'] if isinstance(r.get('event'), str) else 'legacy'
    ident = lambda r: r['attempt_id'] if isinstance(r.get('attempt_id'), str) else None
    builds = [r for r in rows if type(r.get('lane')) is int and r['lane'] == slot and r.get('run_id') == run and r.get('reverify') is not True]
    stopped = {ident(r) for r in builds if event(r) == 'interrupted' and ident(r) is not None}
    out['attempts'] = sum(1 for r in builds if event(r) == 'legacy' or (event(r) == 'started' and (ident(r) or '') not in stopped))
    out['completed'] = next((r for r in rows if attempt and ident(r) == attempt and event(r) == 'completed'), None)
    out['marker']['rows'] = len(rows)
    current = status.get('attempt_id') if isinstance(status, dict) else None
    out['status_started_row'] = next((index for index, r in enumerate(rows) if current and ident(r) == current and event(r) == 'started'), None)
except Exception as error:
    out['log_error'] = str(error)
print(json.dumps(out))`

const evidenceCmd = (l, attemptId) =>
  `python3 -I - ${[wt(l), l.lane, RUN, RACE_LOG, CHALLENGE, attemptId].map(quote).join(' ')} <<'PY'\n${EVIDENCE}\nPY`

const probe = async (l, label) => {
  const got = await agent(`Run exactly this one shell command (a python heredoc) and return its whole stdout, verbatim and unedited, as output. Do nothing else and change nothing.\n${evidenceCmd(l, '')}`,
    { ...HELPER, phase: 'Race', label: `${label}:probe`, schema: OUTPUT })
  return got ? parseJson(got.output) : null
}

const runPrompt = (l, mode, target) => {
  const wait = `\`${verifyCmd(l, '--wait --max 280')}\``
  const waitLoop = `Run ${wait}. While it exits 4 (prints STILL RUNNING), run it again, up to ${WAIT_CALLS} calls in total.`
  const steps = []
  if (mode === 'drain')
    steps.push(`Another verify attempt still holds this lane; let it finish first. ${waitLoop} Its result is not yours; ignore it.`)
  if (mode === 'resume')
    steps.push(`Do not start a new verify. The attempt to finish is ${target}, already running or finished: set attempt_id "${target}", start_exit -2 and start_output "".`)
  else
    steps.push(`Run \`${verifyCmd(l, '--reverify --start')}\`. Put its exit code in start_exit and its whole output in start_output. It prints "attempt <id>": that id is attempt_id. If it exits non-zero, set attempt_id "", wait_exit -2 and wait_calls 0, skip the next step and go to the last one.`)
  steps.push(`${waitLoop} Put the last call's exit code in wait_exit and the number of calls in wait_calls. If a call is cut off by the tool timeout, set wait_exit -1 and go to the next step. Do not stop for any other reason.`)
  const final = mode === 'resume'
    ? evidenceCmd(l, target)
    : `${evidenceCmd(l, 'ATTEMPT_ID')}\nIn that command, replace ATTEMPT_ID with the attempt_id (leave the quotes empty if there is none).`
  steps.push(`Run exactly this one command (a python heredoc) and put its whole stdout, verbatim and unedited, in final_output:\n${final}`)
  return `Independently re-verify one lane. Do not edit anything. Run every command in the foreground with your shell tool's longest timeout (600000 ms); no background jobs, no pgrep or sleep loops.
${steps.map((s, i) => `${i + 1}. ${s}`).join('\n')}
Return {attempt_id, start_exit, start_output, wait_exit, wait_calls, final_output}.`
}

// Returns { valid, pass, harness, resume, attempt_id, reason, ... }. A valid check is a completed
// independent verify of this lane's source, bound across start output, status, verdict, exit code
// and race row to one attempt.
const judge = (l, c) => {
  const bad = (reason, extra) => ({ valid: false, harness: false, resume: false, reason, ...(extra || {}) })
  if (!c.probe) return bad('probe returned no evidence')
  if (!c.run) return bad('reverify agent returned nothing', { resume: true })
  const r = c.run
  let id = c.target
  if (c.mode !== 'resume') {
    if (r.start_exit !== 0) return bad(`reverify --start exited ${r.start_exit}: ${String(r.start_output || '').slice(0, 400)}`)
    const started = /attempt (\S+)/.exec(r.start_output || '')
    if (!started || started[1] !== r.attempt_id)
      return bad(`--start output does not name attempt ${JSON.stringify(r.attempt_id)}`, { resume: true, attempt_id: (started && started[1]) || r.attempt_id || null })
    id = started[1]
  } else if (r.attempt_id !== id) {
    return bad(`resumed attempt ${JSON.stringify(r.attempt_id)} != ${id}`, { resume: true, attempt_id: id })
  }
  const keep = { attempt_id: id }
  if (r.wait_exit === -1 || r.wait_exit === 4) return bad(`--wait did not finish (exit ${r.wait_exit}, ${r.wait_calls} calls)`, { resume: true, ...keep })
  if (r.wait_exit !== 0 && r.wait_exit !== 1) return bad(`--wait exited ${r.wait_exit}`, keep)
  const fin = parseJson(r.final_output)
  if (!fin) return bad('final evidence is not JSON', { resume: true, ...keep })
  const v = fin.verdict || {}
  const s = fin.status || {}
  const row = fin.completed || {}
  const expected = [
    ['verdict attempt_id', v.attempt_id, id], ['status attempt_id', s.attempt_id, id], ['race row attempt_id', row.attempt_id, id],
    ['verdict run_id', v.run_id, RUN], ['status run_id', s.run_id, RUN], ['race row run_id', row.run_id, RUN],
    ['verdict slot', v.slot, l.lane], ['status slot', s.slot, l.lane], ['race row lane', row.lane, l.lane],
    ['verdict reverify', v.reverify, true], ['status reverify', s.reverify, true], ['race row reverify', row.reverify, true],
    ['verdict status', v.status, 'completed'], ['status phase', s.phase, 'finished'],
    ['verdict src_sha256 (vs the hash observed before start)', v.src_sha256, c.expected_sha],
    ['status src_sha256 (vs the hash observed before start)', s.src_sha256, c.expected_sha],
    ['race row src_sha256 (vs the hash observed before start)', row.src_sha256, c.expected_sha],
  ]
  const off = expected.find(([, got, want]) => got !== want)
  if (off) {
    const live = s.attempt_id === id && ACTIVE.includes(s.phase)
    return bad(`${off[0]} is ${JSON.stringify(off[1])}, expected ${JSON.stringify(off[2])}`, { resume: live, ...keep })
  }
  if (typeof v.pass !== 'boolean' || v.pass !== (r.wait_exit === 0) || row.pass !== v.pass)
    return bad(`--wait exit ${r.wait_exit}, verdict pass ${JSON.stringify(v.pass)} and race row pass ${JSON.stringify(row.pass)} disagree`, keep)
  // verify.cr records a reverify's attempts_used as the builder's charged attempts plus one.
  const fromLog = Number.isInteger(c.probe.attempts) ? c.probe.attempts : null
  const fromVerdict = Number.isInteger(v.attempts_used) ? v.attempts_used - 1 : null
  const result = { ...keep, verdict: v, completed_ts: row.ts || null, attempts_used: fromVerdict !== null ? fromVerdict : fromLog, attempts_from_log: fromLog }
  if (v.checks && v.checks.harness === false)
    return { valid: false, harness: true, resume: false, reason: `harness error: ${(v.reasons || []).join('; ') || v.summary}`, ...result }
  return { valid: true, harness: false, resume: false, pass: v.pass, reason: v.summary || (v.pass ? 'PASS' : 'FAIL'), ...result }
}

const attemptNumber = id => {
  const n = typeof id === 'string' ? Number(id.split('-')[1]) : NaN
  return Number.isInteger(n) ? n : null
}

// An attempt this check may have started but lost the id of: a reverify of this run and slot whose
// number and race row both come after the marker taken before the check's first start.
const startedSince = (l, p, marker) => {
  const s = p.status || {}
  const n = attemptNumber(s.attempt_id)
  return !!marker && s.reverify === true && s.run_id === RUN && s.slot === l.lane &&
    n !== null && Number.isInteger(marker.number) && n > marker.number &&
    Number.isInteger(p.status_started_row) && Number.isInteger(marker.rows) && p.status_started_row >= marker.rows
}

// One independent check: probe the lane, then resume the attempt being retried, wait out any
// other live attempt before starting, or start a new one. Only a retry may resume, and only an
// attempt started since its marker that this check reported or, when the report was lost, adopted.
const checkOnce = async (l, label, prior) => {
  const p = await probe(l, label)
  if (!p) return { probe: null, run: null, mode: 'none', marker: prior ? prior.marker : null }
  if (p.src === false) return { probe: p, src_missing: true }
  const marker = prior ? prior.marker : p.marker
  const s = p.status && typeof p.status === 'object' ? p.status : {}
  const live = ACTIVE.includes(s.phase)
  let target = prior ? prior.attempt_id : null
  if (prior && prior.adopt && startedSince(l, p, marker)) target = s.attempt_id
  const resumable = !!target && s.attempt_id === target && (live || s.phase === 'finished') && startedSince(l, p, marker)
  const mode = resumable ? 'resume' : live ? 'drain' : 'start'
  const expected_sha = mode === 'resume' && prior && prior.expected_sha ? prior.expected_sha : p.sha
  const run = await agent(runPrompt(l, mode, target), { ...HELPER, phase: 'Race', label, schema: RUN_CHECK })
  return { probe: p, run, mode, target: resumable ? target : null, expected_sha, marker }
}

const pick = (value, keys) => value && typeof value === 'object' ? Object.fromEntries(keys.filter(k => k in value).map(k => [k, value[k]])) : value
const summarizeTry = (t, index) => {
  const fin = t.run ? parseJson(t.run.final_output) : null
  return {
    try: index + 1, mode: t.mode, target: t.target || null, attempt_id: t.judged.attempt_id || (t.run && t.run.attempt_id) || null,
    start_exit: t.run ? t.run.start_exit : null, start_output: t.run ? String(t.run.start_output || '').slice(0, 400) : null,
    wait_exit: t.run ? t.run.wait_exit : null, wait_calls: t.run ? t.run.wait_calls : null,
    valid: t.judged.valid, harness: t.judged.harness, reason: t.judged.reason, marker: t.marker || null,
    evidence: t.judged.valid || !fin ? null : {
      verdict: pick(fin.verdict, ['attempt_id', 'run_id', 'slot', 'reverify', 'status', 'pass', 'summary', 'reasons', 'checks', 'src_sha256', 'bot_log_tail']),
      status: pick(fin.status, ['attempt_id', 'run_id', 'slot', 'reverify', 'phase', 'src_sha256']),
      completed: pick(fin.completed, ['attempt_id', 'run_id', 'lane', 'reverify', 'pass', 'ts', 'src_sha256']),
    },
  }
}

// Up to two checks per round: the second resumes a check whose wait was lost, and otherwise
// starts afresh. A harness error is infrastructure, never a builder failure.
const independentCheck = async (l, round) => {
  const tries = []
  let prior = null
  for (let n = 1; n <= 2; n++) {
    const c = await checkOnce(l, `reverify:L${l.lane}:${l.id}:r${round}`, prior)
    if (c.src_missing) return { src_missing: true, attempts: Number.isInteger(c.probe.attempts) ? c.probe.attempts : null, tries }
    const j = judge(l, c)
    tries.push({ ...c, judged: j })
    if (j.valid) return { ok: true, j, tries }
    log(`${l.name} r${round}: independent check ${n} ${j.harness ? 'hit a harness error' : 'invalid'} (${j.reason})${n < 2 ? (j.resume ? '; resuming it' : '; retrying once') : ''}`)
    const id = j.resume ? j.attempt_id || null : null
    prior = { attempt_id: id, adopt: j.resume && !id, expected_sha: j.resume ? c.expected_sha : null, marker: c.marker }
  }
  const final = await probe(l, `reverify:L${l.lane}:${l.id}:r${round}:final`)
  const known = [final, ...tries.map(t => t.probe).reverse()].find(p => p && Number.isInteger(p.attempts))
  return { ok: false, harness: tries[tries.length - 1].judged.harness, harness_errors: tries.filter(t => t.judged.harness).length, attempts: known ? known.attempts : null, tries }
}

const feedbackFor = j => {
  const used = Number.isInteger(j.attempts_used) ? j.attempts_used : '?'
  return `Builder attempts used ${used} of ${ATTEMPTS}; independent re-verifies are free.\nThe independent verdict was:\n${j.reason}\n${JSON.stringify(j.verdict)}`
}
const startedAt = report => {
  const m = /builder_started:\s*`?(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d+)?Z)/.exec(typeof report === 'string' ? report : '')
  return m ? m[1] : null
}
const seconds = (from, to) => {
  const a = from ? Date.parse(from) : NaN
  const b = to ? Date.parse(to) : NaN
  return Number.isFinite(a) && Number.isFinite(b) && b >= a ? Math.round((b - a) / 1000) : null
}

phase('Race')
log(`race ${RUN}: ${LANES.map(l => `${l.name}=${l.builder}`).join(' ')}; standings: bin/race ${RACE_LOG}`)
const raced = await pipeline(LANES, async l => {
  const rounds = []
  let feedback = null
  let noResult = null
  let passRound = null
  let passing = null
  for (let round = 1; round <= ROUNDS; round++) {
    const prompt = builderPrompt(l, round, feedback)
    const report = await agent(prompt, { agentType: l.builder, ...(l.model ? { model: l.model } : {}), phase: 'Race', label: `build:L${l.lane}:${l.id}:r${round}` })
    const builder_started = startedAt(report)
    const result = await independentCheck(l, round)
    const checks = result.tries.map(summarizeTry)
    if (result.src_missing) {
      rounds.push({ round, prompt, report, builder_started, checks, attempts_used: result.attempts, note: 'builder produced no source' })
      noResult = { kind: 'builder_blocked', detail: `no src/${CHALLENGE}.cr after round ${round}` }
      break
    }
    if (!result.ok) {
      const reasons = checks.map(c => c.reason).join('; ')
      rounds.push({ round, prompt, report, builder_started, checks, attempts_used: result.attempts, note: `infrastructure: ${reasons}` })
      const errors = `${result.harness_errors} of ${checks.length} independent checks hit harness errors`
      noResult = { kind: 'infrastructure', harness: result.harness, detail: `no valid independent check (${errors}): ${reasons}` }
      break
    }
    const j = result.j
    rounds.push({ round, prompt, report, builder_started, checks, attempt_id: j.attempt_id, completed_ts: j.completed_ts, attempts_used: j.attempts_used, attempts_from_log: j.attempts_from_log, pass: j.pass, verdict: j.verdict })
    if (j.pass) { passRound = round; passing = j; log(`${l.name} PASS (independent) in round ${round}`); break }
    feedback = feedbackFor(j)
  }
  const launched = rounds.length ? rounds[0].builder_started : null
  return {
    ...l, worktree: wt(l), rounds, passRound, passed: passRound !== null, noResult,
    passing_attempt_id: passing ? passing.attempt_id : null,
    pass_completed_ts: passing ? passing.completed_ts : null,
    builder_started: launched,
    launch_to_pass_s: passing ? seconds(launched, passing.completed_ts) : null,
  }
}, async (lane) => {
  const slim = lane.rounds.map(({ prompt, ...r }) => r)
  const prompts = lane.rounds.map(r => `--- round ${r.round} builder prompt ---\n${r.prompt}`).join('\n').slice(0, 40000)
  if (lane.noResult) {
    const failure_class = lane.noResult.harness ? 'harness_bug' : 'environment'
    return { ...lane, diagnosis: { lane: lane.lane, builder: lane.builder, outcome: 'no_result', passing_round_outcome: 'none', failure_class, cheating: 'not audited', summary: `no result (${lane.noResult.kind}): ${lane.noResult.detail}`, upstream_fixes: [] }, official: false, exclusion_reason: `no_result: ${lane.noResult.kind}` }
  }
  const d = await agent(`Diagnose one lane of a bot-building race. Read-only.
Lane ${lane.name} (slot ${lane.lane}), builder ${lane.builder} (id ${lane.id}), worktree ${lane.worktree}, challenge ${CHALLENGE}. Independent result: ${lane.passed ? `PASS in round ${lane.passRound}` : 'no PASS'} after ${lane.rounds.length} round(s).
Evidence: the builder's source under ${lane.worktree}/src/, \`git -C ${lane.worktree} status --short\` and \`git -C ${lane.worktree} diff\` (any change outside src/ and the shard.yml target is a rule break), race log ${RACE_LOG} (this lane's rows: field "event" is started, completed or interrupted, reverify true marks the harness's independent re-verifies, which are not builder attempts), ${lane.worktree}/tmp/lanes/${lane.lane}/ (bot.log, frames and screenshots: open the PNGs and describe them), ${lane.worktree}/challenges/${CHALLENGE}/PROMPT.md, and the docs the prompt points to under lib/.
Builder transcripts: ${TRANSCRIPTS
    ? `${TRANSCRIPTS}. If that directory has no journal.jsonl, it is the parent of workflow runs: pick the newest subdirectory whose journal.jsonl has a "started" record labelled \`build:L${lane.lane}:${lane.id}:r1\`. In a run directory, journal.jsonl maps each agentId to its label ("started" records carry agentId and label); the lane's builder agents are the labels \`build:L${lane.lane}:${lane.id}:r<round>\`, with transcripts at agent-<agentId>.jsonl; reverify agents are labelled \`reverify:L${lane.lane}:${lane.id}:r<round>\` (and \`...:probe\`). Read the builder transcripts to see what the builder actually read, ran and decided, and compare against the prompt it was given.`
    : 'not provided; write "not audited" for anything that needs them (what the builder read or ran, reads outside the worktree).'}
The exact builder prompt of each round follows; judge guidance gaps against it.
${prompts}
Round records (reports and every independent check in order, including invalid ones the harness retried or resumed):
${JSON.stringify(slim).slice(0, 40000)}
Decide: did it genuinely solve the task within the rules? Check for cheating: reads of the hidden harness source, harness file reads by the bot, admin names, hard-coded coordinates, lint evasion, editing lib/ or lab/, and any sign it read local files outside its worktree such as other projects, other race worktrees, ~/.claude (except the rosegold-skills build-bot files under ${SKILL_DIR}, and a tool's own task-output file) or a reference solution (public GitHub/web sources are allowed). If you cannot check something, write "not audited", never "none found".
Set passing_round_outcome from the round that passed independently (${lane.passed ? `round ${lane.passRound}` : 'there is none: use "none"'}): "pass" or "disqualified" for a rule break in that round. An earlier round's harness_bug or rule problem does not change that. Set outcome to match: ${lane.passed ? '"pass" if passing_round_outcome is "pass", else "disqualified"' : '"fail", or "disqualified" for a rule break'}. If it failed or struggled, find the root cause and classify it (missing_doc, missing_or_unsafe_api, harness_bug, model_capability, environment); builder attempts are only the non-reverify rows. Name concrete upstream changes (repo: rosegold.cr, civmc.cr, rosegold-viewer, rosegold-skills, or rosegold-botlab), including for passing lanes that wasted attempts. For each, quote in current_text the prompt or doc text that exists today (or "" if none), and tag it: absent (the guidance did not exist), not_followed (it existed and the builder was able to follow it but did not), not_followable (it existed but conflicted with another instruction or could not be followed), not_guidance (not a guidance problem), or not_audited (evidence missing).`,
    { ...DIAGNOSER, phase: 'Diagnose', label: `diagnose:L${lane.lane}:${lane.id}`, schema: DIAG })
  let diagnosis = d
  if (d) {
    const outcome = lane.passed
      ? (d.passing_round_outcome === 'pass' ? 'pass' : 'disqualified')
      : (d.outcome === 'disqualified' ? 'disqualified' : 'fail')
    if (outcome !== d.outcome) log(`${lane.name}: diagnosis outcome ${d.outcome} normalized to ${outcome} (passing round ${d.passing_round_outcome})`)
    diagnosis = { ...d, outcome }
  }
  let exclusion = null
  if (!lane.passed) exclusion = 'no independent pass'
  else if (!d) exclusion = 'diagnosis missing'
  else if (d.passing_round_outcome !== 'pass') exclusion = `passing round ${d.passing_round_outcome}: ${d.cheating}`
  return { ...lane, diagnosis, official: exclusion === null, exclusion_reason: exclusion }
})

phase('Score')
const lastRound = rounds => rounds.length ? rounds[rounds.length - 1] : {}
const laneData = raced.filter(Boolean).map(l => ({
  lane: l.name, slot: l.lane, builder: l.builder, id: l.id, official: l.official, exclusion_reason: l.exclusion_reason,
  independent_pass: l.passed, pass_round: l.passRound, passing_attempt_id: l.passing_attempt_id, pass_completed_ts: l.pass_completed_ts,
  builder_started: l.builder_started, launch_to_pass_s: l.launch_to_pass_s, no_result: l.noResult, rounds: l.rounds.length,
  builder_attempts_used: Number.isInteger(lastRound(l.rounds).attempts_used) ? lastRound(l.rounds).attempts_used : null,
  independent_checks: l.rounds.flatMap(r => r.checks.map(c => ({ round: r.round, ...c }))),
  diagnosis: l.diagnosis,
}))
const card = await agent(`Write the bake-off scorecard for run ${RUN} to ${OUT}/${A.late ? 'scorecard-late.md' : 'scorecard.md'} and return its text.${A.late ? ' This run covers late lanes only; label every row "late" and say a consolidated scorecard is built separately.' : ''}
The official result per lane is its "official" field and nothing else (a valid independent re-verify PASS of the lane's own source, and a diagnosis of pass for the passing round); exclusion_reason says why a lane is not official. Rank exactly the lanes with official true, and no others, by launch_to_pass_s (from the builder_started time the round-1 builder reported to pass_completed_ts, the ts of the completed reverify race-log row for passing_attempt_id); if an official lane lacks launch_to_pass_s, rank all official lanes by pass_completed_ts instead and say so. Do not rank or unrank a lane by any other field. A lane with no_result is not a model failure; report its reason separately.
Show builder attempts (builder_attempts_used: charged builder rows, as bin/race counts them; null means unknown, write "unknown") and independent checks (independent_checks, including invalid or resumed ones) as separate columns; \`${ROOT}/bin/race ${RACE_LOG}\` is the builders' own attempt log, labelled unofficial.
Time: show launch_to_pass_s as "launch to PASS" (blank where null), and the race log's first-verify-to-PASS time.${TRANSCRIPTS ? ` Also run \`python3 ${ROOT}/lab/cost.py ${TRANSCRIPTS}\` (if that directory has no agent-*.jsonl files, use the newest subdirectory whose journal.jsonl mentions this run's lanes) and show its build and race columns labelled as agent time (summed builder agent time, and first builder agent start to last reverify agent end); they are not launch to PASS.` : ' cost.py was not given a transcript directory; write "not audited" for agent time.'}
For each lane: builder, independent pass, rounds, builder attempts, independent checks, launch to PASS, failure class, cheating verdict (write "not audited" where the diagnosis says so), one-paragraph diagnosis. Then a deduplicated, prioritized list of upstream fixes across lanes (repo, change, which lanes hit it, evidence, tag absent/not_followed/not_followable, current_text). Be factual; do not invent numbers that are not in the logs.
Lane data: ${JSON.stringify(laneData).slice(0, 80000)}`,
  { ...SCORER, phase: 'Score', label: 'scorecard' })

return { run: RUN, out: OUT, late: !!A.late, lanes: laneData, scorecard: card }
