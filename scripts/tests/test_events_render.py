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
]
ENV_CAPTURE = [
    "PIPELINE_IMAGE", "PIPELINE_NAME", "DEPLOY_REGISTRY",
    "DEPLOY_REGISTRY_USER", "DEPLOY_REGISTRY_TOKEN",
]
ENV_CAPTURE_MULTI = [
    "PIPELINE_IMAGE", "PIPELINE_NAME", "DEPLOY_REGISTRY",
    "DEPLOY_REGISTRY_USER", "DEPLOY_REGISTRY_TOKEN",
    "DEPLOY_IMAGE", "LOCAL_IMAGE", "LOCAL_IMAGE_CANDIDATES",
    "PIPELINE_REGISTRY_URL", "PIPELINE_CURL", "PIPELINE_DOCKER",
    "CAPTURE_PREFER", "PIPELINE_CAPTURE_REGISTRY_CMD",
    "PIPELINE_CAPTURE_LOCAL_CMD",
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
        self.assertEqual(len(pipelines), 1)
        pipeline = pipelines[0]
        self.assertEqual(pipeline["slug"], "anime-tracker-any")
        self.assertEqual(pipeline["name"], "Anime tracker any")
        self.assertEqual(pipeline["stages"], [
            {
                "name": "capture",
                "command": "pipeline-capture-multi",
                "timeout_ms": 60000,
                "docker": False,
                "env": ENV_CAPTURE_MULTI,
                "outputs": [{"kind": "event", "topic": "pipeline.deployable"}],
            },
            {
                "name": "deploy",
                "command": "deploy",
                "timeout_ms": 900000,
                "docker": True,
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
        self.assertEqual(poll["pipeline"], "anime-tracker-any")
        self.assertNotIn("topic", poll)
        self.assertEqual(poll["payload"], {"reason": "schedule"})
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

    def test_headless_anime_flavor_keeps_the_pipeline(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            subprocess.run(
                ["python3", str(RENDER), str(BASE), str(out), "--stack", "headless",
                 "--with", "anime-tracker", "--anime", "--without", "sonarr", "--deploy"],
                cwd=ROOT, check=True, capture_output=True, text=True)
            data = json.loads(out.read_text())
        pipelines = [p for p in data["pipelines"] if p["slug"] == "anime-tracker-any"]
        self.assertEqual(len(pipelines), 1)
        self.assertEqual([s["name"] for s in pipelines[0]["stages"]], ["capture", "deploy"])
        polls = [a for a in data["activities"] if a["slug"] == "pipeline-poll"]
        self.assertEqual(len(polls), 1)
        self.assertEqual(polls[0]["action"], "run_pipeline")
        self.assertNotIn("topic", polls[0])
        for name in OBSERVABILITY_TOPICS:
            self.assertFalse(data["topics"][name].get("subscribers") or [])

    def test_pipelines_filter_selects_source(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "anime-tracker-any,anime-tracker-source")
        pipelines = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(pipelines, ["anime-tracker-any", "anime-tracker-source"])
        polls = [a["slug"] for a in data["activities"] if a.get("action") == "run_pipeline"]
        self.assertIn("pipeline-poll", polls)
        self.assertIn("pipeline-poll-source", polls)
        self.assertEqual(len(polls), 2)
        source = [p for p in data["pipelines"] if p["slug"] == "anime-tracker-source"][0]
        self.assertEqual([s["command"] for s in source["stages"]], ["pipeline-source-github", "pipeline-build", "deploy"])

    def test_pipelines_filter_local(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy", "--pipelines", "anime-tracker-local")
        pipelines = [p["slug"] for p in data["pipelines"]]
        self.assertEqual(pipelines, ["anime-tracker-local"])
        polls = [a["slug"] for a in data["activities"] if a.get("action") == "run_pipeline"]
        # A pipeline local existe para disparo manual; o poll agendado dela foi removido
        # (o agendamento unico e' o pipeline-poll multi-fonte).
        self.assertEqual(polls, [])

    def test_deploy_default_one_pipeline_one_activity(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        self.assertEqual(len(data["pipelines"]), 1)
        polls = [a for a in data["activities"] if a.get("action") == "run_pipeline"]
        self.assertEqual(len(polls), 1)
