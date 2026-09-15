# nginx COM suporte a Proxy-WASM — exigido pelo plugin do Sablier.
#
# O plugin oficial do Sablier para nginx e um modulo Proxy-WASM (WASM), e o nginx
# oficial NAO carrega WASM. Base = exemplo oficial do projeto (Kong ngx_wasm_module,
# prerelease 0.6.0, build v8 x86_64): o tarball ja traz o binario nginx compilado com
# o modulo. Mantemos em /opt/nginx-wasm (e nao em /etc/nginx) porque o compose monta
# ./nginx:/etc/nginx:ro — assim os MESMOS arquivos de config continuam valendo.
#
# Uso: so no e2e (docker-compose.jellyfin.yml, servico nginx).
FROM ubuntu:25.10

RUN apt-get update \
 && apt-get install -y --no-install-recommends libatomic1 ca-certificates wget \
 && rm -rf /var/lib/apt/lists/*

# nginx + modulo wasm (Kong ngx_wasm_module prerelease 0.6.0)
ARG WASMX_URL=https://github.com/Kong/ngx_wasm_module/releases/download/prerelease-0.6.0/wasmx-prerelease-0.6.0-v8-x86_64-ubuntu22.04.tar.gz
RUN mkdir -p /opt/nginx-wasm \
 && wget -qO /tmp/wasmx.tar.gz "$WASMX_URL" \
 && tar -xzf /tmp/wasmx.tar.gz -C /tmp \
 && cp -a /tmp/wasmx-prerelease-0.6.0-v8-x86_64-ubuntu22.04/. /opt/nginx-wasm/ \
 && rm -rf /tmp/wasmx.tar.gz /tmp/wasmx-prerelease-0.6.0-v8-x86_64-ubuntu22.04 \
 && /opt/nginx-wasm/nginx -V 2>&1 | head -2

# plugin Proxy-WASM do Sablier — caminho referenciado no bloco `wasm` do nginx.conf
ARG SABLIER_PLUGIN_VERSION=v1.1.0
RUN mkdir -p /wasm \
 && wget -qO /wasm/sablierproxywasm.wasm \
      "https://github.com/sablierapp/sablier-proxywasm-plugin/releases/download/${SABLIER_PLUGIN_VERSION}/sablier-proxywasm-plugin.wasm" \
 && ls -la /wasm/

WORKDIR /opt/nginx-wasm
CMD ["/opt/nginx-wasm/nginx", "-g", "daemon off;", "-c", "/etc/nginx/nginx.conf"]
