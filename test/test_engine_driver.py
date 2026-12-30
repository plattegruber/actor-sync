"""Test the local harness without pretending to have run the engine."""
import json
from pathlib import Path
import tempfile
import unittest

import engine


class EngineDriverTest(unittest.TestCase):
    def test_project_generation_is_isolated(self):
        with tempfile.TemporaryDirectory(prefix="actor sync ") as folder:
            project = engine.project(Path(folder), 4321)
            self.assertTrue(json.loads(project.read_text())["Plugins"][0]["Enabled"])
            self.assertTrue((project.parent / "Plugins/ActorSync/ActorSync.uplugin").is_file())
            self.assertIn("Port=4321", (project.parent / "Config/DefaultGame.ini").read_text())
            self.assertTrue((project.parent / "Source/Probe/Probe.cpp").is_file())

    def test_fixture_verdict_requires_exactly_one_success(self):
        with tempfile.TemporaryDirectory() as folder:
            path = Path(folder)
            fixture = dict(fullTestPath="ActorSync.Protocol.V1", state="Success")
            for rows in [[], [dict(fixture, state="Fail")], [fixture, fixture],
                         [dict(fixture, fullTestPath="Other")]]:
                (path / "index.json").write_text(json.dumps({"tests": rows}))
                with self.assertRaises(AssertionError):
                    engine.verify_report(path)
            (path / "index.json").write_text(json.dumps({"tests": [fixture]}))
            engine.verify_report(path)

    def test_missing_engine_stops_before_build(self):
        with tempfile.TemporaryDirectory() as folder:
            for system in ["Windows", "Darwin", "Linux"]:
                with self.assertRaises(FileNotFoundError):
                    engine.paths(Path(folder), system)


if __name__ == "__main__":
    unittest.main()
