import json, pathlib, subprocess, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
RENDER = ROOT / "scripts" / "events-render.py"
BASE = ROOT / "scripts" / "events.json"

RELEASE_SLUGS = [
    "anideck-release",
    "liveplay-release",
    "nervature-release",
    "nervature-packages-release",
]
LOCAL_DEPLOY_SLUGS = ["translator-release"]
DEPLOY_SLUGS = [
    "anideck",
    "media-stack",
    "event-hub",
    "anideck-release",
    "translator-release",
    "liveplay-release",
    "nervature-release",
    "nervature-packages-release",
]
RELEASE_INPUTS = [
    "PIPELINE_RELEASE_CHANNEL",
    "PIPELINE_RELEASE_VERSION",
    "PIPELINE_RELEASE_COMMIT",
    "PIPELINE_RELEASE_REF",
]
LOCAL_PRUNE_ENVS = [
    "PIPELINE_LOCAL_PRUNE",
    "PIPELINE_LOCAL_PRUNE_BUILD_CACHE",
    "PIPELINE_LOCAL_PRUNE_DANGLING",
    "PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL",
    "PIPELINE_DOCKER",
    "PIPELINE_NAME",
]
LOCAL_PRUNE_RELEASE_ENV = {
    "PIPELINE_LOCAL_PRUNE": "1",
    "PIPELINE_LOCAL_PRUNE_BUILD_CACHE": "1",
    "PIPELINE_LOCAL_PRUNE_DANGLING": "1",
    "PIPELINE_LOCAL_PRUNE_DANGLING_UNTIL": "24h",
}
OBSERVABILITY_TOPICS = ("pipeline.requested", "pipeline.deployable", "pipeline.run.finished")


def render(src, dst, *args):
    subprocess.run(["python3", str(RENDER), str(src), str(dst), "--stack", "plex", *args],
                   cwd=ROOT, check=True, capture_output=True, text=True)
    return json.loads(pathlib.Path(dst).read_text())


