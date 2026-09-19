#!/usr/bin/env python3
"""poc.py — NATS JetStream: fan-out, retry configuravel e log de falhas com retencao.

Subcomandos:
  setup    cria os streams (EVENTS, FAILED com 30d, e um temporario pra provar a limpeza)
  fanout   1 publicacao -> N consumidores duraveis (cada um recebe a mensagem)
  retry    consumidor que sempre falha: NAK + backoff, estoura max_deliver
  dlq      servico de dead-letter: escuta o advisory e copia a mensagem pro FAILED
  verify   mostra o que ficou no FAILED e prova a limpeza automatica por MaxAge
  bench    mede latencia publish->consume e throughput

NAO e' integracao no repo: e' o PoC do estudo E10 (BACKLOG). Sobe um `poc-nats` a parte e roda
contra ele; nada do stack depende disto. O numero do E10 traz as medicoes.

    docker run -d --name poc-nats -p 14222:4222 -p 18222:8222 -v /tmp/nats-poc/data:/data \\
      nats:latest -js -sd /data -m 8222
    uv venv /tmp/nats-poc/venv && uv pip install --python /tmp/nats-poc/venv/bin/python nats-py
    /tmp/nats-poc/venv/bin/python scripts/estudo-nats-jetstream.py setup
    # e entao: fanout | retry | dlq | verify | bench | latency
"""
import asyncio, json, os, statistics, sys, time

import nats
from nats.errors import TimeoutError as NatsTimeout
from nats.js.api import ConsumerConfig, AckPolicy

URL = os.environ.get("NATS_URL", "nats://127.0.0.1:14222")
EVENTS, FAILED, TMP = "EVENTS", "FAILED", "TMP_LIMPEZA"
RETENCAO_FALHAS = 30 * 24 * 60 * 60          # 30 dias — o pedido do usuario
RETENCAO_DEMO = 15                            # segundos, so' pra provar a limpeza agora
MAX_DELIVER = int(os.environ.get("MAX_DELIVER", "3"))
ACK_WAIT = float(os.environ.get("ACK_WAIT", "2"))
BACKOFF = [1, 2, 5][:max(0, MAX_DELIVER - 1)]


def log(*a):
    print("   ", *a, flush=True)


async def _on_err(e):
    log("erro de conexao:", e)


async def conn():
    return await nats.connect(URL, error_cb=_on_err)


# ---------------------------------------------------------------- setup
async def cmd_setup():
    nc = await conn()
    js = nc.jetstream()

    await js.delete_stream(EVENTS) if await _existe(js, EVENTS) else None
    await js.delete_stream(FAILED) if await _existe(js, FAILED) else None

    await js.add_stream(name=EVENTS, subjects=["media.>"], storage="file",
                        description="eventos do stack (o 'work queue')")
    log(f"stream {EVENTS}: subjects=media.> storage=file")

    # O log de retries que falharam: stream propria, com MaxAge. A limpeza dos 30 dias e'
    # feita pelo PROPRIO JetStream — nao precisa de cron, job ou script de purge.
    await js.add_stream(name=FAILED, subjects=["failed.>"], storage="file",
                        max_age=RETENCAO_FALHAS,
                        description="deliveries que estouraram max_deliver (retencao 30d)")
    log(f"stream {FAILED}: subjects=failed.> max_age={RETENCAO_FALHAS}s (30 dias)")

    # temporario com TTL curto: prova que o MaxAge limpa sozinho, sem esperar 30 dias
    await js.add_stream(name=TMP, subjects=["tmp.>"], storage="file", max_age=RETENCAO_DEMO)
    log(f"stream {TMP}: max_age={RETENCAO_DEMO}s (so' pra demonstrar a limpeza)")

    # fan-out: N consumidores duraveis no MESMO subject. Cada durable tem seu proprio cursor,
    # entao cada um recebe TODAS as mensagens. (Um unico consumidor com N workers seria
    # work-queue: divide a carga. Sao coisas diferentes, e o JetStream faz as duas.)
    for nome in ("fanout-a", "fanout-b", "fanout-c"):
        await js.add_consumer(EVENTS, ConsumerConfig(
            durable_name=nome, ack_policy=AckPolicy.EXPLICIT, ack_wait=30,
            filter_subject="media.imported"))
    log("consumidores fanout-a/b/c no subject media.imported (cada um recebe tudo)")

    # retry configuravel: max_deliver, ack_wait e backoff POR CONSUMIDOR
    await js.add_consumer(EVENTS, ConsumerConfig(
        durable_name="flaky", ack_policy=AckPolicy.EXPLICIT,
        ack_wait=ACK_WAIT, max_deliver=MAX_DELIVER, backoff=BACKOFF or None,
        filter_subject="media.translate"))
    log(f"consumidor flaky: max_deliver={MAX_DELIVER} ack_wait={ACK_WAIT}s backoff={BACKOFF}")
    await nc.close()


async def _existe(js, nome):
    try:
        await js.stream_info(nome)
        return True
    except Exception:
        return False


