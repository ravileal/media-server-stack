# hub-executor — disposable image the event-hub runs once per event.
#
# It is ONE image for every language a command may be written in: the runner dispatches by
# extension (bash: .sh/.bash, python: .py, node: .js/.cjs/.mjs) and executes anything else
# directly through its shebang. Adding a command never means a new image or a new base.
#
# It carries NO command. The hub mounts the host directory named by HUB_EXECUTOR_SCRIPTS
# (flag `--executor-scripts`) read-only at /scripts, so a new script is a new FILE there: the
# next delivery dispatches it, no rebuild and no restart. Baked commands are the exception.
#
# argv[1] = the command name (a file in /scripts, without the extension) and the event
# arrives as EVENT_HUB_EVENT / EVENT_HUB_EVENT_ID / EVENT_HUB_ATTEMPT. No state, no mounts
# besides the commands directory: the container dies after each run. The network is defined by
# the hub (--executor-network). The commands talk to the Sonarr/Transmission APIs with curl +
# jq, hence those two packages here.
#
# node comes as the official binary copied from node:24-slim (same Debian bookworm base,
# compatible glibc) instead of the Debian package: no npm, no corepack, one ~150 MB binary.
# Measured cost of having node here — transfer (save|gzip) 46 MB -> 89 MB, on-disk layers
# 196 MB -> 369 MB, container boot unchanged (350-410 ms, no-op run). Drop the COPY line and
# the .js/.cjs/.mjs entries of runner.py if node ever stops being worth that.
#
# Distro package tooling (pipeline-package-build/publish/prune): nfpm builds the 4
# packages; dpkg-scanpackages (dpkg-dev), createrepo_c, apk (apk-tools-static from
# Alpine) and repo-add (pacman-package-manager) generate the APT/RPM/APK/pacman
# indexes. The modern Rust toolchain comes from rust:1-slim (same Debian 13 base)
# so cargo/rustc satisfy current Cargo.lock MSRV instead of Debian's old apt cargo.
# The static musl target is fetched in the rust stage and linked in the final
# image with musl-tools/musl-gcc so release binaries also run on Alpine musl.
# The pinned executor tag used by the gated capture is never built/retagged by this image.
FROM alpine:3.20 AS apk-tools
RUN apk add --no-cache apk-tools-static

FROM goreleaser/nfpm:v2.43.0 AS nfpm

# Static ffmpeg/ffprobe for the liveplay release smoke (pipeline-smoke-image.sh
# copies the binaries into the clean player container; a dynamic build would
# miss its libs in python:3.12-slim). PIPELINE_SMOKE_FFMPEG/PIPELINE_SMOKE_FFPROBE
# can still override them per run.
FROM mwader/static-ffmpeg:7.0.2 AS ffmpeg

FROM rust:1-slim AS rust
RUN rustup target add x86_64-unknown-linux-musl

FROM python:3.12-slim

COPY --from=node:24-slim /usr/local/bin/node /usr/local/bin/node
COPY --from=apk-tools /sbin/apk.static /usr/local/bin/apk
COPY --from=nfpm /usr/bin/nfpm /usr/local/bin/nfpm
COPY --from=ffmpeg /ffmpeg /usr/local/bin/ffmpeg
COPY --from=ffmpeg /ffprobe /usr/local/bin/ffprobe
COPY --from=rust /usr/local/cargo /usr/local/cargo
COPY --from=rust /usr/local/rustup /usr/local/rustup
ENV RUSTUP_HOME=/usr/local/rustup CARGO_HOME=/usr/local/cargo PATH=/usr/local/cargo/bin:$PATH
ENV CC_x86_64_unknown_linux_musl=musl-gcc CARGO_TARGET_X86_64_UNKNOWN_LINUX_MUSL_LINKER=musl-gcc

# docker CLI + compose plugin: the `deploy` command drives the host daemon through the
# socket the hub mounts for subscribers that declare `docker: true`. They have to be in the
# SAME apt layer as the rest — a separate RUN would add a layer for no reason. The base is
# Debian, so the package names are the Debian ones: `docker-cli` ships the client and
# `docker-compose` installs the v2 plugin at /usr/libexec/docker/cli-plugins.
# Static ffmpeg/ffprobe come from the ffmpeg multi-stage above (liveplay smoke).
# Package repo tools are in the same layer: dpkg-scanpackages (dpkg-dev), createrepo_c
# (createrepo-c), repo-add (pacman-package-manager + makepkg helper scripts + bsdtar from
# libarchive-tools), ar (binutils), gcc/libc6-dev + musl-tools/musl-dev as linkers for the
# copied Rust toolchain and static musl C deps (sqlite/ring),
# plus gzip/tar used by the index manifests and gnupg/openssl to sign packages/indices.
RUN apt-get update \
 && apt-get install -y --no-install-recommends bash curl jq git ca-certificates \
      docker-cli docker-compose \
      dpkg-dev createrepo-c gzip pacman-package-manager makepkg \
      libarchive-tools binutils gnupg openssl gcc libc6-dev musl-tools musl-dev \
 && rm -rf /var/lib/apt/lists/*

COPY runner.py /runner.py

# Empty on purpose: it is the mount point of the commands directory. Created here so the image
# alone still answers `--list` with "nothing" instead of a missing-directory error.
RUN mkdir -p /scripts

ENTRYPOINT ["python3", "/runner.py"]
