"""Test the local harness without pretending to have run the engine."""
import json
from pathlib import Path
import tempfile
import unittest
from unittest.mock import patch

import engine
import entity_game


class EngineDriverTest(unittest.TestCase):
    def test_typed_example_rejects_transient_drift_or_lost_attachment(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "game.log"
            ship = "ENTITY_SHIP dredger-07 comet-07 1 1 1 drift=0\n"
            winch = "ENTITY_WINCH winch-07 dredger-07 8.00 8.00 1 drift=0\n"
            for bad in [ship.replace("drift=0", "drift=1"), ship.replace("1 drift", "0 drift"),
                        winch.replace("1 drift", "0 drift")]:
                log.write_text(bad + ship + winch)
                with self.assertRaises(AssertionError):
                    entity_game.verify_entities(log, "comet-07 1 1", "8.00 8.00")
            log.write_text(ship + winch)
            entity_game.verify_entities(log, "comet-07 1 1", "8.00 8.00")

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

    def test_drift_requires_one_warning_per_session_and_a_fresh_baseline(self):
        with tempfile.TemporaryDirectory() as folder:
            log = Path(folder) / "game.log"
            warning = "ActorSync drift id=tank-1 field=fuel_liters property=FuelRemaining expected writer=elixir\n"
            first = warning + "PROBE_DRIFT_OK 80.00\n"
            after = warning + "PROBE_DRIFT_OK 45.00\n"
            for bad in [first, first * 2, first + warning + after, first + after + "PROBE_BAD_DRIFT",
                        (first + after).replace("FuelRemaining", "Unbound")]:
                log.write_text(bad)
                with self.assertRaises(AssertionError):
                    engine.verify_drift(log, ["80.00", "45.00"])
            log.write_text(first + after)
            engine.verify_drift(log, ["80.00", "45.00"])

    def test_flight_speed_uses_displacement_and_checkpoint_time(self):
        def state(at, x):
            motion = {"at": at, "p": [x, 0, 0], "v": [10, 0, 0]}
            return {"session": "one", "owner": "physics", "ship": {"motion": motion}}

        start = state(1000, 100)
        self.assertAlmostEqual(engine.verify_speed(start, state(4000, 130)), 10)
        with self.assertRaisesRegex(AssertionError, "Expected 10 m/s"):
            engine.verify_speed(start, state(7011, 177.456))

    @patch("engine.subprocess.Popen")
    def test_rebound_requires_new_log_evidence(self, popen):
        popen.return_value.poll.return_value = None
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            log = root / "flight-2.log"
            before = ("PROBE_TANK 45.00 0\nPROBE_OWNER return 100.0\n"
                      "PROBE_TANK 60.00 1\nPROBE_OWNER return 101.0\n")
            log.write_text(before)
            with engine.game(["editor"], root, 2) as observe:
                observe("return", "60.00 1", mark=True)
                with self.assertRaises(TimeoutError):
                    observe("return", "45.00 0", timeout=.05)
                log.write_text(before + "PROBE_OWNER return 155.0\nPROBE_TANK 45.00 0\n"
                               "PROBE_OWNER return 156.0\n")
                self.assertEqual(observe("return", "45.00 0"), 155)

    @patch("engine.subprocess.Popen")
    def test_mounted_probe_checks_offset_and_both_motion_phases(self, popen):
        popen.return_value.poll.return_value = None
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            log = root / "flight-4.log"
            text = ("PROBE_OWNER outbound 10.0\nPROBE_OWNER outbound 11.0\n"
                    "PROBE_TANK 60.00 1\nPROBE_MOUNT granted\n")
            log.write_text(text)
            with engine.game(["editor", "-ProbeMounted"], root, 4) as observe:
                with self.assertRaises(TimeoutError):
                    observe("outbound", "60.00 1", timeout=.05)
                text = "PROBE_MOUNT moving_host\n" + text
                log.write_text(text)
                self.assertEqual(observe("outbound", "60.00 1"), 10.)
                log.write_text(text + "PROBE_BAD_MOUNT\n")
                with self.assertRaises(AssertionError):
                    observe("outbound", "60.00 1")

    @patch("engine.subprocess.Popen")
    def test_siblings_require_simultaneous_readings_and_fresh_mount(self, popen):
        popen.return_value.poll.return_value = None
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            log = root / "flight-6.log"
            moving = "PROBE_MOUNT moving_host\nPROBE_MOUNT granted\n"
            ship = "PROBE_OWNER outbound 10.0\nPROBE_OWNER outbound 11.0\n"
            pair = "PROBE_PAIR 45.00 0 15.00 1\n"
            text = moving + ship + "PROBE_TANK 45.00 0\nPROBE_TANK 15.00 1\n"
            log.write_text(text)
            with engine.game(["editor", "-ProbeMounted", "-ProbeSiblings"], root, 6) as observe:
                with self.assertRaises(TimeoutError):
                    observe("outbound", "45.00 0 15.00 1", timeout=.05)
                log.write_text(text + pair)
                observe("outbound", "45.00 0 15.00 1", mark=True)
                log.write_text(text + pair + ship + pair)
                with self.assertRaises(TimeoutError):
                    observe("outbound", "45.00 0 15.00 1", fresh_mount=True, timeout=.05)
                log.write_text(text + pair + moving + ship + pair)
                observe("outbound", "45.00 0 15.00 1", fresh_mount=True)

    @patch("engine.Host")
    def test_fleet_games_use_separate_empty_stores(self, host):
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            earlier = root / "world.state"
            earlier.write_bytes(b"earlier flight")
            # Stop at the host constructor, before starting the game or VM.
            host.side_effect = StopIteration
            for run, interval, owners in [(8, 100, 40), (9, 200, 60)]:
                with self.assertRaises(StopIteration):
                    engine.fleet_game([], root, 4141, run, interval, owners)
                store = root / f"fleet-{interval}"
                host.assert_called_with(store, fleet_ms=interval)
                self.assertEqual(list(store.iterdir()), [])
                (store / "world.state").write_bytes(b"fleet")
            self.assertEqual(earlier.read_bytes(), b"earlier flight")

    @patch("engine.subprocess.Popen")
    def test_fleet_counts_require_fresh_matching_observations(self, popen):
        popen.return_value.poll.return_value = None
        with tempfile.TemporaryDirectory() as folder:
            root = Path(folder)
            log = root / "flight-8.log"
            text = "PROBE_FLEET 60 40 20\n"
            log.write_text(text)
            with engine.game(["editor", "-ProbeFleet"], root, 8) as observe:
                observe(fleet=(60, 40, 20), mark=True)
                log.write_text(text + "PROBE_FLEET 60 0 0\n")
                with self.assertRaises(TimeoutError):
                    observe(fleet=(60, 40, 20), timeout=.05)

    def test_missing_engine_stops_before_build(self):
        with tempfile.TemporaryDirectory() as folder:
            for system in ["Windows", "Darwin", "Linux"]:
                with self.assertRaises(FileNotFoundError):
                    engine.paths(Path(folder), system)


if __name__ == "__main__":
    unittest.main()
