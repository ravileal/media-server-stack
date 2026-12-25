/**
 * env.mjs — one stack per run, owned by Testcontainers.
 *
 * `startStack()` is the only place that knows a stack exists: it copies the real compose files of
 * the anime flavor into `/tmp/journey-<id>/stack`, boots them under a project/prefix/ports of its
 * own and waits until the ingress (`nginx`) and the event hub answer. Everything the run writes
 * (library, SQLite, hub data, downloads, the rendered events table) lives inside that one directory,
 * so a run can neither read nor leave anything from another one.
 *
 * Why a copy instead of the working tree: the compose project dir is also the base of every
 * relative bind (`./nginx`, `./transmission/config`) and of `.env`. Driving the checkout would write
 * generated files into the repo and, worse, inherit whatever `.env` the operator has there — the
 * prod values. The copy is the deploy, minus the operator.
 *
 * `baseUrl` is the host side (published nginx port, for seeding/probes); `ingressUrl` is what the
 * browser inside the network uses (`http://anime.localhost`) and it must stay spelled that way:
 * the nginx server blocks route by Host, and the tracker builds the player URL from it.
 *
 * Env (all optional):
 *   STACK_DIR          checkout the compose files and the images come from (default: this repo).
 *                      `/opt/stacks/plex` is refused unless JOURNEY_ALLOW_PROD=1.
 *   JOURNEY_RUN_ID     pin the run id (default: timestamp + 4 random chars)
 *   JOURNEY_TMP        parent of `/tmp/journey-<id>` (default: /tmp)
 *   JOURNEY_STATE_FILE state file that names the stack `--reuse`/`--down` resolves (default:
 *                      `$JOURNEY_TMP/journey-current.json`). Two lanes on one machine set their
 *                      own: a shared pointer makes lane B reuse lane A's stack.
 *   JOURNEY_EDGE_HOST  service name of the ingress inside the network (default: nginx)
 *   JOURNEY_ALL_SERVICES  1 boots the whole flavor instead of JOURNEY_SERVICES (measurement only)
 *   JOURNEY_API_IMAGE  image of the tracker api when it is not local (a published tag); the source
 *                      of the tracker is another repo, so a runner with no checkout names it here
 */
import { execFile } from 'node:child_process';
import { cp, mkdir, readFile, rm, writeFile } from 'node:fs/promises';
import net from 'node:net';
import path from 'node:path';
import { promisify } from 'node:util';

import { DockerComposeEnvironment, Wait } from 'testcontainers';

import { request } from './http.mjs';

// Reexportado para o outro driver do repo (`scripts/e2e-tc.mjs`): ele sobe o stack do E2E pelo
// MESMO Testcontainers, na MESMA versao e na MESMA arvore de dependencias (um `npm ci` so'). Sem
// isto o E2E precisaria de um segundo node_modules com a mesma versao pinada, que divergiria.
export { DockerComposeEnvironment, Wait };

const exec = promisify(execFile);

/** The prod stack. Never booted, driven or edited from here. */
export const PROD_STACK_DIR = '/opt/stacks/plex';

/**
 * The services the journey needs — the closed list handed to `up()`. Plex, Sonarr and Seerr take no
 * part in click → cue and would drag multi-GB pulls into every run; `transmission` stays because the
 * player depends on it and the hub's anime commands talk to it.
 */
export const JOURNEY_SERVICES = ['nginx', 'hub', 'anideck', 'player', 'translator', 'transmission'];

/**
 * Which services this run boots. `JOURNEY_ALL_SERVICES=1` boots the whole flavor (the cut plus
 * Plex) — the opt-in used to measure the cut, never the default: Plex takes no part in click → cue
 * and would add a GB-scale image and a slow first boot to every run.
 */
export function journeyServices(env = process.env) {
  if ((env.JOURNEY_ALL_SERVICES || '').trim() === '1') return undefined; // no list = every service
  return JOURNEY_SERVICES;
}

