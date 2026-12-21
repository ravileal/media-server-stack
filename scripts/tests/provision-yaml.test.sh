#!/usr/bin/env bash
# Contract test for provision.yaml + slim nerv.json (Task 5, provision engine).
# Shell + python only: no Rust build, no docker. Exit 0 iff every check passes.
set -u
cd "$(dirname "$0")/../.." || exit 1

python3 - <<'PY'
import json
import sys
from pathlib import Path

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

REMOVED = ["NGINX_HTTP_PORT", "NGINX_ALT_PORT", "NAME_PREFIX",
           "COMPOSE_PROJECT_NAME", "STACK_DIR",
           "ENVIRONMENT_STACK_DIR", "ENVIRONMENT_PROJECT_NAME"]
CATALOG = {"provision_stack", "sync_stack", "verify_stack"}

# ---------- provision.yaml ----------
ypath = Path("provision.yaml")
ytext = ypath.read_text() if ypath.exists() else ""
check("provision.yaml exists", ypath.exists())
spec = None
if ypath.exists():
    try:
        import yaml
        spec = yaml.safe_load(ytext)
        check("provision.yaml parses as YAML mapping", isinstance(spec, dict),
              f"type={type(spec).__name__}")
    except Exception as e:  # noqa: BLE001 - contract test reports, never crashes silently
        check("provision.yaml parses as YAML mapping", False, str(e))
if not isinstance(spec, dict):
    spec = {}
inp = spec.get("inputs") or {}
profiles = spec.get("profiles") or {}
execution = spec.get("execution") or {}
envs = spec.get("environments") or {}
stages = spec.get("stages") or []

check("top-level keys exactly schema/inputs/profiles/execution/stages (no environments)",
      set(spec) == {"schema", "inputs", "profiles", "execution", "stages"},
      f"got={sorted(spec)}")
check("no environments section in provision.yaml",
      "environments" not in spec, f"got={sorted(spec)}")
check("schema declared", isinstance(spec.get("schema"), str) and bool(spec.get("schema")))
check("input set exactly media_dir/product/lan_domain/plex_claim",
      set(inp) == {"media_dir", "product", "lan_domain", "plex_claim"},
      f"got={sorted(inp)}")
check("media_dir default $cwd", (inp.get("media_dir") or {}).get("default") == "$cwd",
      f"got={(inp.get('media_dir') or {}).get('default')!r}")
prod = inp.get("product") or {}
check("product default anideck", prod.get("default") == "anideck",
      f"got={prod.get('default')!r}")
check("product options exactly anideck/plex/jellyfin",
      prod.get("options") == ["anideck", "plex", "jellyfin"],
      f"got={prod.get('options')!r}")
check("headless is not a user-facing product (no option, no profile key)",
      "headless" not in (prod.get("options") or []) and "headless" not in profiles,
      f"options={(prod.get('options') or [])!r} profiles={sorted(profiles)}")
lan = inp.get("lan_domain") or {}
check("lan_domain optional", lan.get("required") is not True,
      f"required={lan.get('required')!r}")
claim = inp.get("plex_claim") or {}
check("plex_claim declared as secret", claim.get("type") == "secret",
      f"type={claim.get('type')!r}")
check("plex_claim carries no value/default", "value" not in claim and "default" not in claim,
      f"keys={sorted(claim)}")
check("plex_claim keys subset of type/required/when",
      set(claim) <= {"type", "required", "when"}, f"keys={sorted(claim)}")
check("profile set exactly anideck/plex/jellyfin",
      set(profiles) == {"anideck", "plex", "jellyfin"}, f"got={sorted(profiles)}")
check("every profile is a non-empty mapping",
      all(isinstance(v, dict) and bool(v) for v in profiles.values()))
check("plex profile requires the plex_claim secret",
      (profiles.get("plex") or {}).get("requires_secret") == "plex_claim",
      f"got={(profiles.get('plex') or {}).get('requires_secret')!r}")

# Per-profile data the generic engine consumes (names are a contract with the
# nervature engine: exact values and order, nothing extra).
ANIDECK_PIN = ("ghcr.io/ravileal/anideck-api@sha256:"
               "77c13432e9fa065d3205b5da216653e9738489faf32f9749a0179de543a14140")
