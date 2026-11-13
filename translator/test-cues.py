#!/usr/bin/env python3
"""test-cues.py — contrato do `POST /cues` do translator (stdlib, sem framework).

O endpoint e' o caminho quente do player: ele manda os cues de um trecho da legenda e precisa
receber A MESMA QUANTIDADE, NA MESMA ORDEM, com id/start/end ecoados e `<i>`/`<b>` intactos.
Um bug aqui nao quebra o player — ele mostra a legenda em ingles e o usuario so' percebe depois.

O teste sobe o Handler REAL numa porta efemera e troca so' a funcao de traducao (`app.TRADUZ`)
por um duble: o contrato da rota e' exercitado de ponta a ponta (HTTP, validacao, status codes)
SEM carregar o ctranslate2, sem modelo e sem rede.

uso:
  python3 translator/test-cues.py          # 0 = tudo verde
"""
import importlib.util
import json
import pathlib
import re
import sys
import threading
import urllib.error
import urllib.request

AQUI = pathlib.Path(__file__).resolve().parent


def carrega_app():
    spec = importlib.util.spec_from_file_location("translator_app", AQUI / "app.py")
    mod = importlib.util.module_from_spec(spec)
    sys.modules["translator_app"] = mod
    spec.loader.exec_module(mod)
    # o log do service escreve em /var/log/translator.log; no teste basta nao poluir o stdout
    mod.log = lambda msg: None
    return mod


app = carrega_app()

# duble deterministico: traduz PALAVRA a palavra preservando pontuacao, entao o resultado e'
# previsivel o bastante para comparar com o exemplo do contrato ("Hello\\nworld" -> "Olá\\nmundo").
DIC = {
    "Hello": "Olá", "world": "mundo", "Good": "Bom", "morning": "dia",
    "Run": "Corra", "now": "agora", "Don't": "Não", "stop": "pare",
}


def duble(texto: str) -> str:
    return re.sub(r"[A-Za-z']+", lambda m: DIC.get(m.group(0), m.group(0)), texto)


def quebra(texto: str) -> str:
    raise RuntimeError("modelo explodiu")


def sem_modelo(texto: str) -> str:
    raise app.ModeloIndisponivel("pacote Argos nao encontrado")


def sobe_servidor():
    srv = app.ThreadingHTTPServer(("127.0.0.1", 0), app.Handler)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    return srv, f"http://127.0.0.1:{srv.server_address[1]}"


def post(base: str, corpo: bytes, cabecalhos=None):
    req = urllib.request.Request(
        base + "/cues", data=corpo, method="POST",
        headers={"Content-Type": "application/json", **(cabecalhos or {})},
    )
    try:
        with urllib.request.urlopen(req, timeout=15) as r:
            return r.status, json.loads(r.read() or b"{}"), dict(r.headers)
    except urllib.error.HTTPError as exc:
        return exc.code, json.loads(exc.read() or b"{}"), dict(exc.headers)


FALHAS = []


def checa(nome: str, ok: bool, detalhe: str = "") -> None:
    print(("  ok   " if ok else "  FALHA ") + nome + (f"   [{detalhe}]" if detalhe and not ok else ""))
    if not ok:
        FALHAS.append(nome)


