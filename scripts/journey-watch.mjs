#!/usr/bin/env node
/**
 * journey-watch — does the click still reach a translated cue?
 *
 * Drives a real Chromium over the stack that is already answering, asserts each hop of the journey
 * and stops at the first broken one with `JOURNEY FAIL hop N (nome): detalhe`. Nothing here starts,
 * stops or builds a stack: the base URL and the series id arrive by environment, and the script has
 * no opinion about who booted it (compose today, Testcontainers when the orchestration moves).
 *
 * Env:
 *   JOURNEY_BASE_URL     origin of the anime-tracker ingress (default http://anime.localhost)
 *   JOURNEY_SERIES_ID    series whose page is opened (default 2)
 *   JOURNEY_EPISODE      optional pin, e.g. S04E01, when the first row is not the one to prove
 *   JOURNEY_HUB_URL      event hub origin for hop 7 (default http://hub:8095, empty disables it)
 *   JOURNEY_EDGE_HOST    host the *.localhost names resolve to inside the container (default nginx)
 *   JOURNEY_EDGE_IP      ingress IP for the firefox resolver (net::ERR at loopback without it)
 *   JOURNEY_PLAYER_HOST  player hostname when it is not `player.<base>` (default derived)
 *   JOURNEY_TIMEOUT_SCALE  multiplies every hop budget (default 1; 2 for a cold stack)
 *   JOURNEY_PAUSE_AFTER  comma-separated hops after which the run parks and waits for a line on
 *                        stdin (the host driver injects a fault there; nothing happens when unset)
 *   JOURNEY_BROWSER      chromium (default) · firefox · chrome. The Playwright chromium build has
 *                        no H.264/AAC, so a stack that serves MP4/HLS without transcoding needs
 *                        firefox (or a chrome channel installed in the image)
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
const pauseAfter = new Set(
  env('JOURNEY_PAUSE_AFTER')
    .split(',')
    .map((value) => Number(value.trim()))
    .filter((value) => Number.isInteger(value) && value > 0),
);
const browserName = env('JOURNEY_BROWSER', 'chromium');
const headful = env('JOURNEY_HEADFUL') === '1';
const shotDir = env('JOURNEY_SHOT_DIR', '/tmp/journey-shots');
const stackDir = env('STACK_DIR');
const allowProd = env('JOURNEY_ALLOW_PROD') === '1';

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
  const engine = playwright[browserName];
  if (!engine) throw new Error(`JOURNEY_BROWSER="${browserName}" não existe no Playwright (use chromium, firefox ou chrome)`);
  const launch = { headless: !headful };
  if (browserName === 'chromium') {
    // hls.js + MSE only gets AVC/AAC on a chrome-codec build; the resolver rule keeps the real
    // ingress hostnames (anime.localhost/player.localhost) without editing /etc/hosts.
    launch.args = ['--autoplay-policy=no-user-gesture-required', '--disable-background-timer-throttling', ...resolverArgs()];
  } else if (browserName === 'chrome') {
    launch.args = ['--autoplay-policy=no-user-gesture-required', ...resolverArgs()];
  } else if (browserName === 'firefox') {
    // Firefox has no --host-resolver-rules. Browsers send every *.localhost to loopback before DNS
    // (measured), so the only hook left is forcing the name resolution to the ingress IP — safe here
    // because the page only talks to the ingress (anime/player.localhost), never to anything else.
    const edgeIp = env('JOURNEY_EDGE_IP');
    if (edgeIp !== '') launch.firefoxUserPrefs = { 'network.dns.forceResolve': edgeIp };
  }
  const browser = await engine.launch(launch);
  const context = { page: null, baseUrl, seriesId, episode, hub: hubUrl, edgeIp: env('JOURNEY_EDGE_IP'), state: {} };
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
