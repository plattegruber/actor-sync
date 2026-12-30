"""Build an isolated UE Probe, or reuse the exact same editor or staged binary."""
import argparse
from pathlib import Path
import platform
import re
import subprocess
import tempfile
from driver import EntityHost
from engine import check_bindings, game, paths, project


def verify_entities(path, ship, winch):
    log = path.read_text(errors="replace")
    assert "ENTITY_SHIP dredger-07 " + ship + " 1 drift=0" in log, path
    assert "ENTITY_WINCH winch-07 dredger-07 " + winch + " 1 drift=0" in log, path
    # A later correct reading must not hide an earlier drift or lost attachment.
    for row in log.splitlines():
        if "ENTITY_SHIP " in row or "ENTITY_WINCH " in row:
            assert row.rstrip().endswith(" 1 drift=0"), row


def run(engine, evidence=None, packaged=False):
    target, build, editor = paths(engine, platform.system())
    folder = Path(tempfile.mkdtemp(prefix="ActorSync-Entity-"))
    host = EntityHost(folder)
    print("Evidence", folder, flush=True)
    if evidence is None:
        if packaged:
            raise ValueError("Pass --project pointing to the staged test folder")
        file = project(folder, host.port)
        subprocess.run([str(build), "ProbeEditor", target, "Development",
                        f"-Project={file}", "-WaitMutex"], check=True)
    else:
        file = evidence / "Probe/Probe.uproject"
        cfg = (file.parent / "Config/DefaultGame.ini").read_text()
        host.port = int(re.search(r"Port=(\d+)", cfg)[1])

    exe = file.parent / "Saved/StagedBuilds/Windows/Probe/Binaries/Win64/Probe.exe"
    command = [str(exe)] if packaged else [str(editor), str(file)]
    command += ["-unattended", "-NullRHI", "-nosound", "-NoSplash", "-ProbeEntities"]

    if not packaged:
        check_bindings(command, folder, "examples/entity_preflight.exs")

    with host:
        with game(command, folder, 1):
            first = host.until(lambda s: s["writer"] == "unreal", 120)
            assert first["state"] == "closed" and first["groups"] == 1
            assert host.ask("request") == {"requested": True}
            host.until(lambda s: s["state"] == "opening_requested")
            final = host.until(lambda s: s["state"] == "open" and s["line"] == 8
                               and s["at"] - first["at"] >= 3000)
            assert final["errors"] == 0 and first["session"] == final["session"]
            assert final["writer"] == "unreal" and final["count"] == 2 and final["groups"] == 1
            assert host.ask("conflict") == {"rejected": True}
            speed = (final["x"] - first["x"]) * 1000 / (final["at"] - first["at"])
            assert abs(speed - 10) < .5, speed
            verify_entities(folder / "flight-1.log", "comet-07 1 1", "8.00 8.00")
            print(f"PASS one grant, open, 8 m, mixed write denied, {speed:.3f} m/s")
        host.until(lambda s: not s["live"] and s["writer"] == "elixir")
        assert host.ask("offline") == {"updated": True}

    # Restart the host VM as well as the game, using the same durable file.
    with host:
        restored = host.ask()
        assert restored["target"] == "comet-19" and restored["line"] == 2
        with game(command, folder, 2):
            back = host.until(lambda s: s["writer"] == "unreal", 120)
            last = host.until(lambda s: s["at"] >= back["at"] + 1000)
            assert first["session"] != last["session"] == back["session"]
            assert last["writer"] == "unreal" and last["errors"] == 0
            assert last["count"] == 2 and last["groups"] == 1 and last["state"] == "closed"
            assert last["x"] > final["x"] and last["target"] == "comet-19" and last["line"] == 2
            verify_entities(folder / "flight-2.log", "comet-19 0 0", "2.00 2.00")
            print("PASS offline edit and cold restart, same IDs, closed, 2 m, clean bindings")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("engine", type=Path)
    cli.add_argument("--project", type=Path, help="Evidence directory containing Probe/")
    cli.add_argument("--packaged", action="store_true", help="Use staged Win64 Development game")
    args = cli.parse_args()
    run(args.engine.resolve(), args.project.resolve() if args.project else None, args.packaged)
