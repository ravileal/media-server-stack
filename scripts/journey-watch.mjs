#!/usr/bin/env node
/**
 * journey-watch — does the click still reach a translated cue?
 *
 * Drives a real browser over the stack that is already answering, asserts each hop of the journey
 * and stops at the first broken one with `JOURNEY FAIL hop N (nome): detalhe`. Nothing here starts,
 * stops or builds a stack: the base URL and the series id arrive by environment, and the script has
 * no opinion about who booted it (compose today, Testcontainers when the orchestration moves).
 *
 * Env:
 *   JOURNEY_BASE_URL     origin of the anime-tracker ingress (default http://anime.localhost)
 *   JOURNEY_SERIES_ID    series whose page is opened (default 2)
 *   JOURNEY_EPISODE      optional pin, e.g. S04E01, when the first row is not the one to prove
 *   JOURNEY_HUB_URL      event hub origin for hop 7 (default http://hub:8095, empty disables it)
 *   JOURNEY_RUN_STARTED_AT  ISO instant this execution booted; hop 7 only accepts a subtitle.status
 *                        at or after it (an older one belongs to a previous run). Without the
 *                        window the hop fails instead of accepting history.
 *   JOURNEY_RUN_ID       the run id, only to name this execution in hop 7's failure
 *   JOURNEY_EDGE_HOST    host the *.localhost names resolve to inside the container (default nginx)
 *   JOURNEY_EDGE_IP      ingress IP for the firefox resolver; empty = the driver resolves
 *                        JOURNEY_EDGE_HOST itself (prefs, never a manual /etc/hosts step)
 *   JOURNEY_PLAYER_HOST  player hostname when it is not `player.<base>` (default derived)
 *   JOURNEY_TIMEOUT_SCALE  multiplies every hop budget (default 1; 2 for a cold stack)
 *   JOURNEY_BROWSER      auto (default) · chromium · firefox · chrome. `auto` measures which engine
 *                        decodes H.264/AAC in THIS environment and uses it: the Playwright chromium
 *                        build ships no proprietary codecs, so a stack that serves MP4/HLS without
 *                        transcoding only plays on firefox. An explicit name skips the choice (and
 *                        fails at hop 4, with the engine's own error, when it cannot decode).
 *   JOURNEY_PAUSE_AFTER  comma-separated hops after which the run parks and waits for a line on
 *                        stdin (the host driver injects a fault there; nothing happens when unset)
 *   JOURNEY_HEADFUL=1    show the browser (needs a display)
 *   JOURNEY_SHOT_DIR     where the failure screenshot goes (default /tmp/journey-shots)
 *   STACK_DIR            the stack the run drives; `/opt/stacks/plex` is refused (prod)
 *   JOURNEY_ALLOW_PROD=1 the explicit override for the prod refusal
 *   PLAYWRIGHT_NODE_MODULES  node_modules that holds the playwright package (container mount)
 *
 * Exit: 0 every hop passed · 1 a hop broke (named on stdout) · 2 refused before touching anything.
 */
import { mkdir, writeFile } from 'node:fs/promises';
import { createRequire } from 'node:module';
import dns from 'node:dns/promises';
import path from 'node:path';

import { hops, HopError } from './journey-lib/hops.mjs';
import { formatFailure, formatHop, formatHubTail, formatPass } from './journey-lib/report.mjs';

const PROD_DIR = '/opt/stacks/plex';

const env = (name, fallback = '') => (process.env[name] ?? fallback).trim();

