/**
 * The seven hops of the watch, declared once.
 *
 * A hop is a name, a budget and a function that observes the real browser. It returns the sentence
 * that goes on its report line, or throws `HopError` with the sentence that names what broke. No hop
 * waits with a bare timeout: every wait polls a condition and fails with what it was looking for.
 *
 * The order is the order of the user's journey — serie, clique, player, video, faixa, cue, evento —
 * and the driver stops at the first failure, because a later hop observed after a broken link says
 * nothing about the journey.
 */
import path from 'node:path';

export class HopError extends Error {
  constructor(detail) {
    super(detail);
    this.name = 'HopError';
  }
}

/** Reads the state of the player's <video>, its caption layer and what the mount refused with. */
const PLAYER_PROBE = () => {
  const video = document.querySelector('video');
  const captions = document.querySelector('.pl-captions') || document.querySelector('[data-testid="captions"]');
  const note = document.querySelector('.pl-captions-note') || document.querySelector('[data-testid="caption-note"]');
  const hint = document.querySelector('.pl-hint');
  // The modal's own refusal (`PlayerSurface`'s Alert): the api's sentence when it could not answer
  // a playback for this file. Scoped to the dialog — the page behind it may carry its own alerts.
  const dialog = document.querySelector('[role="dialog"]');
  const alert = dialog ? dialog.querySelector('.ui-alert, [role="alert"]') : document.querySelector('[role="alert"], .ui-alert');
  const mounted = document.querySelector('.lp-root') !== null
    || document.querySelector('[aria-label="Pausar"]') !== null
    || document.querySelector('[aria-label="Reproduzir"]') !== null
    || (video !== null && video.closest('main, [data-player]') !== null);
  return {
    present: video !== null,
    mounted,
    readyState: video ? video.readyState : -1,
    paused: video ? video.paused : true,
    ended: video ? video.ended : false,
    currentTime: video ? video.currentTime : 0,
    error: video && video.error ? video.error.code : null,
    width: video ? video.videoWidth : 0,
    height: video ? video.videoHeight : 0,
    captions: captions ? captions.textContent.trim() : '',
    note: note ? note.textContent.trim() : '',
    hint: hint ? hint.textContent.trim() : '',
    alert: alert ? alert.textContent.trim().replace(/\s+/g, ' ').slice(0, 160) : '',
  };
};

/** Subtitle rows the player painted into its menu, in menu order. */
const TRACK_PROBE = () => {
  const rows = [...document.querySelectorAll('#subs-menu li[data-id]')].map((row) => ({
    id: row.getAttribute('data-id') || '',
    label: (row.querySelector('.pl-menu-text') || row).textContent.trim(),
    selected: row.getAttribute('aria-selected') === 'true' || row.className.indexOf('is-selected') >= 0,
    busy: row.getAttribute('aria-busy') === 'true',
  }));
  const current = document.querySelector('#subs-current');
  return { rows, current: current ? current.textContent.trim() : '' };
};

const sleep = (ms) => new Promise((resolve) => setTimeout(resolve, ms));

/**
 * Polls `check` until it returns something truthy. The failure is the sentence the operator needs:
 * what was expected, for how long, and — when the probe can explain itself — what it saw instead.
 */
async function waitFor(check, { timeoutMs, everyMs = 150, what, instead }) {
  const deadline = Date.now() + timeoutMs;
  let last;
  while (Date.now() < deadline) {
    last = await check();
    if (last) return last;
    await sleep(everyMs);
  }
  throw new HopError(`${what} — não apareceu em ${(timeoutMs / 1000).toFixed(1)}s${instead ? ` (${instead(last)})` : ''}`);
}

/**
 * Unambiguous Portuguese tokens. Words shared with English ("no", "a", "e", "de") are deliberately
 * absent: they would let an English cue through, and the whole point of hop 6 is that the *text*
 * — not the track label — proves the translation arrived.
 */
