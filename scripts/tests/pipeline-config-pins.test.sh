#!/usr/bin/env bash
# ============================================================
# pipeline-config-pins.test.sh — contrato da camada de configuracao/eventos/pins
# (spec 42): pins de producao por versao/digest, imagens locais/dev-only fora
# do provision de producao, eventos de release explicitos e self-deploy do hub
# via hub-deploy.sh (sem pipeline-restart-hub em producao).
#
# Sem Docker/rede: le os arquivos versionados e valida o JSON/YAML e as marcas
# positivas (o que deve existir) e negativas (o que nao pode existir).
# Exit 0 iff every check passes.
# ============================================================
set -euo pipefail

HERE=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
ROOT=$(cd "$HERE/../.." && pwd)
cd "$ROOT"

python3 - <<'PY'
import json, pathlib, re, sys, yaml

checks = 0
fails = 0

def check(name, ok, detail=""):
    global checks, fails
    checks += 1
    if ok:
        print(f"ok - {name}")
    else:
        fails += 1
        print(f"FAIL - {name}" + (f" :: {detail}" if detail else ""))

def read(rel):
    return pathlib.Path(rel).read_text(encoding="utf-8")

ANIDECK_PIN = ("ghcr.io/ravileal/anideck-api@sha256:"
               "244a12697ed1529e87824f08d2e7dc11fb0b5a39bd1688742d1f10a4d8f78774")
HUB_PIN = "ghcr.io/ravileal/nervature@sha256:c8543eab18cc5f21be33ec55e8046f5fd5886212a0bad689df69da62cf81f983"
PLAYER_PIN = "v0.6.23"

# ---------- provision.yaml: pins de producao ----------
prov_text = read("provision.yaml")
spec = yaml.safe_load(prov_text) or {}
profiles = spec.get("profiles") or {}
check("provision.yaml anideck profile pinned by immutable digest",
      (profiles.get("anideck") or {}).get("image") == ANIDECK_PIN,
      f"got={(profiles.get('anideck') or {}).get('image')!r}")
check("provision.yaml has no :latest/:local profile image",
      all(not str((p or {}).get("image") or "").endswith((":latest", ":local"))
          for p in profiles.values() if isinstance(p, dict)))
check("provision.yaml keeps wg-mock/liveplay:source/anideck-api:local out of production",
      all(tok not in prov_text for tok in (
          "wg-mock", "liveplay:source", "anideck-api:local", "nervature:local",
          "translator:latest", "player.source",
      )))

# ---------- setup.sh: defaults e guards ----------
setup_text = read("setup.sh")
check("setup.sh HUB_VERSION default is exact published version",
      'HUB_VERSION="${HUB_VERSION:-1.18.5}"' in setup_text and
      f'HUB_IMAGE="{HUB_PIN}"' in setup_text)
check("setup.sh ANIME_IMAGE default is the immutable digest pin",
      f'ANIME_IMAGE="${{ANIME_IMAGE:-{ANIDECK_PIN}}}"' in setup_text)
check("setup.sh rejects mutable ANIME_IMAGE :latest",
      "ANIME_IMAGE='$ANIME_IMAGE' usa tag mutavel ':latest'" in setup_text)
check("setup.sh rejects mutable PLAYER_VERSION latest/local",
      "PLAYER_VERSION='$PLAYER_VERSION' e' mutavel" in setup_text and
      'latest|local)' in setup_text)
check("setup.sh HUB_PULL_POLICY derives missing for digest/immutable and always for mutable",
      "*@sha256:*) HUB_PULL_POLICY=\"${HUB_PULL_POLICY:-missing}\"" in setup_text and
      "latest|local|beta|alpha|edge|main|master|develop|\"\")" in setup_text and
      'HUB_PULL_POLICY="${HUB_PULL_POLICY:-always}"' in setup_text)
check("setup.sh keeps HUB_IMAGE local build as explicit dev opt-in",
      "HUB_IMAGE=nervature:local" in setup_text)
check("setup.sh documents ffmpeg-tools/hub-executor local-only preservation",
      "hub-executor:local" in setup_text and "trace-95538a3" in setup_text)

# ---------- compose: pins coerentes e dev-only ----------
hub = read("docker-compose.hub.yml")
check("docker-compose.hub.yml default image is exact release pin",
      f"image: ${{HUB_IMAGE:-{HUB_PIN}}}" in hub)