FLAVOR_FIELDS = {
    "anideck": {
        "media_server": "anideck", "anime": True,
        "image": ANIDECK_PIN,
        "compose_files": ["docker-compose.yml", "docker-compose.headless.yml",
                          "docker-compose.hub.yml", "docker-compose.anime.yml"],
        "stack_flavor": "headless", "nginx_base": "nginx/nginx.conf",
    },
    "plex": {
        "media_server": "plex", "anime": False,
        "compose_files": ["docker-compose.yml", "docker-compose.hub.yml"],
        "stack_flavor": "plex", "nginx_base": "nginx/nginx.conf",
    },
    "jellyfin": {
        "media_server": "jellyfin", "anime": False,
        "compose_files": ["docker-compose.jellyfin.yml", "docker-compose.hub.yml"],
        "stack_flavor": "jellyfin", "nginx_base": "nginx/nginx.conf.jellyfin",
    },
}
PROFILE_KEYS = {"media_server", "anime", "requires_secret", "image",
                "compose_files", "conditional_compose_files", "stack_flavor", "nginx_base"}
for _name, _want in FLAVOR_FIELDS.items():
    _prof = profiles.get(_name) or {}
    check(f"profile {_name} keys subset of the declared vocabulary",
          set(_prof) <= PROFILE_KEYS, f"keys={sorted(_prof)}")
    check(f"profile {_name} media_server {_want['media_server']}",
          _prof.get("media_server") == _want["media_server"],
          f"got={_prof.get('media_server')!r}")
    check(f"profile {_name} anime {_want['anime']}",
          _prof.get("anime") is _want["anime"], f"got={_prof.get('anime')!r}")
    if "image" in _want:
        check(f"profile {_name} image exactly {_want['image']} (image-only, no source build)",
              _prof.get("image") == _want["image"], f"got={_prof.get('image')!r}")
    else:
        check(f"profile {_name} declares no image (only the source-buildable app carries one)",
              "image" not in _prof, f"got={_prof.get('image')!r}")
    check(f"profile {_name} compose_files exactly the base order",
          _prof.get("compose_files") == _want["compose_files"],
          f"got={_prof.get('compose_files')!r}")
    check(f"profile {_name} stack_flavor {_want['stack_flavor']}",
          _prof.get("stack_flavor") == _want["stack_flavor"],
          f"got={_prof.get('stack_flavor')!r}")
    check(f"profile {_name} nginx_base {_want['nginx_base']}",
          _prof.get("nginx_base") == _want["nginx_base"],
          f"got={_prof.get('nginx_base')!r}")
    _files = _prof.get("compose_files") or []
    check(f"profile {_name} fileset has no vpn/nginx-conf overlay declared",
          not any("vpn" in f or f == "docker-compose.nginx-conf.yml" for f in _files),
          f"got={_files!r}")
_anideck_image = (profiles.get("anideck") or {}).get("image") or ""
check("anideck image is a registry reference pinned by digest (never :latest/:local)",
      isinstance(_anideck_image, str)
      and _anideck_image.startswith("ghcr.io/ravileal/anideck-api@sha256:")
      and len(_anideck_image.split("@sha256:", 1)[1]) == 64,
      f"got={_anideck_image!r}")
for _pname, _prof in profiles.items():
    _img = (_prof or {}).get("image") if isinstance(_prof, dict) else None
    if _img is not None:
        check(f"profile {_pname} image is immutable (no :latest/:local)",
              not str(_img).endswith(":latest") and not str(_img).endswith(":local"),
              f"got={_img!r}")
    _files = list((_prof or {}).get("compose_files") or []) if isinstance(_prof, dict) else []
    _cond = [c.get("file") for c in ((_prof or {}).get("conditional_compose_files") or [])
             if isinstance(c, dict)] if isinstance(_prof, dict) else []
    check(f"profile {_pname} keeps dev/test overlays out of production provision",
          not any(("vpn-mock" in str(f) or "player.source" in str(f) or "wg-mock" in str(f))
                  for f in _files + _cond),
          f"files={_files + _cond!r}")
check("provision.yaml production profiles never use :local/:latest/local fallbacks",
      not any(tok in ytext for tok in (
          "anideck-api:local", "anideck-api:latest", "liveplay:source",
          "wg-mock", "nervature:local", "translator:latest",
      )),
      "found mutable/dev-only image reference in manifest text")
