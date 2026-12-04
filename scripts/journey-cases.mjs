#!/usr/bin/env node
/**
 * journey-cases — the negative journeys: each one breaks one link and proves the run names it.
 *
 * The happy path (`journey-run.mjs`) proves the click still reaches a translated cue. It does not
 * prove that the journey *fails* when a link breaks — a test that only ever goes green cannot tell
 * "the hop caught it" from "the hop never looked". This driver boots one isolated stack per case
 * (same `DockerComposeEnvironment` as `--fresh`), injects exactly one fault, runs the same seven
 * hops and asserts three things: exit code 1, the hop that broke, and a sentence that names the
 * cause. Nothing is asserted about the other five hops except that they passed.
 *
 * The four cases and the fault each injects:
 *   translator-down  no pt-BR rendition exists (the subscriber is stopped before the import) so the
 *                    caption layer keeps the English document → hop 6.
 *   player-down      the player dies after the click (the screen was loaded while it was up) so the
 *                    HLS never gets an init segment → hop 3, with the player's own answer.
 *   hub-down         the event hub is stopped after the translation landed, so hops 1-6 must still
 *                    pass and only the event correlation → hop 7.
 *   no-subtitle      the fixture is encoded without a source track, so the player has no menu to
 *                    paint → hop 5.
 *
 * `player-down` is the one fault that only makes sense *during* the journey: the row's button is
 * painted from a playback answer read at page load, so a player that is already down makes hop 1
 * fail with "no Assistir button" — a true failure, but not the link this case exists to prove. The
 * driver therefore parks the watcher after hop 1 (`JOURNEY_PAUSE_AFTER`), stops the container and
 * only then lets the run continue: the player is gone exactly when the modal opens it.
 *
 * Usage:
 *   node scripts/journey-cases.mjs                 # all four cases, one isolated stack each
 *   node scripts/journey-cases.mjs --case hub-down # a single case (repeatable)
 *   node scripts/journey-cases.mjs --list          # the cases and what each proves
 *
 * Exit: 0 every case failed in its own hop with its own sentence · 1 a case proved something else ·
 * 2 refused/invalid before touching anything (prod stack, unknown case, missing dependency).
 */
import { execFile } from 'node:child_process';
import { stat } from 'node:fs/promises';
import path from 'node:path';
import { promisify } from 'node:util';

import { ProdRefusalError, startStack } from './journey-lib/env.mjs';
import { publishImported, seedFixture, waitForSubtitleStatus } from './journey-lib/fixture.mjs';
import { runBrowser } from './journey-lib/run.mjs';

const exec = promisify(execFile);
const args = process.argv.slice(2);

const say = (line = '') => console.log(line);
const seconds = (ms) => `${(ms / 1000).toFixed(1)}s`;

/** `--case <name>` (repeatable) narrows the suite; the default is every case. */
function selectCases(argv) {
  const picked = [];
  for (let i = 0; i < argv.length; i += 1) {
    if (argv[i] === '--case') {
      const value = argv[i + 1];
      if (!value) throw new Error('--case precisa de um nome');
      picked.push(value);
      i += 1;
    } else if (argv[i].startsWith('--case=')) {
      picked.push(argv[i].slice('--case='.length));
    }
  }
  return picked;
}

/** Stops one service of *this* run and verifies it really stopped before anything depends on it. */
async function stopService(stack, service) {
  const name = `${stack.project}-${service}`;
  try {
    await exec('docker', ['stop', '--time', '5', name]);
  } catch (error) {
    throw new Error(`não consegui parar ${name}: ${String(error.message).split('\n')[0]}`);
  }
  const { stdout } = await exec('docker', ['inspect', '-f', '{{.State.Running}}', name]);
  if (stdout.trim() !== 'false') throw new Error(`${name} continuou rodando depois do stop`);
  return name;
}