check("docker-compose.hub.yml default pull_policy is missing for immutable pin",
      "pull_policy: ${HUB_PULL_POLICY:-missing}" in hub)
check("docker-compose.hub.yml has no legacy PIPELINE_PUBLISH env keys",
      '"PIPELINE_PUBLISH' not in hub and "- PIPELINE_PUBLISH=" not in hub)
for var in ("PIPELINE_IMAGE_REPO", "HUB_DEPLOY_PHASE", "HUB_DEPLOY_INSTANCE"):
    check(f"docker-compose.hub.yml forwards {var} to hub process",
          f"- {var}=${{{var}:-" in hub)
check("docker-compose.hub.yml defaults HUB_DEPLOY_INSTANCE to anime2",
      "- HUB_DEPLOY_INSTANCE=${HUB_DEPLOY_INSTANCE:-anime2}" in hub)
for var in ("PIPELINE_RELEASE_CHANNEL", "PIPELINE_RELEASE_VERSION",
            "PIPELINE_RELEASE_COMMIT", "PIPELINE_RELEASE_REF"):
    check(f"docker-compose.hub.yml does not inject {var} statically (run input only)",
          f"- {var}=" not in hub)
check("docker-compose.hub.yml documents hub-executor local-only and trace tag preserved",
      "hub-executor:local" in hub and "trace-95538a3" in hub)

anime = read("docker-compose.anime.yml")
check("docker-compose.anime.yml requires ANIME_IMAGE without local fallback",
      'image: "${ANIME_IMAGE:?' in anime and "ANIME_IMAGE:-" not in anime)
check("docker-compose.anime.yml has no anideck-api:local fallback",
      "anideck-api:local" not in anime)
_anideck_block = anime.split("  anideck:", 1)[1].split("  anime-db:", 1)[0]
check("docker-compose.anime.yml pull_policy is coherent with immutable pin (missing)",
      "pull_policy: missing" in _anideck_block and "pull_policy: always" not in _anideck_block)

player = read("docker-compose.player.yml")
check("docker-compose.player.yml default player pin is exact v0.6.23",
      f"PLAYER_VERSION:-{PLAYER_PIN}" in player)
check("docker-compose.player.yml has no latest/local mutable fallback",
      "latest" not in player.split("services:")[1].split("image:", 1)[1].splitlines()[0]
      and "local" not in player.split("services:")[1].split("image:", 1)[1].splitlines()[0])
check("docker-compose.player.yml pull_policy missing for immutable pin",
      "pull_policy: missing" in player)

translator = read("docker-compose.translator.yml")
check("docker-compose.translator.yml is local dev-only translator:local (no translator:latest)",
      "TRANSLATOR_IMAGE:-translator:local" in translator and "translator:latest" not in translator)
check("docker-compose.translator.yml fixes conflicting pull_policy always",
      "pull_policy: missing" in translator and "pull_policy: always" not in translator)
check("docker-compose.translator.yml marks LOCAL/DEV-ONLY",
      "DEV-ONLY" in translator and "nunca publicada" in translator)

ffmpeg = read("docker-compose.ffmpeg.yml")
check("docker-compose.ffmpeg.yml keeps ffmpeg-tools:local with LOCAL-ONLY/smoke docs",
      "image: ffmpeg-tools:local" in ffmpeg and "LOCAL-ONLY" in ffmpeg and "Smoke proprio" in ffmpeg)
check("docker-compose.ffmpeg.yml does not publish ffmpeg-tools to a registry",
      "ghcr.io" not in ffmpeg and "docker push" not in ffmpeg)

source = read("docker-compose.player.source.yml")
check("docker-compose.player.source.yml is explicitly DEV-ONLY/outside production provision",
      "DEV-ONLY" in source and "fora do provision de producao" in source)
vpn_mock = read("docker-compose.vpn-mock.yml")
check("docker-compose.vpn-mock.yml is explicitly TEST/DEV-ONLY/outside production provision",
      "TEST/DEV-ONLY" in vpn_mock and "fora do provision de producao" in vpn_mock
      and "nervature/wg-mock:local" in vpn_mock)

# ---------- events.json: release explicita, sem publish comum/periodico ----------
events_text = read("scripts/events.json")
events = json.loads(events_text)
deploy = events.get("deploy") or {}
pipes = {p["slug"]: p for p in deploy.get("pipelines") or []}
RELEASE_SLUGS = ["anideck-release", "liveplay-release",
                 "nervature-release", "nervature-packages-release"]