const baseUrl = env('JOURNEY_BASE_URL', 'http://anime.localhost').replace(/\/+$/, '');
const seriesId = env('JOURNEY_SERIES_ID', '2');
const episode = env('JOURNEY_EPISODE');
const hubUrl = env('JOURNEY_HUB_URL', 'http://hub:8095').replace(/\/+$/, '');
const edgeHost = env('JOURNEY_EDGE_HOST', 'nginx');
const timeoutScale = Number(env('JOURNEY_TIMEOUT_SCALE', '1')) || 1;
const browserName = env('JOURNEY_BROWSER', 'auto').toLowerCase();
const runStartedAt = env('JOURNEY_RUN_STARTED_AT');
const runId = env('JOURNEY_RUN_ID');
const pauseAfter = new Set(
  env('JOURNEY_PAUSE_AFTER')
    .split(',')
    .map((value) => Number(value.trim()))
    .filter((value) => Number.isInteger(value) && value > 0),
);
const headful = env('JOURNEY_HEADFUL') === '1';
const shotDir = env('JOURNEY_SHOT_DIR', '/tmp/journey-shots');
const stackDir = env('STACK_DIR');
const allowProd = env('JOURNEY_ALLOW_PROD') === '1';

/** The codec pair the player's HLS carries when the stack does not transcode it away. */
const CODECS = ['video/mp4; codecs="avc1.42E01E"', 'audio/mp4; codecs="mp4a.40.2"'];

/** Refuses the production stack before a browser exists; the override is one explicit flag. */
function prodGuard() {
  if (stackDir === '' || allowProd) return;
  const resolved = path.resolve(stackDir);
  if (resolved === PROD_DIR || resolved.startsWith(`${PROD_DIR}${path.sep}`)) {
    console.error('JOURNEY FAIL: refusing to drive prod');
    console.error(`  STACK_DIR=${resolved} · use STACK_DIR=<stack de teste> ou JOURNEY_ALLOW_PROD=1`);
    process.exit(2);
  }
}

/** Playwright lives in the image's mounted module dir when this runs in a container. */
function loadPlaywright() {
  const modules = env('PLAYWRIGHT_NODE_MODULES');
  if (modules !== '') return createRequire(`${modules.replace(/\/+$/, '')}/`)('playwright');
  return createRequire(import.meta.url)('playwright');
}

/** Chromium resolves the ingress names itself: the container has no /etc/hosts entry for them. */
function resolverArgs() {
  let host;
  try {
    host = new URL(baseUrl).hostname;
  } catch {
    return [];
  }
  if (!host.endsWith('.localhost') || edgeHost === '') return [];
  const playerHost = env('JOURNEY_PLAYER_HOST', host.replace(/^anime\./, 'player.'));
  const rules = [`MAP ${host} ${edgeHost}`];
  if (playerHost && playerHost !== host) rules.push(`MAP ${playerHost} ${edgeHost}`);
  return [`--host-resolver-rules=${rules.join(',')}`];
}

/**
 * The ingress IP firefox is pinned to.
 *
 * `JOURNEY_EDGE_IP` wins when the caller already knows it; otherwise the driver resolves
 * `JOURNEY_EDGE_HOST` (the compose service name) itself. A *.localhost name inside the run's
 * network has no DNS answer, and reaching the ingress is a driver concern — never an operator
 * editing /etc/hosts before a run.
 */
async function firefoxEdgeIp() {
  const pinned = env('JOURNEY_EDGE_IP');
  if (pinned !== '') return pinned;
  if (edgeHost === '') return '';
  try {
    const { address } = await dns.lookup(edgeHost);
    return address;
  } catch {
    return '';
  }
}

/** Launch options per engine: every name workaround lives here, not in instructions. */
async function launchOptions(name) {
  const launch = { headless: !headful };
  if (name === 'chromium') {
    // hls.js + MSE only gets AVC/AAC on a chrome-codec build; the resolver rule keeps the real
    // ingress hostnames (anime.localhost/player.localhost) without editing /etc/hosts.
    launch.args = ['--autoplay-policy=no-user-gesture-required', '--disable-background-timer-throttling', ...resolverArgs()];
  } else if (name === 'chrome') {
    launch.args = ['--autoplay-policy=no-user-gesture-required', ...resolverArgs()];
  } else if (name === 'firefox') {
    // Firefox has no --host-resolver-rules, and a *.localhost name inside the network resolves to
    // nowhere. `network.dns.forceResolve` pins every lookup to the ingress IP — safe here because
    // the page only talks to the ingress (anime/player.localhost), never to anything else.
    const ip = await firefoxEdgeIp();
    if (ip !== '') launch.firefoxUserPrefs = { 'network.dns.forceResolve': ip };
  }
  return launch;
}

