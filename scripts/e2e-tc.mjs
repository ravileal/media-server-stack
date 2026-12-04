#!/usr/bin/env node
/**
 * e2e-tc.mjs — o E2E do flavor ANIME=1 com o ciclo de vida do stack nas maos do Testcontainers.
 *
 * Antes: `scripts/e2e-anime.sh` copiava o repo para /tmp, rodava `setup.sh --yes` (que subia o
 * stack com `docker compose up`) e depois media o resultado com bash. O ciclo de vida estava
 * espalhado — o setup subia, o shell derrubava no trap — e um run que morresse no meio deixava
 * containers e volumes para tras.
 *
 * Agora ha' um dono so': este driver copia o repo (HEAD) para `/tmp/e2e-<id>/stack`, roda o setup
 * em duas fases (`--no-up` = configs; `--up-external` = pos-up, sem subir nada), sobe o stack com
 * `DockerComposeEnvironment` dos MESMOS compose files que o flavor declara no `.env`, espera
 * nginx + hub + api e derruba tudo no `finally` — inclusive quando uma checagem falha.
 *
 * A bateria de checagens NAO mora aqui: `scripts/e2e-anime-checks.sh` recebe por env o stack que
 * este driver subiu e roda os mesmos 32 asserts (mais o do ingress pelo nome), com as mesmas
 * mensagens. O que o bash fazia de
 * ciclo de vida (clone, setup, ports, subnet, down) saiu de la'.
 *
 * Isolamento (o mesmo desenho de `scripts/journey-lib/env.mjs`, que e' a base):
 *   - projeto/prefixo/portas/subnet proprios por execucao; `/opt/stacks/plex` e' recusado
 *     (resolveStackDir) — producao nunca e' lida nem escrita;
 *   - midia, downloads, SQLite do tracker, dados do hub e o proprio clone vivem em
 *     `/tmp/e2e-<id>/`; nada escreve na biblioteca real.
 *
 * Uso:
 *   node scripts/e2e-tc.mjs                 # roda e derruba tudo no fim
 *   E2E_KEEP=1 node scripts/e2e-tc.mjs      # deixa o stack de pe' para inspecao
 *   node scripts/e2e-tc.mjs --down          # derruba o que sobrou de um run morto (idempotente)
 *
 * Env (todas opcionais):
 *   ANIME_IMAGE          imagem da api do tracker (default `anime-tracker-api:local`, que builda
 *                        de ANIME_DIR; para CI/demais maquinas use a tag publicada)
 *   ANIME_DIR            checkout do tracker quando a imagem e' local (default ~/projects/anime-tracker)
 *   HUB_IMAGE            imagem do hub (default do setup: a tag publicada no GHCR)
 *   HUB_EXECUTOR_IMAGE   imagem do executor (default hub-executor:local, buildada de ./executor)
 *   E2E_STACK            flavor testado (default jellyfin)
 *   E2E_NO_VPN=1         sobe sem VPN (VPN=none)
 *   E2E_TIMEOUT          teto de cada setup, em segundos (default 1800)
 *   E2E_KEEP=1           nao derruba o stack no fim (imprime como inspecionar e limpar)
 *   E2E_TC_RUN_ID        fixa o id da execucao (default: timestamp + 4 chars)
 *   E2E_TC_TMP           pai de `/tmp/e2e-<id>` (default /tmp)
 *   E2E_TC_STOP_AFTER_BOOT  <servico> para o container desse servico depois do boot, de proposito:
 *                        e' assim que se prova o teardown no caminho de FALHA (a checagem que
 *                        quebrar tem de ser nomeada e nada pode sobrar).
 */
import { execFile, spawn } from 'node:child_process';
import { access, chmod, mkdir, readdir, readFile, rm, writeFile } from 'node:fs/promises';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { promisify } from 'node:util';
import { fileURLToPath } from 'node:url';

import { DockerComposeEnvironment, ProdRefusalError, Wait, resolveStackDir } from './journey-lib/env.mjs';

const exec = promisify(execFile);
const HERE = path.dirname(fileURLToPath(import.meta.url));
const ROOT = path.resolve(HERE, '..');
const CHECKS = path.join(HERE, 'e2e-anime-checks.sh');
const POINTER_NAME = 'e2e-current.json';