# ---------------------------------------------------------------- fan-out
async def cmd_fanout():
    nc = await conn()
    js = nc.jetstream()
    payload = {"id": 1, "evento": "media.imported", "arquivo": "ep01.mkv"}
    await js.publish("media.imported", json.dumps(payload).encode())
    log(f"1 publicacao em media.imported: {payload}")

    # sem nenhum consumidor para desenhar, cada durable guarda a mensagem pra si
    for nome in ("fanout-a", "fanout-b", "fanout-c"):
        info = await js.consumer_info(EVENTS, nome)
        log(f"consumidor {nome}: {info.num_pending} mensagem(ns) esperando por ele")
    log("=> cada consumidor recebeu a MESMA publicacao (fan-out, nao divisao de carga)")
    await nc.close()


# ---------------------------------------------------------------- retry
async def cmd_retry():
    nc = await conn()
    js = nc.jetstream()
    await js.publish("media.translate", json.dumps({"id": 7, "arquivo": "ep07.mkv"}).encode())
    log("publicado em media.translate (o consumidor 'flaky' vai falhar de proposito)")

    sub = await js.pull_subscribe("media.translate", durable="flaky", stream=EVENTS)
    tentativas = []
    for i in range(MAX_DELIVER):
        try:
            msgs = await sub.fetch(1, timeout=ACK_WAIT + 6)
        except NatsTimeout:
            log(f"tentativa {i+1}: timeout esperando (backoff)")
            continue
        for m in msgs:
            meta = m.metadata
            tentativas.append({"delivery": meta.num_delivered, "t": round(time.time(), 2)})
            log(f"entrega #{meta.num_delivered}: falhou de proposito -> nak()")
            await m.nak(delay=1)
    for a, b in zip(tentativas, tentativas[1:]):
        log(f"intervalo entre entregas: {b['t'] - a['t']:.1f}s")
    log(f"max_deliver={MAX_DELIVER} atingido: o JetStream para de entregar e publica o advisory")
    await nc.close()


# ---------------------------------------------------------------- dead-letter
async def cmd_dlq(segundos="25"):
    """Servico de dead-letter: escuta o advisory de max_deliver e arquiva a mensagem.

    O advisory diz QUAL mensagem estourou (stream + sequencia), mas nao carrega o corpo: o
    servico busca a mensagem original pelo stream_seq e republica no stream FAILED.
    """
    nc = await conn()
    js = nc.jetstream()
    arquivadas = []

    async def on_advisory(msg):
        try:
            d = json.loads(msg.data)
            stream, seq = d["stream"], d["stream_seq"]
            orig = await js.get_msg(stream, seq)
            corpo = json.loads(orig.data)
            registro = {
                "stream": stream, "consumer": d["consumer"], "entregas": d["deliveries"],
                "subject_original": orig.subject, "corpo": corpo,
                "arquivado_em": time.strftime("%Y-%m-%dT%H:%M:%S"),
            }
            await js.publish(f"failed.{orig.subject}", json.dumps(registro).encode())
            # A mensagem veio de get_msg, nao de um consumidor: nao existe ack pra ela. O
            # primitivo certo pra tirar o original do stream depois de arquivado e' delete_msg
            # por sequencia. Sem isso o EVENTS acumularia pra sempre os que estouraram.
            await js.delete_msg(stream, seq)
            arquivadas.append(registro)
            log(f"advisory: {stream}/{d['consumer']} seq={seq} apos {d['deliveries']} entregas"
                f" -> arquivado em failed.{orig.subject}")
        except Exception as e:
            log("erro no dlq:", e)

    sub = await nc.subscribe("$JS.EVENT.ADVISORY.CONSUMER.MAX_DELIVERIES.>", cb=on_advisory)
    # subscribe() com callback e' assincrono: sem o flush o servidor pode ainda nao ter
    # registrado o interesse quando o primeiro advisory sai, e a mensagem se perde.
    await nc.flush()
    log(f"dlq escutando o advisory por {segundos}s...")
    await asyncio.sleep(float(segundos))
    await sub.unsubscribe()
    log(f"arquivadas nesta janela: {len(arquivadas)}")
    await nc.close()


# ---------------------------------------------------------------- verify
async def cmd_verify():
    nc = await conn()
    js = nc.jetstream()
    for nome in (EVENTS, FAILED, TMP):
        try:
            i = await js.stream_info(nome)
            log(f"stream {nome}: {i.state.messages} msg, {i.state.bytes} bytes, "
                f"max_age={i.config.max_age}")
        except Exception as e:
            log(f"stream {nome}: {e}")
    sub = await js.subscribe("failed.>", stream=FAILED, ordered_consumer=True)
    n = 0
    while True:
        try:
            m = await sub.next_msg(timeout=2)
        except NatsTimeout:
            break
        n += 1
        d = json.loads(m.data)
        log(f"FAILED[{n}] consumer={d['consumer']} entregas={d['entregas']} "
            f"subject={d['subject_original']} corpo={d['corpo']}")
    await sub.unsubscribe()
    if n == 0:
        log("FAILED vazio (rode: poc.py dlq antes)")

    # limpeza automatica: o TMP tem TTL de 15s; o JetStream purga sozinho
    await js.publish("tmp.x", b"mensagem que vai expirar")
    log(f"publicado em {TMP} (max_age={RETENCAO_DEMO}s) — esperando expirar...")
    await asyncio.sleep(RETENCAO_DEMO + 6)
    i = await js.stream_info(TMP)
    log(f"{TMP} depois de {RETENCAO_DEMO + 6}s: {i.state.messages} msg "
        f"=> {'PURGADO sozinho' if i.state.messages == 0 else 'ainda tem msg'}")
    await nc.close()


