#!/usr/bin/env node
/**
 * journey-run — one isolated stack, the seven hops, and nothing left behind.
 *
 * `fresh` (default) boots a stack of its own under `/tmp/journey-<id>`, asserts the tracker starts
 * empty, seeds the one fixture the click needs, drives `scripts/journey-watch.mjs` inside the
 * Playwright container and drops the whole environment (containers, volumes, directory). `--keep`
 * boots the same way but leaves the stack standing, and `--reuse` is the local loop over it: it
 * resolves the stack, seeds nothing and stops nothing — state is preserved on purpose.
 *
 * The driver keeps its contract: it receives `JOURNEY_BASE_URL`, `JOURNEY_SERIES_ID`,
 * `JOURNEY_HUB_URL` and `STACK_DIR` by environment and does not know who booted the stack.
 *
 * Usage:
 *   node scripts/journey-run.mjs            # fresh: isolated, torn down at the end
 *   node scripts/journey-run.mjs --keep     # fresh, but leave the stack up for --reuse
 *   node scripts/journey-run.mjs --reuse    # fast loop over the stack --keep left up
 *   node scripts/journey-run.mjs --down     # drop that stack (containers + volumes + directory)
 *
 * Exit: 0 every hop passed · 1 a hop or the environment broke · 2 refused/invalid (prod or missing
 * prerequisites), before touching anything.
 */
import { appendFile, mkdir, readFile } from 'node:fs/promises';
import { spawn } from 'node:child_process';
import path from 'node:path';

import { ProdRefusalError, dropStack, saveState, startStack } from './journey-lib/env.mjs';
import { publishImported, readCounts, seedFixture, waitForSubtitleStatus } from './journey-lib/fixture.mjs';

const args = new Set(process.argv.slice(2));
const reuse = args.has('--reuse');
const keep = args.has('--keep');
const tmpRoot = (process.env.JOURNEY_TMP || '/tmp').replace(/\/+$/, '');
const journal = path.join(tmpRoot, 'journey-runs.jsonl');

const seconds = (ms) => `${(ms / 1000).toFixed(1)}s`;
const say = (line = '') => console.log(line);

/** Runs the browser inside the stack's own network: compose owns the recipe, the driver owns hops. */
function runHops({ stack, seriesId }) {
  return new Promise((resolve) => {
    const child = spawn(
      'docker',
      ['compose', ...stack.composeArgs, '--profile', 'journey', 'run', '--rm', '--no-deps', 'journey'],
      {
        env: {
          ...process.env,
          // Compose interpolates the whole file set even for `run`: without the run's own values the
          // base services render `:/animes` and compose refuses to start anything.
          ...stack.environment,
          // Inside the network the ingress names are the real ones; the launch hook maps them.
          JOURNEY_BASE_URL: stack.ingressUrl,
          JOURNEY_SERIES_ID: String(seriesId),
          JOURNEY_HUB_URL: 'http://hub:8095',
          JOURNEY_EDGE_HOST: 'nginx',
          JOURNEY_EDGE_IP: stack.edgeIp,
          JOURNEY_BROWSER: process.env.JOURNEY_BROWSER || 'firefox',
          // A cold stack pays the first transcode; the scale only widens per-hop budgets.
          JOURNEY_TIMEOUT_SCALE: process.env.JOURNEY_TIMEOUT_SCALE || '2',
          // The stack this browser drives is the run's copy, never prod: the guard agrees.
          STACK_DIR: '/work',
          PLAYWRIGHT_NODE_MODULES: '/modules/node_modules',
        },
        stdio: 'inherit',
      },
    );
    child.on('exit', (code) => resolve(code === null ? 1 : code));
    child.on('error', () => resolve(1));
  });
}

/** Records the run so the next one can show what it did NOT inherit. */
async function writeJournal(record) {
  await mkdir(path.dirname(journal), { recursive: true });
  await appendFile(journal, `${JSON.stringify(record)}\n`);
}

/** The last run that finished, read from the journal — the state this run must not have inherited. */
async function readJournalLast() {
  try {
    const lines = (await readFile(journal, 'utf8')).trim().split('\n').filter(Boolean);
    return lines.length === 0 ? null : JSON.parse(lines.at(-1));
  } catch {
    return null;
  }
}

