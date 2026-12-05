import json, pathlib, subprocess, tempfile, unittest

ROOT = pathlib.Path(__file__).resolve().parents[2]
RENDER = ROOT / "scripts" / "events-render.py"
BASE = ROOT / "scripts" / "events.json"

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
            render(stripped, a); render(BASE, b)
            self.assertEqual(a.read_bytes(), b.read_bytes())

    def test_deploy_renders_capture_and_deploy_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            data = render(BASE, out, "--deploy")
        topics = data["topics"]
        self.assertNotIn("deploy.poll", topics)
        self.assertEqual(
            [s["name"] for s in topics["pipeline.requested"]["subscribers"]],
            ["pipeline-capture"])
        self.assertEqual(
            [s["name"] for s in topics["pipeline.deployable"]["subscribers"]],
            ["deploy"])
        capture = topics["pipeline.requested"]["subscribers"][0]
        self.assertNotIn("docker", capture)
        self.assertEqual(capture["outputs"],
                         [{"kind": "event", "topic": "pipeline.deployable"}])
        deploy = topics["pipeline.deployable"]["subscribers"][0]
        self.assertTrue(deploy["docker"])
        activity = [a for a in data["activities"] if a["slug"] == "pipeline-poll"][0]
        self.assertEqual(activity["topic"], "pipeline.requested")
        self.assertEqual(activity["schedule"]["interval_minutes"], 15)
        self.assertEqual(activity["payload"],
                         {"pipeline": "anime-tracker", "reason": "schedule"})
        self.assertEqual(len(topics), 13)

    def test_headless_anime_flavor_keeps_the_chain(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = pathlib.Path(tmp) / "out.json"
            subprocess.run(
                ["python3", str(RENDER), str(BASE), str(out), "--stack", "headless",
                 "--with", "anime-tracker", "--anime", "--without", "sonarr", "--deploy"],
                cwd=ROOT, check=True, capture_output=True, text=True)
            data = json.loads(out.read_text())
        self.assertIn("pipeline-capture", data["topics"]["pipeline.requested"]["subscribers"][0]["name"])
        polls = [a for a in data["activities"] if a["slug"] == "pipeline-poll"]
        self.assertEqual(len(polls), 1)
        self.assertEqual(polls[0]["topic"], "pipeline.requested")