for slug in RELEASE_SLUGS:
    check(f"events.json declares release pipeline {slug}", slug in pipes)
check("events.json has no legacy PIPELINE_PUBLISH/PIPELINE_PUBLISH_TAG keys",
      '"PIPELINE_PUBLISH"' not in events_text
      and '"PIPELINE_PUBLISH_TAG"' not in events_text)
check("events.json has no :local publish target",
      "ghcr.io/ravileal/anideck-api:local" not in events_text
      and "ghcr.io/ravileal/nervature:local" not in events_text)
check("events.json common build pipelines never invoke publish/smoke/promote/prune",
      all(all(s.get("command") not in (
          "pipeline-publish-image", "pipeline-smoke-image",
          "pipeline-promote-image", "pipeline-prune-images",
          "pipeline-package-publish", "pipeline-package-prune",
          "pipeline-prune-local")
          for s in pipes[slug]["stages"])
          for slug in ("anideck", "media-stack", "event-hub")))
check("events.json has no periodic pipeline-poll or publish-promote-prune activity",
      all(a.get("slug") not in ("pipeline-poll", "publish", "promote", "prune")
          for a in events.get("activities") or [])
      and all(a.get("pipeline") not in RELEASE_SLUGS
              for a in events.get("activities") or [])
      and (deploy.get("activities") or []) == [])
for slug in ("anideck-release", "liveplay-release", "nervature-release"):
    p = pipes.get(slug, {})
    inputs = {i.get("name"): i for i in p.get("inputs") or []}
    check(f"{slug} declares explicit channel/version/commit/ref inputs",
          set(inputs) == {"PIPELINE_RELEASE_CHANNEL", "PIPELINE_RELEASE_VERSION",
                          "PIPELINE_RELEASE_COMMIT", "PIPELINE_RELEASE_REF"}
          and all(i.get("required") for i in inputs.values())
          and [o.get("value") for o in inputs["PIPELINE_RELEASE_CHANNEL"].get("options") or []]
          == ["stable", "prerelease"])
    stage_names = [s["name"] for s in p.get("stages") or []]
    commands = [s.get("command") for s in p.get("stages") or []]
    check(f"{slug} splits publish -> smoke -> promote -> prune with real scripts",
          all(c in commands for c in (
              "pipeline-publish-image", "pipeline-smoke-image",
              "pipeline-promote-image", "pipeline-prune-images"))
          and "promote" in stage_names)
    check(f"{slug} has no dead when on nested inputs",
          all(not s.get("when") for s in p.get("stages") or []))
    rel_env = (p.get("environments") or {}).get("release") or {}
    check(f"{slug} sets the prerelease promote skip policy in its release env",
          rel_env.get("PIPELINE_PROMOTE_PRERELEASE_POLICY") == "skip")
    check(f"{slug} keeps release inputs off non-tag stages and declares them on tag",
          all((i.get("name") in (s.get("env") or [])) == (s.get("name") == "tag")
              for s in p.get("stages") or []
              for i in p.get("inputs") or []))
LOCAL_PRUNE_STAGE_ENVS = {
    "PIPELINE_LOCAL_PRUNE", "PIPELINE_LOCAL_PRUNE_BUILD_CACHE",
    "PIPELINE_LOCAL_PRUNE_DANGLING", "PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL",
    "PIPELINE_DOCKER", "PIPELINE_NAME",
}
LOCAL_PRUNE_RELEASE_ENV = {
    "PIPELINE_LOCAL_PRUNE": "1",
    "PIPELINE_LOCAL_PRUNE_BUILD_CACHE": "1",
    "PIPELINE_LOCAL_PRUNE_DANGLING": "1",
    "PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL": "24h",
}
for slug, dep in (("anideck-release", "prune"), ("liveplay-release", "prune"),
                  ("nervature-release", "prune"), ("translator-release", "deploy")):
    p = pipes.get(slug, {})
    by_name = {s.get("name"): s for s in p.get("stages") or []}
    st = by_name.get("local-prune") or {}
    check(f"{slug} declares local-prune stage after {dep}",
          st.get("command") == "pipeline-prune-local"
          and st.get("timeout_ms") == 300000
          and st.get("max_attempts") == 1
          and st.get("docker") is True
          and st.get("depends_on") == [dep],
          f"stage={st!r}")
    check(f"{slug} local-prune stage declares its env flags",
          set(st.get("env") or []) == LOCAL_PRUNE_STAGE_ENVS,
          f"env={st.get('env')!r}")
    rel_env = (p.get("environments") or {}).get("release") or {}
    check(f"{slug} release env configures local-prune flags",
          all(rel_env.get(k) == v for k, v in LOCAL_PRUNE_RELEASE_ENV.items()),
          f"env={rel_env!r}")
