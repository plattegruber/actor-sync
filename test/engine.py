"""Build a disposable project and verify standalone and attached Unreal sessions."""
import argparse
from contextlib import contextmanager
import json
import os
from pathlib import Path
import platform
import re
import shutil
import subprocess
import tempfile
import time

from driver import Host, ROOT
from latency import delayed_link


def paths(root, name):
    engine = root if root.name.lower() == "engine" else root / "Engine"
    scripts = engine / "Build/BatchFiles"
    if name == "Windows":
        target, build, editor = "Win64", scripts / "Build.bat", "Win64/UnrealEditor.exe"
    elif name == "Linux":
        target, build, editor = "Linux", scripts / "Linux/Build.sh", "Linux/UnrealEditor"
    elif name == "Darwin":
        target, build, editor = "Mac", scripts / "Mac/Build.sh", "Mac/UnrealEditor.app/Contents/MacOS/UnrealEditor"
    else:
        raise ValueError(name)
    editor = engine / "Binaries" / editor
    for path in (build, editor):
        if not path.is_file():
            raise FileNotFoundError(f"Check the engine root. Missing {path}")
    return target, build, editor


def project(folder, port):
    dst = folder / "Probe"
    shutil.copytree(ROOT / "test/Probe", dst)
    shutil.copytree(ROOT / "Unreal/ActorSync", dst / "Plugins/ActorSync",
                    ignore=shutil.ignore_patterns("Binaries", "Intermediate"))
    (dst / "Content").mkdir()
    (dst / "Config").mkdir()
    (dst / "Config/DefaultGame.ini").write_text(
        "[/Script/ActorSync.ActorSyncSettings]\nEnabled=True\nLocalDemo=True\n"
        f"Port={port}\nWorldId=demo\n")
    return dst / "Probe.uproject"


def verify_report(folder):
    report = json.loads((folder / "index.json").read_text(encoding="utf-8-sig"))
    matches = [t for t in report["tests"] if t["fullTestPath"] == "ActorSync.Protocol.V1"]
    assert len(matches) == 1 and matches[0]["state"] == "Success", matches


def verify_drift(log, expected):
    text = log.read_text(errors="replace")
    assert "PROBE_BAD_DRIFT" not in text, log
    assert re.findall(r"PROBE_DRIFT_OK ([0-9.]+)", text) == expected, log
    warning = "ActorSync drift id=tank-1 field=fuel_liters property=FuelRemaining expected writer=elixir"
    assert text.count("ActorSync drift ") == text.count(warning) == len(expected), log


def verify_speed(start, end):
    """Compare two accepted checkpoints from the demo's constant 10 m/s flight."""
    assert start["session"] == end["session"] and end["owner"] == "physics"
    a, b = (state["ship"]["motion"] for state in (start, end))
    elapsed = (b["at"] - a["at"]) / 1000
    assert elapsed >= 3, elapsed
    speed = (b["p"][0] - a["p"][0]) / elapsed
    # Allow for frame and checkpoint timing jitter on a busy test machine.
    assert abs(speed - 10) <= .5, f"Expected 10 m/s, observed {speed:.3f} m/s"
    return speed


