/**
 * Report formatting for the journey watch.
 *
 * The run has exactly two endings: every hop passed, or the first broken hop ends the run with a
 * sentence that names it. Nothing here decides anything — it only turns `{hop, ok, detail, ms}`
 * into the lines the operator reads.
 */

/** Width of the hop name column, so `ok`/`FAIL` line up without a second pass. */
const NAME_WIDTH = 18;

const dots = (name) => name + ' ' + '.'.repeat(Math.max(3, NAME_WIDTH - name.length));

const ms = (value) => `${Math.round(value)}ms`;

/** One line per hop: `HOP 3/7 player-abre ......... ok 412ms · detail`. */
export function formatHop(result, total) {
  const status = result.ok ? 'ok' : 'FAIL';
  const head = `HOP ${result.hop}/${total} ${dots(result.name)} ${status} ${ms(result.ms)}`;
  return result.detail === '' ? head : `${head} · ${result.detail}`;
}

/**
 * The single line that ends a failed run. The hop number, the name and the observed detail are all
 * mandatory: a bare timeout would hide which of the seven links broke.
 */
export function formatFailure(result) {
  return `JOURNEY FAIL hop ${result.hop} (${result.name}): ${result.detail}`;
}

/** The closing line of a green run. */
export function formatPass(results) {
  const total = results.reduce((sum, r) => sum + r.ms, 0);
  return `JOURNEY PASS ${results.length}/${results.length} · ${ms(total)} de ponta a ponta`;
}

/** Last deliveries of the hub, printed under a failure so the event side is not a guess. */
export function formatHubTail(deliveries, error) {
  if (error) return [`hub: sem leitura das entregas (${error})`];
  if (!deliveries || deliveries.length === 0) return ['hub: nenhuma entrega registrada'];
  return [
    `hub: últimas ${deliveries.length} entregas`,
    ...deliveries.map((d) => {
      const attempt = d.attempts === undefined ? '' : ` · tentativa ${d.attempts}`;
      const code = d.exit_code === null || d.exit_code === undefined ? '' : ` · exit ${d.exit_code}`;
      const err = d.last_error ? ` · ${String(d.last_error).slice(0, 80)}` : '';
      return `  #${d.id} ${d.topic} → ${d.subscriber} [${d.status}${code}${attempt}]${err}`;
    }),
  ];
}