_anideck_cond = (profiles.get("anideck") or {}).get("conditional_compose_files") or []
check("anideck conditional overlays: ffmpeg then translator then player for PLAYER=1",
      [(c.get("file"), c.get("input"), c.get("equals")) for c in _anideck_cond] == [
          ("docker-compose.ffmpeg.yml", "PLAYER", "1"),
          ("docker-compose.translator.yml", "PLAYER", "1"),
          ("docker-compose.player.yml", "PLAYER", "1"),
      ],
      f"got={_anideck_cond!r}")
check("every conditional compose file exists in the repo",
      all((c.get("file") and Path(c["file"]).is_file()) for c in _anideck_cond),
      f"missing={[c.get('file') for c in _anideck_cond if not (c.get('file') and Path(c['file']).is_file())]!r}")
check("every compose_files entry exists in the repo",
      all(Path(f).is_file() for _p in profiles.values()
          if isinstance(_p, dict) for f in (_p.get("compose_files") or [])),
      f"missing={[f for _p in profiles.values() if isinstance(_p, dict) for f in (_p.get('compose_files') or []) if not Path(f).is_file()]!r}")
check("every nginx_base exists in the repo",
      all(Path(_p.get("nginx_base")).is_file() for _p in profiles.values()
          if isinstance(_p, dict) and _p.get("nginx_base")),
      f"got={sorted({str(_p.get('nginx_base')) for _p in profiles.values() if isinstance(_p, dict)})}")
check("per-run project_name media-stack-{uuid8}",
      execution.get("project_name") == "media-stack-{uuid8}",
      f"got={execution.get('project_name')!r}")
check("per-run stack_dir template <media_dir>/media-stack-{uuid8}",
      execution.get("stack_dir") == "{media_dir}/media-stack-{uuid8}",
      f"got={execution.get('stack_dir')!r}")
ports = execution.get("ports") or {}
def port(name):
    p = ports.get(name) or {}
    return p.get("preferred"), p.get("fallback")
check("http preferred port 80", port("http")[0] == 80, f"got={port('http')}")
check("alt preferred port 32560", port("alt")[0] == 32560, f"got={port('alt')}")
check("both ports fallback next-free",
      port("http")[1] == "next-free" and port("alt")[1] == "next-free",
      f"http={port('http')} alt={port('alt')}")
teardown = execution.get("teardown") or {}
check("teardown declared per-run but disabled (persistent by default)",
      teardown.get("enabled") is False and teardown.get("scope") == "per-run",
      f"got={teardown!r}")
check("provision.yaml declares no environments values", not envs, f"got={envs!r}")
check("stage names exactly provision/sync-stack/verify",
      [s.get("name") for s in stages if isinstance(s, dict)] == ["provision", "sync-stack", "verify"],
      f"got={[s.get('name') for s in stages if isinstance(s, dict)]!r}")
actions = [(s.get("action") if isinstance(s, dict) else None) for s in stages]
check("stage actions exactly the builtin catalog in order",
      actions == ["provision_stack", "sync_stack", "verify_stack"] and set(actions) <= CATALOG,
      f"got={actions!r}")
check("every stage timeout_ms positive",
      all(isinstance(s, dict) and isinstance(s.get("timeout_ms"), int) and s["timeout_ms"] > 0
          for s in stages) and len(stages) == 3)
def keys_deep(node):
    if isinstance(node, dict):
        for k, v in node.items():
            yield k
            yield from keys_deep(v)
    elif isinstance(node, list):
        for v in node:
            yield from keys_deep(v)
check("no shell/command keys anywhere in provision.yaml",
      not ({"command", "shell", "exec", "script"} & set(keys_deep(spec))))
check("no derived input names in provision.yaml text",
      all(n not in ytext for n in REMOVED))

# ---------- nerv.json ----------
npath = Path("nerv.json")
ntext = npath.read_text() if npath.exists() else ""
nerv = None
try:
    nerv = json.loads(ntext)
    check("nerv.json parses as JSON", isinstance(nerv, dict))
except Exception as e:  # noqa: BLE001
    check("nerv.json parses as JSON", False, str(e))
if not isinstance(nerv, dict):
    nerv = {}
pipes = nerv.get("pipelines") or []
pipe = pipes[0] if pipes and isinstance(pipes[0], dict) else {}
check("pipeline identity kept (namespace/slug/name)",
      nerv.get("namespace") == "media-stack" and pipe.get("slug") == "setup-apply"
      and pipe.get("name") == "Media stack setup (declarative)",
      f"ns={nerv.get('namespace')!r} slug={pipe.get('slug')!r} name={pipe.get('name')!r}")