@contextmanager
def game(command, folder, run):
    log = folder / f"flight-{run}.log"
    game_process = subprocess.Popen([*command, "/Engine/Maps/Entry", "-game",
                                     "-ExecCmds=t.MaxFPS 60",
                                     "-forcelogflush", f"-abslog={log}"])
    try:
        start = 0

        def observed(mission=None, tank=None, timeout=30, mark=False, fresh_mount=False, fleet=None):
            nonlocal start
            deadline = time.monotonic() + timeout
            while time.monotonic() < deadline:
                if game_process.poll() is not None:
                    raise RuntimeError(f"Game exited. Inspect {log}")
                text = log.read_text(errors="replace") if log.exists() else ""
                assert "PROBE_DUPLICATE" not in text, log
                assert "PROBE_LOCAL_OVERWRITE" not in text, log
                assert "PROBE_BAD_MOUNT" not in text, log
                # Ignore old observations after the host restart. Keep
                # checking the entire log for invariant violations.
                recent = text[start:]
                if fleet is not None:
                    counts = re.findall(r"PROBE_FLEET (\d+) (\d+) (\d+)", recent)
                    if counts and tuple(map(int, counts[-1])) == fleet:
                        if mark:
                            start = len(text)
                        return
                    time.sleep(.25)
                    continue
                mount_log = recent if fresh_mount else text
                if "-ProbeMounted" in command and not all(
                        f"PROBE_MOUNT {phase}" in mount_log for phase in ("moving_host", "granted")):
                    time.sleep(.25)
                    continue
                marker = "PROBE_PAIR" if "-ProbeSiblings" in command else "PROBE_TANK"
                xs = re.findall(r"PROBE_OWNER " + mission + r" ([-.0-9]+)", recent)
                if len(xs) >= 2 and float(xs[-1]) > float(xs[0]) and f"{marker} {tank}" in recent:
                    if mark:
                        start = len(text)
                    return float(xs[0])
                time.sleep(.25)
            if fleet is not None:
                raise TimeoutError(f"Expected bound, owned and deferred counts {fleet} in {log}")
            raise TimeoutError(f"No moving owner with mission {mission} in {log}")
        yield observed
    finally:
        if game_process.poll() is None:
            game_process.kill()
        game_process.wait(timeout=30)


def mounted_games(command, folder, port):
    # Same compiled plugin, different game class and a separate durable world.
    store = folder / "mounted"
    store.mkdir()
    host = Host(store, mounted=True)
    host.port = port
    command = [*command, "-ProbeMounted"]
    with host:
        with game(command, folder, 4) as observe:
            initial = host.until(lambda s: s["sequence"] >= 3, 240)
            assert initial["bodies"] == ["ship"] and sorted(initial["members"]) == ["ship", "tank-1"]
            assert initial["tank_parent"] == "ship" and initial["valve_writer"] == "unreal"
            observe("outbound", "80.00 0")
            assert host.ask("open_valve") == {"requested": True}
            opened = host.until(lambda s: s["tank"]["valve_actual_open"] and
                                s["sequence"] >= initial["sequence"] + 30)
            assert opened["session"] == initial["session"] and opened["rejections"] == 0
            observe("outbound", "60.00 1")
        offline = host.until(lambda s: not s["connected"])
        assert offline["valve_writer"] == "elixir" and offline["tank"]["valve_actual_open"]
        assert host.ask("fallback") == {"closed": True}
        host.until(lambda s: s["owner"] == "host")
        with game(command, folder, 5) as observe:
            restored = host.until(lambda s: s["sequence"] >= 3, 240)
            assert restored["session"] != initial["session"]
            assert restored["count"] == 2 and restored["bodies"] == ["ship"]
            assert restored["tank_parent"] == "ship" and restored["rejections"] == 0
            assert restored["tank"] == {"fuel_liters": 45, "valve_requested_open": False,
                                        "valve_actual_open": False}
            observe("outbound", "45.00 0")
            assert host.ask("open_valve") == {"requested": True}
            reopened = host.until(lambda s: s["tank"]["valve_actual_open"])
            assert reopened["session"] == restored["session"]
            observe("outbound", "60.00 1")
    return dict(initial=initial, opened=opened, offline=offline, restored=restored, reopened=reopened)