/** Os flags que o RUN 2 deixa o `.env` responder (o resto continua vindo do ambiente). */
const FLAGS_FROM_ENV_FILE = ['ANIME', 'HUB', 'SABLIER', 'PROXY', 'PTBR_SUBS', 'STACK'];

const log = (msg) => console.log(msg);
const step = (msg) => console.log(`\n== ${msg}`);

function fail(msg) {
  throw new Error(msg);
}

/** Resolve um executavel de forma herdavel pelo setup (docker/curl/... continuam os do host). */
function baseEnv() {
  return { ...process.env };
}

async function docker(args, { cwd = ROOT, env = baseEnv(), allowFail = false } = {}) {
  try {
    return await exec('docker', args, { cwd, env, maxBuffer: 64 * 1024 * 1024 });
  } catch (error) {
    if (allowFail) return { stdout: '', stderr: String(error.stderr || error.message) };
    const detail = String(error.stderr || error.stdout || error.message).trim();
    fail(`docker ${args[0]} falhou${detail ? `: ${detail.split('\n').slice(-3).join(' | ')}` : ''}`);
  }
}

/* --------------------------------------------------------------------------------------------
 * Isolamento: id, portas e subnet desta execucao
 * ------------------------------------------------------------------------------------------ */

function newRunId() {
  const pinned = (process.env.E2E_TC_RUN_ID || '').trim();
  if (pinned !== '') {
    if (!/^[a-z0-9][a-z0-9-]{2,30}$/.test(pinned)) {
      fail(`E2E_TC_RUN_ID="${pinned}" inválido (use [a-z0-9-], 3..31 chars)`);
    }
    return pinned;
  }
  return `${Date.now().toString(36)}${Math.random().toString(36).slice(2, 6)}`;
}

/** Primeira porta livre a partir de `base` — o mesmo contrato do harness antigo. */
function freePort(base) {
  return new Promise((resolve, reject) => {
    let port = base;
    const attempt = () => {
      if (port > base + 200) {
        reject(new Error(`nenhuma porta livre entre ${base} e ${base + 200}`));
        return;
      }
      const server = net.createServer();
      server.unref();
      server.once('error', () => {
        port += 1;
        attempt();
      });
      server.listen(port, '127.0.0.1', () => {
        server.close(() => resolve(port));
      });
    };
    attempt();
  });
}

/** Primeiro /24 livre entre 10.42 e 10.249 — a `proxy_net` tem subnet fixa e nao pode colidir. */
async function freeSubnet() {
  const { stdout } = await docker(['network', 'ls', '-q']);
  const ids = stdout.split('\n').map((line) => line.trim()).filter(Boolean);
  const used = [];
  for (const id of ids) {
    const inspected = await docker(['network', 'inspect', id], { allowFail: true });
    if (!inspected.stdout) continue;
    for (const network of JSON.parse(inspected.stdout)) {
      for (const config of (network.IPAM || {}).Config || []) {
        if (config.Subnet) used.push(config.Subnet);
      }
    }
  }
  const toRange = (cidr) => {
    const [address, bitsRaw] = cidr.split('/');
    const bits = Number(bitsRaw);
    const octets = address.split('.').map(Number);
    const base = ((octets[0] << 24) >>> 0) + (octets[1] << 16) + (octets[2] << 8) + octets[3];
    const size = 2 ** (32 - bits);
    return [base, base + size];
  };
  const ranges = used.map(toRange);
  for (let third = 42; third < 250; third += 1) {
    const [start, end] = toRange(`10.${third}.0.0/24`);
    if (!ranges.some(([uStart, uEnd]) => start < uEnd && uStart < end)) return `10.${third}.0.0/24`;
  }
  return fail('nenhuma subnet /24 livre entre 10.42 e 10.249');
}

/* --------------------------------------------------------------------------------------------
 * A copia do deploy: o HEAD do checkout, nunca a working tree
 * ------------------------------------------------------------------------------------------ */