/** The compose files of the anime flavor, in the same order setup.sh chains them. */
export const COMPOSE_FILES = [
  'docker-compose.yml',
  'docker-compose.hub.yml',
  'docker-compose.anime.yml',
  'docker-compose.translator.yml',
  'docker-compose.player.yml',
  'docker-compose.ffmpeg.yml',
  'docker-compose.nginx-conf.yml',
  'docker-compose.journey.yml',
];

/** Directories copied whole: they are the compose's relative bind sources and the build contexts. */
const STACK_DIRS = ['nginx', 'translator', 'transmission', 'scripts'];

/** Tool caches inside the bind sources: unreadable to another uid and never used by the stack. */
const CACHE_SEGMENTS = ['.ruff_cache', '__pycache__', '.pytest_cache', '.mypy_cache', 'node_modules'];

/** Raised before anything is created; the caller turns it into exit code 2. */
export class ProdRefusalError extends Error {
  constructor(stackDir) {
    super(`refusing to drive prod (STACK_DIR=${stackDir})`);
    this.name = 'ProdRefusalError';
  }
}

/** The stack the run drives, refused when it is the production directory. */
export function resolveStackDir(stackDir = process.env.STACK_DIR || defaultStackDir()) {
  const resolved = path.resolve(stackDir);
  const allowProd = (process.env.JOURNEY_ALLOW_PROD || '').trim() === '1';
  if (!allowProd && (resolved === PROD_STACK_DIR || resolved.startsWith(`${PROD_STACK_DIR}${path.sep}`))) {
    throw new ProdRefusalError(resolved);
  }
  return resolved;
}

function defaultStackDir() {
  return path.resolve(path.dirname(new URL(import.meta.url).pathname), '../..');
}

/** A run id that is safe for a compose project, a container prefix and a directory name. */
export function newRunId() {
  const pinned = (process.env.JOURNEY_RUN_ID || '').trim();
  if (pinned !== '') {
    if (!/^[a-z0-9][a-z0-9-]{2,30}$/.test(pinned)) {
      throw new Error(`JOURNEY_RUN_ID="${pinned}" inválido (use [a-z0-9-], 3..31 chars)`);
    }
    return pinned;
  }
  const suffix = Math.random().toString(36).slice(2, 6);
  return `${Date.now().toString(36)}${suffix}`;
}