/** Everything between "the stack is up" and "the stack is gone", with the cleanup on any thrown error. */
async function runJourney(stack, startedAt) {
  say(`== Journey Watch · run ${stack.id} (${reuse ? 'reuse' : 'fresh'}) ==`);
  say(`stack ${stack.stackDir}`);
  say(`projeto ${stack.project} · nginx :${stack.port} · ingress ${stack.ingressUrl}`);
  if (!reuse) say(`boot das duas esperas (nginx + hub): ${seconds(stack.bootMs)}`);

  // 1. The isolation claim, before anything writes: this DB was created by this run's api.
  const before = await readCounts(stack.dbPath);
  say(`banco do tracker antes de semear: series=${before.series} episodes=${before.episodes} files=${before.files} queue=${before.queue}`);
  const previous = stack.previousRun ? stack.previousRun : await readJournalLast();
  if (previous) {
    const inherited = before.fixtureSeries;
    say(`run anterior: ${previous.id} · série "${previous.seriesTitle || '?'}" · ${inherited} linha(s) de fixture no banco deste run`);
  }

  // 2. Fixture: only when the environment is new. `reuse` keeps what is already seeded.
  let fixture;
  if (reuse) {
    if (!stack.seriesId) throw new Error('o ambiente reaproveitado não tem série — rode uma vez sem --reuse');
    fixture = { seriesId: stack.seriesId, title: `Journey Run ${stack.id}`, file: '', bytes: 0, scan: null };
    say(`série reaproveitada: id ${fixture.seriesId} · estado preservado entre runs`);
  } else {
    fixture = await seedFixture({
      runId: stack.id,
      mediaDir: stack.mediaDir,
      dbPath: stack.dbPath,
      baseUrl: stack.baseUrl,
      fixtureDir: path.join(stack.runDir, 'fixture'),
    });
    const mb = (fixture.bytes / 1024 / 1024).toFixed(1);
    say(`fixture: "${fixture.title}" (id ${fixture.seriesId}) · ${mb} MB · scan registrou ${path.basename(fixture.file)}`);
    const after = await readCounts(stack.dbPath);
    say(`banco depois da fixture: series=${after.series} episodes=${after.episodes} files=${after.files} queue=${after.queue}`);
    await saveState({ runDir: stack.runDir, seriesId: fixture.seriesId, seriesTitle: fixture.title });

    // The translator is a hub subscriber: the import event is what makes it translate THIS run's
    // file, and `subtitle.status` is the delivery hop 7 correlates. Waiting here keeps the hops
    // deterministic instead of hoping the translation wins a race with the browser.
    const announced = await publishImported({
      baseUrl: stack.baseUrl,
      file: fixture.file,
      title: fixture.title,
      seriesId: fixture.seriesId,
      season: fixture.season,
      episode: fixture.episodeNumber,
      downloadId: fixture.downloadId,
    });
    say(`hub: media.imported aceito (evento ${announced && announced.id !== undefined ? announced.id : '?'}) · aguardando subtitle.status`);
    const translated = await waitForSubtitleStatus({ baseUrl: stack.baseUrl, file: fixture.file });
    if (!translated.ok) {
      throw new Error('o translator não publicou subtitle.status para o fixture — hop 7 não teria o que correlacionar');
    }
    say(`tradução: subtitle.status no trace (${(translated.trace.do_entregas ?? '?')} entregas correlatas)`);
  }

  // 3. The hops, in a real browser, inside the stack's network.
  const code = await runHops({ stack, seriesId: fixture.seriesId });
  const elapsed = Date.now() - startedAt;

  // 4. Tear down. Default fresh drops everything (containers, volumes, directory); `--keep` leaves
  // the stack standing so the next `--reuse` is a seconds-long loop; `reuse` never touches it.
  if (!reuse && keep) {
    say(`== ambiente preservado para --reuse (${stack.project}) · ${seconds(elapsed)} no total ==`);
    say(`  loop local: node scripts/journey-run.mjs --reuse`);
    say(`  desmontar:  node scripts/journey-run.mjs --down`);
  } else if (!reuse) {
    const teardown = await stack.stop({ keepDir: code !== 0 });
    say(
      `== ambiente derrubado (containers + volumes)${teardown.keptDir ? ` · dados preservados em ${teardown.keptDir}` : ''} · ${seconds(elapsed)} no total ==`,
    );
  } else {
    say(`== reuse: ambiente preservado (${stack.project}) · ${seconds(elapsed)} no total ==`);
  }

  if (!reuse) {
    await writeJournal({
      id: stack.id,
      at: new Date().toISOString(),
      bootMs: stack.bootMs,
      totalMs: elapsed,
      dbPath: stack.dbPath,
      runDir: stack.runDir,
      seriesId: fixture.seriesId,
      seriesTitle: fixture.title,
      hub: `${stack.baseUrl}/trace`,
      exit: code,
    }).catch(() => {});
  }
  return code;
}

async function main() {
  const startedAt = Date.now();
  if (args.has('--down')) {
    const dropped = await dropStack();
    say(
      dropped.project
        ? `== ambiente ${dropped.project} derrubado (containers + volumes + ${dropped.runDir}) ==`
        : '== nada para derrubar (nenhum ambiente no ponteiro) ==',
    );
    return 0;
  }
  const stack = await startStack({ fresh: !reuse, reuse, keep });
  try {
    return await runJourney(stack, startedAt);
  } catch (error) {
    // A run that breaks before the hops still must not leave containers behind: `reuse` and `--keep`
    // own the stack on purpose, every other path drops it here (and keeps the data for a postmortem).
    if (!reuse && !keep) await stack.stop({ keepDir: true }).catch(() => {});
    throw error;
  }
}

const code = await main().catch((error) => {
  if (error instanceof ProdRefusalError) {
    console.error(`JOURNEY FAIL: refusing to drive prod`);
    console.error(`  ${error.message} · use STACK_DIR=<checkout> ou JOURNEY_ALLOW_PROD=1`);
    return 2;
  }
  if (error && error.code === 'ERR_MODULE_NOT_FOUND' && String(error.message).includes('testcontainers')) {
    console.error('JOURNEY FAIL: falta a dependência testcontainers');
    console.error('  rode: npm ci --prefix scripts/journey-lib');
    return 2;
  }
  console.error(`JOURNEY FAIL: ${error && error.message ? error.message : error}`);
  return 1;
});
process.exit(code);