/** What a case is: the hop it must break, the sentence it must say, and the fault it injects. */
const CASES = {
  'translator-down': {
    what: 'sem tradução: o import não ganha faixa pt-BR e a legenda segue em inglês',
    hop: 6,
    name: 'legenda-ptbr',
    detail: /cue em inglês, sem tradução pt-BR/i,
    // Before the fixture is announced: the hub never delivers the import to a stopped subscriber,
    // so no pt-BR track is injected into the file — the player has only the English document.
    async beforeFixture({ stack }) {
      return stopService(stack, 'translator');
    },
    waitTranslation: false,
  },
  'player-down': {
    what: 'player fora do ar quando o clique abre o modal: o HLS nunca recebe o init',
    hop: 3,
    name: 'player-abre',
    detail: /o player não abriu o stream/i,
    // A player that is down when the page loads means no "Assistir" button at all (hop 1), which is
    // a different failure. The fault lands after hop 1 — the row's playback answer is already
    // cached (30 s, keyed by the file's mtime), so the click still opens the modal — and the modal
    // finds a player that cannot serve the stream. Stopping it after hop 2 would be too late: the
    // modal is opened by the click itself and the video is already playing when hop 3 runs.
    pauseAfter: 1,
    async onPause({ stack }) {
      return stopService(stack, 'player');
    },
    waitTranslation: true,
  },
  'hub-down': {
    what: 'hub fora depois da tradução: os hops 1-6 passam e só o evento não é publicado',
    hop: 7,
    name: 'evento-publicado',
    detail: /GET \/trace\?path= não respondeu/i,
    // After the trace exists: stopping the hub earlier would also kill the translation, and the
    // case would fail at hop 6 instead of proving that the event hop is the broken one.
    async beforeHops({ stack }) {
      return stopService(stack, 'hub');
    },
    waitTranslation: true,
  },
  'no-subtitle': {
    what: 'video sem faixa eng: o player não tem legenda de origem para listar',
    hop: 5,
    name: 'legenda-existe',
    detail: /não tem faixa de origem \(eng\)/i,
    subtitles: false,
    waitTranslation: false,
  },
};

/** Containers and volumes this project still owns — residue after the teardown is a case failure. */
async function residue(project) {
  const containers = await exec('docker', [
    'ps', '-a', '--filter', `label=com.docker.compose.project=${project}`, '--format', '{{.Names}}',
  ]).then(({ stdout }) => stdout.trim().split('\n').filter(Boolean), () => ['?']);
  const volumes = await exec('docker', [
    'volume', 'ls', '-q', '--filter', `label=com.docker.compose.project=${project}`,
  ]).then(({ stdout }) => stdout.trim().split('\n').filter(Boolean), () => ['?']);
  return { containers, volumes };
}

/** Every hop before the broken one passed, the broken one broke for the reason, nothing ran after. */
function judge(name, definition, run) {
  const problems = [];
  if (run.code !== 1) problems.push(`exit ${run.code} (esperado 1)`);
  if (!run.failure) {
    problems.push('a saída não trouxe uma linha JOURNEY FAIL');
  } else {
    if (run.failure.hop !== definition.hop) {
      problems.push(`falhou no hop ${run.failure.hop} (esperado ${definition.hop})`);
    }
    if (run.failure.name !== definition.name) {
      problems.push(`hop ${run.failure.hop} é "${run.failure.name}" (esperado "${definition.name}")`);
    }
    if (!definition.detail.test(run.failure.detail)) {
      problems.push(`o detalhe não casa ${definition.detail}: "${run.failure.detail}"`);
    }
  }
  for (let n = 1; n < definition.hop; n += 1) {
    const hop = run.hops.find((candidate) => candidate.hop === n);
    if (!hop) problems.push(`hop ${n} não foi observado`);
    else if (!hop.ok) problems.push(`hop ${n} (${hop.name}) não passou: ${hop.detail}`);
  }
  const after = run.hops.find((hop) => hop.hop > definition.hop);
  if (after) problems.push(`a run continuou no hop ${after.hop} depois de quebrar o ${definition.hop}`);
  if (definition.pauseAfter && !run.pausedAt) problems.push(`o driver não pausou depois do hop ${definition.pauseAfter}`);
  return problems;
}

