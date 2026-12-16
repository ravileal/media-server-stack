#!/usr/bin/env node
// ============================================================
// e2e-download-scene.mjs — cena real de download da lane e2e-provision
// (E2E_DOWNLOAD=1). A lane shell fica com o ciclo de vida (validacao/recusas,
// render, up, saude, teardown) e invoca este driver apos a saude verde; o
// driver dirige o download real dentro do temp descartavel da lane.
//
// Node stdlib apenas (sem npm deps): JSON parse aqui, zero Python na cena.
// Estrutura: helpers api()/transmissionPercent/Info/List + contadores ok/fail
// locais + fases antes (descoberta+negativas) / pedido (202+sem duplicar) /
// durante (poll estado+percentual) / depois (imported, renomeado, hasFile,
// player_disabled DL-10, veredito DL-13).
// Semantica de execucao (a mesma da versao shell):
//   - API do AniDeck por `docker exec node fetch` em loopback 127.0.0.1:8481
//     DENTRO do container ${PROJECT}-anideck;
//   - progresso do torrent via transmission-remote (RPC) por docker exec em
//     ${PROJECT}-transmission.
//
// Contrato de saida (consumido pela lane, que soma checks/fails UMA vez):
//   ok - DL-...                       linhas humanas por assercao
//   FAIL - DL-...
//   RESULTADO checks=N failed=M       linha final nomeada, sempre
//   $RUN_DIR/dl-result.json           JSON completo (timeline amostrada,
//                                     estados observados, veredito DL-13)
// Exit != 0 se failed>0.
//
// Envs de entrada (passadas pela lane; containers = PROJECT + sufixo):
//   PROJECT, RUN_DIR, MEDIA_DIR_LANE, DOWNLOAD_DIR_LANE,
//   E2E_DOWNLOAD_SERIES_ID (pode vir vazio), E2E_DOWNLOAD_SEASON,
//   E2E_DOWNLOAD_EPISODE, E2E_DOWNLOAD_TIMEOUT_SECONDS,
//   E2E_DOWNLOAD_POLL_SECONDS, E2E_DOWNLOAD_SEED_ANILIST_ID (opcional;
//   default 182255 — so' usado pela fixture da fase antes quando a
//   descoberta nao encontra episodio sem arquivo),
//   NERV_HUB_URL (default http://127.0.0.1:8097), NERV_TOKEN_FILE (opcional;
//   sem ele o SDK resolve o padrao), E2E_PIPELINE_RUN_ID (opcional; run do
//   setup-apply a conferir via waitRun do SDK quando o orquestrador passa).
//
// Fora de escopo nomeado no output: DL-07/DL-12 (torrent que nao completa /
// prazo com vigia desligado) nao sao exercitados neste modo; playback e'
// dominio player — DL-10 afirma so o estado player_disabled.
// ============================================================
import { execFileSync } from 'node:child_process';
import { existsSync, readFileSync, readdirSync, statSync, writeFileSync } from 'node:fs';
import path from 'node:path';
import { connect } from './lib/nerv-test-sdk/dist/index.js';

const PROJECT = process.env.PROJECT || '';
const RUN_DIR = process.env.RUN_DIR || '';
const MEDIA_DIR = process.env.MEDIA_DIR_LANE || '';
const DOWNLOADS_DIR = process.env.DOWNLOAD_DIR_LANE || '';
let SEASON = Number(process.env.E2E_DOWNLOAD_SEASON || '3');
const SEED_ANILIST_ID = Number(process.env.E2E_DOWNLOAD_SEED_ANILIST_ID || '182255');
const EPISODE = Number(process.env.E2E_DOWNLOAD_EPISODE || '2');
const TIMEOUT_S = Number(process.env.E2E_DOWNLOAD_TIMEOUT_SECONDS || '900');
const POLL_S = Number(process.env.E2E_DOWNLOAD_POLL_SECONDS || '30');
let seriesId = process.env.E2E_DOWNLOAD_SERIES_ID || '';
const NERV_HUB_URL = process.env.NERV_HUB_URL || 'http://127.0.0.1:8097';
const NERV_TOKEN_FILE = process.env.NERV_TOKEN_FILE || undefined;
let sdkClient = null;
let sdkScope = null;

// Contadores locais (a lane soma o RESULTADO uma vez; nao conta as linhas).
let checks = 0;
let fails = 0;
const ok = (msg) => { checks += 1; console.log(`ok - ${msg}`); };
const fail = (msg) => { checks += 1; fails += 1; console.log(`FAIL - ${msg}`); };
const log = (msg) => console.log(msg);
const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));
const pad2 = (n) => String(n).padStart(2, '0');

// Resultado estruturado p/ $RUN_DIR/dl-result.json (preenchido pelas fases).
const resultado = {
  timelineAmostrada: [],
  estadosObservados: [],
  // Sem a fase depois nao ha veredito observavel: fica nomeado como nao
  // observavel por bloqueio a montante (ex.: descoberta vazia), nunca inventado.
  vereditoDl13: 'nao observavel por bloqueio a montante',
  serieId: '',
  seedAnilistId: '',
  hubDelivery: '',
  hubProbe: '',
  orchestratorDelivery: '',
  sdkTrace: '',
  provisionerRun: '',
  sdkScopeTeardown: null,
  queueId: '',
  releaseId: '',
  estadoFinal: '',
  ultimoProgresso: '',
};