async function copyHead(sourceDir, stackDir) {
  await mkdir(stackDir, { recursive: true });
  // `git clone` NESTE diretorio clonaria o repo do worktree (branch default = main), nao o branch
  // em teste — o archive do HEAD e' o unico caminho que testa exatamente o commit atual.
  //
  // `safe.directory` explicito: na lane local (`scripts/ci-local.sh`) o uid do runner (1001) le' um
  // checkout de outro dono, e o git recusa com "dubious ownership" — o mesmo motivo pelo qual
  // actions/checkout registra o workspace do runner. E' o NOSSO diretorio, passado por argumento.
  const git = (args) => exec('git', ['-c', `safe.directory=${sourceDir}`, '-C', sourceDir, ...args]);
  await exec('bash', ['-c', 'set -o pipefail; git -c "safe.directory=$3" -C "$1" archive --format=tar HEAD | tar -x -C "$2"',
    'bash', sourceDir, stackDir, sourceDir], { maxBuffer: 64 * 1024 * 1024 });
  const { stdout } = await git(['rev-parse', '--short', 'HEAD']);
  const { stdout: dirty } = await git(['status', '--porcelain']);
  return { commit: stdout.trim(), dirty: dirty.split('\n').filter(Boolean).length };
}

/* --------------------------------------------------------------------------------------------
 * Provisionamento: o setup nas duas fases, sem ciclo de vida
 * ------------------------------------------------------------------------------------------ */

/** netbird/avahi-resolve mascarados: o run mede o ambiente do CI, nao o do dono da maquina. */
async function writeHostShims(dir) {
  await mkdir(dir, { recursive: true });
  await writeFile(path.join(dir, 'netbird'), '#!/bin/sh\nexit 0\n');
  await writeFile(path.join(dir, 'avahi-resolve'), '#!/bin/sh\nexit 1\n');
  for (const file of ['netbird', 'avahi-resolve']) await chmod(path.join(dir, file), 0o755);
  return dir;
}

async function readEnvFile(file) {
  const values = {};
  for (const line of (await readFile(file, 'utf8')).split('\n')) {
    const match = /^([A-Z_][A-Z0-9_]*)=(.*)$/.exec(line.trim());
    if (!match) continue;
    values[match[1]] = match[2].replace(/^"(.*)"$/, '$1');
  }
  return values;
}

/**
 * Roda o setup uma vez. `phase` decide so' o que o define: `--no-up` gera configs e para;
 * `--up-external` faz tudo menos subir container (imagens, pos-up, "== Pronto ==").
 *
 * Devolve o exit code em vez de lancar quando `strict` e' falso: o assert de RUN 1/RUN 2 mora na
 * bateria de checagens (`RUN 1 (setup do zero com ANIME=1)`), e ela precisa do stack de pe' para
 * poder reportar — entao uma falha de pos-up nao aborta o run, vira o exit que o assert le'.
 */
async function runSetup({ stackDir, env, phase, logFile, timeoutMs, strict = true }) {
  const args = [phase === 'provision' ? '--no-up' : '--up-external', '--yes'];
  let output = '';
  let exit = 0;
  try {
    const result = await exec(path.join(stackDir, 'setup.sh'), args, {
      cwd: stackDir,
      env,
      timeout: timeoutMs,
      maxBuffer: 128 * 1024 * 1024,
    });
    output = `${result.stdout}${result.stderr}`;
  } catch (error) {
    exit = Number(error.code) || 1;
    output = `${String(error.stdout || '')}${String(error.stderr || error.message)}`;
    if (error.killed) exit = 124;
  }
  await writeFile(logFile, output);
  if (phase === 'post-up' && exit === 0 && !output.includes('== Pronto ==')) {
    exit = 1;
    await writeFile(logFile, `${output}\n<!-- o setup saiu 0 sem "== Pronto ==" -->\n`);
  }
  if (exit !== 0) {
    // O log vive no diretorio do run, que o teardown apaga (de proposito). Sem imprimir aqui, uma
    // falha de setup chegaria na bateria como "RUN 1 falhou" sem o PORQUE — foi assim que a lane
    // antiga escondeu um SQLITE_CANTOPEN por uma rodada inteira.
    const tail = `${output}`.trim().split('\n').slice(-15).map((line) => `    ${line}`).join('\n');
    console.error(`  !! setup.sh ${args[0]} saiu ${exit} — ultimas linhas de ${path.basename(logFile)}:\n${tail}`);
    if (strict) fail(`setup.sh ${args[0]} saiu ${exit}`);
  }
  return { exit, logFile };
}