/** One isolated stack, one fault, the seven hops, the teardown — always, success or not. */
async function runCase(name, definition) {
  const startedAt = Date.now();
  let stack = null;
  let problems = [];
  let failure = null;
  let teardownNote = '';
  say('');
  say(`== caso ${name}: espera JOURNEY FAIL hop ${definition.hop} (${definition.name}) ==`);
  say(`   ${definition.what}`);
  try {
    stack = await startStack({ fresh: true });
    say(`   stack ${stack.project} · ingress ${stack.ingressUrl} · boot ${seconds(stack.bootMs)}`);

    if (definition.beforeFixture) {
      const stopped = await definition.beforeFixture({ stack });
      say(`   falha injetada: ${stopped} parado`);
    }

    const fixture = await seedFixture({
      runId: stack.id,
      mediaDir: stack.mediaDir,
      dbPath: stack.dbPath,
      baseUrl: stack.baseUrl,
      fixtureDir: path.join(stack.runDir, 'fixture'),
      subtitles: definition.subtitles !== false,
    });
    say(`   fixture: "${fixture.title}" (id ${fixture.seriesId}) · ${(fixture.bytes / 1024 / 1024).toFixed(1)} MB${definition.subtitles === false ? ' · sem faixa de legenda' : ''}`);

    await publishImported({
      baseUrl: stack.baseUrl,
      file: fixture.file,
      title: fixture.title,
      seriesId: fixture.seriesId,
      season: fixture.season,
      episode: fixture.episodeNumber,
      downloadId: fixture.downloadId,
    });
    say('   hub: media.imported aceito');

    if (definition.waitTranslation) {
      const translated = await waitForSubtitleStatus({
        baseUrl: stack.baseUrl,
        file: fixture.file,
        since: startedAt,
      });
      if (!translated.ok) throw new Error('o translator não publicou subtitle.status — a base do caso não ficou de pé');
      say('   tradução: subtitle.status no trace');
    }

    if (definition.beforeHops) {
      const stopped = await definition.beforeHops({ stack });
      say(`   falha injetada: ${stopped} parado`);
    }

    const run = await runBrowser({
      stack,
      seriesId: fixture.seriesId,
      pauseAfter: definition.pauseAfter ? [definition.pauseAfter] : [],
      onPause: definition.onPause ? (hop) => definition.onPause({ stack, hop }) : null,
      // hop 7's window is this case's boot, exactly as in the happy path: a `subtitle.status` a
      // previous run left on the hub can never close it.
      extraEnv: {
        JOURNEY_RUN_STARTED_AT: new Date(startedAt).toISOString(),
        JOURNEY_RUN_ID: stack.id,
      },
    });
    failure = run.failure;
    problems = judge(name, definition, run);
    if (run.pausedAt) say(`   (a run pausou no hop ${run.pausedAt} para a injeção)`);
  } catch (error) {
    problems.push(`o caso não chegou ao veredito: ${error.message}`);
  } finally {
    if (stack) {
      try {
        await stack.stop({ keepDir: false });
        const left = await residue(stack.project);
        const dir = await stat(stack.runDir).then(() => true, () => false);
        if (left.containers.length > 0) problems.push(`resíduo de containers: ${left.containers.join(', ')}`);
        if (left.volumes.length > 0) problems.push(`resíduo de volumes: ${left.volumes.join(', ')}`);
        if (dir) problems.push(`resíduo de diretório: ${stack.runDir}`);
        teardownNote = `teardown ${stack.project}: containers=${left.containers.length} volumes=${left.volumes.length} dir=${dir ? 'ficou' : 'removido'}`;
      } catch (error) {
        problems.push(`o teardown falhou: ${error.message}`);
      }
      say(`   ${teardownNote} · ${seconds(Date.now() - startedAt)} no total`);
    }
  }

  if (problems.length === 0) {
    say(`CASE PASS ${name} · JOURNEY FAIL hop ${failure.hop} (${failure.name}): ${failure.detail}`);
    return { name, ok: true };
  }
  say(`CASE FAIL ${name}`);
  for (const problem of problems) say(`   - ${problem}`);
  if (failure) say(`   observado: hop ${failure.hop} (${failure.name}): ${failure.detail}`);
  return { name, ok: false };
}

async function main() {
  if (args.includes('--list')) {
    for (const [name, definition] of Object.entries(CASES)) {
      say(`${name.padEnd(16)} hop ${definition.hop} ${definition.name} — ${definition.what}`);
    }
    return 0;
  }
  const picked = selectCases(args);
  const unknown = picked.filter((name) => !(name in CASES));
  if (unknown.length > 0) {
    say(`caso desconhecido: ${unknown.join(', ')} · disponíveis: ${Object.keys(CASES).join(', ')}`);
    return 2;
  }
  const names = picked.length > 0 ? picked : Object.keys(CASES);

  say(`== journey-cases · ${names.length} caso(s): ${names.join(', ')} ==`);
  const results = [];
  for (const name of names) results.push(await runCase(name, CASES[name]));

  const failed = results.filter((result) => !result.ok);
  say('');
  if (failed.length === 0) {
    say(`== os ${results.length} casos falharam no hop certo, pelo motivo certo · resíduo: nenhum ==`);
    return 0;
  }
  say(`== ${failed.length}/${results.length} caso(s) não provaram a falha esperada: ${failed.map((r) => r.name).join(', ')} ==`);
  return 1;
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