check("executor_source kept verbatim",
      (pipe.get("executor_source") or {}) == {
          "url": "https://github.com/ravileal/media-server-stack.git",
          "ref": "develop", "scripts_path": "executor/scripts"},
      f"got={pipe.get('executor_source')!r}")
ninputs = pipe.get("inputs") or []
check("nerv.json input set exactly MEDIA_DIR/STACK/LAN_DOMAIN/PLEX_CLAIM/PLAYER/VPN/VPN_MOCK/VPN_CONF/WG_MOCK_DIR/EXTRA_COMPOSE_FILES (no ANIME_IMAGE)",
      [i.get("name") for i in ninputs if isinstance(i, dict)]
      == ["MEDIA_DIR", "STACK", "LAN_DOMAIN", "PLEX_CLAIM", "PLAYER", "VPN",
          "VPN_MOCK", "VPN_CONF", "WG_MOCK_DIR", "EXTRA_COMPOSE_FILES"],
      f"got={[i.get('name') for i in ninputs if isinstance(i, dict)]!r}")
check("nerv.json has no ANIME_IMAGE input/label",
      '"ANIME_IMAGE"' not in ntext and "AniDeck image" not in ntext)
check("no derived input name anywhere in nerv.json",
      all(n not in ntext for n in REMOVED))
by_name = {i.get("name"): i for i in ninputs if isinstance(i, dict)}
stack_in = by_name.get("STACK") or {}
check("STACK default anideck, options without headless",
      stack_in.get("default") == "anideck"
      and [o.get("value", o) if isinstance(o, dict) else o for o in (stack_in.get("options") or [])]
      == ["anideck", "plex", "jellyfin"],
      f"got={stack_in.get('default')!r} {stack_in.get('options')!r}")
claim_in = by_name.get("PLEX_CLAIM") or {}
check("PLEX_CLAIM secret with no stored value",
      claim_in.get("kind") == "secret" and "default" not in claim_in and "value" not in claim_in)
nstages = pipe.get("stages") or []
check("nerv.json stage names kept provision/sync-stack/verify",
      [s.get("name") for s in nstages if isinstance(s, dict)] == ["provision", "sync-stack", "verify"],
      f"got={[s.get('name') for s in nstages if isinstance(s, dict)]!r}")
nactions = [(s.get("action") if isinstance(s, dict) else None) for s in nstages]
check("nerv.json stages point at builtin actions, no command key",
      nactions == ["provision_stack", "sync_stack", "verify_stack"]
      and all("command" not in s for s in nstages if isinstance(s, dict)),
      f"got={nactions!r}")
check("nerv.json stage timeouts preserved 1800000/900000/300000",
      [s.get("timeout_ms") for s in nstages if isinstance(s, dict)] == [1800000, 900000, 300000],
      f"got={[s.get('timeout_ms') for s in nstages if isinstance(s, dict)]!r}")
check("nerv.json declares no environments (wizard never asks environment)",
      "environments" not in pipe, f"got={pipe.get('environments')!r}")
check("nerv.json keeps only setup-apply (release pipelines live in scripts/events.json)",
      [p.get("slug") for p in pipes if isinstance(p, dict)] == ["setup-apply"],
      f"got={[p.get('slug') for p in pipes if isinstance(p, dict)]!r}")
check("nerv.json has no publish/release-pipeline references",
      all(slug not in ntext for slug in (
          "anideck-release", "liveplay-release", "nervature-release",
          "nervature-packages-release", "PIPELINE_PUBLISH",
      )), "found release/publish reference in nerv.json")
stage_envs = {s.get("name"): s.get("env") for s in nstages if isinstance(s, dict)}
check("nerv.json stage env arrays pinned (pass-through divergence signals, never absorbed)",
      stage_envs == {
          "provision": ["EVENT_HUB_INPUT_MEDIA_DIR", "EVENT_HUB_INPUT_STACK",
                        "EVENT_HUB_INPUT_LAN_DOMAIN", "EVENT_HUB_INPUT_PLEX_CLAIM"],
          "sync-stack": ["EVENT_HUB_ARTIFACT", "EVENT_HUB_INPUT_STACK"],
          "verify": ["EVENT_HUB_ARTIFACT", "EVENT_HUB_INPUT_STACK",
                     "EVENT_HUB_INPUT_LAN_DOMAIN"],
      },
      f"got={stage_envs!r}")

print(f"CHECKS={checks} FAILS={fails}")
sys.exit(1 if fails else 0)
PY
