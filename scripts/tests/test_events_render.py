import json, pathlib, subprocess, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
RENDER = ROOT / "scripts" / "events-render.py"
BASE = ROOT / "scripts" / "events.json"

ENV_PIPELINE = [
    "DEPLOY_PROJECT", "DEPLOY_SERVICE", "DEPLOY_DIR", "DEPLOY_FILES",
    "DEPLOY_STACK_DIR", "DEPLOY_REGISTRY", "DEPLOY_REGISTRY_USER",
    "DEPLOY_REGISTRY_TOKEN", "INGRESS_TRACKER_ALIAS", "INGRESS_NETWORK",
    "DEPLOY_HEALTH_URL", "DEPLOY_HEALTH_RETRIES", "DEPLOY_HEALTH_DELAY",
    "DEPLOY_PRUNE_OLD_IMAGES", "DEPLOY_KEEP_PREVIOUS_IMAGES",
    "DEPLOY_USE_ARTIFACT",
]
ENV_CAPTURE = [
    "PIPELINE_IMAGE", "PIPELINE_NAME", "DEPLOY_REGISTRY",
    "DEPLOY_REGISTRY_USER", "DEPLOY_REGISTRY_TOKEN",
]
ENV_CAPTURE_LOCAL = [
    "DEPLOY_IMAGE", "LOCAL_IMAGE", "LOCAL_IMAGE_CANDIDATES", "PIPELINE_NAME",
]
ENV_CHECKOUT = [
    "REPO_URL", "SOURCE_REF", "SOURCE_CHECKOUT", "GITHUB_TOKEN", "PIPELINE_NAME",
]
ENV_GATES = [
    "PIPELINE_NAME", "GITHUB_TOKEN", "PIPELINE_GATES_IMAGE",
    "PIPELINE_GATES_GIT_IMAGE", "PIPELINE_GATES_VOLUME",
]
ENV_BUILD = [
    "BUILD_CONTEXT", "BUILD_DOCKERFILE", "BUILD_TAG", "PIPELINE_NAME",
    "GITHUB_TOKEN",
]
OBSERVABILITY_TOPICS = ("pipeline.requested", "pipeline.deployable", "pipeline.run.finished")


def render(src, dst, *args):
    subprocess.run(["python3", str(RENDER), str(src), str(dst), "--stack", "plex", *args],
                   cwd=ROOT, check=True, capture_output=True, text=True)
    return json.loads(pathlib.Path(dst).read_text())