class EventsRenderTest(unittest.TestCase):
    def test_without_deploy_flag_is_identical_to_file_without_block(self):
        data = json.loads(BASE.read_text())
        data.pop("deploy")
        data.pop("translator", None)
        with tempfile.TemporaryDirectory() as tmp:
            stripped = pathlib.Path(tmp) / "base.json"
            stripped.write_text(json.dumps(data))
            a = pathlib.Path(tmp) / "a.json"; b = pathlib.Path(tmp) / "b.json"
            without_block = render(stripped, a)
            before = render(BASE, b)
            self.assertEqual(a.read_bytes(), b.read_bytes())
        self.assertEqual(without_block, before)
        slugs = [p["slug"] for p in before.get("pipelines", [])]
        # Antes: base (telegram-monitor) intacta; nenhuma pipeline do bloco deploy
        # (comum ou release) aparece sem --deploy.
        self.assertEqual(slugs, ["telegram-monitor"])
        for slug in DEPLOY_SLUGS:
            self.assertNotIn(slug, slugs)
        self.assertFalse(any(t in before["topics"] for t in OBSERVABILITY_TOPICS))
        self.assertFalse(any(a["slug"] == "pipeline-poll" for a in before.get("activities", [])))
        # O bloco opt-in do translator nunca vaza cru e a secao efemera so' existe com o servico.
        self.assertNotIn("translator", before)
        self.assertNotIn("ephemeral_services", before)

    def test_media_imported_has_no_translator_subscriber(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--with", "translator")
        names = [s.get("name") for s in data["topics"]["media.imported"]["subscribers"]]
        self.assertNotIn("translator", names)
        urls = [s.get("url", "") for s in data["topics"]["media.imported"]["subscribers"]]
        self.assertFalse(any("translator" in u for u in urls))

    def test_subtitle_status_is_published_by_anideck_without_static_subscriber(self):
        source = json.loads(BASE.read_text())
        self.assertNotIn("translator", source.get("producers") or {})
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out)
        topic = data["topics"]["subtitle.status"]
        self.assertEqual(topic.get("subscribers") or [], [])
        self.assertNotIn("api-subtitle-status", json.dumps(topic))
        self.assertNotIn("translator", data.get("producers") or {})
        self.assertIn("anideck", topic["description"].lower())

    def test_translator_absent_omits_ephemeral_services(self):
        for args in ((), ("--deploy",), ("--anime", "--with", "anideck")):
            with tempfile.TemporaryDirectory() as tmp:
                out = pathlib.Path(tmp) / "out.json"
                data = render(BASE, out, *args)
            self.assertNotIn("ephemeral_services", data, f"args={args}")

    def test_translator_present_injects_ephemeral_service(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--with", "translator")
        self.assertNotIn("translator", data)
        services = data.get("ephemeral_services")
        self.assertEqual(services, [{
            "name": "translator",
            "namespace": "anime2",
            "containers": ["translator"],
            "target_url": "http://translator:8080",
            "gate_port": 8091,
            "idle_after_seconds": 300,
            "wake_timeout_ms": 60000,
            "health_path": "/health",
        }])
        self.assertNotIn("TRANSLATION_JOB_TOKEN", json.dumps(data))

    def test_translator_container_and_gate_port_are_configurable(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--stack", "headless", "--with", "translator",
                          "--translator-container", "anime2-translator",
                          "--translator-gate-port", "8099")
        services = data.get("ephemeral_services") or []
        self.assertEqual(len(services), 1)
        self.assertEqual(services[0]["containers"], ["anime2-translator"])
        self.assertEqual(services[0]["gate_port"], 8099)
        self.assertEqual(services[0]["idle_after_seconds"], 300)

    def test_translator_without_anime_keeps_events_rendered(self):
        # O flavor sem AniDeck nao chama --with translator; mesmo com o bloco opt-in no
        # arquivo base, o render padrao omite a secao efemera e o bloco cru.
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--stack", "plex")
        self.assertNotIn("ephemeral_services", data)
        self.assertNotIn("translator", data)

    def test_deploy_declares_common_and_release_pipelines(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        topics = data["topics"]
        # 11 tópicos base + 3 de observabilidade; nenhum é removido pelo filtro de subscribers.
        self.assertEqual(len(topics), 14)
        for name in OBSERVABILITY_TOPICS:
            self.assertIn(name, topics)
            self.assertFalse(topics[name].get("subscribers") or [],
                             f"{name} não pode ter subscriber: o motor publica direto")

        slugs = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(slugs, ["telegram-monitor"] + DEPLOY_SLUGS)

        # Build comum: somente local, sem publish/alvo :local de registry.
        anideck = next(p for p in data["pipelines"] if p["slug"] == "anideck")
        self.assertEqual([s["name"] for s in anideck["stages"]],
                         ["capture-remote", "capture-local", "checkout", "gates", "build", "deploy"])
        build = next(s for s in anideck["stages"] if s["name"] == "build")
        for forbidden in ("PIPELINE_PUBLISH", "PIPELINE_PUBLISH_TAG", "GHCR_TOKEN"):
            self.assertNotIn(forbidden, build["env"])
        self.assertNotIn("PIPELINE_PUBLISH", json.dumps(anideck["environments"]))

        event_hub = next(p for p in data["pipelines"] if p["slug"] == "event-hub")
        self.assertEqual([s["command"] for s in event_hub["stages"]],
                         ["pipeline-source-github", "pipeline-cargo-gates", "pipeline-build"])
        self.assertNotIn("PIPELINE_PUBLISH", json.dumps(event_hub))
        self.assertNotIn("PIPELINE_PUBLISH_TAG", json.dumps(event_hub))
        self.assertNotIn("pipeline-restart-hub", json.dumps(event_hub))

        # Nenhum alvo de publish :local ou env legado de publish em lugar nenhum.
        dumped = json.dumps(data)
        self.assertNotIn('"PIPELINE_PUBLISH"', dumped)
        self.assertNotIn('"PIPELINE_PUBLISH_TAG"', dumped)
        self.assertNotIn("ghcr.io/ravileal/anideck-api:local", dumped)
        self.assertNotIn("ghcr.io/ravileal/nervature:local", dumped)

        # Pipelines de release explicitas por input.
        for slug in ("anideck-release", "liveplay-release", "nervature-release"):
            p = next(p for p in data["pipelines"] if p["slug"] == slug)
            self.assertEqual([i["name"] for i in p["inputs"]], RELEASE_INPUTS)
            channel = p["inputs"][0]
            self.assertEqual(channel["kind"], "select")
            self.assertTrue(channel["required"])
            self.assertEqual([o["value"] for o in channel["options"]], ["stable", "prerelease"])
            for name in RELEASE_INPUTS[1:]:
                self.assertTrue(next(i for i in p["inputs"] if i["name"] == name)["required"])
            stage_by_name = {s["name"]: s for s in p["stages"]}
            self.assertEqual(stage_by_name["build"]["command"], "pipeline-build")
            self.assertEqual(stage_by_name["publish"]["command"], "pipeline-publish-image")
            self.assertEqual(stage_by_name["smoke"]["command"], "pipeline-smoke-image")
            self.assertEqual(stage_by_name["promote"]["command"], "pipeline-promote-image")
            self.assertEqual(stage_by_name["prune"]["command"], "pipeline-prune-images")
            # Sem when morto em input aninhado: o script de promote aplica a
            # politica de skip para prerelease (nunca move latest).
            self.assertFalse(any(s.get("when") for s in p["stages"]))
            self.assertEqual(p["environments"]["release"].get(
                "PIPELINE_PROMOTE_PRERELEASE_POLICY"), "skip")
            # Release inputs chegam via run input (EVENT_HUB_INPUT_*); o stage
            # git-tag é a única exceção: declara-os no env para receber os valores
            # e criar/mover a tag stable no commit publicado.
            for name in RELEASE_INPUTS:
                for st in p["stages"]:
                    if st["name"] == "tag":
                        self.assertIn(name, st.get("env", []))
                    else:
                        self.assertNotIn(name, st.get("env", []))
            self.assertEqual(stage_by_name["publish"]["depends_on"], ["build"])
            self.assertEqual(stage_by_name["smoke"]["depends_on"], ["publish"])
            self.assertEqual(stage_by_name["promote"]["depends_on"],
                             ["compat"] if slug == "nervature-release" else ["smoke"])
            self.assertEqual(stage_by_name["tag"]["command"], "pipeline-git-tag")
            self.assertFalse(stage_by_name["tag"].get("docker"))
            self.assertEqual(stage_by_name["tag"]["depends_on"], ["prune"])
            local_prune = stage_by_name["local-prune"]
            self.assertEqual(local_prune["command"], "pipeline-prune-local")
            self.assertEqual(local_prune["timeout_ms"], 300000)
            self.assertEqual(local_prune["max_attempts"], 1)
            self.assertTrue(local_prune["docker"])
            self.assertEqual(local_prune["depends_on"], ["prune"])
            self.assertEqual(set(local_prune["env"]), set(LOCAL_PRUNE_ENVS))
            for key, value in LOCAL_PRUNE_RELEASE_ENV.items():
                self.assertEqual(p["environments"]["release"].get(key), value,
                                 f"{slug} release env {key}")
            input_names = [i["name"] for i in p["inputs"]]
            for env in ("PIPELINE_RELEASE_VERSION", "PIPELINE_RELEASE_CHANNEL",
                        "PIPELINE_RELEASE_COMMIT"):
                self.assertIn(env, input_names)
            self.assertIn("PIPELINE_IMAGE_REPO", stage_by_name["publish"]["env"])
            self.assertNotIn("latest", json.dumps(stage_by_name["publish"]).lower())
            self.assertNotIn(":local", json.dumps(stage_by_name["publish"]).lower())

        for slug in ("anideck-release", "liveplay-release"):
            rel = next(p for p in data["pipelines"] if p["slug"] == slug)
            rel_stages = {s["name"]: s for s in rel["stages"]}
            self.assertEqual(rel_stages["deploy"]["command"], "deploy")
            self.assertEqual(rel_stages["tag"]["command"], "pipeline-git-tag")
            self.assertEqual(rel_stages["tag"]["depends_on"], ["prune"])
            self.assertEqual(rel_stages["deploy"]["depends_on"], ["promote"])
            self.assertEqual(rel_stages["prune"]["depends_on"], ["deploy"])
            self.assertEqual(set(rel_stages["deploy"]["env"]),
                             set(next(s for s in next(p for p in data["pipelines"]
                                                      if p["slug"] == "anideck")["stages"]
                                      if s["name"] == "deploy")["env"]))

        packages = next(p for p in data["pipelines"]
                        if p["slug"] == "nervature-packages-release")
        self.assertEqual([i["name"] for i in packages["inputs"]], RELEASE_INPUTS)
        self.assertEqual([s["command"] for s in packages["stages"]], [
            "pipeline-source-github",
            "pipeline-cargo-gates",
            "pipeline-package-build",
            "pipeline-package-publish",
            "pipeline-git-tag",
            "pipeline-package-prune",
        ])
        pkg_by_name = {s["name"]: s for s in packages["stages"]}
        self.assertEqual(pkg_by_name["gates"]["depends_on"], ["checkout"])
        self.assertEqual(pkg_by_name["build"]["depends_on"], ["gates"])
        self.assertEqual(pkg_by_name["publish"]["depends_on"], ["build"])
        self.assertEqual(pkg_by_name["tag"]["depends_on"], ["prune"])
        self.assertEqual(pkg_by_name["prune"]["depends_on"], ["publish"])
        self.assertNotIn("local-prune", pkg_by_name)
        self.assertNotIn("pipeline-prune-local", [s["command"] for s in packages["stages"]])
        for name in RELEASE_INPUTS:
            self.assertIn(name, pkg_by_name["tag"]["env"])
        self.assertFalse(pkg_by_name["tag"].get("docker"))

        # Hub release: self-deploy exclusivamente via hub-deploy.sh (nunca restart)
        # e compat matrix antes de promote (latest x develop bloqueia promoção).
        hub_release = next(p for p in data["pipelines"] if p["slug"] == "nervature-release")
        hub_stage_names = [s["name"] for s in hub_release["stages"]]
        self.assertEqual(hub_stage_names[-8:],
                         ["compat", "promote", "tag", "hub-gate", "hub-snapshot", "hub-apply",
                          "prune", "local-prune"])
        hub_by_name = {s["name"]: s for s in hub_release["stages"]}
        self.assertEqual(hub_by_name["compat"]["command"], "pipeline-hub-manifest-compat")
        self.assertEqual(hub_by_name["compat"]["depends_on"], ["smoke"])
        self.assertEqual(hub_by_name["promote"]["depends_on"], ["compat"])
        self.assertEqual(hub_by_name["tag"]["command"], "pipeline-git-tag")
        self.assertEqual(hub_by_name["tag"]["depends_on"], ["prune"])
        self.assertEqual(hub_by_name["hub-gate"]["depends_on"], ["promote"])
        hub_commands = [s["command"] for s in hub_release["stages"]]
        self.assertEqual(hub_commands.count("hub-deploy"), 3)
        self.assertNotIn("pipeline-restart-hub", dumped)
        for st in hub_release["stages"]:
            if st["command"] == "hub-deploy":
                self.assertIn("HUB_DEPLOY_EXPECT_VERSION", st["env"])
                self.assertNotIn("HUB_DEPLOY_EXPECTED_VERSION", st["env"])
                self.assertEqual(st.get("data_dir"), "/opt/stacks/anime2")
        hub_env = hub_release["environments"]["release"]
        self.assertEqual(hub_env.get("HUB_DEPLOY_STATE_DIR"), "/data/.hub-deploy")
        self.assertEqual(hub_env.get("HUB_DEPLOY_ANIME2_DATA_DIR"), "/data/hub-data")
        self.assertEqual(hub_env.get("HUB_DEPLOY_PRECONDITIONED"), "1")
        # Nenhuma pipeline comum dispara publish/smoke/promote/prune.
        for slug in ("anideck", "media-stack", "event-hub"):
            p = next(p for p in data["pipelines"] if p["slug"] == slug)
            self.assertFalse(any(s["command"] in (
                "pipeline-publish-image", "pipeline-smoke-image",
                "pipeline-promote-image", "pipeline-prune-images",
                "pipeline-package-publish", "pipeline-package-prune",
                "pipeline-prune-local",
            ) for s in p["stages"]))
            self.assertNotIn("local-prune", [s["name"] for s in p["stages"]])

    def test_media_stack_pipeline_runs_in_anime2_environment_with_stack_dir(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        media_stack = next(p for p in data["pipelines"] if p["slug"] == "media-stack")
        self.assertEqual(media_stack.get("default_environment"), "anime2")
        envs = media_stack.get("environments") or {}
        self.assertIn("anime2", envs)
        self.assertNotIn("gated", envs)
        anime2 = envs["anime2"]
        self.assertEqual(anime2.get("STACK_DIR"), "/opt/stacks/anime2")
        self.assertEqual(anime2.get("HUB_DEPLOY_ANIME2_STACK_DIR"), "/opt/stacks/anime2")
        self.assertEqual(anime2.get("HUB_DEPLOY_ANIME2_DATA_DIR"), "/data/hub-data")
        self.assertEqual(anime2.get("HUB_DEPLOY_STATE_DIR"), "/data/.hub-deploy")
        self.assertEqual(anime2.get("REPO_URL"),
                         "https://github.com/ravileal/media-server-stack.git")
        sync = next(s for s in media_stack["stages"] if s["name"] == "sync")
        self.assertEqual(sync.get("data_dir"), "/opt/stacks/anime2")
        self.assertNotIn("DEPLOY_FILES", sync.get("env") or [])

    def test_translator_release_pipeline_is_local_build_smoke_deploy(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        p = next(p for p in data["pipelines"] if p["slug"] == "translator-release")
        self.assertEqual(p.get("default_environment"), "release")
        rel = p["environments"]["release"]
        expected = {
            "REPO_URL": "https://github.com/ravileal/media-server-stack.git",
            "SOURCE_CHECKOUT": "1",
            "BUILD_CONTEXT": ".",
            "BUILD_DOCKERFILE": "translator/Dockerfile",
            "BUILD_TAG": "translator:trace-{run_id}",
            "PIPELINE_NAME": "translator-release",
            "PIPELINE_SMOKE_PROFILE": "translator",
            "PIPELINE_SMOKE_LOCAL_ARTIFACT": "1",
            "DEPLOY_USE_ARTIFACT": "1",
            "DEPLOY_SERVICE": "translator",
            "DEPLOY_ARTIFACT_ENV": "TRANSLATOR_IMAGE",
            "DEPLOY_ARTIFACT_ALLOW_LOCAL": "1",
            "DEPLOY_HEALTH_URL": "http://translator:8080/health",
            "DEPLOY_HEALTH_REQUIRE": "status=ok",
            "DEPLOY_HEALTH_RETRIES": "20",
            "DEPLOY_HEALTH_DELAY": "2",
            "PIPELINE_PRUNE_REFERENCE_CMD": (
                "docker inspect --format '{{.Config.Image}} {{.Image}}' $(docker ps -aq)"
            ),
            **LOCAL_PRUNE_RELEASE_ENV,
        }
        for key, value in expected.items():
            self.assertEqual(rel.get(key), value, f"translator-release env {key}")

        inputs = p.get("inputs") or []
        source_inputs = [i for i in inputs if i.get("name") == "SOURCE_REF"]
        self.assertEqual(len(source_inputs), 1)
        self.assertEqual(source_inputs[0].get("kind"), "text")
        self.assertEqual(source_inputs[0].get("default"), "main")
        self.assertFalse(source_inputs[0].get("required", False))

        stages = p["stages"]
        self.assertEqual([s["name"] for s in stages],
                         ["checkout", "gates", "build", "smoke", "deploy", "local-prune"])
        self.assertEqual([s["command"] for s in stages], [
            "pipeline-source-github",
            "pipeline-gates",
            "pipeline-build",
            "pipeline-smoke-image",
            "deploy",
            "pipeline-prune-local",
        ])
        by_name = {s["name"]: s for s in stages}
        self.assertEqual(by_name["gates"]["depends_on"], ["checkout"])
        self.assertEqual(by_name["build"]["depends_on"], ["gates"])
        self.assertEqual(by_name["smoke"]["depends_on"], ["build"])
        self.assertEqual(by_name["deploy"]["depends_on"], ["smoke"])
        local_prune = by_name["local-prune"]
        self.assertEqual(local_prune["timeout_ms"], 300000)
        self.assertEqual(local_prune["max_attempts"], 1)
        self.assertTrue(local_prune["docker"])
        self.assertEqual(local_prune["depends_on"], ["deploy"])
        self.assertEqual(set(local_prune["env"]), set(LOCAL_PRUNE_ENVS))
        for name in ("REPO_URL", "SOURCE_REF", "SOURCE_CHECKOUT", "GITHUB_TOKEN", "PIPELINE_NAME"):
            self.assertIn(name, by_name["checkout"]["env"])
        for name in ("PIPELINE_NAME", "GITHUB_TOKEN", "PIPELINE_GATES_IMAGE",
                     "PIPELINE_GATES_GIT_IMAGE", "PIPELINE_GATES_VOLUME"):
            self.assertIn(name, by_name["gates"]["env"])
        for name in ("BUILD_CONTEXT", "BUILD_DOCKERFILE", "BUILD_TAG",
                     "BUILD_ARGS", "BUILD_LABELS", "BUILD_VERSION",
                     "PIPELINE_NAME", "GITHUB_TOKEN"):
            self.assertIn(name, by_name["build"]["env"])
        for name in ("PIPELINE_SMOKE_TAG", "PIPELINE_SMOKE_CONTAINER_PORT",
                     "PIPELINE_SMOKE_BASE_URL", "PIPELINE_SMOKE_RUN_ARGS",
                     "PIPELINE_SMOKE_PROFILE", "PIPELINE_SMOKE_LOCAL_ARTIFACT",
                     "PIPELINE_SMOKE_WAIT_SECS", "PIPELINE_SMOKE_POLL_INTERVAL",
                     "PIPELINE_SMOKE_HTTP_TIMEOUT",
                     "PIPELINE_SMOKE_TRANSLATOR_WAIT_SECS",
                     "PIPELINE_SMOKE_FFMPEG", "PIPELINE_SMOKE_FFPROBE",
                     "PIPELINE_NAME", "PIPELINE_DOCKER", "PIPELINE_CURL"):
            self.assertIn(name, by_name["smoke"]["env"])
        anideck = next(p for p in data["pipelines"] if p["slug"] == "anideck")
        anideck_deploy_env = next(
            s for s in anideck["stages"] if s["name"] == "deploy")["env"]
        self.assertEqual(set(by_name["deploy"]["env"]), set(anideck_deploy_env))
        self.assertIn("DEPLOY_ARTIFACT_ALLOW_LOCAL", by_name["deploy"]["env"])
        self.assertIn("DEPLOY_ARTIFACT_ENV", by_name["deploy"]["env"])

        dumped = json.dumps(p)
        self.assertNotIn("PIPELINE_PUBLISH", dumped)
        self.assertNotIn("GHCR_TOKEN", dumped)
        for forbidden in ("pipeline-publish-image", "pipeline-promote-image",
                          "pipeline-git-tag"):
            self.assertNotIn(forbidden, [s["command"] for s in stages])

    def test_deploy_has_no_periodic_publish_activity(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        activities = data.get("activities", [])
        # O bloco deploy nao declara nenhuma activity periodica (publish/promote/prune
        # e deploy rodam sob comando/evento de release explicito).
        source = json.loads(BASE.read_text())
        self.assertEqual(source["deploy"].get("activities") or [], [])
        for slug in RELEASE_SLUGS + ["pipeline-poll"]:
            self.assertNotIn(slug, [a.get("slug") for a in activities])
        for act in activities:
            self.assertNotIn(act.get("pipeline"), RELEASE_SLUGS)
            self.assertNotIn(act.get("action"), ("publish", "promote", "prune"))
        # Base preservada (ticks do app continuam, mas nenhum e' publish).
        self.assertEqual(sorted(a["slug"] for a in activities),
                         ["progressive-import-tick", "telegram-monitor-poll"])

    def test_pipelines_filter_selects_release_and_never_leaks_without_deploy(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "anideck-release")
        slugs = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(slugs, ["telegram-monitor", "anideck-release"])
        self.assertNotIn('"PIPELINE_PUBLISH"', json.dumps(data))

        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "anideck")
        slugs = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(slugs, ["telegram-monitor", "anideck"])

        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "unknown-slug")
        slugs = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(slugs, ["telegram-monitor"])
        self.assertFalse(any(s in slugs for s in RELEASE_SLUGS))

    def test_deploy_removes_static_subscribers_of_the_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        subscribers = [s for topic in data["topics"].values()
                       for s in topic.get("subscribers") or []]
        names = {s.get("name") for s in subscribers}
        commands = {s.get("command") for s in subscribers}
        self.assertNotIn("pipeline-capture", names)
        self.assertNotIn("deploy", names)
        self.assertNotIn("pipeline-capture", commands)
        self.assertNotIn("deploy", commands)

    def test_publish_event_activity_with_empty_topic_is_still_pruned(self):
        source = json.loads(BASE.read_text())
        source["topics"]["empty.test"] = {"description": "sem subscriber"}
        source["activities"].append({
            "slug": "empty-poll",
            "name": "Empty poll",
            "topic": "empty.test",
            "action": "publish_event",
            "payload": {"reason": "schedule"},
            "schedule": {"kind": "interval", "interval_minutes": 15},
        })
        with tempfile.TemporaryDirectory() as tmp:
            src = pathlib.Path(tmp) / "in.json"; out = pathlib.Path(tmp) / "out.json"
            src.write_text(json.dumps(source))
            data = render(src, out)
        slugs = [a["slug"] for a in data.get("activities", [])]
        self.assertNotIn("empty-poll", slugs)
        self.assertIn("progressive-import-tick", slugs)

    def test_headless_prunes_tick_and_reports_it_in_the_summary(self):
        def run_render(*args):
            with tempfile.TemporaryDirectory() as tmp:
                out = pathlib.Path(tmp) / "out.json"
                proc = subprocess.run(
                    ["python3", str(RENDER), str(BASE), str(out), *args],
                    cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                return proc.stdout, json.loads(out.read_text())

        stdout, data = run_render("--stack", "headless", "--with", "anideck", "--anime")
        slugs = [a["slug"] for a in data.get("activities", [])]
        self.assertNotIn("progressive-import-tick", slugs)
        self.assertEqual(data["topics"]["import.tick"]["subscribers"], [])
        self.assertNotIn("atividade progressive-import-tick fora do flavor:", stdout)
        self.assertIn(
            "1 atividade(s) fora do flavor: "
            "progressive-import-tick (topico import.tick sem subscriber)",
            stdout)

        stdout, data = run_render("--stack", "plex")
        slugs = [a["slug"] for a in data.get("activities", [])]
        self.assertIn("progressive-import-tick", slugs)
        self.assertNotIn("progressive-import-tick (topico import.tick sem subscriber)", stdout)

    def test_headless_anime_flavor_keeps_the_pipeline(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            subprocess.run(
                ["python3", str(RENDER), str(BASE), str(out), "--stack", "headless",
                 "--with", "anideck", "--anime", "--without", "sonarr", "--deploy"],
                cwd=ROOT, check=True, capture_output=True, text=True)
            data = json.loads(out.read_text())
        pipelines = [p for p in data["pipelines"] if p["slug"] == "anideck"]
        self.assertEqual(len(pipelines), 1)
        self.assertEqual([s["name"] for s in pipelines[0]["stages"]],
                         ["capture-remote", "capture-local", "checkout", "gates", "build", "deploy"])
        for name in OBSERVABILITY_TOPICS:
            self.assertFalse(data["topics"][name].get("subscribers") or [])
