"""Exercise the typed example across a cold host restart without Unreal."""
from pathlib import Path
import socket
import sys
import tempfile

from driver import EntityHost, ROOT

sys.path.insert(0, str(ROOT / "examples"))
from smoke import Runtime, fixture


class EntityPeer(Runtime):
    def __init__(self, host):
        self.socket = socket.create_connection(("127.0.0.1", host.port), timeout=5)
        self.stream = self.socket.makefile("rb")
        self.session = ""
        self.send("hello", role="physics", key=fixture["hello"]["key"],
                  schemas={"dredger": 1, "winch": 1}, field_bindings=1, attached_fields=1)
        self.session = self.read("welcome")["session"]
        begin = self.read("begin")
        rows = [self.read("item")["entity"] for _ in range(begin["count"])]
        self.entities = {row["entity_id"]: row for row in rows}
        assert len(rows) == 2 and self.entities["winch-07"]["parent_id"] == "dredger-07"
        self.send("ready", ref=self.read("end")["id"])
        self.send("acquire", group="dredger-07", rev=begin["rev"])
        self.grant = self.read("grant")
        assert list(self.grant["bodies"]) == ["dredger-07"]

    def sample(self, grant):
        self.send("sample", group=grant["group"], token=grant["token"], at=grant["at"],
                  bodies=grant["bodies"], seq=1, properties={
                      "dredger-07": {"grapple_open": True}, "winch-07": {"line_m": 8.0}})


def run(folder):
    host = EntityHost(folder)
    with host:
        first = EntityPeer(host)
        assert host.ask("request") == {"requested": True}
        assert first.read("put")["entity"]["fields"]["grapple_requested_open"]
        assert first.read("put")["entity"]["fields"]["setpoint_m"] == 8
        assert host.ask()["state"] == "opening_requested"
        first.sample(first.grant)
        host.until(lambda s: s["state"] == "open" and s["line"] == 8)
        assert host.ask("conflict") == {"rejected": True}
        first.close()
        host.until(lambda s: not s["live"] and s["writer"] == "elixir")
        assert host.ask("offline") == {"updated": True}

    with host:
        second = EntityPeer(host)
        assert second.session != first.session and second.grant["token"] != first.grant["token"]
        assert second.entities["dredger-07"]["fields"] == {
            "target_id": "comet-19", "grapple_requested_open": False, "grapple_open": False}
        assert second.entities["winch-07"]["fields"] == {"setpoint_m": 2, "line_m": 2}
        assert second.grant["properties"] == {
            "dredger-07": {"grapple_open": False}, "winch-07": {"line_m": 2}}
        second.sample(first.grant)
        assert second.read("error")["reason"] == "invalid_grant"
        state = host.ask()
        assert state["state"] == "closed" and state["line"] == 2 and state["groups"] == 1
        second.close()
    print("PASS typed request, mounted observation, offline edits, cold restart and stale grant")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("Enable assertions")
    with tempfile.TemporaryDirectory() as folder:
        run(Path(folder))