/** Reads what the engine itself says about decoding H.264/AAC (MSE is what hls.js uses). */
const CODEC_PROBE = (types) => {
  const answer = {};
  for (const type of types) {
    const video = document.createElement('video');
    answer[type] = {
      mse: typeof MediaSource !== 'undefined' ? MediaSource.isTypeSupported(type) : null,
      canPlayType: video.canPlayType(type) || '',
    };
  }
  return answer;
};

/** One measurement of an engine's codecs, plus whether the pair is decodable. */
async function codecReport(engine, launch) {
  const browser = await engine.launch(launch);
  try {
    const page = await browser.newPage();
    const answer = await page.evaluate(CODEC_PROBE, CODECS);
    const decodable = CODECS.every((type) => {
      const row = answer[type] || {};
      return row.mse === true || row.canPlayType === 'probably' || row.canPlayType === 'maybe';
    });
    const detail = CODECS.map((type) => {
      const row = answer[type] || {};
      const codec = /codecs="([^"]+)"/.exec(type);
      const label = row.mse === true ? 'mse' : row.canPlayType || 'não';
      return `${codec ? codec[1] : type}=${label}`;
    }).join(' ');
    return { decodable, detail };
  } finally {
    await browser.close().catch(() => {});
  }
}

/**
 * Picks the engine: `auto` measures the codecs of every engine the image ships and takes the first
 * that decodes AVC/AAC; an explicit `JOURNEY_BROWSER` is honoured as given.
 */
async function pickBrowser(playwright) {
  const explicit = browserName !== 'auto';
  const candidates = explicit ? [browserName] : ['chromium', 'firefox'];
  const seen = [];
  for (const name of candidates) {
    const engine = playwright[name];
    if (!engine) {
      if (explicit) {
        throw new Error(`JOURNEY_BROWSER="${browserName}" não existe no Playwright (use auto, chromium, firefox ou chrome)`);
      }
      seen.push(`${name}: ausente da imagem`);
      continue;
    }
    const launch = await launchOptions(name);
    let report;
    try {
      report = await codecReport(engine, launch);
    } catch (error) {
      seen.push(`${name}: não abriu (${String(error.message).split('\n')[0]})`);
      continue;
    }
    seen.push(`${name}: ${report.detail}`);
    if (report.decodable || explicit) {
      const why = explicit ? 'escolhido por JOURNEY_BROWSER' : 'auto: decodifica H.264/AAC';
      const rejected = seen.length > 1 ? ` · descartados ${seen.slice(0, -1).join(' · ')}` : '';
      console.log(`browser: ${name} (${why})${rejected} · ${report.detail}`);
      if (!report.decodable) {
        console.log(`aviso: ${name} não decodifica H.264/AAC — o hop do vídeo (3/4) vai bater nisso, e a falha é do navegador, não da stack`);
      }
      return { name, engine, launch, decodable: report.decodable };
    }
  }
  throw new Error(
    `nenhum navegador da imagem decodifica H.264/AAC (${seen.join(' · ')}) — ` +
      'a stack entrega MP4/HLS e o hop 4 não teria como tocar; escolha JOURNEY_BROWSER ou sirva um codec que o navegador decodifique',
  );
}

/**
 * Parks the run between two hops when the host driver asked for it (`JOURNEY_PAUSE_AFTER`).
 *
 * The fault belongs to whoever booted the stack — this script still starts and stops nothing. It
 * only prints that it is parked and waits for one line on stdin, so the driver can stop a container
 * and resume knowing the fault is in place before the next hop is observed. A stdin without a
 * writer (a bare `compose run` from a terminal) ends the pause instead of hanging the run.
 */