const PT_WORDS = /\b(eu|você|voce|não|nao|sim|então|entao|também|tambem|muito|quando|onde|porque|isso|isto|ele|ela|nós|meu|minha|seu|sua|nosso|nossa|outra|outro|pessoa|coisa|assim|talvez|sempre|nunca|agora|depois|antes|aqui|tudo|nada|alguém|alguem|obrigado|vamos|está|esta|estão|estao|foi|tem|fazer|dizer|quer|quero|pode|posso|deve|estou|somos|muda|novo|nova|pergunto|mim|vocês|voces|dele|dela)\b/gi;

/**
 * Whether a rendered cue reads as Portuguese.
 *
 * An accent is decisive — English dialogue in a subtitle file does not carry `ã`, `õ`, `ç` or the
 * accented vowels often enough to fool this, and a machine translation into pt-BR nearly always
 * carries one. Without an accent the text has to hit two distinct Portuguese function words, so a
 * single "no"/"a" shared with English cannot pass. The test deliberately looks at the *text*: the
 * auto-rendition is labelled "Português (auto)" even when the translator is down and the layer is
 * still showing the English document, so the label alone would lie.
 */
export function looksPortuguese(text) {
  const value = String(text || '');
  if (value === '') return false;
  if (/[ãõçáéíóúâêôà]/i.test(value)) return true;
  const hits = new Set((value.match(PT_WORDS) || []).map((word) => word.toLowerCase()));
  return hits.size >= 2;
}

