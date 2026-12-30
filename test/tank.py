"""Run the tank acceptance flow without requiring Unreal."""
import tempfile
from driver import Host, ROOT
import sys

sys.path.insert(0, str(ROOT / "examples"))
from smoke import Runtime, fixture
import socket


class TankPeer(Runtime):
    def __init__(self, host):
        self.socket = socket.create_connection(("127.0.0.1", host.port), timeout=5)
        self.stream = self.socket.makefile("rb")
        self.session = ""
        self.send("hello", role="physics", key=fixture["hello"]["key"],
                  schemas={"vessel": 1, "fuel_tank": 1}, field_bindings=1)
        welcome = self.read("welcome")
        self.session = welcome["session"]
        rules = welcome["field_bindings"]["fuel_tank"]
        assert rules["valve_actual_open"]["writer"] == "unreal_while_granted"
        assert rules["fuel_liters"]["writer"] == "elixir"
        begin = self.read("begin")
        rows = [self.read("item")["entity"] for _ in range(begin["count"])]
        assert sorted(e["entity_id"] for e in rows) == ["ship", "tank-1"]
        self.fields = next(e["fields"] for e in rows if e["entity_id"] == "tank-1")
        self.send("ready", ref=self.read("end")["id"])
        self.send("acquire", group="valve-1", rev=begin["rev"])
        self.grant = self.read("grant")
        assert self.grant["properties"]["tank-1"]["valve_actual_open"] is False

    def sample(self, grant, valve):
        self.send("sample", group="valve-1", token=grant["token"], seq=1,
                  at=grant["at"], bodies=grant["bodies"],
                  properties={"tank-1": {"valve_actual_open": valve}})


def run():
    with tempfile.TemporaryDirectory() as folder, Host(folder, tank=True) as host:
        first = TankPeer(host)
        assert first.fields["fuel_liters"] == 80
        host.ask("open_valve")
        fields = first.read("put")["entity"]["fields"]
        assert fields["fuel_liters"] == 60 and fields["valve_requested_open"]
        first.sample(first.grant, True)
        host.until(lambda s: s["tank"]["valve_actual_open"])
        first.close()
        disconnected = host.until(lambda s: not s["connected"])
        assert disconnected["tank_seq"] == 1
        assert host.ask("fallback") == {"closed": True}
        assert host.ask()["tank"]["valve_actual_open"] is False
        host.until(lambda s: s["tank_seq"] == 0)
        second = TankPeer(host)
        assert second.fields == {"fuel_liters": 45, "valve_requested_open": False,
                                 "valve_actual_open": False}
        second.sample(first.grant, True)
        assert second.read("error")["reason"] == "invalid_grant"
        assert host.ask()["tank"]["valve_actual_open"] is False
        second.sample(second.grant, True)
        host.until(lambda s: s["tank"]["valve_actual_open"])
        second.close()
    print("PASS valve handoff, disconnected host edits, rebind and stale grant rejection")


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("This suite requires enabled assertions")
    run()