for slug in ("anideck", "media-stack", "event-hub", "nervature-packages-release"):
    p = pipes.get(slug, {})
    check(f"{slug} has no local-prune stage",
          all(s.get("name") != "local-prune"
              and s.get("command") != "pipeline-prune-local"
              for s in p.get("stages") or []))
pkgs = pipes.get("nervature-packages-release", {})
check("nervature-packages-release uses checkout+gates before package scripts",
      [s.get("command") for s in pkgs.get("stages") or []] == [
          "pipeline-source-github", "pipeline-cargo-gates",
          "pipeline-package-build", "pipeline-package-publish",
          "pipeline-git-tag", "pipeline-package-prune"])
PKG_SIGN_ENVS = (
    "PIPELINE_PACKAGE_GPG_KEY_B64", "PIPELINE_PACKAGE_GPG_PASSPHRASE",
    "PIPELINE_PACKAGE_APK_KEY_B64", "PIPELINE_PACKAGE_APK_PASSPHRASE",
)
_pkg_by_name = {s.get("name"): s for s in pkgs.get("stages") or []}
for _stage_name in ("build", "publish", "prune"):
    _env = _pkg_by_name.get(_stage_name, {}).get("env") or []
    check(f"nervature-packages-release {_stage_name} stage declares all signing secret envs",
          all(v in _env for v in PKG_SIGN_ENVS),
          f"env={_env!r}")
for _stage_name in ("checkout", "gates"):
    _env = _pkg_by_name.get(_stage_name, {}).get("env") or []
    check(f"nervature-packages-release {_stage_name} stage does not declare signing secrets",
          not any(v in _env for v in PKG_SIGN_ENVS),
          f"env={_env!r}")
check("provision.yaml and nerv.json do not declare package signing secret envs",
      all(v not in prov_text and v not in read("nerv.json") for v in PKG_SIGN_ENVS))
for slug in ("anideck-release", "liveplay-release"):
    rel = pipes.get(slug, {})
    by_name = {s.get("name"): s for s in rel.get("stages") or []}
    check(f"{slug} has deploy stage consuming remote artifact after promote",
          by_name.get("deploy", {}).get("command") == "deploy"
          and by_name.get("deploy", {}).get("depends_on") == ["promote"]
          and by_name.get("prune", {}).get("depends_on") == ["deploy"])
hub_rel = pipes.get("nervature-release", {})
hub_by_name = {s.get("name"): s for s in hub_rel.get("stages") or []}
check("nervature-release has compat stage before promote",
      hub_by_name.get("compat", {}).get("command") == "pipeline-hub-manifest-compat"
      and hub_by_name.get("promote", {}).get("depends_on") == ["compat"])
check("nervature-release hub stages use HUB_DEPLOY_EXPECT_VERSION (not EXPECTED)",
      all("HUB_DEPLOY_EXPECT_VERSION" in (s.get("env") or [])
          and "HUB_DEPLOY_EXPECTED_VERSION" not in (s.get("env") or [])
          for s in hub_rel.get("stages") or [] if s.get("command") == "hub-deploy")
      and "HUB_DEPLOY_EXPECTED_VERSION" not in events_text)
hub_rel = pipes.get("nervature-release", {})
hub_cmds = [s.get("command") for s in hub_rel.get("stages") or []]
check("nervature-release self-deploys via hub-deploy.sh (3 phases, no pipeline-restart-hub)",
      hub_cmds.count("hub-deploy") == 3 and "pipeline-restart-hub" not in events_text)
check("nervature-release hub-deploy stages mount managed stack data_dir",
      all(s.get("data_dir") == "/opt/stacks/anime2"
          for s in hub_rel.get("stages") or [] if s.get("command") == "hub-deploy"))