def sibling_game(command, folder, port):
    store = folder / "siblings"
    store.mkdir()
    host = Host(store, siblings=True)
    host.port = port
    command = [*command, "-ProbeMounted", "-ProbeSiblings"]
    with host, game(command, folder, 6) as observe:
        initial = host.until(lambda s: s["sequence"] >= 3, 240)
        assert initial["bodies"] == ["ship"] and sorted(initial["members"]) == ["ship", "tank-1", "tank-2"]
        assert initial["sibling"] == {"fuel_liters": 12, "valve_requested_open": False,
                                      "valve_actual_open": False}
        observe("outbound", "80.00 0 12.00 0", mark=True)
        assert host.ask("open_valve") == {"requested": True}
        opened = host.until(lambda s: s["tank"]["valve_actual_open"])
        assert opened["sibling"] == initial["sibling"] and opened["session"] == initial["session"]
        observe("outbound", "60.00 1 12.00 0", mark=True)
        host.restart_with_closed_valve()
        restored = host.until(lambda s: s["sequence"] >= 3, 90)
        assert restored["session"] != opened["session"] and restored["count"] == 3
        assert restored["tank"] == {"fuel_liters": 45, "valve_requested_open": False,
                                     "valve_actual_open": False}
        assert restored["sibling"] == {"fuel_liters": 15, "valve_requested_open": False,
                                        "valve_actual_open": True}
        observe("outbound", "45.00 0 15.00 1", mark=True, fresh_mount=True)
        assert host.ask("open_valve") == {"requested": True}
        reopened = host.until(lambda s: s["tank"]["valve_actual_open"])
        assert reopened["session"] == restored["session"] and reopened["bodies"] == ["ship"]
        assert reopened["sibling"] == restored["sibling"] and reopened["rejections"] == 0
        observe("outbound", "60.00 1 15.00 1")
    return dict(initial=initial, opened=opened, restored=restored, reopened=reopened)


def delayed_game(command, folder, project_file):
    store = folder / "delayed"
    store.mkdir()
    config = project_file.parent / "Config/DefaultGame.ini"
    original = config.read_text()
    with Host(store, mounted=True) as host, delayed_link(host.port) as port:
        try:
            config.write_text(re.sub(r"(?m)^Port=[0-9]+$", f"Port={port}", original))
            with game([*command, "-ProbeMounted"], folder, 7) as observe:
                first = host.until(lambda s: s["sequence"] >= 3, 240)
                observe("outbound", "80.00 0")
                assert host.ask("open_valve") == {"requested": True}
                deadline = time.monotonic() + 20
                while True:
                    last = host.ask()
                    assert last["connected"] and last["session"] == first["session"], last
                    assert last["owner"] == "physics" and last["rejections"] == 0, last
                    if time.monotonic() >= deadline:
                        break
                    time.sleep(.25)
                assert last["sequence"] >= first["sequence"] + 120
                assert last["tank"]["valve_actual_open"]
                observe("outbound", "60.00 1")
                return dict(first=first, last=last, one_way_delay_ms=560)
        finally:
            config.write_text(original)


def fleet_game(command, folder, port, run, interval, owners):
    # Independent handoffs, identical game and geometry, only the cadence changes.
    # Each cadence needs a fresh ship template, independent of prior flights.
    store = folder / f"fleet-{interval}"
    store.mkdir()
    host = Host(store, fleet_ms=interval)
    host.port = port
    with host, game([*command, "-ProbeFleet"], folder, run) as observe:
        first = host.until(lambda s: s["owners"] == owners and s["minimum"] >= 1, 240)
        expected = (60, owners, 60 - owners)
        observe(fleet=expected, mark=True)
        deadline = time.monotonic() + 14
        while True:
            last = host.ask()
            assert last["session"] == first["session"] and last["connected"], last
            assert last["owners"] == owners and last["count"] == 60, last
            assert last["queue"] < 256 and last["rejections"] == 0, last
            if time.monotonic() >= deadline:
                break
            time.sleep(.25)
        assert last["minimum"] >= first["minimum"] + 9000 // interval
        observe(fleet=expected)
    return dict(interval=interval, first=first, last=last)