/**
 * As imagens que o `up` NAO consegue resolver sozinho: as de tag LOCAL (sem `/`) precisam sair do
 * checkout e o executor nem e' servico do compose. Tag de registro so' e' puxada quando a imagem
 * ainda nao esta' no host — assim uma maquina sem credencial de GHCR (ou offline) roda com a copia
 * local em vez de falhar, e um runner limpo continua fazendo o pull de verdade.
 */
async function ensureImages({ stackDir, env, composeFiles, project }) {
  const envFile = await readEnvFile(path.join(stackDir, '.env'));
  const animeImage = envFile.ANIME_IMAGE || 'anime-tracker-api:local';
  const hubImage = envFile.HUB_IMAGE || 'event-hub:local';
  const executorImage = envFile.HUB_EXECUTOR_IMAGE || 'hub-executor:local';
  const files = composeFiles.flatMap((file) => ['-f', path.join(stackDir, file)]);
  const compose = ['compose', '-p', project, ...files];
  const sources = {};

  const ensureRegistryImage = async (ref) => {
    const present = await docker(['image', 'inspect', ref], { cwd: stackDir, env, allowFail: true });
    if ((present.stdout || '').trim() !== '') {
      sources[ref] = 'local';
      return;
    }
    await docker(['pull', ref], { cwd: stackDir, env });
    sources[ref] = 'pulled';
  };

  if (animeImage.includes('/')) {
    await ensureRegistryImage(animeImage);
  } else {
    // Tag local = build do checkout. O contexto e o Dockerfile vem do compose (`build:` do
    // servico), nao de uma copia aqui — mas o diretorio tem de existir ANTES do build, senao o
    // erro sai como "failed to solve" no meio do up.
    const context = env.ANIME_DIR || path.join(os.homedir(), 'projects/anime-tracker');
    if (!(await access(context).then(() => true).catch(() => false))) {
      fail(`ANIME_IMAGE=${animeImage} e' tag local e ANIME_DIR=${context} nao existe — passe ANIME_DIR ou use a tag publicada do tracker`);
    }
    await docker([...compose, 'build', 'anime-tracker'], { cwd: stackDir, env });
    sources[animeImage] = 'built';
  }
  if (hubImage.includes('/')) {
    await ensureRegistryImage(hubImage);
  } else {
    const hubDir = env.HUB_DIR || path.join(os.homedir(), 'projects/event-hub');
    if (!(await access(hubDir).then(() => true).catch(() => false))) {
      fail(`HUB_IMAGE=${hubImage} e' tag local e HUB_DIR=${hubDir} nao existe — passe HUB_DIR ou use a tag publicada do hub`);
    }
    await docker(['build', '-q', '--build-arg', `CARGO_BUILD_JOBS=${process.env.CARGO_BUILD_JOBS || 3}`, '-t', hubImage, hubDir],
      { cwd: stackDir, env });
    sources[hubImage] = 'built';
  }
  await docker(['build', '-q', '-t', executorImage, './executor'], { cwd: stackDir, env });
  await docker(['image', 'inspect', executorImage], { cwd: stackDir, env });
  sources[executorImage] = 'built';
  return { animeImage, hubImage, executorImage, sources };
}

/* --------------------------------------------------------------------------------------------
 * Boot: o dono do ciclo de vida
 * ------------------------------------------------------------------------------------------ */

/** nginx responde pela rota do tracker — prova ingress + api juntos, nao so' o processo. */
const nginxWait = () => Wait.forHttp('/health', 80)
  .withHeaders({ Host: 'anime.localhost' })
  .forStatusCode(200)
  .withStartupTimeout(240_000);

/**
 * O hub nao publica porta (a LAN chega nele pelo ingress), entao `Wait.forHttp` nao tem porta do
 * host para sondar: o curl roda DENTRO do container, que e' exatamente o que o healthcheck dele faz.
 */
const hubWait = () => Wait.forSuccessfulCommand('curl -fsS http://127.0.0.1:8095/health')
  .withStartupTimeout(180_000);

