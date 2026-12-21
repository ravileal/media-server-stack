#!/bin/bash
# Static contract of executor/Dockerfile:
#   - distro package tooling available: nfpm, dpkg-scanpackages (dpkg-dev),
#     createrepo_c, apk (apk-tools-static), repo-add (pacman-package-manager),
#     modern Rust toolchain copied from rust:1-slim with the static musl
#     target/linker (x86_64-unknown-linux-musl + musl-tools/musl-dev) so
#     binaries run on Alpine musl as well as glibc distros + gzip/tar helpers;
#     static ffmpeg/ffprobe for the liveplay smoke;
#   - base executor contract preserved: python3.12-slim, node binary,
#     docker-cli + compose, runner.py entrypoint, /scripts mount point;
#   - no pinned executor tag literal is built/targeted.
set -euo pipefail
HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
DOCKERFILE="$HERE/../Dockerfile"
FAILS=0; CHECKS=0
ok() { CHECKS=$((CHECKS + 1)); printf 'ok - %s\n' "$1"; }
fail() { CHECKS=$((CHECKS + 1)); FAILS=$((FAILS + 1)); printf 'FAIL - %s\n' "$1"; }
[ -f "$DOCKERFILE" ] || { printf 'FAIL - %s missing\n' "$DOCKERFILE"; exit 1; }
has() { if grep -Fq -- "$1" "$DOCKERFILE"; then ok "Dockerfile has $1"; else fail "Dockerfile missing $1"; fi; }
has_not() { if grep -Fq -- "$1" "$DOCKERFILE"; then fail "Dockerfile unexpectedly has $1"; else ok "Dockerfile lacks $1"; fi; }

has "FROM python:3.12-slim"
has "COPY --from=node:24-slim /usr/local/bin/node /usr/local/bin/node"
has "COPY runner.py /runner.py"
has 'ENTRYPOINT ["python3", "/runner.py"]'
has "mkdir -p /scripts"
has "docker-cli"
has "docker-compose"
has "jq"
has "curl"

# Package tooling (single stage sources or apt packages)
has "FROM alpine:3.20 AS apk-tools"
has "apk add --no-cache apk-tools-static"
has "COPY --from=apk-tools /sbin/apk.static /usr/local/bin/apk"
has "FROM goreleaser/nfpm:v2.43.0 AS nfpm"
has "COPY --from=nfpm /usr/bin/nfpm /usr/local/bin/nfpm"
has "dpkg-dev"
has "createrepo-c"
has "pacman-package-manager"
has "makepkg"
has "gzip"
has "libarchive-tools"
has "binutils"
has "gnupg"
has "openssl"
RUN_APT_BLOCK=$(awk '/^RUN apt-get update/{f=1} f{print} f && !/\\$/{exit}' "$DOCKERFILE")
if printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "libarchive-tools" && \
   printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "binutils" && \
   printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "gnupg" && \
   printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "openssl"; then
  ok "package signing tools are in the same apt layer"
else
  fail "package signing tools are not in the same apt layer"
fi
if printf '%s\n' "$RUN_APT_BLOCK" | grep -Eq '(^|[[:space:]])cargo([[:space:]]|$)'; then
  fail "Dockerfile still installs the old apt cargo"
else
  ok "Dockerfile does not install the old apt cargo"
fi
has "FROM rust:1-slim AS rust"
RUST_STAGE_BLOCK=$(awk '/^FROM rust:1-slim AS rust/{f=1;next} f && /^FROM /{exit} f{print}' "$DOCKERFILE")
if printf '%s\n' "$RUST_STAGE_BLOCK" | grep -Fq "rustup target add x86_64-unknown-linux-musl"; then
  ok "rust stage adds x86_64-unknown-linux-musl target"
else
  fail "rust stage missing rustup target add x86_64-unknown-linux-musl"
fi
if printf '%s\n' "$RUST_STAGE_BLOCK" | grep -Fq "x86_64-unknown-linux-musl"; then
  ok "rust stage configures static musl target"
else
  fail "rust stage lacks static musl target config"
fi
has "COPY --from=rust /usr/local/cargo /usr/local/cargo"
has "COPY --from=rust /usr/local/rustup /usr/local/rustup"
has 'ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH'
if printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "musl-tools" && \
   printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "musl-dev" && \
   printf '%s\n' "$RUN_APT_BLOCK" | grep -Fq "gcc"; then
  ok "musl-tools/musl-dev/gcc are in the executor apt layer for static musl builds"
else
  fail "executor apt layer lacks musl-tools/musl-dev/gcc"
fi
has "FROM mwader/static-ffmpeg:7.0.2 AS ffmpeg"
has "COPY --from=ffmpeg /ffmpeg /usr/local/bin/ffmpeg"
has "COPY --from=ffmpeg /ffprobe /usr/local/bin/ffprobe"

has_not "trace-95538a3"
has_not "hub-executor:local"

printf '\n%d checks, %d failures\n' "$CHECKS" "$FAILS"
[ "$FAILS" -eq 0 ] || exit 1
