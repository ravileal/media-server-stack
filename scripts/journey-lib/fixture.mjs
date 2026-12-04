/**
 * fixture.mjs — the one series a fresh stack has to have before the click.
 *
 * A brand-new tracker DB is empty by design (migrations only), and an empty tracker has no series,
 * no episode and no file: hop 1 would have nothing to open. So the run seeds exactly one fixture,
 * and the fixture carries the run id in its title and in the file name. That is the isolation
 * evidence in one line: everything the click can reach belongs to THIS run, and nothing from a
 * previous one can be in a database that was created two seconds ago.
 *
 * Two deliberate choices:
 *   - the rows go in by SQL (the api has no route that creates a series without calling AniList),
 *     but the file is registered by the api's own `POST /api/v1/library/scan` — the real path that
 *     discovers a file on disk and writes `episode_files`/`has_file`;
 *   - the video is generated locally with the translator image's ffmpeg (x264 + aac + one English
 *     subtitle track) instead of copied from the library on the host: `/mnt/hdd` is never read, and
 *     the file is big enough for the scan's 20 MB floor.
 */
import { execFile } from 'node:child_process';
import path from 'node:path';
import { promisify } from 'node:util';
import { DatabaseSync } from 'node:sqlite';
import { mkdir, writeFile } from 'node:fs/promises';
import { request } from './http.mjs';

const exec = promisify(execFile);

/** The English lines the fixture plays; hop 6 fails if these come back untranslated. */
const CUES = [
  [1, '00:00:01,000', '00:00:04,500', 'I never thought I would see this place again.'],
  [2, '00:00:05,000', '00:00:08,500', 'You should not be here tonight.'],
  [3, '00:00:09,000', '00:00:12,500', 'Then why did you come back to me?'],
  [4, '00:00:13,000', '00:00:16,500', 'Because there is nothing left to lose.'],
  [5, '00:00:17,000', '00:00:20,000', 'Wait for me by the old bridge.'],
];

/** Row counts of the tracker DB — the raw evidence that the run starts from nothing. */
export async function readCounts(dbPath) {
  const db = new DatabaseSync(dbPath, { readOnly: true });
  try {
    const count = (table) => {
      try {
        return db.prepare(`SELECT COUNT(*) AS n FROM ${table}`).get().n;
      } catch {
        return null;
      }
    };
    return {
      series: count('series'),
      episodes: count('episodes'),
      files: count('episode_files'),
      queue: count('queue_items'),
      // What only a previous run could have left: the fixture titles carry the run id.
      fixtureSeries: db.prepare("SELECT COUNT(*) AS n FROM series WHERE title_romaji LIKE 'Journey Run %'").get().n,
    };
  } finally {
    db.close();
  }
}

/** Inserts a row filling every NOT NULL column the caller did not name, so migrations can grow. */
function insert(db, table, values) {
  const columns = db.prepare(`PRAGMA table_info(${table})`).all();
  const row = { ...values };
  for (const column of columns) {
    // The primary key is the rowid: letting SQLite assign it keeps the fixture a normal row (`id 0`
    // would be a value no other writer of this table ever produces).
    if (column.pk === 1 || column.name in row || column.notnull !== 1 || column.dflt_value !== null) continue;
    row[column.name] = String(column.type).toUpperCase().includes('INT') ? 0 : '';
  }
  const names = Object.keys(row);
  const statement = db.prepare(
    `INSERT INTO ${table} (${names.map((name) => `"${name}"`).join(', ')}) VALUES (${names.map(() => '?').join(', ')})`,
  );
  const result = statement.run(...names.map((name) => row[name]));
  return Number(result.lastInsertRowid);
}

/** Writes the .srt the muxer turns into the single English track. */
async function writeCues(file) {
  const text = CUES.map(([n, start, end, line]) => `${n}\n${start} --> ${end}\n${line}\n`).join('\n');
  await writeFile(file, text);
}