/**
 * A api do tracker tambem nao publica porta. `forHealthCheck` usa o healthcheck DECLARADO no
 * compose (node + fetch em /health) — sem duplicar a sonda aqui, e sem herdar a armadilha de
 * escrever o mesmo teste duas vezes e as duas versoes divergirem.
 */
const apiWait = () => Wait.forHealthCheck().withStartupTimeout(180_000);

async function boot({ stackDir, composeFiles, project, environment, keep }) {
  const compose = new DockerComposeEnvironment(stackDir, composeFiles)
    .withProjectName(project)
    // stack PRESERVADO para inspecao: sem o reaper o stack sobrevive ao fim do processo (que e' o
    // ponto do E2E_KEEP). Em qualquer outro modo o reaper fica como rede de seguranca.
    .withAutoCleanup(!keep)
    .withEnvironment(environment)
    .withWaitStrategy('nginx', nginxWait())
    .withWaitStrategy('hub', hubWait())
    .withWaitStrategy('anime-tracker', apiWait())
    .withStartupTimeout(300_000);
  const startedAt = Date.now();
  const started = await compose.up();
  return { started, bootMs: Date.now() - startedAt };
}

/* --------------------------------------------------------------------------------------------
 * Teardown: down() sempre, e uma auditoria que prova que nada sobrou
 * ------------------------------------------------------------------------------------------ */

/** Volumes do projeto por label: `down -v` nao pega volume de servico de profile inativo. */
async function removeProjectVolumes(project) {
  const { stdout } = await docker(['volume', 'ls', '-q', '--filter', `label=com.docker.compose.project=${project}`], { allowFail: true });
  const names = (stdout || '').split('\n').map((line) => line.trim()).filter(Boolean);
  if (names.length > 0) await docker(['volume', 'rm', ...names], { allowFail: true });
}

/**
 * Arquivos root-owned (dados do hub) saem por um container: `rm -rf` do host falharia. O diretorio
 * em si tambem sai por ele (montando o PAI e removendo pelo nome): com `/tmp` sticky, um run feito
 * por outro uid (o 1001 do `ci-local`) deixa um diretorio vazio que o `rm` do host nao consegue
 * apagar — e "vazio" ainda conta como sobra na auditoria.
 */
async function removeRunDir(runDir) {
  try {
    await rm(runDir, { recursive: true, force: true });
    return;
  } catch {
    // cai no container abaixo
  }
  const parent = path.dirname(runDir);
  const base = path.basename(runDir);
  await docker(['run', '--rm', '-v', `${parent}:/w`, 'alpine:latest', 'sh', '-c', `rm -rf "/w/${base}"`], { allowFail: true });
  await rm(runDir, { recursive: true, force: true }).catch(() => {});
}

/** Quantos containers/volumes do projeto ainda existem. Prova (ou reprova) o teardown. */
async function leftovers(project) {
  const [containers, volumes] = await Promise.all([
    docker(['ps', '-a', '--format', '{{.Names}}', '--filter', `label=com.docker.compose.project=${project}`], { allowFail: true }),
    docker(['volume', 'ls', '-q', '--filter', `label=com.docker.compose.project=${project}`], { allowFail: true }),
  ]);
  const names = (containers.stdout || '').split('\n').map((line) => line.trim()).filter(Boolean);
  const vols = (volumes.stdout || '').split('\n').map((line) => line.trim()).filter(Boolean);
  // O filtro por label e' exato; o `docker ps -a` que o operador digita e' por nome, entao o
  // auditor olha os DOIS — e' o mesmo matcher que o README/prova usam.
  const byName = await docker(['ps', '-a', '--format', '{{.Names}}', '--filter', `name=${project}`], { allowFail: true });
  const named = (byName.stdout || '').split('\n').map((line) => line.trim()).filter(Boolean);
  return { containers: [...new Set([...names, ...named])], volumes: vols };
}