class EventsRenderTest(unittest.TestCase):
    def test_without_deploy_flag_is_identical_to_file_without_block(self):
        data = json.loads(BASE.read_text())
        data.pop("deploy")
        with tempfile.TemporaryDirectory() as tmp:
            stripped = pathlib.Path(tmp) / "base.json"
            stripped.write_text(json.dumps(data))
            a = pathlib.Path(tmp) / "a.json"; b = pathlib.Path(tmp) / "b.json"
            without_block = render(stripped, a)
            before = render(BASE, b)
            self.assertEqual(a.read_bytes(), b.read_bytes())
        self.assertEqual(without_block, before)
        self.assertNotIn("pipelines", before)
        self.assertFalse(any(t in before["topics"] for t in OBSERVABILITY_TOPICS))
        self.assertFalse(any(a["slug"] == "pipeline-poll" for a in before.get("activities", [])))

    def test_deploy_declares_pipeline_and_observability_topics(self):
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

        pipelines = data["pipelines"]
        self.assertEqual([p["slug"] for p in pipelines],
                         ["anideck", "media-stack", "event-hub"])
        pipeline = [p for p in pipelines if p["slug"] == "anideck"][0]
        self.assertEqual(pipeline["slug"], "anideck")
        self.assertEqual(pipeline["name"], "Anime tracker")
        self.assertEqual(pipeline["stages"], [
            {
                "name": "capture-remote",
                "command": "pipeline-capture",
                "timeout_ms": 60000,
                "docker": False,
                "when": {"mode": "remote"},
                "env": ENV_CAPTURE,
                "outputs": [{"kind": "event", "topic": "pipeline.deployable"}],
            },
            {
                "name": "capture-local",
                "command": "pipeline-capture-local",
                "timeout_ms": 60000,
                "docker": True,
                "when": {"mode": "local"},
                "env": ENV_CAPTURE_LOCAL,
                "outputs": [{"kind": "event", "topic": "pipeline.deployable"}],
            },
            {
                "name": "checkout",
                "command": "pipeline-source-github",
                "timeout_ms": 60000,
                "docker": False,
                "when": {"mode": "gated"},
                "env": ENV_CHECKOUT,
                "outputs": [{"kind": "event", "topic": "pipeline.deployable"}],
            },
            {
                "name": "gates",
                "command": "pipeline-gates",
                "timeout_ms": 1800000,
                "max_attempts": 1,
                "docker": True,
                "when": {"mode": "gated"},
                "depends_on": ["checkout"],
                "env": ENV_GATES,
                "outputs": [{"kind": "event", "topic": "pipeline.deployable"}],
            },
            {
                "name": "build",
                "command": "pipeline-build",
                "timeout_ms": 600000,
                "max_attempts": 1,
                "docker": True,
                "when": {"mode": "gated"},
                "depends_on": ["gates"],
                "env": ENV_BUILD,
                "outputs": [{"kind": "event", "topic": "pipeline.deployable"}],
            },
            {
                "name": "deploy",
                "command": "deploy",
                "timeout_ms": 900000,
                "docker": True,
                "depends_on": ["capture-remote", "capture-local", "build"],
                "env": ENV_PIPELINE,
            },
        ])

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

    def test_pipeline_poll_activity_survives_prune_as_run_pipeline(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        polls = [a for a in data["activities"] if a["slug"] == "pipeline-poll"]
        self.assertEqual(len(polls), 1)
        poll = polls[0]
        self.assertEqual(poll["action"], "run_pipeline")
        self.assertEqual(poll["pipeline"], "anideck")
        self.assertNotIn("topic", poll)
        self.assertEqual(poll["payload"], {"reason": "schedule", "mode": "remote"})
        self.assertEqual(poll["schedule"], {"kind": "interval", "interval_minutes": 15})
        # As outras atividades `publish_event` continuam com tópico e intactas.
        self.assertTrue(all("topic" in a for a in data["activities"] if a["slug"] != "pipeline-poll"))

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
        # Run 6 do hub 8097 (STACK=headless, sem Sonarr): o subscriber
        # progressive-import cai no filtro e a atividade e' podada, mas a
        # linha solta "atividade ... fora do flavor" antes do resumo lia-se
        # como aviso de falha colado no PROGRESS seguinte. O prune fica; o
        # relato vai para o resumo final, junto dos subscribers removidos.
        def run_render(*args):
            with tempfile.TemporaryDirectory() as tmp:
                out = pathlib.Path(tmp) / "out.json"
                proc = subprocess.run(
                    ["python3", str(RENDER), str(BASE), str(out), *args],
                    cwd=ROOT, capture_output=True, text=True)
                self.assertEqual(proc.returncode, 0, proc.stderr)
                return proc.stdout, json.loads(out.read_text())

        # DURANTE (headless): subscriber import.tick cai por precisar de sonarr.
        stdout, data = run_render("--stack", "headless", "--with", "anideck", "--anime")
        # DEPOIS: tick fora do JSON e do relato solto; resumo nomeia o prune.
        slugs = [a["slug"] for a in data.get("activities", [])]
        self.assertNotIn("progressive-import-tick", slugs)
        self.assertEqual(data["topics"]["import.tick"]["subscribers"], [])
        self.assertNotIn("atividade progressive-import-tick fora do flavor:", stdout)
        self.assertIn(
            "1 atividade(s) fora do flavor: "
            "progressive-import-tick (topico import.tick sem subscriber)",
            stdout)

        # ANTES intacto no flavor plex: sonarr presente mantem subscriber e tick
        # (outras atividades sem servico — airing-scan sem anideck — seguem o
        # mesmo prune e podem aparecer no resumo; o tick, nao).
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
        polls = [a for a in data["activities"] if a["slug"] == "pipeline-poll"]
        self.assertEqual(len(polls), 1)
        self.assertEqual(polls[0]["action"], "run_pipeline")
        self.assertNotIn("topic", polls[0])
        for name in OBSERVABILITY_TOPICS:
            self.assertFalse(data["topics"][name].get("subscribers") or [])

    def test_pipelines_filter_selects_default_pipeline(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "anideck")
        pipelines = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(pipelines, ["anideck"])
        polls = [a["slug"] for a in data["activities"] if a.get("action") == "run_pipeline"]
        self.assertEqual(polls, ["pipeline-poll"])
        pipeline = data["pipelines"][0]
        self.assertEqual([s["command"] for s in pipeline["stages"]],
                         ["pipeline-capture", "pipeline-capture-local",
                          "pipeline-source-github", "pipeline-gates",
                          "pipeline-build", "deploy"])

    def test_pipelines_filter_unknown_slug_yields_nothing(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "anime-tracker-local")
        # The old per-flavor slugs are gone: the single anime-tracker pipeline carries
        # the remote/local/gated modes, so filtering by a retired slug selects nothing.
        self.assertEqual([p["slug"] for p in data["pipelines"]], [])
        polls = [a["slug"] for a in data["activities"] if a.get("action") == "run_pipeline"]
        self.assertEqual(polls, [])

    def test_deploy_default_pipelines_one_activity(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        self.assertEqual(len(data["pipelines"]), 3)
        polls = [a for a in data["activities"] if a.get("action") == "run_pipeline"]
        self.assertEqual(len(polls), 1)