/**
 * Encodes a ~30 MB H.264/AAC MKV, with one English subtitle track unless `subtitles` is false.
 *
 * CBR on purpose: the scan only registers files above 20 MB, and a test pattern is too compressible
 * to reach that by accident. ffmpeg comes from the translator image (the stack's own binary), so the
 * host needs nothing installed. `subtitles:false` is the negative case's file: the same episode with
 * no source track at all, which is what makes hop 5 (legenda-existe) fail for its own reason.
 */
async function encodeVideo({ mediaDir, fixtureDir, relative, subtitles = true }) {
  const target = path.join(mediaDir, relative);
  await mkdir(path.dirname(target), { recursive: true });
  const inputs = [
    '-f', 'lavfi', '-i', 'testsrc2=size=1920x1080:rate=25:duration=24',
    '-f', 'lavfi', '-i', 'sine=frequency=440:sample_rate=48000:duration=24',
  ];
  const maps = ['-map', '0:v', '-map', '1:a'];
  const subtitlesOut = [];
  if (subtitles) {
    await writeCues(path.join(fixtureDir, 'en.srt'));
    inputs.push('-i', '/fixture/en.srt');
    maps.push('-map', '2:s');
    subtitlesOut.push('-c:s', 'srt', '-metadata:s:s:0', 'language=eng', '-metadata:s:s:0', 'title=English');
  }
  await exec(
    'docker',
    [
      'run', '--rm',
      // The image runs as its own uid; writing into a bind owned by the caller (uid 1000 here,
      // 1001 on the CI runner) would fail with EACCES. Running as the caller keeps the file's
      // owner equal to the tree that the stack later mounts.
      '--user', `${process.getuid?.() ?? 0}:${process.getgid?.() ?? 0}`,
      '-v', `${mediaDir}:/out`,
      '-v', `${fixtureDir}:/fixture:ro`,
      'translator:latest',
      'ffmpeg', '-hide_banner', '-loglevel', 'error', '-y',
      ...inputs,
      ...maps,
      '-c:v', 'libx264', '-preset', 'ultrafast', '-pix_fmt', 'yuv420p',
      '-b:v', '10M', '-minrate', '10M', '-maxrate', '10M', '-bufsize', '20M', '-x264-params', 'nal-hrd=cbr',
      '-g', '50', '-c:a', 'aac', '-b:a', '128k',
      ...subtitlesOut,
      `/out/${relative}`,
    ],
    { timeout: 300_000 },
  );
  const { stdout } = await exec('stat', ['-c', '%s', target]);
  return { target, bytes: Number(stdout.trim()) };
}

/**
 * Publishes `media.imported` on the hub exactly as the tracker's importer does (`POST /events/<topic>`
 * with the documented payload), so this run's translator — the hub's real subscriber — translates
 * this run's fixture file and answers with `subtitle.status`.
 *
 * Not a shortcut for its own sake: the isolation story needs a file that belongs to THIS run, and
 * this file is generated here, so no earlier translation can exist. The event is what the importer
 * would have published had a torrent placed the file.
 */
export async function publishImported({ baseUrl, file, title, seriesId, season, episode, downloadId }) {
  const body = {
    event: 'Download',
    title,
    series_id: seriesId,
    season,
    episodes: [episode],
    path: file,
    download_id: downloadId,
  };
  const response = await request(baseUrl, {
    method: 'POST',
    pathname: '/events/media.imported',
    host: 'hub.localhost',
    body,
  });
  if (response.status !== 202 && response.status !== 200) {
    throw new Error(`POST /events/media.imported respondeu ${response.status} (${response.text.slice(0, 200)})`);
  }
  return response.body;
}

/** The hub's own correlation view of a file — the same route hop 7 reads. */
export async function readTrace(baseUrl, file) {
  const response = await request(baseUrl, { pathname: `/trace?path=${encodeURIComponent(file)}`, host: 'hub.localhost' });
  if (response.status !== 200) throw new Error(`GET /trace respondeu ${response.status}`);
  return response.body;
}

