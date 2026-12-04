/**
 * http.mjs — a request helper that can set `Host`.
 *
 * The whole stack routes by Host header (`anime.localhost`, `hub.localhost`), and `fetch()` refuses
 * to set it — undici drops the override and the request lands on nginx's default_server (Plex, 502).
 * `node:http` sets it, so every host-side probe of the ingress goes through here.
 */
import http from 'node:http';

/** `request(baseUrl, {method, pathname, host, body}) -> {status, body, text}`. */
export function request(baseUrl, { method = 'GET', pathname, host = 'anime.localhost', body = null, timeoutMs = 30_000 }) {
  const url = new URL(baseUrl);
  const payload = body === null ? null : Buffer.from(JSON.stringify(body));
  return new Promise((resolve, reject) => {
    const req = http.request(
      {
        host: url.hostname,
        port: url.port,
        method,
        path: pathname,
        headers: {
          Host: host,
          ...(payload ? { 'content-type': 'application/json', 'content-length': payload.length } : {}),
        },
        timeout: timeoutMs,
      },
      (res) => {
        const chunks = [];
        res.on('data', (chunk) => chunks.push(chunk));
        res.on('end', () => {
          const text = Buffer.concat(chunks).toString('utf8');
          let parsed = null;
          try {
            parsed = JSON.parse(text);
          } catch {
            parsed = null;
          }
          resolve({ status: res.statusCode, body: parsed, text });
        });
      },
    );
    req.on('timeout', () => req.destroy(new Error(`timeout em ${method} ${pathname}`)));
    req.on('error', reject);
    if (payload) req.write(payload);
    req.end();
  });
}