function pauseForInjection(hop) {
  return new Promise((resolve) => {
    console.log(`JOURNEY PAUSED after hop ${hop}`);
    const stdin = process.stdin;
    if (!stdin || typeof stdin.once !== 'function') {
      resolve();
      return;
    }
    const done = () => {
      stdin.removeListener('data', done);
      stdin.removeListener('end', done);
      stdin.removeListener('error', done);
      stdin.pause();
      resolve();
    };
    stdin.once('data', done);
    stdin.once('end', done);
    stdin.once('error', done);
    stdin.resume();
  });
}

/** Runs the hops in order; the first failure ends the run. */
async function runHops(page, list, context) {
  const results = [];
  for (const hop of list) {
    const started = Date.now();
    const budget = () => hop.budgetMs * timeoutScale;
    try {
      const detail = await hop.run({ ...context, budget });
      const result = { hop: hop.n, name: hop.name, ok: true, detail: String(detail || ''), ms: Date.now() - started };
      results.push(result);
      console.log(formatHop(result, list.length));
      if (pauseAfter.has(hop.n)) await pauseForInjection(hop.n);
    } catch (error) {
      if (error instanceof HopError) {
        // expected failure: the message is the whole story
      } else {
        console.error(error?.stack || String(error));
      }
      const detail = error instanceof HopError ? error.message : `erro inesperado: ${error.message}`;
      const result = { hop: hop.n, name: hop.name, ok: false, detail, ms: Date.now() - started };
      results.push(result);
      return { passed: results.filter((r) => r.ok).length, failed: result, results };
    }
  }
  return { passed: results.length, failed: null, results };
}

/** Last deliveries, so a failure shows whether the event side moved at all. */
async function hubTail() {
  if (!hubUrl) return formatHubTail(null, 'JOURNEY_HUB_URL vazio');
  try {
    const response = await fetch(`${hubUrl}/deliveries?limite=8`, { signal: AbortSignal.timeout(5000) });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    return formatHubTail(await response.json(), null);
  } catch (error) {
    return formatHubTail(null, error.message);
  }
}

async function main() {
  prodGuard();

  const playwright = loadPlaywright();
  const { engine, launch, name } = await pickBrowser(playwright);
  const browser = await engine.launch(launch);
  const context = {
    page: null,
    baseUrl,
    seriesId,
    episode,
    hub: hubUrl,
    // neg's hop 3 explains a player that did not open by asking the ingress for the HLS master.
    edgeIp: env('JOURNEY_EDGE_IP'),
    // hop 7's window: only an event at or after this execution's boot can be this run's
    windowStart: runStartedAt,
    runId,
    browser: name,
    state: {},
  };
  let results;
  try {
    context.page = await browser.newPage({ viewport: { width: 1280, height: 800 } });
    results = await runHops(context.page, hops, context);
    if (results.failed !== null) {
      await mkdir(shotDir, { recursive: true }).catch(() => {});
      const shot = path.join(shotDir, `journey-fail-hop-${results.failed.hop}.png`);
      await context.page.screenshot({ path: shot, fullPage: false }).catch(() => {});
      await writeFile(`${shot}.txt`, `${formatFailure(results.failed)}\n`).catch(() => {});
      results.shot = shot;
    }
  } finally {
    await browser.close().catch(() => {});
  }

  if (results.failed === null) {
    console.log(formatPass(results.results));
    return 0;
  }

  console.log(formatFailure(results.failed));
  for (const line of await hubTail()) console.log(line);
  if (results.shot) console.log(`screenshot: ${results.shot}`);
  return 1;
}

const code = await main().catch((error) => {
  console.error(`JOURNEY FAIL: ${error && error.message ? error.message : error}`);
  return 1;
});
process.exit(code);
