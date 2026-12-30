"""Kill disposable peers and VMs only. Run with python3 test/faults.py."""
import json
import math
import os
from pathlib import Path
import subprocess
import sys
import tempfile

from driver import Host, ROOT

sys.path.insert(0, str(ROOT / "examples"))
from smoke import Runtime

if not __debug__:
    raise RuntimeError("This suite requires enabled assertions")


def acquire(client):
    client.send("acquire", group="flight", rev=client.rev)
    grant = client.read("grant")
    return {k: grant[k] for k in ("group", "token", "at", "bodies")}


def send_event(client, event):
    client.send("event", **event)
    msg = client.read("committed")
    assert msg["ref"] == event["id"]
    return msg["result"]


def checkpoint(port):
    client = Runtime(port)
    sample = acquire(client)
    sample["bodies"]["ship"]["p"][0] = 200
    client.send("sample", seq=1, **sample)
    client.send("ping")
    client.read("pong")
    return client, sample


def verify_motion(ship, sample):
    m = ship["motion"]
    assert ship["fields"]["mission"] == "outbound"
    expected = 200 + (m["at"] - sample["at"]) / 100
    assert math.isclose(m["p"][0], expected, abs_tol=.01, rel_tol=0), (m, expected)


def kill_writer(host):
    with host:
        child = subprocess.Popen(
            [sys.executable, __file__, str(host.port)], stdin=subprocess.PIPE,
            stdout=subprocess.PIPE, text=True)
        try:
            sample = json.loads(child.stdout.readline())
            assert host.ask()["sequence"] == 1
        finally:
            child.kill()
            child.wait(timeout=5)
        state = host.until(lambda s: not s["connected"])
        assert state["owner"] == "physics"
        state = host.until(lambda s: s["owner"] == "host", 7)
        verify_motion(state["ship"], sample)
        client = Runtime(host.port)
        verify_motion(client.ship, sample)
        new = acquire(client)
        assert sample["token"] != new["token"]
        client.send("sample", seq=9999, **sample)
        assert client.read("error")["reason"] == "invalid_grant"
        client.send("release", seq=1, **new)
        client.read("released")
        client.close()
    print("PASS peer killed during flight, fallback, re-entry, late checkpoint rejected")


def kill_host(host, phase):
    with host:
        client, sample = checkpoint(host.port)
        event = dict(id="cargo-event", entity_id="ship", name="cargo_arrived",
                     args={"shipment_id": "shipment-1"}, at=sample["at"], token=sample["token"])
        outbox = host.path.with_suffix(".json")
        with outbox.open("w") as file:
            json.dump(event, file)
            file.flush()
            os.fsync(file.fileno())
        Path(str(host.path) + "." + phase).touch()
        client.send("event", **event)
        assert host.reply() == {"paused": phase}
        host.kill()
        client.close()

    with host:
        client = Runtime(host.port)
        verify_motion(client.ship, sample)
        assert host.ask()["owner"] == "host"
        grant = acquire(client)
        retry = json.loads(outbox.read_text())
        expected = "pending_review" if phase == "before" else "delivered"
        for _ in range(3):
            assert send_event(client, retry) == expected
        if phase == "after":
            # New event ID for the same shipment still cannot double deliver.
            second = dict(retry, id="other-event", token=grant["token"], at=grant["at"])
            assert send_event(client, second) == "delivered"
        state = host.ask()
        assert state["deliveries"] == ([] if phase == "before" else ["shipment-1"])
        assert state["pending"] == int(phase == "before")
        assert state["reports"] == (1 if phase == "before" else 2)
        client.close()
    print(f"PASS VM killed {phase} atomic save, durable retry result {expected}")


if __name__ == "__main__":
    if len(sys.argv) == 2:
        peer, pose = checkpoint(int(sys.argv[1]))
        print(json.dumps(pose), flush=True)
        sys.stdin.readline()
    else:
        with tempfile.TemporaryDirectory() as folder:
            kill_writer(Host(folder))
        for boundary in ("before", "after"):
            with tempfile.TemporaryDirectory() as folder:
                kill_host(Host(folder), boundary)