# ---------------------------------------------------------------- bench
async def cmd_bench(n="3000"):
    n = int(n)
    nc = await conn()
    js = nc.jetstream()
    await js.add_stream(name="BENCH", subjects=["bench.>"], storage="file") \
        if not await _existe(js, "BENCH") else None
    await js.purge_stream("BENCH")

    # latencia: o consumidor compara o horario do publish com o do receive
    t0 = time.time()
    for i in range(n):
        await js.publish("bench.x", json.dumps({"seq": i, "ts": time.time()}).encode())
    dt_pub = time.time() - t0
    log(f"publish: {n} msgs em {dt_pub:.2f}s = {n/dt_pub:,.0f} msg/s (com ack de cada uma)")

    sub = await js.pull_subscribe("bench.x", durable="bench-c", stream="BENCH")
    lat, lidos, t0 = [], 0, time.time()
    while lidos < n:
        try:
            msgs = await sub.fetch(min(500, n - lidos), timeout=5)
        except NatsTimeout:
            break
        for m in msgs:
            lat.append((time.time() - json.loads(m.data)["ts"]) * 1000)
            await m.ack()
            lidos += 1
    dt_con = time.time() - t0
    lat.sort()
    def pct(p):
        return lat[min(len(lat) - 1, int(len(lat) * p))]
    log(f"consume: {lidos} msgs em {dt_con:.2f}s = {lidos/dt_con:,.0f} msg/s")
    log(f"latencia publish->consume: p50={pct(0.50):.2f}ms p95={pct(0.95):.2f}ms "
        f"p99={pct(0.99):.2f}ms max={lat[-1]:.2f}ms")
    i = await js.stream_info("BENCH")
    log(f"disco: {i.state.bytes} bytes pra {i.state.messages} msgs "
        f"= {i.state.bytes/max(1, i.state.messages):.0f} B/msg")
    await nc.close()


# ---------------------------------------------------------------- latencia
async def cmd_latency(n="500"):
    """Latencia publish->consume DE VERDADE: consumidor rodando em paralelo.

    O bench acima publica tudo e so' depois consome, entao o que ele chama de latencia e' a
    espera na fila (deu p50 de 235ms — artefato). Aqui o consumidor sobe ANTES e fica esperando,
    que e' o caso real: a mensagem chega e e' processada na hora.
    """
    n = int(n)
    nc = await conn()
    js = nc.jetstream()
    if not await _existe(js, "LAT"):
        await js.add_stream(name="LAT", subjects=["lat.>"], storage="file")
    await js.purge_stream("LAT")

    lat, pronto = [], asyncio.Event()

    async def consumidor():
        sub = await js.pull_subscribe("lat.x", durable="lat-c", stream="LAT")
        pronto.set()
        lidos = 0
        while lidos < n:
            try:
                msgs = await sub.fetch(50, timeout=3)
            except NatsTimeout:
                break
            for m in msgs:
                lat.append((time.time() - json.loads(m.data)["ts"]) * 1000)
                await m.ack()
                lidos += 1

    task = asyncio.create_task(consumidor())
    await pronto.wait()
    t0 = time.time()
    for i in range(n):
        await js.publish("lat.x", json.dumps({"seq": i, "ts": time.time()}).encode())
        await asyncio.sleep(0.002)          # ~500/s, ritmo de evento de verdade
    await task
    dt = time.time() - t0
    lat.sort()
    def pct(p):
        return lat[min(len(lat) - 1, int(len(lat) * p))]
    log(f"{len(lat)} msgs publicadas em {dt:.2f}s (com consumidor ativo)")
    log(f"latencia publish->consume: p50={pct(0.50):.2f}ms p95={pct(0.95):.2f}ms "
        f"p99={pct(0.99):.2f}ms max={lat[-1]:.2f}ms")
    await nc.close()


CMDS = {"setup": cmd_setup, "fanout": cmd_fanout, "retry": cmd_retry,
        "dlq": cmd_dlq, "verify": cmd_verify, "bench": cmd_bench, "latency": cmd_latency}

if __name__ == "__main__":
    if len(sys.argv) < 2 or sys.argv[1] not in CMDS:
        print("uso:", " | ".join(CMDS)); sys.exit(1)
    asyncio.run(CMDS[sys.argv[1]](*sys.argv[2:]))