_hub_env = (hub_rel.get("environments") or {}).get("release") or {}
check("nervature-release hub deploy env maps data/state inside executor /data",
      _hub_env.get("HUB_DEPLOY_STATE_DIR") == "/data/.hub-deploy"
      and _hub_env.get("HUB_DEPLOY_ANIME2_DATA_DIR") == "/data/hub-data"
      and _hub_env.get("HUB_DEPLOY_PRECONDITIONED") == "1")
check("release pipelines use single release-input helper (EVENT_HUB_INPUT_*)",
      all((pathlib.Path("executor/scripts") / name).read_text().find("lib/release-inputs.sh") >= 0
          for name in ("pipeline-source-github.sh", "pipeline-build.sh",
                       "pipeline-publish-image.sh", "pipeline-promote-image.sh",
                       "pipeline-package-build.sh", "pipeline-package-publish.sh",
                       "pipeline-package-prune.sh")))
check("release pipelines declare no dead when condition on nested inputs",
      all(not st.get("when")
          for slug in ("anideck-release", "liveplay-release", "nervature-release",
                       "nervature-packages-release")
          for st in (pipes.get(slug) or {}).get("stages") or []))
check("package release stages share data_dir and PIPELINE_PACKAGE_DIR=/data",
      all(st.get("data_dir") == "/var/lib/nervature/release-packages"
          for st in (pipes.get("nervature-packages-release") or {}).get("stages") or []
          if st.get("command") in ("pipeline-package-build", "pipeline-package-publish",
                                   "pipeline-package-prune"))
      and ((pipes.get("nervature-packages-release") or {}).get("environments") or {})
          .get("release", {}).get("PIPELINE_PACKAGE_DIR") == "/data")
check("nerv.json keeps only setup-apply (no duplicated release pipelines)",
      [p.get("slug") for p in json.loads(read("nerv.json")).get("pipelines") or []] == ["setup-apply"])

# ---------- documentacao do contrato de env e imagens locais ----------
exec_doc = read("executor/README.md")
for needle in (
    "PIPELINE_RELEASE_CHANNEL", "PIPELINE_RELEASE_VERSION", "PIPELINE_RELEASE_COMMIT",
    "PIPELINE_RELEASE_REF", "hub-deploy", "HUB_DEPLOY_PHASE", "HUB_DEPLOY_INSTANCE",
    "ffmpeg-tools:local", "hub-executor:local", "hub-executor:trace-95538a3",
    "translator:local",
    "PIPELINE_PACKAGE_GPG_KEY_B64", "PIPELINE_PACKAGE_GPG_PASSPHRASE",
    "PIPELINE_PACKAGE_APK_KEY_B64", "PIPELINE_PACKAGE_APK_PASSPHRASE",
    "keys/", "apk/x86_64/", "signed-by=", "Rotação", "rebuild",
    "pipeline-prune-local", "local-prune", "PIPELINE_LOCAL_PRUNE",
    "PIPELINE_LOCAL_PRUNE_BUILD_CACHE", "PIPELINE_LOCAL_PRUNE_DANGLING",
    "PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL", "24h", "image prune -a",
):
    check(f"executor/README.md documents {needle}", needle in exec_doc)
readme = read("README.md")
for needle in ("Pins de produção", "digest", "hub-deploy.sh", "translator:local",
               "ffmpeg-tools:local", "hub-executor:local",
               "PIPELINE_PACKAGE_GPG_KEY_B64", "PIPELINE_PACKAGE_APK_KEY_B64",
               "keys/", "apk/x86_64/", "assinad", "Rotação", "rebuild",
               "pipeline-prune-local", "local-prune", "PIPELINE_LOCAL_PRUNE",
               "PIPELINE_LOCAL_PRUNE_BUILD_CACHE", "PIPELINE_LOCAL_PRUNE_DANGLING",
               "PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL", "24h", "image prune -a"):
    check(f"README.md documents {needle}", needle in readme)

# ---------- integracao F1.6 / smoke / sync / prune (spec 44) ----------
sync_env = next(s for s in pipes["media-stack"]["stages"] if s["name"] == "sync").get("env") or []
check("media-stack sync stage receives EXPECT_IMAGE/HUB_EXPECT_VERSION",
      "EXPECT_IMAGE" in sync_env and "HUB_EXPECT_VERSION" in sync_env)