async function teardown({ started, project, runDir, keepDir = false }) {
  if (started) await started.down({ removeVolumes: true }).catch(() => {});
  // `up` pode ter falhado antes de existir `started`: o projeto ainda pode ter container/rede.
  if (!started) {
    const envFile = await readEnvFile(path.join(runDir, 'stack/.env')).catch(() => ({}));
    const files = (envFile.COMPOSE_FILE || '').split(':').filter(Boolean);
    if (files.length > 0) {
      await docker(['compose', '-p', project, ...files.flatMap((file) => ['-f', path.join(runDir, 'stack', file)]),
        'down', '-v', '--remove-orphans'], { cwd: path.join(runDir, 'stack'), allowFail: true });
    } else {
      const ids = await docker(['ps', '-aq', '--filter', `label=com.docker.compose.project=${project}`], { allowFail: true });
      const list = (ids.stdout || '').split('\n').map((line) => line.trim()).filter(Boolean);
      if (list.length > 0) await docker(['rm', '-f', ...list], { allowFail: true });
    }
  }
  await removeProjectVolumes(project);
  if (!keepDir) await removeRunDir(runDir);
}

/* --------------------------------------------------------------------------------------------
 * O run
 * ------------------------------------------------------------------------------------------ */

async function runChecks({ env }) {
  return new Promise((resolve) => {
    const child = spawn('bash', [CHECKS], { env, stdio: 'inherit' });
    child.on('close', (code) => resolve(code ?? 1));
  });
}

async function dropLeftovers(pointerFile) {
  let state = null;
  try {
    state = JSON.parse(await readFile(pointerFile, 'utf8'));
  } catch {
    return { project: null };
  }
  if (!state || !state.project) return { project: null };
  log(`== derrubando o ambiente ${state.project} (${state.runDir})`);
  await teardown({ started: null, project: state.project, runDir: state.runDir });
  await rm(pointerFile, { force: true }).catch(() => {});
  return { project: state.project, runDir: state.runDir };
}