/** A port nobody is listening on right now; compose publishes nginx on it for the host-side probes. */
function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.on('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

/**
 * Re-copies the files the browser executes (and the journey compose file that feeds it) into the
 * run's copy. Fresh boots do it as part of the deploy; `reuse` does it too, so the fast loop runs
 * the checkout's CURRENT driver — a stack preserved for the loop is state, the driver is not.
 */
async function refreshDriver(sourceDir, stackDir) {
  await mkdir(path.join(stackDir, 'scripts/journey-lib'), { recursive: true });
  for (const file of ['journey-watch.mjs', 'journey-lib/hops.mjs', 'journey-lib/report.mjs']) {
    await cp(path.join(sourceDir, 'scripts', file), path.join(stackDir, 'scripts', file));
  }
  await cp(path.join(sourceDir, 'docker-compose.journey.yml'), path.join(stackDir, 'docker-compose.journey.yml'));
}

/** Copies the deploy (compose files + bind sources) into the run directory. */
async function copyStack(sourceDir, stackDir) {
  await mkdir(stackDir, { recursive: true });
  for (const file of COMPOSE_FILES) {
    await cp(path.join(sourceDir, file), path.join(stackDir, file));
  }
  for (const dir of STACK_DIRS) {
    // Only what compose needs: local caches (`.ruff_cache`, `__pycache__`) are owned by whoever ran
    // the tools and are unreadable to another uid — the CI runner runs as 1001 and the checkout is
    // 1000, so copying them fails the run before it starts.
    await cp(path.join(sourceDir, dir), path.join(stackDir, dir), {
      recursive: true,
      filter: (source) => !CACHE_SEGMENTS.some((segment) => source.split(path.sep).includes(segment)),
    });
  }
  await mkdir(path.join(stackDir, 'transmission/config'), { recursive: true });
  await cp(
    path.join(sourceDir, 'transmission/settings.template.json'),
    path.join(stackDir, 'transmission/config/settings.json'),
  );
  // The hub mounts this file even with the proxy off (`${HUB_PROXY:-}` keeps it disabled); without
  // the file Docker would create a directory in its place.
  await cp(path.join(sourceDir, 'scripts/proxy.json'), path.join(stackDir, 'proxy.json'));

  // The browser runs from the copy (`./:/work` in docker-compose.journey.yml), so the driver it
  // executes is the one of this checkout, frozen for the run.
  await refreshDriver(sourceDir, stackDir);

  // What setup.sh renders at deploy time, rendered here for the same flavor (plex + anime + player +
  // translator). The nginx conf already carries the player route, so the generated artifact is the
  // flavor conf itself — no overlay of LAN names or netns in an isolated run.
  await cp(path.join(stackDir, 'nginx/nginx.conf'), path.join(stackDir, 'nginx/nginx.generated.conf'));
  await exec('python3', [
    path.join(sourceDir, 'scripts/events-render.py'),
    path.join(sourceDir, 'scripts/events.json'),
    path.join(stackDir, 'events.json'),
    '--stack', 'plex',
    '--with', 'translator',
    '--with', 'anideck',
    '--anime',
    // No media server and no Sonarr in this run: their subscribers would be delivery that can
    // never work, which the hub would retry four times per event.
    '--without', 'plex',
    '--without', 'sonarr',
  ]);
}

/** Waits until the ingress answers for `anime.localhost` — i.e. nginx is routing to a live tracker. */
function nginxWait() {
  return Wait.forHttp('/health', 80)
    .withHeaders({ Host: 'anime.localhost' })
    .forStatusCode(200)
    .withStartupTimeout(240_000);
}

/**
 * Waits until the hub answers its own `/health` from inside the container.
 *
 * Not `Wait.forHttp('/health', 8095)`: the hub deliberately publishes no host port (the LAN reaches
 * it through the ingress), and the http strategy resolves the *published* port — with none it can
 * never answer. Running curl inside the container proves the same thing the stack's healthcheck does.
 */
function hubWait() {
  return Wait.forSuccessfulCommand('curl -fsS http://127.0.0.1:8095/health').withStartupTimeout(180_000);
}

/** Compose files with absolute paths, so the run can live in any directory. */
function composeArgs(stackDir, project) {
  return ['-p', project, ...COMPOSE_FILES.flatMap((file) => ['-f', path.join(stackDir, file)])];
}

/** The compose environment shared by `up()` and the browser `run` — one source, no drift. */
function composeEnvironment(values) {
  return Object.fromEntries(Object.entries(values).map(([key, value]) => [key, String(value)]));
}

/**
 * The state file naming the stack a `--reuse` or `--down` resolves.
 *
 * `JOURNEY_STATE_FILE` pins it per lane: two runs on the same machine (a CI runner hosts several
 * jobs) would otherwise share one pointer, and lane B's `--reuse` would drive lane A's stack.
 */
function statePointer(tmpRoot) {
  const pinned = (process.env.JOURNEY_STATE_FILE || '').trim();
  return pinned !== '' ? path.resolve(pinned) : path.join(tmpRoot, 'journey-current.json');
}

/** The state a `reuse` run (and a later `fresh` run reporting its predecessor) reads back. */
async function readState(stateFile) {
  try {
    return JSON.parse(await readFile(stateFile, 'utf8'));
  } catch {
    return null;
  }
}

/** Fresh boots (and tears down) a stack; reuse only resolves and validates the last one. */
export async function startStack({ fresh = true, reuse = false, keep = false } = {}) {
  if (fresh === reuse) throw new Error('startStack precisa de exatamente um modo: fresh ou reuse');
  const sourceDir = resolveStackDir();
  const tmpRoot = (process.env.JOURNEY_TMP || '/tmp').replace(/\/+$/, '');
  const pointer = statePointer(tmpRoot);
  const pointerState = await readState(pointer);

  if (reuse) return reuseStack(pointerState);
  return bootStack({ sourceDir, tmpRoot, pointer, pointerState, keep });
}

/** `reuse`: nothing is created and nothing is dropped — the stack and its data stay as they are. */
async function reuseStack(state) {
  if (!state || !state.project) {
    throw new Error('nenhum ambiente para reaproveitar — rode uma vez sem --reuse primeiro');
  }
  const { baseUrl, port } = state;
  let listing = '';
  try {
    listing = (await exec('docker', ['ps', '--filter', `label=com.docker.compose.project=${state.project}`, '--format', '{{.Names}}'])).stdout.trim();
  } catch {
    listing = '';
  }
  if (listing === '') {
    throw new Error(`o ambiente ${state.project} não está de pé — rode sem --reuse para subir outro`);
  }
  // The driver (and its compose file) come from the checkout as it is NOW: the loop exists to run
  // the current code against a stack that is already warm.
  await refreshDriver(resolveStackDir(), state.stackDir).catch(() => {});
  const health = await request(baseUrl, { pathname: '/health' }).catch((error) => ({ status: 0, text: error.message }));
  if (health.status !== 200) {
    throw new Error(`${baseUrl} (Host: anime.localhost) respondeu ${health.status}${health.text ? ` (${String(health.text).slice(0, 120)})` : ''}`);
  }
  const names = listing.split('\n').filter(Boolean).sort();
  return {
    fresh: false,
    reused: true,
    id: state.id,
    project: state.project,
    runDir: state.runDir,
    stackDir: state.stackDir,
    mediaDir: state.mediaDir,
    dbPath: state.dbPath,
    baseUrl,
    port,
    ingressUrl: 'http://anime.localhost',
    edgeIp: await containerIp(state.project, 'nginx'),
    seriesId: state.seriesId,
    seriesTitle: state.seriesTitle,
    // What a reuse run has to announce again: the same file, season and download row the seed
    // created. Without them the run could not produce a `subtitle.status` of its own.
    file: state.file,
    season: state.season,
    episodeNumber: state.episodeNumber,
    downloadId: state.downloadId,
    services: state.services || JOURNEY_SERVICES,
    containers: names,
    environment: state.environment || {},
    composeArgs: composeArgs(state.stackDir, state.project),
    // `reuse` preserves state on purpose: stopping here would erase the fast loop's whole point.
    stop: async () => ({ removed: false, containers: names }),
  };
}

/** IP of one container in the run's own network — what the browser needs to resolve the ingress. */
async function containerIp(project, service, prefix = `${project}-`) {
  const name = `${prefix}${service}`;
  const network = `${project}_media_net`;
  try {
    const { stdout } = await exec('docker', [
      'inspect', '-f', `{{(index .NetworkSettings.Networks "${network}").IPAddress}}`, name,
    ]);
    return stdout.trim();
  } catch {
    return '';
  }
}

async function bootStack({ sourceDir, tmpRoot, pointer, pointerState, keep }) {
  const id = newRunId();
  const project = `journey-${id}`;
  const runDir = path.join(tmpRoot, `journey-${id}`);
  const stackDir = path.join(runDir, 'stack');
  const mediaDir = path.join(runDir, 'media');
  const downloadsDir = path.join(runDir, 'downloads');
  const hubData = path.join(runDir, 'hub-data');
  const animeData = path.join(runDir, 'anime-data');

  await mkdir(mediaDir, { recursive: true });
  await mkdir(downloadsDir, { recursive: true });
  await mkdir(hubData, { recursive: true });
  await mkdir(animeData, { recursive: true });
  await copyStack(sourceDir, stackDir);

  const httpPort = await freePort();
  const altPort = await freePort();
  const environment = composeEnvironment({
    // Critical: every container_name in the compose files is `${NAME_PREFIX:-}<service>`. An empty
    // prefix would make this run fight prod for exactly the same names.
    NAME_PREFIX: `${project}-`,
    NGINX_HTTP_PORT: httpPort,
    NGINX_ALT_PORT: altPort,
    PUID: process.getuid ? process.getuid() : 1000,
    PGID: process.getgid ? process.getgid() : 1000,

    MEDIA_DIR: mediaDir,
    DOWNLOAD_DIR: downloadsDir,
    ANIME_DATA: animeData,
    HUB_DATA: hubData,
    HUB_EVENTS: path.join(stackDir, 'events.json'),
    HUB_PROXY_FILE: path.join(stackDir, 'proxy.json'),

    HUB_IMAGE: process.env.HUB_IMAGE || 'event-hub:local',
    HUB_EXECUTOR_IMAGE: process.env.HUB_EXECUTOR_IMAGE || 'hub-executor:local',
    HUB_SCRIPTS_DIR: path.join(sourceDir, 'executor/scripts'),
    // The short compose name does not resolve through the Docker API, which is how the hub spawns a
    // command; it has to be told the real network of THIS project.
    HUB_EXECUTOR_NETWORK: `${project}_media_net`,
    // JOURNEY_API_IMAGE is the journey's own name for the tracker api: the image is not built here
    // (the tracker source is another repo), so a run against a published tag names it without
    // borrowing the e2e-anime variable, which gates a different job.
    ANIME_IMAGE: process.env.JOURNEY_API_IMAGE || process.env.ANIME_IMAGE || 'anideck-api:local',
    ANIME_DIR: path.resolve(sourceDir, '..', 'AniDeck'),
    // The local player build, so a run never pulls a release just to prove the click.
    PLAYER_IMAGE: process.env.JOURNEY_PLAYER_IMAGE || 'ghcr.io/ravileal/liveplay',
    PLAYER_VERSION: process.env.JOURNEY_PLAYER_VERSION || 'v0.6.21',
    PLAYER_TOKEN: '',
  });
  const compose = new DockerComposeEnvironment(stackDir, COMPOSE_FILES)
    .withProjectName(project)
    // `--keep` hands ownership of the stack to the operator: with the reaper registered the stack
    // would be wiped the moment this process exits, which is exactly what the local loop needs to
    // survive. Every other mode keeps the reaper as the safety net.
    .withAutoCleanup(!keep)
    .withEnvironment(environment)
    .withWaitStrategy('nginx', nginxWait())
    .withWaitStrategy('hub', hubWait())
    .withStartupTimeout(300_000);

  const services = journeyServices();
  const startedAt = Date.now();
  let started;
  try {
    started = services ? await compose.up(services) : await compose.up();
  } catch (error) {
    // `compose` is the builder (`DockerComposeEnvironment`): it has no `down()` — only the object
    // `up()` returns has one, and that object does not exist when `up` is what failed. The project
    // containers are already torn down by testcontainers' own compose client on a failed `up`; what
    // it cannot know about is this run's volumes and directory, so only those are cleaned here.
    //
    // The original message is the whole point of the catch (a missing tag, a service that never
    // answered), so the cleanup is best-effort and never replaces it: `removeProjectVolumes` and
    // `removeRunDir` swallow their own errors, and the thrown error is the one from `up`.
    await removeProjectVolumes(project);
    if (!keep) await removeRunDir(runDir);
    throw error;
  }
  const bootMs = Date.now() - startedAt;

  const edgeIp = await containerIp(project, 'nginx');
  const state = {
    id,
    project,
    runDir,
    stackDir,
    mediaDir,
    dbPath: path.join(animeData, 'anideck.db'),
    port: httpPort,
    baseUrl: `http://127.0.0.1:${httpPort}`,
    ingressUrl: 'http://anime.localhost',
    edgeIp,
    services: services || 'all',
    environment,
    composeFiles: COMPOSE_FILES.map((file) => path.join(stackDir, file)),
    bootMs,
    createdAt: new Date().toISOString(),
    previousRun: pointerState ? { id: pointerState.id, runDir: pointerState.runDir } : null,
  };
  await writeFile(path.join(runDir, 'state.json'), `${JSON.stringify(state, null, 2)}\n`);
  await writeFile(pointer, `${JSON.stringify(state, null, 2)}\n`);

  const stop = async ({ keepDir = false } = {}) => {
    const result = await started.down({ removeVolumes: true });
    await removeProjectVolumes(project);
    if (!keepDir) await removeRunDir(runDir);
    // The pointer only ever names a live stack: a torn-down run must not be offered to --reuse.
    const current = await readState(pointer);
    if (current && current.id === id) await rm(pointer, { force: true }).catch(() => {});
    return { removed: true, keptDir: keepDir ? runDir : null, ...result };
  };

  return {
    fresh: true,
    reused: false,
    id,
    project,
    runDir,
    stackDir,
    mediaDir,
    dbPath: state.dbPath,
    baseUrl: state.baseUrl,
    port: httpPort,
    ingressUrl: state.ingressUrl,
    edgeIp,
    seriesId: null,
    services: services || 'all',
    environment,
    bootMs,
    previousRun: state.previousRun,
    composeArgs: composeArgs(stackDir, project),
    stop,
  };
}

/** Volumes of this project, removed by name: `down -v` skips volumes only a profiled service uses. */
async function removeProjectVolumes(project) {
  const { stdout } = await exec('docker', [
    'volume', 'ls', '-q', '--filter', `label=com.docker.compose.project=${project}`,
  ]).catch(() => ({ stdout: '' }));
  const names = stdout.trim().split('\n').filter(Boolean);
  if (names.length > 0) await exec('docker', ['volume', 'rm', ...names]).catch(() => {});
}

/** Removes a run directory: root-owned files (hub data, player HLS) go through a throwaway container. */
async function removeRunDir(runDir) {
  try {
    await rm(runDir, { recursive: true, force: true });
    return;
  } catch {
    // fall through: the hub runs as root and leaves a backup it owns
  }
  await exec('docker', ['run', '--rm', '-v', `${runDir}:/w`, 'alpine:latest', 'sh', '-c', 'rm -rf /w/* /w/.[!.]*'])
    .catch(() => {});
  await rm(runDir, { recursive: true, force: true }).catch(() => {});
}

/** Persists what a later `--reuse` needs (the seeded series), in both the run dir and the pointer. */
export async function saveState(patch) {
  const tmpRoot = (process.env.JOURNEY_TMP || '/tmp').replace(/\/+$/, '');
  for (const file of [path.join(patch.runDir, 'state.json'), statePointer(tmpRoot)]) {
    const current = (await readState(file)) || {};
    await writeFile(file, `${JSON.stringify({ ...current, ...patch }, null, 2)}\n`);
  }
}

/** Tears down the stack `--reuse` would resolve, and its directory. `--down` is the closing move. */
export async function dropStack() {
  const tmpRoot = (process.env.JOURNEY_TMP || '/tmp').replace(/\/+$/, '');
  const pointer = statePointer(tmpRoot);
  const state = await readState(pointer);
  // Idempotent on purpose: `--down` runs in the `always()` step of CI, where a green run has
  // already torn itself down and there is nothing left to drop.
  if (!state || !state.project) return { project: null, runDir: null };
  await exec(
    'docker',
    ['compose', '-p', state.project, ...(state.composeFiles || []).flatMap((file) => ['-f', file]), '--profile', 'journey', 'down', '-v', '--remove-orphans'],
    { env: { ...process.env, ...(state.environment || {}) } },
  ).catch(() => {});
  await removeProjectVolumes(state.project);
  await removeRunDir(state.runDir);
  await rm(pointer, { force: true }).catch(() => {});
  return { project: state.project, runDir: state.runDir };
}