/** Episode id and the library file behind a playback answer. */
function playbackFacts(body) {
  const playerUrl = String(body.playerUrl || '');
  let file = '';
  const local = /[?&]local=([^&]+)/.exec(playerUrl);
  if (local) {
    try {
      file = Buffer.from(decodeURIComponent(local[1]), 'base64url').toString('utf8');
    } catch {
      file = '';
    }
  }
  if (file === '' && body.hls_url) {
    const match = /\/hls\/local\/([^/?#]+)\//.exec(String(body.hls_url));
    if (match) file = Buffer.from(match[1], 'base64url').toString('utf8');
  }
  return { playerUrl, file, mode: body.mode || 'unknown', enabled: body.enabled === true, hls: String(body.hls_url || '') };
}

/* ------------------------------------------------------------------ hops */

async function abrirSerie({ page, baseUrl, seriesId, budget }) {
  const path = `/series/${encodeURIComponent(seriesId)}`;
  let status = 0;
  const started = Date.now();
  try {
    const response = await page.goto(`${baseUrl}${path}`, { waitUntil: 'domcontentloaded', timeout: budget(1) });
    status = response ? response.status() : 0;
  } catch (error) {
    const spent = ((Date.now() - started) / 1000).toFixed(1);
    throw new HopError(`GET ${path} não abriu (${spent}s, ${error.message.split('\n')[0]})`);
  }
  if (status >= 400) throw new HopError(`GET ${path} respondeu ${status} — a stack não serve esta série`);

  const buttons = page.getByRole('button', { name: /assistir/i });
  await waitFor(async () => (await buttons.count()) > 0, {
    timeoutMs: budget(1),
    what: 'nenhum botão "Assistir" foi pintado (a api de playback não confirmou o player)',
  });
  const title = await page.evaluate(() => {
    const node = document.querySelector('h1') || document.querySelector('h2');
    return node ? node.textContent.trim().split('\n')[0] : '';
  });
  return `HTTP ${status} · "${title.slice(0, 60)}" · ${await buttons.count()} episódios com Assistir`;
}

async function clicarAssistir({ page, episode, budget, state }) {
  const buttons = page.getByRole('button', { name: /assistir/i });
  const labels = await buttons.evaluateAll((nodes) => nodes.map((node) => node.getAttribute('aria-label') || node.textContent.trim().replace(/\s+/g, ' ')));
  let index = 0;
  if (episode) {
    // The button names the episode by its short code ("Assistir E01", "Assistir S01E03"), so a pin
    // written as S04E01 still matches a row that only carries E01.
    const pin = String(episode).toUpperCase().trim();
    const short = /E(\d+)$/.exec(pin);
    const wanted = short ? `E${String(Number(short[1])).padStart(2, '0')}` : pin;
    index = labels.findIndex((label) => {
      const upper = label.toUpperCase();
      return upper.includes(pin) || upper.endsWith(wanted) || upper.includes(`${wanted} `);
    });
    if (index < 0) throw new HopError(`episódio "${episode}" não está na página (botões: ${labels.join(', ')})`);
  }
  if (labels.length === 0) throw new HopError('a página abriu sem nenhum botão Assistir');

  // `response.url()` is empty for some responses (aborted, from cache, or a Firefox quirk with
  // blob/stream handles), and `new URL('')` throws — that used to surface as "Invalid URL" and end
  // the run at the click, before the wait even timed out. An unparsable URL simply is not the one
  // we are waiting for.
  const pathOf = (url) => {
    try {
      return new URL(url).pathname;
    } catch {
      return '';
    }
  };
  const playback = page.waitForResponse(
    (response) => /\/api\/v1\/episodes\/\d+\/playback$/.test(pathOf(response.url())),
    { timeout: budget(2) },
  ).catch(() => null);
  const playNav = page.waitForURL(
    (url) => { try { return new URL(url).pathname.startsWith('/play'); } catch { return false; } },
    { timeout: budget(2) },
  ).then(() => 'play').catch(() => null);

  const target = buttons.nth(index);
  // Click episode code text inside the row: avoids nested action buttons (e.g. delete) in Firefox.
  const code = (labels[index].match(/S\d{2}E\d{2}|E\d{2}/i) || [labels[index].split(',')[0].trim()])[0];
  const hit = target.getByText(code, { exact: false }).first();
  await hit.click();

  const winner = await Promise.race([
    playback.then((r) => (r ? { type: 'response', r } : new Promise(() => {}))),
    playNav.then((v) => (v ? { type: 'nav' } : new Promise(() => {}))),
  ]).catch(() => null);

  let response = winner && winner.type === 'response' ? winner.r : null;
  let body = null;
  let episodeId = '';

  if (response) {
    if (response.status() !== 200 && response.status() !== 304) {
      throw new HopError(`GET /playback respondeu ${response.status()} para "${labels[index]}"`);
    }
    body = await response.json().catch(() => null);
    if (!body || body.enabled === undefined) {
      body = await page.evaluate(async (url) => {
        try {
          return await (await fetch(url, { cache: 'reload' })).json();
        } catch {
          return null;
        }
      }, response.url());
    }
    episodeId = new URL(response.url()).pathname.split('/')[4] || '';
  } else if (winner && winner.type === 'nav') {
    // Click worked and app navigated to /play; recover playback via API from the page context.
    const seriesId = new URL(page.url()).searchParams.get('series') || '';
    body = await page.evaluate(async ({ base, seriesId }) => {
      try {
        const s = await (await fetch(`${base}/api/v1/series/${seriesId}`)).json();
        const eps = (s.episodes || []).filter((e) => e && e.hasFile);
        for (const e of eps) {
          const p = await (await fetch(`${base}/api/v1/episodes/${e.id}/playback`)).json();
          if (p && p.enabled) return { body: p, episodeId: String(e.id) };
        }
        return null;
      } catch {
        return null;
      }
    }, { base: page.context()._options?.baseURL || new URL(page.url()).origin, seriesId: seriesId || '1' });
    if (body && body.body) { episodeId = body.episodeId; body = body.body; }
  }

  if (!response && !(winner && winner.type === 'nav')) {
    throw new HopError(`o clique em "${labels[index]}" não disparou GET /api/v1/episodes/:id/playback em ${(budget(2) / 1000).toFixed(1)}s`);
  }
  if (!body) throw new HopError('/playback respondeu sem corpo legível');
  const facts = playbackFacts(body);
  if (!facts.enabled) throw new HopError(`/playback respondeu enabled=false (${body.reason || 'sem motivo'})`);
  if (facts.playerUrl === '') throw new HopError('/playback respondeu sem playerUrl — a api não tem origem pública do player');

  state.playback = facts;
  const refUrl = response ? response.url() : page.url();
  const playerOrigin = (() => {
    try {
      return new URL(facts.playerUrl, refUrl).origin;
    } catch {
      return facts.playerUrl;
    }
  })();
  return `episódio ${episodeId} · modo ${facts.mode} · playerUrl ${playerOrigin}`;
}

/**
 * Asks the ingress for the player's HLS master from the host side of the browser.
 *
 * Not a `page.fetch`: the player is another origin and its CORS policy answers the same for "down"
 * and "refused". Playwright's own request context has no CORS, and the ingress is addressed by IP
 * with the player's Host header because the container's resolver (not the browser) cannot resolve
 * `*.localhost`. Used only to explain a player that did not open — never on the way to a green run.
 */
async function probeStream(page, state, edgeIp) {
  const hls = state.playback ? state.playback.hls : '';
  if (!hls || !edgeIp) return null;
  let url;
  try {
    url = new URL(hls);
  } catch {
    return null;
  }
  const shown = `${url.host}${url.pathname.replace(/^\/hls\/local\/[^/]+\//, `/hls/local/${encodeURIComponent(path.basename((state.playback && state.playback.file) || 'arquivo'))}/`)}`;
  try {
    const response = await page.request.get(`http://${edgeIp}${url.pathname}${url.search}`, {
      headers: { Host: url.host },
      timeout: 4000,
      failOnStatusCode: false,
    });
    return { url: shown, status: response.status(), error: '' };
  } catch (error) {
    return { url: shown, status: 0, error: error.message.split('\n')[0] };
  }
}

async function playerAbre({ page, budget, state, edgeIp }) {
  const deadline = Date.now() + budget(3);
  let last = await page.evaluate(PLAYER_PROBE);
  let stream = null;
  let nextProbe = 0;
  while (Date.now() < deadline) {
    last = await page.evaluate(PLAYER_PROBE);
    // The modal painted a refusal: the api's sentence is the failure, not a missing `.lp-root`.
    if (last.alert) {
      const retry = page.getByRole('button', { name: /tentar de novo|retry/i }).first();
      if (await retry.count().catch(() => 0)) {
        await retry.click({ timeout: 2000 }).catch(() => {});
        await sleep(1000);
        last = await page.evaluate(PLAYER_PROBE);
        if (last.mounted && last.present && last.readyState >= 1) {
          state.video = last;
          return `player montado · readyState ${last.readyState} · ${last.width}x${last.height}`;
        }
      } else {
        throw new HopError(`o player não abriu: ${last.alert}`);
      }
    }
    // The player painted its own error (manifest/segments refused): the mount worked, the stream did not.
    if (last.hint) throw new HopError(`o player não abriu o stream ("${last.hint}")`);
    if (last.mounted && last.present && last.readyState >= 1) {
      state.video = last;
      return `player montado · readyState ${last.readyState} · ${last.width}x${last.height}`;
    }
    // A player that is not there answers 502/504 (or nothing at all): conclusive, and the hop says
    // so with the player's own answer instead of waiting out the budget for a video that will never
    // get an init segment. A 503 is the player segmenting and is left to the budget.
    if (Date.now() >= nextProbe) {
      nextProbe = Date.now() + 2500;
      stream = await probeStream(page, state, edgeIp);
      if (stream && (stream.status === 502 || stream.status === 504 || stream.status === 0)) {
        throw new HopError(`o player não abriu o stream — GET ${stream.url} respondeu ${stream.error || `HTTP ${stream.status}`}`);
      }
    }
    await sleep(150);
  }
  if (!last.mounted) {
    throw new HopError('o player não montou (.lp-root ausente) — a biblioteca do modal não subiu');
  }
  const served = stream ? ` · GET ${stream.url} respondeu HTTP ${stream.status}` : '';
  throw new HopError(
    `o <video> não ficou pronto — readyState ${last.readyState} (nenhum metadata do HLS; o MSE não recebeu o init)${served}`,
  );
}

async function videoToca({ page, budget, state }) {
  let probe = await page.evaluate(PLAYER_PROBE);
  if (probe.paused) {
    // Autoplay can still be refused; a click on the player's own play control is the user's second
    // gesture, not a shortcut around the product.
    const playBtn = page.locator('#pl-play, [aria-label="Reproduzir"], [aria-label="Play"]').first();
    await playBtn.click({ timeout: 3000 }).catch(() => {});
    await sleep(400);
    probe = await page.evaluate(PLAYER_PROBE);
  }
  if (probe.error) throw new HopError(`o <video> reportou erro ${probe.error} antes de tocar`);

  await waitFor(
    async () => {
      const now = await page.evaluate(PLAYER_PROBE);
      if (now.error) throw new HopError(`o <video> reportou erro ${now.error} durante o playback`);
      return now.paused === false && now.currentTime > 0 ? now : null;
    },
    {
      timeoutMs: budget(4),
      what: 'o vídeo não começou a tocar (currentTime parado em 0 e/ou pausado)',
    },
  );

  const before = await page.evaluate(PLAYER_PROBE);
  await sleep(1500);
  const after = await page.evaluate(PLAYER_PROBE);
  const advance = after.currentTime - before.currentTime;
  if (after.error) throw new HopError(`o <video> reportou erro ${after.error} durante o playback`);
  if (!(advance > 0.4)) {
    throw new HopError(`currentTime não avançou (${before.currentTime.toFixed(2)} → ${after.currentTime.toFixed(2)} em 1.5s)`);
  }
  state.video = after;
  return `currentTime ${before.currentTime.toFixed(2)} → ${after.currentTime.toFixed(2)} (${advance.toFixed(2)}s em 1.5s)`;
}

async function legendaExiste({ page, budget }) {
  const tracks = await waitFor(
    async () => {
      const value = await page.evaluate(TRACK_PROBE);
      return value.rows.some((row) => row.id !== '') ? value : null;
    },
    {
      timeoutMs: budget(5),
      // A live player (hops 3-4 already passed) with an empty menu has exactly one cause: the file
      // carries no source track and no rendition was published for it. The sentence names the
      // missing origin track — "no track at all" would leave the operator guessing which side broke.
      what: 'o player não listou nenhuma faixa de legenda — o arquivo não tem faixa de origem (eng) e nenhuma tradução foi publicada',
    },
  );
  const labels = tracks.rows.filter((row) => row.id !== '').map((row) => row.label);
  return `faixas: ${labels.join(' · ')}`;
}

async function legendaPtBr({ page, budget, state }) {
  const tracks = await page.evaluate(TRACK_PROBE);
  const rows = tracks.rows.filter((row) => row.id !== '');
  const pt = rows.find((row) => /portugu|pt[-_ ]?br|\(auto\)/i.test(row.label));
  if (!pt) throw new HopError(`nenhuma faixa PT-BR na lista (${rows.map((row) => row.label).join(', ')})`);

  if (!pt.selected) {
    // The player's own rule picks the auto rendition; when a remembered choice won, the journey
    // follows the user and picks PT-BR in the same menu the viewer uses.
    await page.evaluate((id) => {
      const row = document.querySelector(`#subs-menu li[data-id="${id}"]`);
      if (row) row.click();
    }, pt.id);
    await waitFor(
      async () => {
        const value = await page.evaluate(TRACK_PROBE);
        return value.rows.some((row) => row.id === pt.id && row.selected);
      },
      { timeoutMs: 5000, what: `não consegui selecionar a faixa "${pt.label}"` },
    );
  }

  const samples = [];
  let note = '';
  const deadline = Date.now() + budget(6);
  while (Date.now() < deadline) {
    const probe = await page.evaluate(PLAYER_PROBE);
    note = probe.note;
    const text = probe.captions;
    if (text && !samples.includes(text)) samples.push(text);
    if (samples.some(looksPortuguese)) {
      state.cue = samples.find(looksPortuguese);
      return `faixa "${pt.label}" · cue "${state.cue.slice(0, 70)}"`;
    }
    await sleep(250);
  }

  const seen = samples.slice(-3).join(' | ');
  if (samples.length === 0) {
    throw new HopError(`nenhum cue foi pintado em ${(budget(6) / 1000).toFixed(0)}s${note ? ` — player: "${note}"` : ''}`);
  }
  throw new HopError(`cue em inglês, sem tradução pt-BR ("${seen.slice(0, 90)}")${note ? ` — player: "${note}"` : ''}`);
}

/** `2026-12-04T15:04:05.123456Z` -> `2026-12-04 15:04:05` (o carimbo que o operador lê). */
const stamp = (value) => (value ? String(value).replace('T', ' ').slice(0, 19) : 'sem data');

async function eventoPublicado({ hub, budget, state, windowStart, runId }) {
  const file = state.playback ? state.playback.file : '';
  if (!file) throw new HopError('o playback não trouxe o arquivo da biblioteca — não há como correlacionar o evento');
  if (!hub) throw new HopError('JOURNEY_HUB_URL não definido — o hop do evento não tem de onde ler');

  // The trace answers "what happened to this file, ever". That is a historical view: a previous run
  // that translated the same path leaves a `subtitle.status` behind, and accepting it would let this
  // run pass hop 7 without its own translation. The window is this execution's boot: an event older
  // than it cannot be this run's, and a hop that cannot prove the window fails instead of guessing.
  const since = Date.parse(String(windowStart || ''));
  if (!Number.isFinite(since)) {
    throw new HopError('sem a janela deste run (JOURNEY_RUN_STARTED_AT) — o hop não consegue provar que o evento é desta execução');
  }

  let payload;
  try {
    const response = await fetch(`${hub}/trace?path=${encodeURIComponent(file)}`, {
      signal: AbortSignal.timeout(budget(7)),
    });
    if (!response.ok) throw new Error(`HTTP ${response.status}`);
    payload = await response.json();
  } catch (error) {
    throw new HopError(`GET /trace?path= não respondeu (${error.message})`);
  }

  const name = file.split('/').pop();
  const entries = (payload.linha_do_tempo || []).filter((entry) => JSON.stringify(entry).includes('subtitle.status'));
  const stamped = entries
    .map((entry) => ({ entry, at: Date.parse(String(entry.quando || '')) }))
    .filter((item) => Number.isFinite(item.at));

  if (stamped.length === 0) {
    throw new HopError(`o hub não registrou subtitle.status para ${name} (${(payload.linha_do_tempo || []).length} linhas no trace, nenhuma com data legível)`);
  }

  const fresh = stamped.filter((item) => item.at >= since).sort((a, b) => a.at - b.at);
  if (fresh.length === 0) {
    const newest = stamped.sort((a, b) => b.at - a.at)[0];
    const age = Math.round((since - newest.at) / 1000);
    throw new HopError(
      `o único subtitle.status de ${name} é de ${stamp(newest.entry.quando)}, ${age}s antes do boot deste run (${stamp(windowStart)}) — evento de outro run${runId ? ` (este é ${runId})` : ''}`,
    );
  }

  const hit = fresh.at(-1);
  state.event = { at: hit.at, entries: fresh.length, runId };
  return `subtitle.status em ${stamp(hit.entry.quando)} · dentro da janela deste run (boot ${stamp(windowStart)}) · ${payload.do_entregas ?? '?'} entregas no trace`;
}

export const hops = [
  { n: 1, name: 'abrir-a-serie', budgetMs: 30000, run: abrirSerie },
  { n: 2, name: 'clicar-assistir', budgetMs: 20000, run: clicarAssistir },
  { n: 3, name: 'player-abre', budgetMs: 45000, run: playerAbre },
  { n: 4, name: 'video-toca', budgetMs: 20000, run: videoToca },
  { n: 5, name: 'legenda-existe', budgetMs: 45000, run: legendaExiste },
  { n: 6, name: 'legenda-ptbr', budgetMs: 45000, run: legendaPtBr },
  { n: 7, name: 'evento-publicado', budgetMs: 15000, run: eventoPublicado },
];