_ms = pipes.get("media-stack", {})
_ms_envs = _ms.get("environments") or {}
_ms_anime2 = _ms_envs.get("anime2") or {}
check("media-stack default_environment is anime2",
      _ms.get("default_environment") == "anime2",
      f"got={_ms.get('default_environment')!r}")
check("media-stack declares anime2 environment with STACK_DIR=/opt/stacks/anime2",
      _ms_anime2.get("STACK_DIR") == "/opt/stacks/anime2",
      f"got={_ms_anime2.get('STACK_DIR')!r}")
check("media-stack anime2 environment declares REPO_URL",
      _ms_anime2.get("REPO_URL") == "https://github.com/ravileal/media-server-stack.git",
      f"got={_ms_anime2.get('REPO_URL')!r}")
check("media-stack pipeline has no gated environment",
      "gated" not in _ms_envs,
      f"environments={sorted(_ms_envs)!r}")
_ms_sync = next(s for s in pipes["media-stack"]["stages"] if s["name"] == "sync")
check("media-stack sync stage mounts stack dir as data_dir",
      _ms_sync.get("data_dir") == "/opt/stacks/anime2",
      f"got={_ms_sync.get('data_dir')!r}")
check("media-stack anime2 environment maps HUB_DEPLOY stack/data/state paths",
      _ms_anime2.get("HUB_DEPLOY_ANIME2_STACK_DIR") == "/opt/stacks/anime2"
      and _ms_anime2.get("HUB_DEPLOY_ANIME2_DATA_DIR") == "/data/hub-data"
      and _ms_anime2.get("HUB_DEPLOY_STATE_DIR") == "/data/.hub-deploy",
      f"env={_ms_anime2!r}")
check("media-stack sync stage env has no DEPLOY_FILES",
      "DEPLOY_FILES" not in (_ms_sync.get("env") or []),
      f"env={_ms_sync.get('env')!r}")
_prepush = read("scripts/hooks/pre-push")
check("pre-push media-stack trigger sends environment anime2",
      '\\"environment\\":\\"anime2\\"' in _prepush
      or '"environment":"anime2"' in _prepush)
check("pre-push media-stack trigger does not send environment gated",
      '\\"environment\\":\\"gated\\"' not in _prepush
      and '"environment":"gated"' not in _prepush)
check("compose forwards EXPECT_IMAGE/HUB_EXPECT_VERSION to hub",
      "EXPECT_IMAGE=${EXPECT_IMAGE:-}" in hub and "HUB_EXPECT_VERSION=${HUB_EXPECT_VERSION:-}" in hub)
check("compose forwards PIPELINE_SMOKE_FFMPEG/FFPROBE/RUN_ARGS",
      all(f"- {v}=${{{v}:-}}" in hub for v in (
          "PIPELINE_SMOKE_FFMPEG", "PIPELINE_SMOKE_FFPROBE", "PIPELINE_SMOKE_RUN_ARGS")))
check("compose forwards PIPELINE_PACKAGE_REFERENCE* sources",
      all(f"- {v}=${{{v}:-}}" in hub for v in (
          "PIPELINE_PACKAGE_REFERENCES_FILE", "PIPELINE_PACKAGE_REFERENCE_FILES",
          "PIPELINE_PACKAGE_REFERENCES_CMD")))
check("compose uses HUB_DEPLOY_EXPECT_VERSION (no EXPECTED alias)",
      "- HUB_DEPLOY_EXPECT_VERSION=${HUB_DEPLOY_EXPECT_VERSION:-}" in hub
      and "- HUB_DEPLOY_EXPECTED_VERSION=" not in hub)
check("compose forwards compatibility matrix env",
      all(f"- {v}=${{{v}:-}}" in hub for v in (
          "HUB_COMPAT_PROD_REF", "HUB_COMPAT_LATEST_REF",
          "HUB_COMPAT_MANIFEST_DEVELOP_DIR", "HUB_COMPAT_MANIFEST_PROD_DIR")))
check("hub executor Dockerfile provides static ffmpeg/ffprobe",
      "FROM mwader/static-ffmpeg:7.0.2 AS ffmpeg" in read("executor/Dockerfile")
      and "COPY --from=ffmpeg /ffmpeg" in read("executor/Dockerfile")
      and "COPY --from=ffmpeg /ffprobe" in read("executor/Dockerfile"))

print(f"CHECKS={checks} FAILS={fails}")
sys.exit(1 if fails else 0)
PY