def growing_fleet(command, folder, port):
    store = folder / "growing-fleet"
    store.mkdir()
    host = Host(store, fleet_ms=100, fleet_size=39)
    host.port = port
    with host, game([*command, "-ProbeFleet"], folder, 10) as observe:
        initial = host.until(lambda s: s["owners"] == 39 and s["minimum"] >= 3, 240)
        observe(fleet=(39, 39, 0), mark=True)
        assert host.ask("grow") == {"added": 21}
        first = host.until(lambda s: s["owners"] == 40 and s["minimum"] >= 3)
        assert len(first["deferred"]) == 20
        observe(fleet=(60, 40, 20), mark=True)
        deadline = time.monotonic() + 16
        while True:
            last = host.ask()
            assert last["session"] == initial["session"] and last["owners"] == 40, last
            assert last["original_progress"] >= 0 and last["rejections"] == first["rejections"], last
            if time.monotonic() >= deadline:
                break
            time.sleep(.25)
        assert last["original_progress"] >= 100
        assert all(last["deferred"][key] - x > 150 for key, x in first["deferred"].items())
        observe(fleet=(60, 40, 20))
    return dict(initial=initial, first=first, last=last)


def check_bindings(command, folder, script="examples/preflight.exs"):
    export = folder / "bindings.json"
    subprocess.run([*command, "-run=ActorSyncExport", f"-Output={export}"],
                   check=True, timeout=900)
    mix = shutil.which("mix.bat" if os.name == "nt" else "mix")
    if not mix:
        raise RuntimeError("Add Elixir 1.18 and OTP 27 to PATH first.")
    subprocess.run([mix, "actor_sync.check", script],
                   cwd=ROOT, env=dict(os.environ, ACTOR_SYNC_EXPORT=str(export)),
                   check=True, timeout=120)


