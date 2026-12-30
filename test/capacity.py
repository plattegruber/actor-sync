"""Exercise 60 independent groups using the documented TCP cadence."""
import socket
import sys
import tempfile
import time

from driver import Host, ROOT

sys.path.insert(0, str(ROOT / "examples"))
from smoke import Runtime, fixture


class FleetPeer(Runtime):
    def __init__(self, port):
        self.socket = socket.create_connection(("127.0.0.1", port), timeout=5)
        self.stream = self.socket.makefile("rb")
        self.session = ""


def check(interval, expected):
    with tempfile.TemporaryDirectory() as folder, Host(folder, fleet_ms=interval) as host:
        peer = FleetPeer(host.port)
        peer.send("hello", **{k: fixture["hello"][k] for k in ("role", "key", "schemas")})
        welcome = peer.read("welcome")
        peer.session = welcome["session"]
        assert welcome["interval"] == interval and welcome["max_groups"] == expected
        baseline = peer.read("begin")
        assert baseline["count"] == 60
        groups = [peer.read("item")["entity"]["group"] for _ in range(60)]
        peer.send("ready", ref=peer.read("end")["id"])
        grants = []
        for i, group in enumerate(groups):
            peer.send("acquire", group=group, rev=baseline["rev"])
            if i < expected:
                grants.append(peer.read("grant"))
            else:
                error = peer.read("error")
                assert error["reason"] == "capacity" and error["group"] == group
                assert error["max_groups"] == expected and error["interval"] == interval

        # Run at full advertised cadence over multiple limiter windows.
        start = time.monotonic()
        for seq in range(1, 4000 // interval + 1):
            time.sleep(max(0, start + seq * interval / 1000 - time.monotonic()))
            at = int(time.time() * 1000)
            for grant in grants:
                group = grant["group"]
                grant["bodies"][group]["at"] = at
                peer.send("sample", group=group, token=grant["token"], at=at, seq=seq,
                          bodies=grant["bodies"])
            if seq * interval % 1000 == 0:
                peer.send("ping")
                peer.read("pong")
                state = host.ask()
                assert state["owners"] == len(grants) and state["session"] == peer.session, state
                assert state["queue"] < 32 and state["minimum"] == seq, state
                assert state["rejections"] == 60 - len(grants)
        peer.close()
        print(f"PASS {interval} ms, {len(grants)} uninterrupted grants, {60-len(grants)} capacity refusals")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("This suite requires enabled assertions")
    check(100, 40)
    check(200, 80)