/** Whether the trace carries the translator's `subtitle.status` for this file at/after `since`. */
export function hasSubtitleStatus(trace, since = Number.NEGATIVE_INFINITY) {
  return (trace.linha_do_tempo || []).some(
    (entry) => JSON.stringify(entry).includes('subtitle.status') && Date.parse(String(entry.quando || '')) >= since,
  );
}

/**
 * Polls the trace until the delivery lands, so the hops run against a settled environment.
 *
 * `since` is the run's own window (its boot instant): a `subtitle.status` older than that is a
 * previous run's, and waiting for it would settle on history. The hop repeats the same comparison.
 */
export async function waitForSubtitleStatus({ baseUrl, file, since = Number.NEGATIVE_INFINITY, timeoutMs = 180_000 }) {
  const deadline = Date.now() + timeoutMs;
  let last = null;
  while (Date.now() < deadline) {
    last = await readTrace(baseUrl, file).catch(() => null);
    if (last && hasSubtitleStatus(last, since)) return { ok: true, trace: last };
    await new Promise((resolve) => setTimeout(resolve, 1500));
  }
  return { ok: false, trace: last };
}

/**
 * Seeds the run's single series and registers its file through the api's library scan.
 * Returns what the journey driver needs to address it.
 */
export async function seedFixture({ runId, mediaDir, dbPath, baseUrl, fixtureDir, subtitles = true }) {
  const title = `Journey Run ${runId}`;
  const fileName = `${title} - S01E01 - The Click.mkv`;
  const relative = `/animes/${title}/${fileName}`;
  await mkdir(fixtureDir, { recursive: true });

  const video = await encodeVideo({ mediaDir, fixtureDir, relative: `${title}/${fileName}`, subtitles });

  // The api is the writer of its own DB: give it a moment to have created/migrated the file.
  const db = new DatabaseSync(dbPath);
  let seriesId;
  try {
    const createdAt = new Date().toISOString();
    seriesId = insert(db, 'series', {
      anilist_id: 900000 + Number(runId.replace(/\D/g, '').slice(-5) || 0),
      title_romaji: title,
      title_english: title,
      format: 'TV',
      year: 2026,
      episodes_total: 1,
      root_folder: `/animes/${title}`,
      monitored: 1,
      synonyms: '[]',
      created_at: createdAt,
    });
    insert(db, 'episodes', {
      series_id: seriesId,
      season: 1,
      number: 1,
      title: 'The Click',
      monitored: 1,
      has_file: 0,
    });
    // The queue row is what makes this episode look like one the tracker *downloaded*: the playback
    // route only asks for a permanent translation (the `media.imported` the hub delivers to the
    // translator) when a producing row exists — a file the scan found and no row ever produced plays
    // as `mode:"file"` and never fires the event. The row is the state the real import leaves.
    insert(db, 'queue_items', {
      id: `journey-${runId}`,
      series_id: seriesId,
      season: 1,
      episodes: '[1]',
      state: 'imported',
      attempts: 0,
      created_at: new Date().toISOString(),
      updated_at: new Date().toISOString(),
    });
  } finally {
    db.close();
  }

  const scan = await request(baseUrl, { method: 'POST', pathname: '/api/v1/library/scan', body: { path: '/animes' } });
  if (scan.status !== 200) {
    throw new Error(`POST /api/v1/library/scan respondeu ${scan.status} (${scan.text.slice(0, 200)})`);
  }
  const detail = await request(baseUrl, { pathname: `/api/v1/series/${seriesId}` });
  if (detail.status !== 200) throw new Error(`GET /api/v1/series/${seriesId} respondeu ${detail.status}`);
  const episode = (detail.body.episodes || []).find((row) => row.season === 1 && row.number === 1);
  const filePath = episode && episode.file ? String(episode.file.path || '') : '';
  if (filePath !== relative) {
    throw new Error(`o scan não registrou ${relative} (episódio: ${JSON.stringify(episode && episode.file)})`);
  }

  return {
    seriesId,
    title,
    file: relative,
    bytes: video.bytes,
    scan: scan.body,
    episodeId: episode.id,
    episodeNumber: 1,
    season: 1,
    downloadId: `journey-${runId}`,
  };
}