def run(root):
    target, build, editor = paths(root, platform.system())
    folder = Path(tempfile.mkdtemp(prefix="ActorSync-"))
    print("Test project and evidence:", folder, flush=True)
    host = Host(folder, tank=True)
    file = project(folder, host.port)
    subprocess.run([str(build), "ProbeEditor", target, "Development",
                    f"-Project={file}", "-WaitMutex"], check=True)
    command = [str(editor), str(file), "-unattended", "-NullRHI", "-nosound", "-NoSplash"]
    check_bindings(command, folder)
    report = folder / "automation"
    subprocess.run([*command, f"-ActorSyncFixture={ROOT / 'fixtures/v1.json'}",
                    "-ExecCmds=Automation RunTests ActorSync.Protocol.V1",
                    "-TestExit=Automation Test Queue Empty", f"-ReportExportPath={report}"],
                   check=True, timeout=900)
    verify_report(report)
    with host:
        with game([*command, "-ProbeDrift"], folder, 1) as observe:
            first = host.until(lambda s: s["sequence"] >= 3, 240)
            observe("outbound", "80.00 0")
            checked = host.until(lambda s: s["tank_seq"] >= 1)
            assert checked["tank"]["fuel_liters"] == 80 and checked["rejections"] == 0
            verify_drift(folder / "flight-1.log", ["80.00"])
            assert host.ask("capture") == {"capture": "target_set"}
            assert host.ask("consume") == {"consumed": True}
            host.until(lambda s: s["tank"]["fuel_liters"] == 85)
            observe("outbound", "85.00 0")
            assert host.ask("open_valve") == {"requested": True}
            host.until(lambda s: s["tank"]["valve_actual_open"] and s["tank_seq"] > 0)
            observe("outbound", "60.00 1")
            delivered = host.until(lambda s: s["deliveries"] == ["shipment-1"], 45)
            assert delivered["reports"] == 2
            target = first["ship"]["motion"]["at"] + 3000
            cruise = host.until(lambda s: s["ship"]["motion"]["at"] >= target)
            print(f"Unreal flight speed: {verify_speed(first, cruise):.3f} m/s")
            host.ask("mission")
            observe("return", "60.00 1")
        last = host.until(lambda s: not s["connected"])
        assert last["owner"] == "physics" and last["tank"]["valve_actual_open"]
        assert host.ask("fallback") == {"closed": True}
        motion = last["ship"]["motion"]
        assert abs(motion["v"][0] - 10) < .01
        recovered = host.until(lambda s: s["owner"] == "host")
        pose = recovered["ship"]["motion"]
        expected = motion["p"][0] + motion["v"][0] * (pose["at"] - motion["at"]) / 1000
        assert abs(pose["p"][0] - expected) <= .01
        with game([*command, "-ProbeDrift"], folder, 2) as observe:
            second = host.until(lambda s: s["sequence"] >= 3, 240)
            assert observe("return", "45.00 0") >= pose["p"][0] - .01
            assert second["session"] != first["session"]
            tank_state = host.until(lambda s: s["tank_seq"] >= 3)
            assert tank_state["tank"] == {"fuel_liters": 45, "valve_requested_open": False,
                                           "valve_actual_open": False}
            assert second["count"] == 2 and second["deliveries"] == ["shipment-1"]
            assert second["reports"] == 2 and second["rejections"] == 0
            assert host.ask("open_valve") == {"requested": True}
            host.until(lambda s: s["tank"]["valve_actual_open"])
            observe("return", "60.00 1", mark=True)
            host.restart_with_closed_valve()
            rebound = host.until(lambda s: s["sequence"] >= 3 and s["tank_seq"] >= 3, 90)
            assert rebound["session"] != second["session"] and rebound["count"] == 2
            assert rebound["deliveries"] == ["shipment-1"] and rebound["reports"] == 2
            assert rebound["tank"] == tank_state["tank"]
            observe("return", "45.00 0", mark=True)
            assert host.ask("open_valve") == {"requested": True}
            reopened = host.until(lambda s: s["tank"]["valve_actual_open"])
            assert reopened["session"] == rebound["session"]
            observe("return", "60.00 1")
            verify_drift(folder / "flight-2.log", ["45.00", "45.00"])
        host.until(lambda s: not s["connected"])
        assert host.ask("fallback") == {"closed": True}
        host.until(lambda s: s["owner"] == "host")
        assert host.ask("hide_tow") == {"hidden": True}
        with game(command, folder, 3) as observe:
            hidden = host.until(lambda s: s["rejections"] >= 1, 240)
            assert hidden["owner"] == "host" and hidden["rejections"] == 1
            assert host.ask("reveal_tow") == {"revealed": True}
            coupled = host.until(lambda s: s["sequence"] >= 3)
            observe("return", "45.00 0")
            assert coupled["session"] == hidden["session"]
            assert sorted(coupled["members"]) == ["ship", "tow"]
            assert coupled["rejections"] == 1
        evidence = dict(first=first, cruise=cruise, last=last, recovered=recovered, second=second,
                        rebound=rebound, reopened=reopened, hidden=hidden, coupled=coupled)
    evidence["mounted"] = mounted_games(command, folder, host.port)
    evidence["siblings"] = sibling_game(command, folder, host.port)
    evidence["delayed"] = delayed_game(command, folder, file)
    evidence["fleet"] = [fleet_game(command, folder, host.port, 8, 100, 40),
                         fleet_game(command, folder, host.port, 9, 200, 60)]
    evidence["growing"] = growing_fleet(command, folder, host.port)
    (folder / "result.json").write_text(json.dumps(evidence, indent=2))
    print("PASS Unreal fixture, single binding, motion, delivery, mission, forced exit, valve fallback, live host restart, re-entry, group visibility retry mounted sibling recovery delayed heartbeat replies and fleet capacity")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("This suite requires enabled assertions")
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("engine", type=Path, help="Unreal installation directory containing Engine")
    run(parser.parse_args().engine.resolve())