async function main() {
  const pointerFile = path.join((process.env.E2E_TC_TMP || '/tmp').replace(/\/+$/, ''), POINTER_NAME);
  if (process.argv.includes('--down')) {
    const dropped = await dropLeftovers(pointerFile);
    log(dropped.project ? `== ok: ${dropped.project} derrubado` : '== nada para derrubar');
    return 0;
  }

  // Guard de producao: nenhuma leitura nem escrita em /opt/stacks/plex (o modelo do journey).
  let sourceDir;
  try {
    sourceDir = resolveStackDir(ROOT);
  } catch (error) {
    if (error instanceof ProdRefusalError) {
      console.error(`== RECUSADO: ${error.message} — este E2E nunca dirige o stack de producao.`);
      return 2;
    }
    throw error;
  }

  const id = newRunId();
  const project = `e2e-${id}`;
  const tmpRoot = (process.env.E2E_TC_TMP || '/tmp').replace(/\/+$/, '');
  const runDir = path.join(tmpRoot, project);
  const stackDir = path.join(runDir, 'stack');
  const mediaDir = path.join(runDir, 'animes');
  const downloadsDir = path.join(runDir, 'dl');
  const keep = (process.env.E2E_KEEP || '0') === '1';
  const timeoutMs = Number(process.env.E2E_TIMEOUT || 1800) * 1000;

  const httpPort = await freePort(8083);
  const altPort = await freePort(32572);
  const jellyfinHttpPort = await freePort(8091);
  const plexPort = await freePort(32402); // livre de proposito: nunca o 32400 do Plex de producao
  const subnet = process.env.PROXY_SUBNET || (await freeSubnet());

  const animeImage = process.env.ANIME_IMAGE || 'anime-tracker-api:local';
  const animeDir = process.env.ANIME_DIR || path.join(os.homedir(), 'projects/anime-tracker');

  await mkdir(mediaDir, { recursive: true });
  await mkdir(downloadsDir, { recursive: true });
  const { commit, dirty } = await copyHead(sourceDir, stackDir);
  const shimDir = await writeHostShims(path.join(runDir, 'host-shim'));

  const baseEnvironment = {
    ...baseEnv(),
    PATH: `${shimDir}:${process.env.PATH}`,
    STACK: process.env.E2E_STACK || 'jellyfin',
    ANIME: '1',
    HUB: '1',
    SABLIER: '0',
    PROXY: '0',
    PTBR_SUBS: '0',
    COMPOSE_PROJECT_NAME: project,
    NAME_PREFIX: `${project}-`,
    NGINX_HTTP_PORT: String(httpPort),
    NGINX_ALT_PORT: String(altPort),
    JELLYFIN_HTTP_PORT: String(jellyfinHttpPort),
    JELLYFIN_PORT: '8096',
    PLEX_PORT: String(plexPort),
    JELLYFIN_PASSWORD: process.env.JELLYFIN_PASSWORD || 'admin123',
    MEDIA_DIR: mediaDir,
    DOWNLOAD_DIR: downloadsDir,
    ANIME_DATA: path.join(stackDir, 'anime-data'),
    PROXY_SUBNET: subnet,
    ANIME_IMAGE: animeImage,
    ANIME_DIR: animeDir,
    E2E_NO_VPN: process.env.E2E_NO_VPN || '0',
  };
  for (const key of ['HUB_IMAGE', 'HUB_EXECUTOR_IMAGE', 'HUB_DIR', 'HUB_SCRIPTS_DIR']) {
    if (process.env[key]) baseEnvironment[key] = process.env[key];
  }
  if (baseEnvironment.E2E_NO_VPN === '1') baseEnvironment.VPN = 'none';

  log(`== E2E ANIME=1 via Testcontainers em ${runDir} (projeto ${project}, stack ${baseEnvironment.STACK})`);
  log(`  commit: ${commit}${dirty > 0 ? ` (+${dirty} arquivo(s) nao commitado(s) NAO entram: o run testa o HEAD)` : ''}`);
  log(`  portas: nginx=${httpPort}/${altPort} jellyfin=${jellyfinHttpPort} plex=${plexPort}  subnet=${subnet}`);
  log(`  PATH do setup: netbird/avahi-resolve mascarados (helpers do host nao entram no teste)`);

  const state = {
    id, project, runDir, stackDir, mediaDir, downloadsDir,
    port: altPort, baseUrl: `http://127.0.0.1:${altPort}`, commit,
    startedAt: new Date().toISOString(),
  };
  await writeFile(pointerFile, `${JSON.stringify(state, null, 2)}\n`);

  let started = null;
  let exitCode = 0;
  // Ctrl-C / SIGTERM tambem derrubam: o `finally` nao roda quando o processo e' morto por sinal, e
  // um run interrompido no meio e' exatamente a sobra que este driver existe para nao deixar.
  let stopping = false;
  const onSignal = async (signal) => {
    if (stopping) return;
    stopping = true;
    log(`\n== ${signal}: derrubando o stack antes de sair`);
    if (!keep) await teardown({ started, project, runDir });
    else log('  E2E_KEEP=1 — stack preservado');
    process.exit(130);
  };
  for (const signal of ['SIGINT', 'SIGTERM']) process.on(signal, () => { void onSignal(signal); });
  try {
    step('RUN 1 fase 1/2: provisionando do zero (setup.sh --no-up — configs, sem container)');
    const run1Log = path.join(runDir, 'run1.log');
    await runSetup({ stackDir, env: baseEnvironment, phase: 'provision', logFile: run1Log, timeoutMs });

    step('imagens do flavor (o que o `up` nao resolve sozinho)');
    const images = await ensureImages({
      stackDir,
      env: baseEnvironment,
      composeFiles: (await readEnvFile(path.join(stackDir, '.env'))).COMPOSE_FILE.split(':'),
      project,
    });
    log(`  api=${images.animeImage} [${images.sources[images.animeImage]}] hub=${images.hubImage} [${images.sources[images.hubImage]}] executor=${images.executorImage} [${images.sources[images.executorImage]}]`);

    const envFile = await readEnvFile(path.join(stackDir, '.env'));
    const composeFiles = envFile.COMPOSE_FILE.split(':');
    log(`  compose do flavor: ${composeFiles.join(' ')}`);

    step(`subindo via DockerComposeEnvironment (${project})`);
    const before = await leftovers(project);
    const animeDataBefore = await readdir(path.join(stackDir, 'anime-data')).catch(() => []);
    log(`  estado antes do up: ${before.containers.length} container(s), ${before.volumes.length} volume(s) do projeto, ` +
      `anime-data com ${animeDataBefore.length} entrada(s) (o DB do tracker e' DESTE run)`);
    const booted = await boot({
      stackDir,
      composeFiles,
      project,
      environment: baseEnvironment,
      keep,
    });
    started = booted.started;
    log(`  no ar em ${(booted.bootMs / 1000).toFixed(1)}s (nginx + hub + api respondendo)`);

    step('RUN 1 fase 2/2: pos-up (setup.sh --up-external — sem subir nem derrubar container)');
    const run1 = await runSetup({ stackDir, env: baseEnvironment, phase: 'post-up', logFile: run1Log, timeoutMs, strict: false });
    if (run1.exit !== 0) log(`  !! o setup do RUN 1 saiu ${run1.exit} (veja ${path.basename(run1Log)}) — o assert do RUN 1 vai reprovar`);

    step('RUN 2: re-run idempotente (flags vindas SO do .env)');
    const run2Env = { ...baseEnvironment };
    for (const key of FLAGS_FROM_ENV_FILE) delete run2Env[key];
    const run2Log = path.join(runDir, 'run2.log');
    const run2 = await runSetup({ stackDir, env: run2Env, phase: 'post-up', logFile: run2Log, timeoutMs, strict: false });
    if (run2.exit !== 0) log(`  !! o setup do RUN 2 saiu ${run2.exit} (veja ${path.basename(run2Log)}) — o assert do RUN 2 vai reprovar`);

    const stopService = (process.env.E2E_TC_STOP_AFTER_BOOT || '').trim();
    if (stopService) {
      const victim = `${project}-${stopService}`;
      step(`falha injetada de proposito: parando ${victim}`);
      await docker(['stop', victim], { allowFail: false });
      log(`  ${victim} parado — as checagens que dependem dele tem de falhar nomeando o que quebrou`);
    }

    step('a bateria de checagens (33 asserts) contra o stack que este driver subiu');
    exitCode = await runChecks({
      env: {
        ...process.env,
        E2E_WORK_DIR: runDir,
        E2E_STACK_DIR: stackDir,
        E2E_MEDIA_DIR: mediaDir,
        E2E_DOWNLOAD_DIR: downloadsDir,
        E2E_PREFIX: `${project}-`,
        E2E_STACK: baseEnvironment.STACK,
        E2E_BASE_URL: state.baseUrl,
        E2E_RUN1_LOG: run1Log,
        E2E_RUN2_LOG: run2Log,
        E2E_RUN1_EXIT: String(run1.exit),
        E2E_RUN2_EXIT: String(run2.exit),
      },
    });
  } catch (error) {
    console.error(`\n!! ${error.message}`);
    exitCode = 1;
  } finally {
    if (keep) {
      log(`\n== E2E_KEEP=1 — stack PRESERVADO para inspecao`);
      log(`  stack dir: ${stackDir}`);
      log(`  rotas: http://127.0.0.1:${altPort} (Host: anime.localhost / transmission.localhost)`);
      log(`  limpar: node scripts/e2e-tc.mjs --down   (projeto ${project})`);
    } else {
      step(`teardown (${project})`);
      await teardown({ started, project, runDir });
      const after = await leftovers(project);
      const dirGone = !(await access(runDir).then(() => true).catch(() => false));
      log(`  auditoria: ${after.containers.length} container(s) e ${after.volumes.length} volume(s) do projeto`);
      if (after.containers.length > 0) log(`  !! SOBROU: ${after.containers.join(', ')}`);
      if (after.volumes.length > 0) log(`  !! SOBROU: ${after.volumes.join(', ')}`);
      if (!dirGone) log(`  !! diretorio ainda existe: ${runDir}`);
      if (dirGone && after.containers.length === 0 && after.volumes.length === 0) {
        log(`  ok: nada sobrou — ${runDir} removido, 0 containers, 0 volumes`);
      } else if (exitCode === 0) {
        exitCode = 1;
      }
      await rm(pointerFile, { force: true }).catch(() => {});
    }
  }
  return exitCode;
}

main()
  .then((code) => process.exit(code))
  .catch((error) => {
    console.error(`!! ${error.stack || error.message}`);
    process.exit(1);
  });