def main() -> int:
    srv, base = sobe_servidor()
    original = app.TRADUZ
    app.TRADUZ = duble
    try:
        # 1. contrato basico: quantidade, ordem, timing ecoado, nome do modelo
        cues = [
            {"id": "0", "start": "00:00:01.000", "end": "00:00:03.500", "text": "Hello\nworld"},
            {"id": "1", "start": "00:00:04.000", "end": "00:00:06.000", "text": "Good morning"},
        ]
        st, corpo, cab = post(base, json.dumps({"cues": cues}).encode())
        checa("200 no request valido", st == 200, f"status={st} body={corpo}")
        saida = corpo.get("cues") or []
        checa("mesma quantidade de cues", len(saida) == len(cues), f"{len(saida)} != {len(cues)}")
        checa("mesma ordem de ids", [c.get("id") for c in saida] == ["0", "1"], str(saida))
        checa("timing ecoado",
              [(c.get("start"), c.get("end")) for c in saida]
              == [(c["start"], c["end"]) for c in cues], str(saida))
        checa("quebra de linha preservada (Hello\\nworld -> Olá\\nmundo)",
              saida[0].get("text") == "Olá\nmundo", repr(saida[0].get("text")))
        checa("texto simples traduzido",
              saida[1].get("text") == "Bom dia", repr(saida[1].get("text")))
        checa("model no corpo", corpo.get("model") == "argos-en-pt", repr(corpo.get("model")))
        checa("CORS liberado", cab.get("Access-Control-Allow-Origin") == "*", str(cab))

        # 2. tags inline preservadas (o player desenha italico/negrito)
        st, corpo, _ = post(base, json.dumps({"cues": [
            {"id": "7", "start": "00:00:10.000", "end": "00:00:12.000",
             "text": "<i>Hello</i> world"},
        ]}).encode())
        texto = (corpo.get("cues") or [{}])[0].get("text", "")
        checa("200 com tag inline", st == 200, f"status={st}")
        checa("<i>/<b> preservados e texto entre eles traduzido",
              texto == "<i>Olá</i> mundo", repr(texto))

        # 3. frase cortada no meio do cue continua completa (split por sentenca)
        st, corpo, _ = post(base, json.dumps({"cues": [
            {"id": "8", "start": "00:00:13.000", "end": "00:00:15.000",
             "text": "Run now. Don't stop!"},
        ]}).encode())
        texto = (corpo.get("cues") or [{}])[0].get("text", "")
        checa("duas frases no mesmo cue, as duas traduzidas",
              texto == "Corra agora. Não pare!", repr(texto))

        # 4. cue vazio e' ecoado sem chamar o modelo
        st, corpo, _ = post(base, json.dumps({"cues": [
            {"id": "9", "start": "00:00:16.000", "end": "00:00:17.000", "text": ""},
        ]}).encode())
        checa("cue vazio ecoado", st == 200 and (corpo.get("cues") or [{}])[0].get("text") == "",
              f"status={st} body={corpo}")

        # 5. traducao que explode -> 502 (o player mantem a legenda original)
        app.TRADUZ = quebra
        st, corpo, _ = post(base, json.dumps({"cues": [
            {"id": "0", "start": "00:00:01.000", "end": "00:00:02.000", "text": "Hello"},
        ]}).encode())
        checa("502 translate_failed quando a traducao levanta",
              st == 502 and corpo.get("error") == "translate_failed", f"status={st} body={corpo}")

        # 6. modelo nao carregado -> 503
        app.TRADUZ = sem_modelo
        st, corpo, _ = post(base, json.dumps({"cues": [
            {"id": "0", "start": "00:00:01.000", "end": "00:00:02.000", "text": "Hello"},
        ]}).encode())
        checa("503 model_not_loaded quando o modelo nao carregou",
              st == 503 and corpo.get("error") == "model_not_loaded", f"status={st} body={corpo}")

        app.TRADUZ = duble
        # 7. validacoes de entrada
        st, corpo, _ = post(base, b"{nao e json")
        checa("400 em JSON invalido", st == 400, f"status={st} body={corpo}")
        st, corpo, _ = post(base, json.dumps({"x": 1}).encode())
        checa("400 sem 'cues'", st == 400, f"status={st} body={corpo}")
        st, corpo, _ = post(base, json.dumps({"cues": "nao e lista"}).encode())
        checa("400 com 'cues' que nao e' lista", st == 400, f"status={st} body={corpo}")
        st, corpo, _ = post(base, json.dumps({"cues": [{"id": "0", "text": 5}]}).encode())
        checa("400 em cue sem text string", st == 400, f"status={st} body={corpo}")

        # 8. limites: 500 cues / 4 KB por cue -> 413
        muitos = [{"id": str(i), "start": "00:00:01.000", "end": "00:00:02.000", "text": "ok"}
                  for i in range(app.MAX_CUES + 1)]
        st, corpo, _ = post(base, json.dumps({"cues": muitos}).encode())
        checa(f"413 acima de {app.MAX_CUES} cues", st == 413, f"status={st} body={corpo}")
        grande = [{"id": "0", "start": "00:00:01.000", "end": "00:00:02.000",
                   "text": "a" * (app.MAX_CUE_BYTES + 1)}]
        st, corpo, _ = post(base, json.dumps({"cues": grande}).encode())
        checa(f"413 em cue acima de {app.MAX_CUE_BYTES} bytes", st == 413,
              f"status={st} body={corpo}")
        limite_ok = [{"id": "0", "start": "00:00:01.000", "end": "00:00:02.000",
                      "text": "a" * app.MAX_CUE_BYTES}]
        st, corpo, _ = post(base, json.dumps({"cues": limite_ok}).encode())
        checa("200 no limite exato de 4 KB (borda inclusa)", st == 200, f"status={st}")

        # 9. funcao pura: a excecao da fn chega a quem chamou (o handler e' quem traduz em 502)
        try:
            app.traduz_cues([{"id": "0", "start": "s", "end": "e", "text": "Hello"}], quebra)
            propagou = False
        except RuntimeError:
            propagou = True
        checa("traduz_cues propaga a falha da fn", propagou)

        # 10. CORS no preflight
        req = urllib.request.Request(base + "/cues", method="OPTIONS")
        with urllib.request.urlopen(req, timeout=10) as r:
            checa("OPTIONS /cues responde 204 com CORS",
                  r.status == 204 and r.headers.get("Access-Control-Allow-Origin") == "*",
                  f"status={r.status}")
    finally:
        app.TRADUZ = original
        srv.shutdown()
        srv.server_close()

    print()
    if FALHAS:
        print(f"FALHOU: {len(FALHAS)} verificacao(oes): {', '.join(FALHAS)}")
        return 1
    print("OK: contrato do /cues verde")
    return 0


if __name__ == "__main__":
    sys.exit(main())
