/**
 * run.mjs — the browser run, spawned once and read line by line.
 *
 * `journey-watch.mjs` never starts or stops a stack: it drives a browser against whatever is
 * answering. This module is the host side of that contract — it assembles the `compose run` of the
 * `journey` profile, forwards the hop lines as they arrive, and turns them back into the results a
 * driver asserts on (exit code, the hop that broke, the transcript).
 *
 * Two options exist for the negative cases and are inert when unused:
 *   - `pauseAfter` is handed to the watcher as `JOURNEY_PAUSE_AFTER`; after that hop passes the
 *     watcher prints `JOURNEY PAUSED after hop N` and waits for a line on stdin. The host driver
 *     injects the fault (stop a container) and writes `go`, so the fault lands between two hops
 *     instead of before the page existed.
 *   - `-T` on `compose run`: without it Docker refuses a non-TTY stdin, which is the channel the
 *     pause handshake uses. It changes nothing else — the browser is headless either way.
 */
import { spawn } from 'node:child_process';

/** `HOP 3/7 player-abre ....... ok 467ms · player montado · …` */
const HOP_LINE = /^HOP (\d+)\/(\d+) (\S+) \.+ (ok|FAIL) (\d+)ms(?: · (.*))?$/;
const PAUSE_LINE = /^JOURNEY PAUSED after hop (\d+)$/;
const FAIL_LINE = /^JOURNEY FAIL hop (\d+) \((.+?)\): (.*)$/;
const PASS_LINE = /^JOURNEY PASS /;

/** The compose `run` of the browser service, with the profile and the flags it needs. */
export function browserArgs(stack) {
  return [
    'compose',
    ...stack.composeArgs,
    '--profile',
    'journey',
    'run',
    '--rm',
    '--no-deps',
    '-T',
    'journey',
  ];
}

/** Environment of the browser: the stack's own values plus what the watcher reads. */
export function browserEnv(stack, { seriesId, episode = '', pauseAfter = [], extra = {} } = {}) {
  return {
    ...process.env,
    // Compose interpolates the whole file set even for `run`: without the run's own values the
    // base services render `:/animes` and compose refuses to start anything.
    ...stack.environment,
    // Inside the network the ingress names are the real ones; the launch hook maps them.
    JOURNEY_BASE_URL: stack.ingressUrl,
    JOURNEY_SERIES_ID: String(seriesId),
    JOURNEY_EPISODE: episode ? String(episode) : '',
    JOURNEY_HUB_URL: 'http://hub:8095',
    JOURNEY_EDGE_HOST: 'nginx',
    JOURNEY_EDGE_IP: stack.edgeIp,
    // `auto` measures H.264/AAC on the engines the image ships and uses the one that can decode;
    // CI pins the measured engine in the workflow.
    JOURNEY_BROWSER: process.env.JOURNEY_BROWSER || 'auto',
    // A cold stack pays the first transcode; the scale only widens per-hop budgets.
    JOURNEY_TIMEOUT_SCALE: process.env.JOURNEY_TIMEOUT_SCALE || '2',
    // The stack this browser drives is the run's copy, never prod: the guard agrees.
    STACK_DIR: '/work',
    PLAYWRIGHT_NODE_MODULES: '/modules/node_modules',
    JOURNEY_PAUSE_AFTER: pauseAfter.join(','),
    ...extra,
  };
}

/**
 * Runs the watcher and returns what it proved.
 *
 * `onPause(hop)` is awaited while the watcher is parked; the handshake line (`go\n`) is only sent
 * after it resolves, so a fault injected there is in place before the next hop starts.
 */
export function runBrowser({ stack, seriesId, episode = '', pauseAfter = [], onPause = null, extraEnv = {} }) {
  const env = browserEnv(stack, { seriesId, episode, pauseAfter, extra: extraEnv });
  return new Promise((resolve) => {
    const child = spawn('docker', browserArgs(stack), { env, stdio: ['pipe', 'pipe', 'pipe'] });
    const hops = [];
    let failure = null;
    let pass = false;
    let pausedAt = null;
    let buffered = '';
    const transcript = [];
    // Lines are handled strictly in order: a pause must finish before the resume is written, or the
    // next hop line would overtake the injection.
    let chain = Promise.resolve();

    const handle = async (line) => {
      transcript.push(line);
      const hop = HOP_LINE.exec(line);
      if (hop) {
        hops.push({
          hop: Number(hop[1]),
          total: Number(hop[2]),
          name: hop[3],
          ok: hop[4] === 'ok',
          ms: Number(hop[5]),
          detail: hop[6] || '',
        });
        return;
      }
      const paused = PAUSE_LINE.exec(line);
      if (paused) {
        const n = Number(paused[1]);
        pausedAt = n;
        if (typeof onPause === 'function') {
          try {
            await onPause(n);
          } catch (error) {
            failure = { hop: n, name: 'injection', detail: `a injeção do caso falhou: ${error.message}`, injected: true };
            child.kill('SIGKILL');
            return;
          }
        }
        child.stdin.write('go\n');
        return;
      }
      const broke = FAIL_LINE.exec(line);
      if (broke) {
        failure = failure && failure.injected
          ? failure
          : { hop: Number(broke[1]), name: broke[2], detail: broke[3] };
        return;
      }
      if (PASS_LINE.test(line)) pass = true;
    };

    child.stdout.setEncoding('utf8');
    child.stdout.on('data', (chunk) => {
      // The operator reads the same lines the driver records; nothing is reformatted.
      process.stdout.write(chunk);
      buffered += chunk;
      const lines = buffered.split('\n');
      buffered = lines.pop();
      for (const line of lines) chain = chain.then(() => handle(line));
    });
    child.stderr.setEncoding('utf8');
    child.stderr.on('data', (chunk) => process.stderr.write(chunk));
    // A closed stdin is not an error: the watcher's pause falls through on its own when the driver
    // has no channel (a bare `compose run` from a terminal that closed).
    child.stdin.on('error', () => {});

    child.on('error', (error) => {
      chain.then(() => resolve({ code: 1, hops, failure: failure || { hop: 0, name: 'spawn', detail: error.message }, pass: false, pausedAt, transcript }));
    });
    child.on('close', (code) => {
      chain = chain.then(() => {
        if (buffered.trim() !== '') return handle(buffered);
        return null;
      });
      chain.then(() => resolve({ code: code === null ? 1 : code, hops, failure, pass, pausedAt, transcript }));
    });
  });
}