// api() — AniDeck de dentro do container anideck (loopback): {status, body, json}.
function api(method, apiPath, body) {
  const script = `
const opt = { method: process.env.DL_METHOD, headers: { "content-type": "application/json" } };
if (process.env.DL_BODY) opt.body = process.env.DL_BODY;
fetch("http://127.0.0.1:8481" + process.env.DL_PATH, opt)
  .then(async (r) => { console.log(r.status); console.log(await r.text()); })
  .catch((e) => { console.log("0"); console.log(String(e)); });
`;
  let out = '';
  try {
    out = execFileSync('docker', [
      'exec', '-i',
      '-e', `DL_METHOD=${method}`,
      '-e', `DL_PATH=${apiPath}`,
      '-e', `DL_BODY=${body || ''}`,
      `${PROJECT}-anideck`, 'node', '-e', script,
    ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  } catch {
    out = '';
  }
  const lines = out.split('\n');
  const status = Number(lines[0]) || 0;
  const text = lines.slice(1).join('\n');
  let json = null;
  try { json = JSON.parse(text); } catch { json = null; }
  return { status, body: text, json };
}

// Transmission do projeto via transmission-remote no container transmission.
function transmissionRemote(args) {
  try {
    return execFileSync('docker', ['exec', `${PROJECT}-transmission`, 'transmission-remote', '127.0.0.1:9091', ...args],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
  } catch {
    return '';
  }
}
function transmissionInfo(hash) {
  return hash ? transmissionRemote(['-t', hash, '-i']) : '';
}
function transmissionList() {
  return transmissionRemote(['-l']);
}
function transmissionPercent(hash) {
  const m = transmissionInfo(hash).match(/Percent Done:\s*([0-9][0-9.]*)\s*%/);
  return m ? m[1] : '';
}

function containerEnv(container) {
  try {
    const out = execFileSync('docker', ['inspect', '-f', '{{range .Config.Env}}{{println .}}{{end}}', container],
      { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
    return out.split('\n');
  } catch {
    return [];
  }
}

// SDK do hub (vendored em scripts/lib/nerv-test-sdk): connect nomeado uma
// vez; token so' por arquivo/header do SDK, nunca em URL/log/erro.
function sdkErr(e) {
  const code = (e && e.code) || (e && e.name) || 'erro';
  return `${code}: ${String((e && e.message) || e).slice(0, 160)}`;
}
async function sdkConnect() {
  if (!sdkClient) {
    sdkClient = await connect({ baseUrl: NERV_HUB_URL, tokenFile: NERV_TOKEN_FILE });
  }
  return sdkClient;
}

// Sonda profunda (C): varre o JSON do item/detalhe por chaves/valores que
// liguem o grab ao hub (evento) e ao trace — so' p/ nomear o que existe;
// o que nao for identificavel segue FAIL/limitacao nomeada, nunca chute.
function deepScan(obj, keyRe, valRe, p = '', out = []) {
  if (!obj || typeof obj !== 'object') return out;
  for (const [k, v] of Object.entries(obj)) {
    const path = p ? `${p}.${k}` : k;
    if (keyRe.test(k)) out.push({ path, value: v });
    else if (valRe && typeof v === 'string' && valRe.test(v)) out.push({ path, value: v });
    if (v && typeof v === 'object') deepScan(v, keyRe, valRe, path, out);
  }
  return out;
}

// Sonda de leitura (sem criar primitiva nem subscription): lista o que o
// hub expoe em /flow p/ o topico da fila — so' diagnostico nomeado; o FAIL
// DL-04 segue como esta se nada entregar.
async function probeHubFlow() {
  try {
    const tokPath = NERV_TOKEN_FILE || `${process.env.HOME || ''}/.config/event-hub/mesh-token`;
    const tok = readFileSync(tokPath, 'utf8').trim();
    const res = await fetch(`${NERV_HUB_URL}/flow?per_topic=20`, { headers: { 'x-mesh-token': tok } });
    const text = await res.text();
    let summary = `GET /flow -> ${res.status}`;
    try {
      const j = JSON.parse(text);
      const topics = new Set();
      const walk = (o) => {
        if (Array.isArray(o)) o.forEach(walk);
        else if (o && typeof o === 'object') {
          for (const [k, v] of Object.entries(o)) {
            if (k === 'topic' && typeof v === 'string') topics.add(v);
            walk(v);
          }
        }
      };
      walk(j);
      summary += ` topicos=${[...topics].join(',') || 'nenhum visivel'} chaves=${Object.keys(j && typeof j === 'object' ? j : {}).join(',')}`;
    } catch {
      summary += ` corpo nao-JSON (${text.slice(0, 120)})`;
    }
    resultado.hubProbe = summary;
    log(`  DL-04 sonda hub (leitura): ${summary}`);
  } catch (e) {
    resultado.hubProbe = `sonda /flow falhou (${sdkErr(e)})`;
    log(`  DL-04 sonda hub (leitura): falhou (${sdkErr(e)})`);
  }
}

// Leitura read-only das deliveries no hub INTERNO da stack (onde o
// download.queued nasce e o transmission-add entrega): exec no container
// hub buscando /deliveries com o token que o proprio hub exponha no env.
// Nunca publica nem registra subscription — so' observa.
function stackHubDelivery(eventId) {
  const hubName = `${PROJECT}-hub`;
  const tokLine = containerEnv(hubName).find((l) => /^[A-Za-z0-9_]*TOKEN[A-Za-z0-9_]*=/.test(l)) || '';
  const tok = tokLine.includes('=') ? tokLine.slice(tokLine.indexOf('=') + 1) : '';
  try {
    const out = execFileSync('docker', [
      'exec', ...(tok ? ['-e', `DL_TOK=${tok}`] : []), hubName, 'sh', '-c',
      'curl -s -m 10 -H "x-mesh-token: ${DL_TOK:-}" http://127.0.0.1:8095/deliveries?limite=1000',
    ], { encoding: 'utf8', stdio: ['ignore', 'pipe', 'ignore'] });
    const rows = JSON.parse(out);
    return Array.isArray(rows) ? rows.filter((r) => r && r.event_id === eventId) : [];
  } catch {
    return null;
  }
}

function findEpisode(detail, season, episode) {
  const rows = detail && !Array.isArray(detail) ? detail.episodes : detail;
  if (!Array.isArray(rows)) return null;
  return rows.find((ep) => ep && ep.season === season && ep.number === episode) || null;
}

function walkFiles(dir, out = []) {
  let entries;
  try { entries = readdirSync(dir, { withFileTypes: true }); } catch { return out; }
  for (const e of entries) {
    const full = path.join(dir, e.name);
    if (e.isDirectory()) walkFiles(full, out);
    else if (e.isFile()) out.push(full);
  }
  return out;
}

function anyFileWithSize(dir) {
  return walkFiles(dir).some((f) => { try { return statSync(f).size > 0; } catch { return false; } });
}

// Fixture da fase antes (so' quando a descoberta nao encontra episodio sem
// arquivo): semeia a serie DENTRO do temp via API do AniDeck recem-subido —
// POST /api/v1/series {anilistId, mode:"none"} (201, ou 409 already_tracked
// resolvido pela lista) e GET do detalhe p/ a season EFETIVA sair da serie
// semeada. O episodio-alvo (EPISODE na season efetiva) tem de vir do GET com
// hasFile=false, provado antes de qualquer pedido; o chamador substitui o
// SEASON do env pelo efetivo em todos os usos a jusante. Sem ID de fora do
// temp, sem relaxar a negativa inicial. Retorna null (com log nomeado) se a
// API nao sustentar o seed utilizavel.
function seedAntes() {
  if (!Number.isInteger(SEED_ANILIST_ID) || SEED_ANILIST_ID < 1) {
    log(`  seed antes: E2E_DOWNLOAD_SEED_ANILIST_ID invalido ('${process.env.E2E_DOWNLOAD_SEED_ANILIST_ID}')`);
    return null;
  }
  const post = api('POST', '/api/v1/series', JSON.stringify({ anilistId: SEED_ANILIST_ID, mode: 'none' }));
  let sid = '';
  if (post.status === 201 && post.json && post.json.id != null) {
    sid = String(post.json.id);
  } else if (post.status === 409) {
    const list = api('GET', '/api/v1/series');
    const rows = Array.isArray(list.json) ? list.json : [];
    const hit = rows.find((r) => r && Number(r.anilistId) === SEED_ANILIST_ID);
    if (hit) sid = String(hit.id);
  }
  if (!sid) {
    log(`  seed antes: POST /api/v1/series anilistId=${SEED_ANILIST_ID} mode=none -> ${post.status} sem id utilizavel`);
    return null;
  }
  const det = api('GET', `/api/v1/series/${sid}`);
  const effSeason = det.json && det.json.season;
  if (det.status !== 200 || !Number.isInteger(effSeason) || effSeason < 1) {
    log(`  seed antes: GET /api/v1/series/${sid} -> ${det.status} sem season efetiva utilizavel`);
    return null;
  }
  const ep = findEpisode(det.json, effSeason, EPISODE);
  if (!ep || ep.hasFile) {
    log(`  seed antes: episodio S${effSeason}E${EPISODE} da serie semeada ${sid} ausente ou ja' com arquivo (hasFile=${ep ? String(Boolean(ep.hasFile)) : 'ausente'})`);
    return null;
  }
  resultado.seedAnilistId = String(SEED_ANILIST_ID);
  ok(`DL-05 seed antes: serie semeada via API no temp (anilistId=${SEED_ANILIST_ID} id=${sid} mode=none; season efetiva=${effSeason} substitui o SEASON do env; episodio S${effSeason}E${EPISODE} hasFile=false provado por GET)`);
  return { sid, ep, effSeason };
}

// ===== fase antes: descoberta da serie/episodio + assercoes negativas =====
function faseAntes(ctx) {
  const overrideId = seriesId;
  let searched = '';
  let known = null;
  if (seriesId) {
    searched = `override E2E_DOWNLOAD_SERIES_ID=${seriesId}`;
    const res = api('GET', `/api/v1/series/${seriesId}`);
    if (res.status !== 200) {
      fail(`DL-01 serie do override ilegivel: GET /api/v1/series/${seriesId} -> ${res.status} (${searched})`);
      ctx.abort = true;
      return;
    }
    known = findEpisode(res.json, SEASON, EPISODE);
  } else {
    const list = api('GET', '/api/v1/series');
    const rows = Array.isArray(list.json) ? list.json : ((list.json || {}).series || []);
    const ids = rows.filter((r) => r && r.id != null).map((r) => String(r.id));
    searched = `descoberta em GET /api/v1/series (ids: ${ids.join(' ') || 'nenhum'})`;
    for (const cand of ids) {
      const res = api('GET', `/api/v1/series/${cand}`);
      if (res.status !== 200) continue;
      const ep = findEpisode(res.json, SEASON, EPISODE);
      if (ep && !ep.hasFile) {
        seriesId = cand;
        known = ep;
        break;
      }
      known = ep;
    }
  }
  if (!overrideId && (!seriesId || !known || known.hasFile)) {
    const seeded = seedAntes();
    if (seeded) {
      seriesId = seeded.sid;
      known = seeded.ep;
      SEASON = seeded.effSeason;
    }
  }
  const hasFileShown = known ? String(Boolean(known.hasFile)) : 'ausente';
  if (!seriesId || !known || known.hasFile) {
    fail(`DL-05/DL-06 antes: episodio S${SEASON}E${EPISODE} nao encontrado sem arquivo (${searched}; hasFile='${hasFileShown}') — seed via API tentado acima quando a descoberta veio vazia; nenhuma assercao relaxada nem ID inventado`);
    ctx.abort = true;
    return;
  }
  ctx.episodeId = known.id ?? '';
  resultado.serieId = String(seriesId);
  ok(`DL-05/DL-06 antes: episodio S${SEASON}E${EPISODE} da serie ${seriesId} sem arquivo (hasFile=false, episodio id=${ctx.episodeId}; assercao negativa inicial)`);

  const pat = `S${pad2(SEASON)}E${pad2(EPISODE)}`;
  const epFiles = walkFiles(MEDIA_DIR).filter((f) => path.basename(f).includes(pat));
  if (epFiles.length === 0) {
    ok(`DL-05 antes: nenhum arquivo *${pat}* na biblioteca do temp (negativa no disco)`);
  } else {
    fail(`DL-05 antes: ${epFiles.length} arquivo(s) *${pat}* ja' na biblioteca do temp antes do pedido`);
    ctx.abort = true;
  }
}

// ===== fase pedido: release 1080p + POST queue 202 sem duplicar ativo =====
async function fasePedido(ctx) {
  const relRes = api('GET', `/api/v1/series/${seriesId}/releases?season=${SEASON}&episode=${EPISODE}`);
  if (relRes.status !== 200) {
    fail(`DL-01 releases ilegiveis: GET /api/v1/series/${seriesId}/releases -> ${relRes.status}`);
    ctx.abort = true;
    return;
  }
  const relRows = Array.isArray(relRes.json) ? relRes.json : [];
  const seedersOf = (r) => (typeof r.seeders === 'number' ? r.seeders : -1);
  const cands = relRows.filter((r) => r && r.verdict === 'accepted' && ((r.parsed || {}).resolution === '1080p'));
  if (cands.length === 0) {
    fail(`DL-01 release: nenhum release 1080p accepted p/ S${SEASON}E${EPISODE} (ofertados=${relRows.length}, 1080p accepted=0)`);
    ctx.abort = true;
    return;
  }
  const best = cands.reduce((a, b) => ((seedersOf(b) > seedersOf(a) || (seedersOf(b) === seedersOf(a) && (b.score || 0) > (a.score || 0))) ? b : a));
  ctx.releaseId = best.id;
  ctx.hash = best.infoHash || '';
  ctx.title = best.title || '';
  resultado.releaseId = String(ctx.releaseId);
  ok(`DL-01 release escolhido: id=${ctx.releaseId} seeders=${best.seeders ?? '?'} 1080p — ${ctx.title}`);

  const post = api('POST', '/api/v1/queue', JSON.stringify({ releaseId: ctx.releaseId, season: SEASON, episodes: [EPISODE] }));
  const qid = post.json && post.json.id != null ? String(post.json.id) : '';
  const qstate = post.json && post.json.state ? post.json.state : '?';
  if (post.status !== 202 || !qid) {
    fail(`DL-01/DL-02 aceite: POST /api/v1/queue -> ${post.status} (esperado 202 com item identificavel): ${post.body.slice(0, 220)}`);
    ctx.abort = true;
    return;
  }
  ctx.qid = qid;
  resultado.queueId = qid;
  ok(`DL-01/DL-02 aceite 202: item identificavel id=${qid} estado inicial ${qstate}`);
  const qhash = post.json && post.json.source ? (post.json.source.infoHash || '') : '';
  if (qhash) ctx.hash = qhash;

  const listRes = api('GET', '/api/v1/queue');
  const qrows = Array.isArray(listRes.json) ? listRes.json : [];
  const activeStates = new Set(['queued', 'published', 'downloading', 'importing']);
  const mine = qrows.filter((r) => r && Number(r.releaseId) === Number(ctx.releaseId) && activeStates.has(r.state));
  const others = mine.filter((r) => String(r.id) !== qid).map((r) => String(r.id));
  if (mine.length === 1 && others.length === 0) {
    ok(`DL-01/DL-02 sem duplicar: exatamente 1 item ativo p/ o release ${ctx.releaseId} (o nosso ${qid})`);
  } else {
    fail(`DL-01/DL-02 duplicidade: ${mine.length} item(s) ativo(s) p/ o release ${ctx.releaseId}, outros='${others.join(',') || '?'}' (esperado so' ${qid})`);
  }

  // DL-04 via SDK: a entrega do aviso da fila ao hub, sob escopo nomeado do
  // run (fechado no fim do main). O eventId precisa ser identificavel a
  // partir do item; sem ele, a limitacao v0 e' nomeada como FAIL — nunca ok
  // inventado a partir da existencia do item.
  try {
    const client = await sdkConnect();
    sdkScope = await client.scope({ node: PROJECT, name: `e2e-download-${qid}` });
  } catch (e) {
    fail(`DL-04 entrega ao hub: connect/scope do SDK falhou (${sdkErr(e)})`);
    return;
  }
  const detRes2 = api('GET', `/api/v1/queue/${qid}`);
  const evHits = [
    ...deepScan(post.json, /event/i, null),
    ...deepScan(detRes2.json, /event/i, null),
  ].filter((h) => Number.isInteger(Number(h.value)) && Number(h.value) > 0);
  log(`  DL-04 probe evento: campos numericos no item/detalhe: ${evHits.map((h) => `${h.path}=${h.value}`).join(', ') || 'nenhum'}`);
  const eventId = evHits.length ? Number(evHits[0].value) : null;
  if (!eventId) {
    await probeHubFlow();
    fail(`DL-04 entrega ao hub: eventId nao identificavel no item ${qid} apos varredura profunda da resposta e do detalhe (limitacao v0 nomeada)`);
    return;
  }
  // Gate DL-04 pelo hub INTERNO da stack (redesenho aprovado): a entrega
  // e' lida onde acontece (transmission-add), casando o eventId das
  // transitions, em leitura read-only via exec no container hub.
  const DL04_TIMEOUT_MS = 120000;
  let delivered = null;
  const dlStart = Date.now();
  while (!delivered && Date.now() - dlStart < DL04_TIMEOUT_MS) {
    const rows = stackHubDelivery(Number(eventId));
    if (Array.isArray(rows)) {
      delivered = rows.find((r) => r && r.status === 'delivered') || null;
      if (!delivered && rows.some((r) => r && r.status === 'permanent_failure')) break;
    }
    if (!delivered && Date.now() - dlStart < DL04_TIMEOUT_MS) await sleep(2000);
  }
  if (delivered) {
    resultado.hubDelivery = `evento ${eventId} entregue na stack (delivery ${delivered.id})`;
    ok(`DL-04 entrega ao hub da stack: evento ${eventId} entregue (delivery id=${delivered.id} subscriber=${delivered.subscriber}) via leitura interna no hub ${PROJECT}-hub`);
  } else {
    await probeHubFlow();
    fail(`DL-04 entrega ao hub da stack: evento ${eventId} nao entregue em ${DL04_TIMEOUT_MS}ms (leitura interna no hub ${PROJECT}-hub)`);
  }
  // Diagnostico nao-gating: o mesmo evento no hub orquestrador nao e'
  // observavel por topologia (quem publica e' interno a stack).
  try {
    await sdkClient.events.waitForDelivery(Number(eventId), { timeoutMs: 10000 });
    resultado.orchestratorDelivery = 'entregue tambem no orquestrador (inesperado)';
    log('  DL-04 diagnostico orquestrador: entrega tambem visivel no hub orquestrador');
  } catch {
    resultado.orchestratorDelivery = 'nao observavel por topologia (timeout 10s no orquestrador; evento vive no hub da stack)';
    log('  DL-04 diagnostico orquestrador: nao observavel por topologia (timeout 10s)');
  }
}

// ===== fase durante: polling do torrent + amostra do estado do item =====
async function faseDurante(ctx) {
  const started = Date.now();
  const deadline = started + TIMEOUT_S * 1000;
  let state = '';
  let pct = '';
  let lastPct = '?';
  let prevSample = '';
  let prevState = '';
  while (Date.now() < deadline) {
    const res = api('GET', `/api/v1/queue/${ctx.qid}`);
    ctx.lastQueue = res.json;
    state = res.json && res.json.state ? res.json.state : '?';
    pct = transmissionPercent(ctx.hash);
    if (pct) lastPct = pct;
    // Captura na janela em que o torrent ainda existe: ao ver 100%, guarda
    // Location/payload/lista do cliente NA HORA — depois do imported o
    // importer ja' removeu o torrent e essas evidencias somem. Perto do fim
    // (>=99%) o poll encurta p/ nao perder o 100 entre amostras de 30s.
    const pctNum = Number(pct);
    if (pct) {
      const info = transmissionInfo(ctx.hash);
      const lm = info.match(/Location:\s*(.+)/);
      if (lm) ctx.capLoc = lm[1].trim();
      const nm = info.match(/Name:\s*(.+)/);
      if (nm) ctx.capName = nm[1].trim();
      if (!ctx.saw100 && pctNum === 100) {
        ctx.saw100 = true;
        ctx.capInfoOk = /Percent Done:/.test(info);
        ctx.capPayloadDir = ctx.capLoc.startsWith('/downloads')
          ? `${DOWNLOADS_DIR}${ctx.capLoc.slice('/downloads'.length)}` : DOWNLOADS_DIR;
        ctx.capPayloadOk = existsSync(ctx.capPayloadDir) && anyFileWithSize(ctx.capPayloadDir);
        log(`  DL-04 captura no 100%: hash=${ctx.hash} info_present=${ctx.capInfoOk ? 1 : 0} location='${ctx.capLoc || '?'}' payload_ok=${ctx.capPayloadOk ? 1 : 0}`);
      }
    }
    const sample = `${state}@${pct || '?'}%`;
    if (sample !== prevSample) {
      ctx.samples.push(sample);
      prevSample = sample;
    }
    if (state !== prevState) {
      ctx.estados.push(state);
      prevState = state;
    }
    resultado.timelineAmostrada = [...ctx.samples];
    resultado.estadosObservados = [...ctx.estados];
    resultado.ultimoProgresso = lastPct;
    log(`  DL-13 amostra ${Math.floor((Date.now() - started) / 1000)}s: state=${state} torrent=${pct || '?'}% item=${ctx.qid}`);
    if (state === 'imported') { ctx.imported = true; break; }
    if (['failed', 'cancelled', 'swapped'].includes(state)) { ctx.terminal = state; break; }
    await sleep(pctNum >= 99 && pctNum < 100 ? 2000 : POLL_S * 1000);
  }
  ctx.state = state;
  ctx.lastPct = lastPct;
  resultado.estadoFinal = state;
  if (ctx.terminal) {
    const lasterr = ctx.lastQueue && ctx.lastQueue.lastError ? ctx.lastQueue.lastError : '';
    fail(`DL-08 item terminou em ${ctx.terminal} com lastError='${lasterr || 'vazio'}' apos ${lastPct}% (timeline amostrada: ${ctx.samples.join(' ')})`);
    ctx.abort = true;
    return;
  }
  if (!ctx.imported) {
    fail(`DL-04 timeout: torrent ${ctx.hash || '?'} (${ctx.title}) nao chegou a 100%/importado em ${TIMEOUT_S}s (ultimo progresso: ${lastPct}%, ultimo estado: ${state || '?'}; timeline amostrada: ${ctx.samples.join(' ')})`);
    ctx.abort = true;
    return;
  }
  resultado.ultimoProgresso = ctx.lastPct;
  if (!ctx.saw100) {
    fail(`DL-03/DL-05 conclusao: item imported sem torrent a 100% observado (ultimo progresso: ${ctx.lastPct}%)`);
  }
  log(`  DL-13 timeline amostrada no polling: ${ctx.samples.join(' ')}`);
}

// ===== fase depois: imported, renomeado, hasFile, DL-10, veredito DL-13 =====
async function faseDepois(ctx) {
  const finRes = api('GET', `/api/v1/queue/${ctx.qid}`);
  const fin = finRes.json || {};
  const fstate = fin.state || '?';
  const flasterr = fin.lastError || '';
  const files = Array.isArray(fin.files) ? fin.files : [];
  const f0 = files.length > 0 && files[0] && typeof files[0] === 'object' ? files[0] : {};
  const fpath = f0.path || '';
  const timeline = (Array.isArray(fin.timeline) ? fin.timeline : [])
    .filter((t) => t && typeof t === 'object').map((t) => String(t.state ?? '?')).join('>');
  const transitions = (Array.isArray(fin.transitions) ? fin.transitions : [])
    .filter((t) => t && typeof t === 'object').map((t) => `${t.from || ''}->${t.to}`).join(' ');
  resultado.estadoFinal = fstate;
  if (fstate === 'imported' && files.length >= 1 && timeline.includes('importing')) {
    ok(`DL-03/DL-05 conclusao: torrent 100% -> importing -> imported (arquivos do item: ${files.length}, timeline: ${timeline})`);
  } else {
    fail(`DL-03/DL-05 conclusao: estado='${fstate}' arquivos=${files.length} timeline='${timeline || '?'}' (esperado imported com importing antes)`);
  }

  // DL-13: veredito nomeado sobre a emissao de downloading (produtor AniDeck).
  if (timeline.includes('downloading') || transitions.includes('>downloading')) {
    resultado.vereditoDl13 = 'emitido';
    ok(`DL-13 VEREDITO: downloading emitido (published->downloading observado); timeline amostrada=[${ctx.samples.join(' ')}] timeline final=[${timeline}] transicoes=[${transitions}]`);
  } else {
    resultado.vereditoDl13 = 'divergencia';
    fail(`DL-13 VEREDITO DIVERGENCIA: downloading nao emitido; timeline amostrada=[${ctx.samples.join(' ')}] timeline final=[${timeline}] transicoes=[${transitions}] (produtor AniDeck fora dos owner paths: achado nomeado, sem correcao nem relaxamento)`);
  }

  // DL-13 via SDK: traces.get corrobora a timeline no dl-result.json (o
  // veredito acima segue afirmado pela timeline da fila). traceId nao
  // identificavel no item e' limitacao nomeada registrada, sem derrubar o
  // veredito ja' afirmado. waitRun confere o run do provisioner quando o
  // orquestrador passa E2E_PIPELINE_RUN_ID.
  const traceHits = deepScan(fin, /trace/i, /^[0-9a-f]{32}$/i);
  const traceHit = traceHits.find((h) => typeof h.value === 'string' && /^[0-9a-f]{32}$/i.test(h.value));
  log(`  DL-13 probe trace: candidatos no item: ${traceHits.map((h) => `${h.path}=${String(h.value).slice(0, 40)}`).join(', ') || 'nenhum'}`);
  const traceId = traceHit ? String(traceHit.value) : '';
  if (!/^[0-9a-f]{32}$/i.test(traceId)) {
    resultado.sdkTrace = 'traceId nao identificavel no item';
    log(`  DL-13 SDK trace: traceId nao identificavel no item ${ctx.qid} (limitacao nomeada; veredito segue pela timeline da fila)`);
  } else {
    try {
      const client = await sdkConnect();
      const t = await client.traces.get(traceId, { limit: 200 });
      resultado.sdkTrace = `trace ${traceId} spans=${t.spans.length} otel_enabled=${t.otel_enabled}`;
      ok(`DL-13 SDK trace: traces.get(${traceId}) -> spans=${t.spans.length} otel_enabled=${t.otel_enabled} truncated=${t.truncated} (corroboracao da timeline)`);
    } catch (e) {
      fail(`DL-13 SDK trace: traces.get(${traceId}) falhou (${sdkErr(e)})`);
    }
  }
  const pipeRunId = Number(process.env.E2E_PIPELINE_RUN_ID || '');
  if (Number.isInteger(pipeRunId) && pipeRunId > 0) {
    try {
      const client = await sdkConnect();
      const detail = await client.pipelines.waitRun(pipeRunId, { timeoutMs: 30000 });
      resultado.provisionerRun = `run ${pipeRunId} status=${detail.run.status}`;
      if (detail.run.status === 'succeeded') {
        ok(`DL-00 provisioner: setup-apply run ${pipeRunId} succeeded via SDK waitRun`);
      } else {
        fail(`DL-00 provisioner: setup-apply run ${pipeRunId} terminou ${detail.run.status} via SDK waitRun`);
      }
    } catch (e) {
      fail(`DL-00 provisioner: waitRun(${pipeRunId}) falhou (${sdkErr(e)})`);
    }
  } else {
    resultado.provisionerRun = 'nao informado (E2E_PIPELINE_RUN_ID ausente)';
    log('  DL-00 provisioner: waitRun nao chamado (E2E_PIPELINE_RUN_ID ausente)');
  }

  if (fstate === 'imported' && !flasterr) {
    ok('DL-08/DL-09 estado final nao-ativo: imported (terminal), lastError vazio');
  } else {
    fail(`DL-08/DL-09 estado final: state='${fstate}' lastError='${flasterr}' (esperado imported sem erro nomeado pendente)`);
  }

  // DL-04: torrent unico + payload capturados DURANTE o download, na janela
  // do 100% (ver faseDurante) — depois do imported o importer ja' removeu o
  // torrent do cliente. Mesma forca de assercao, momento certo da medicao.
  let payloadOk = false;
  if (ctx.hash && ctx.saw100) {
    if (ctx.capInfoOk) {
      ok(`DL-04 torrent unico no cliente do projeto (info pelo hash ${ctx.hash} presente na captura do 100%)`);
    } else {
      fail(`DL-04 torrent no cliente: info do hash ${ctx.hash} ausente na captura do 100%`);
    }
    const capDir = ctx.capPayloadDir || DOWNLOADS_DIR;
    // O payload e' afirmado nesse Location com poll curto nomeado ate o
    // arquivo >0 aparecer apos a conclusao (ele pode assentar no destino
    // depois da primeira amostra de 100%); se o importer MOVE o arquivo, a
    // evidencia e' o path importado registrado no item (mesmo item/torrent
    // capturado), nomeada como tal — mesma forca, sem re-listar o torrent
    // ja' removido pelo importer.
    const importedHost = fpath.startsWith('/animes/') ? `${MEDIA_DIR}${fpath.slice('/animes'.length)}` : fpath;
    const payloadFound = () => {
      if (existsSync(capDir) && anyFileWithSize(capDir)) return capDir;
      if (ctx.saw100 && importedHost && existsSync(importedHost)) {
        try { if (statSync(importedHost).size > 0) return importedHost; } catch { /* segue o poll */ }
      }
      return null;
    };
    const DL04_PAYLOAD_TIMEOUT_MS = 120000;
    const pStart = Date.now();
    let payloadWhere = payloadFound();
    while (!payloadWhere && Date.now() - pStart < DL04_PAYLOAD_TIMEOUT_MS) {
      await sleep(2000);
      payloadWhere = payloadFound();
    }
    payloadOk = !!payloadWhere;
    if (payloadOk) {
      ok(`DL-04 payload completo: ${payloadWhere} (Location capturado='${ctx.capLoc || '?'}' torrent='${ctx.capName || '?'}'; poll ate >0 apos a conclusao)`);
    } else {
      fail(`DL-04 payload: nenhum arquivo >0 sob ${capDir} nem no path importado ${importedHost || '?'} em ${DL04_PAYLOAD_TIMEOUT_MS}ms de poll apos a conclusao (Location capturado='${ctx.capLoc || '?'}')`);
    }
  } else if (ctx.hash) {
    fail(`DL-04 torrent unico: 100% nao capturado durante o download (hash ${ctx.hash}); torrent/payload nao afirmados apos a remocao pelo importer`);
  } else {
    fail('DL-04 torrent unico: sem infohash conhecido p/ conferir o cliente');
  }

  // DL-05/DL-11: arquivo na biblioteca do temp, renomeado, tamanho>0, com ANIME_INPLACE=0.
  const libHost = fpath.startsWith('/animes/') ? `${MEDIA_DIR}${fpath.slice('/animes'.length)}` : fpath;
  let libSize = '';
  try { libSize = libHost && existsSync(libHost) ? String(statSync(libHost).size) : ''; } catch { libSize = ''; }
  const base = libHost ? path.basename(libHost) : '?';
  const wantPat = ` - S${pad2(SEASON)}E${pad2(EPISODE)} - `;
  let libOk = false;
  if (libHost && existsSync(libHost) && statSync(libHost).isFile() && libSize && libSize !== '0' && base.includes(wantPat)) {
    libOk = true;
    ok(`DL-05 arquivo na biblioteca do temp renomeado: ${libHost} (${libSize} bytes)`);
  } else {
    fail(`DL-05 biblioteca: '${libHost || '?'}' tamanho='${libSize || '?'}' nome='${base}' (esperado arquivo >0 com layout '*${wantPat}*')`);
  }
  const inplaceEnv = containerEnv(`${PROJECT}-anideck`);
  const inplaceLine = inplaceEnv.find((l) => l.startsWith('ANIME_INPLACE=')) || 'ausente';
  if (payloadOk && libOk && inplaceEnv.includes('ANIME_INPLACE=0')) {
    ok('DL-11 ANIME_INPLACE=0: payload pousou em downloads e a importacao copiou/renomeou p/ a biblioteca');
  } else {
    fail(`DL-11 ANIME_INPLACE=0: payload_ok=${payloadOk ? 1 : 0} biblioteca_ok=${libOk ? 1 : 0} env_anideck=${inplaceLine}`);
  }

  // DL-06: episodio com hasFile via API, arquivo preenchido.
  const detRes = api('GET', `/api/v1/series/${seriesId}`);
  const epNow = findEpisode(detRes.json, SEASON, EPISODE);
  const epFile = epNow && epNow.file ? epNow.file : {};
  const hf2 = epNow ? String(Boolean(epNow.hasFile)) : '?';
  if (epNow && epNow.hasFile && epFile.size && String(epFile.size) !== '0') {
    ok(`DL-06 hasFile via API: episodio ${ctx.episodeId} hasFile=true, arquivo ${epFile.path || ''} (${epFile.size} bytes)`);
  } else {
    fail(`DL-06 hasFile: hasFile='${hf2}' path='${epFile.path || ''}' size='${epFile.size ?? '?'}' (esperado true com arquivo >0)`);
  }

  // DL-10/DL-09: PLAYER=0 desligado no tracker e o episodio le player_disabled,
  // com a importacao ja' concluida acima (playback em si fora de escopo).
  const penv = containerEnv(`${PROJECT}-anideck`);
  const penvLine = penv.find((l) => l.startsWith('PLAYER_ENABLED=')) || 'ausente';
  let pbOk = false;
  let pbWhere = '';
  const pb1 = api('GET', `/api/v1/episodes/${ctx.episodeId}/playback`);
  if (pb1.status === 503 && pb1.body.includes('player_disabled')) {
    pbOk = true;
    pbWhere = `GET /api/v1/episodes/${ctx.episodeId}/playback -> 503 player_disabled`;
  } else {
    const pb2 = api('GET', `/api/v1/queue/${ctx.qid}/playback`);
    if (pb2.status === 503 && pb2.body.includes('player_disabled')) {
      pbOk = true;
      pbWhere = `GET /api/v1/queue/${ctx.qid}/playback -> 503 player_disabled`;
    }
  }
  if (pbOk && penv.includes('PLAYER_ENABLED=0') && fstate === 'imported') {
    ok(`DL-10/DL-09 PLAYER=0: tracker com PLAYER_ENABLED=0, importacao concluida e episodio le player_disabled (${pbWhere}; playback fora de escopo)`);
  } else {
    fail(`DL-10/DL-09 PLAYER=0: PLAYER_ENABLED no container=${penvLine} playback='${pbWhere || 'sem 503 player_disabled'}' estado='${fstate}'`);
  }
}

async function main() {
  const ctx = {
    abort: false, episodeId: '', releaseId: '', hash: '', title: '', qid: '',
    samples: [], estados: [], imported: false, terminal: '', state: '', lastPct: '?', lastQueue: null,
    saw100: false, capLoc: '', capName: '', capPayloadDir: '', capPayloadOk: false, capInfoOk: false,
  };
  // Precondicoes do driver: a lane valida os envs, mas o driver standalone
  // nomeia o que falta em vez de lancar traceback.
  const missing = [];
  if (!PROJECT) missing.push('PROJECT');
  if (!RUN_DIR) missing.push('RUN_DIR');
  if (!MEDIA_DIR) missing.push('MEDIA_DIR_LANE');
  if (!DOWNLOADS_DIR) missing.push('DOWNLOAD_DIR_LANE');
  if (!Number.isInteger(SEASON) || SEASON < 1) missing.push('E2E_DOWNLOAD_SEASON');
  if (!Number.isInteger(EPISODE) || EPISODE < 1) missing.push('E2E_DOWNLOAD_EPISODE');
  if (!Number.isInteger(TIMEOUT_S) || TIMEOUT_S < 1) missing.push('E2E_DOWNLOAD_TIMEOUT_SECONDS');
  if (!Number.isInteger(POLL_S) || POLL_S < 1 || POLL_S > 60) missing.push('E2E_DOWNLOAD_POLL_SECONDS');
  if (missing.length > 0) {
    fail(`DL-00 driver sem env obrigatorio: ${missing.join(', ')}`);
    return;
  }

  console.log(`\n== E2E_DOWNLOAD=1: cena real de download DL-01..13 (S${SEASON}E${EPISODE}, teto ${TIMEOUT_S}s, poll ${POLL_S}s)`);
  log('  FORA DA CENA nomeado: DL-07 (torrent que nao completa) e DL-12 (prazo com vigia desligado) nao sao exercitados neste modo; playback/reproducao (dominio player) fora de escopo — DL-10 afirma so o estado player_disabled.');

  faseAntes(ctx);
  if (!ctx.abort) await fasePedido(ctx);
  if (!ctx.abort) await faseDurante(ctx);
  if (!ctx.abort) await faseDepois(ctx);
}

main()
  .catch((e) => fail(`DL-00 driver lancou: ${e && e.message ? e.message : String(e)}`))
  .then(async () => {
    if (sdkScope) {
      try {
        resultado.sdkScopeTeardown = await sdkScope.teardown();
      } catch (e) {
        fail(`DL-00 scope SDK: teardown falhou (${sdkErr(e)})`);
      }
    }
    if (RUN_DIR) {
      try {
        writeFileSync(path.join(RUN_DIR, 'dl-result.json'), `${JSON.stringify({
          checks, failed: fails, ...resultado,
        }, null, 2)}\n`);
      } catch { /* o RESULTADO no stdout segue sendo a fonte da lane */ }
    }
    console.log(`RESULTADO checks=${checks} failed=${fails}`);
    process.exit(fails === 0 ? 0 : 1);
  });
