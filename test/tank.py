"""Run the tank acceptance flow without requiring Unreal."""
from pathlib import Path
import socket
import sys
import tempfile

from driver import Host, ROOT

sys.path.insert(0, str(ROOT / "examples"))
from smoke import Runtime, fixture


class TankPeer(Runtime):
    def __init__(self, host):
        self.socket = socket.create_connection(("127.0.0.1", host.port), timeout=5)
        self.stream = self.socket.makefile("rb")
        self.session = ""
        self.send("hello", role="physics", key=fixture["hello"]["key"],
                  schemas={"vessel": 1, "fuel_tank": 1}, field_bindings=1, attached_fields=1)
        welcome = self.read("welcome")
        self.session = welcome["session"]
        rules = welcome["field_bindings"]["fuel_tank"]
        assert rules["valve_actual_open"]["writer"] == "unreal_while_granted"
        assert rules["fuel_liters"]["writer"] == "elixir"
        begin = self.read("begin")
        rows = [self.read("item")["entity"] for _ in range(begin["count"])]
        expected_ids = ["ship", "tank-1"] + (["tank-2"] if host.siblings else [])
        assert sorted(e["entity_id"] for e in rows) == expected_ids
        self.children = {e["entity_id"]: e["fields"] for e in rows if e["type"] == "fuel_tank"}
        if host.mounted:
            assert all(e["parent_id"] == "ship" and "motion" not in e
                       for e in rows if e["type"] == "fuel_tank")
        tank = next(e for e in rows if e["entity_id"] == "tank-1")
        self.fields = tank["fields"]
        self.send("ready", ref=self.read("end")["id"])
        self.send("acquire", group=tank["group"], rev=begin["rev"])
        self.grant = self.read("grant")
        if host.mounted:
            assert set(self.grant["bodies"]) == {"ship"}
        assert self.grant["properties"] == {
            key: {"valve_actual_open": fields["valve_actual_open"]}
            for key, fields in self.children.items()}

    def sample(self, grant, valve, sibling=None, seq=1):
        props = {"tank-1": {"valve_actual_open": valve}}
        if sibling is not None:
            props["tank-2"] = {"valve_actual_open": sibling}
        self.send("sample", group=grant["group"], token=grant["token"], seq=seq,
                  at=grant["at"], bodies=grant["bodies"],
                  properties=props)


def disconnect_open(host):
    first = TankPeer(host)
    assert first.fields == {"fuel_liters": 80, "valve_requested_open": False,
                            "valve_actual_open": False}
    assert host.ask("open_valve") == {"requested": True}
    fields = first.read("put")["entity"]["fields"]
    assert fields["fuel_liters"] == 60 and fields["valve_requested_open"]
    first.sample(first.grant, True)
    host.until(lambda s: s["tank"]["valve_actual_open"])
    first.close()
    disconnected = host.until(lambda s: not s["connected"])
    assert disconnected["tank_seq"] == 1
    return first.grant


def crash_during_edit(host, phase):
    with host:
        old = disconnect_open(host)
        # Stop inside the host adapter while the old motion lease is reserved.
        Path(str(host.path) + "." + phase).touch()
        assert host.ask("fallback") == {"paused": phase}
        host.kill()

    with host:
        expected = ({"fuel_liters": 60, "valve_requested_open": True, "valve_actual_open": True}
                    if phase == "before" else
                    {"fuel_liters": 45, "valve_requested_open": False, "valve_actual_open": False})
        state = host.ask()
        assert state["tank_seq"] == 0 and state["tank"] == expected, state
        second = TankPeer(host)
        assert second.fields == expected and second.grant["token"] != old["token"]
        second.sample(old, not expected["valve_actual_open"])
        assert second.read("error")["reason"] == "invalid_grant"
        assert host.ask()["tank"] == expected
        second.close()
    print(f"PASS host killed {phase} offline edit commit, consistent snapshot and fresh grant")


def restart_host(host):
    with host:
        first = TankPeer(host)
        assert host.ask("open_valve") == {"requested": True}
        first.read("put")
        first.sample(first.grant, True)
        host.until(lambda s: s["tank"]["valve_actual_open"])
        host.restart_with_closed_valve()
        first.close()
        second = TankPeer(host)
        assert second.session != first.session
        assert second.fields == {"fuel_liters": 45, "valve_requested_open": False,
                                 "valve_actual_open": False}
        second.sample(first.grant, True)
        assert second.read("error")["reason"] == "invalid_grant"
        second.sample(second.grant, True)
        host.until(lambda s: s["tank"]["valve_actual_open"])
        second.close()
    print("PASS killed host, isolated offline edit, same-port restart and new valve sample")


def commands_and_refill(host):
    with host:
        peer = TankPeer(host)
        peer.sample(peer.grant, False)
        host.until(lambda s: s["tank_seq"] == 1)
        host.process.stdin.write("capture\n")
        host.process.stdin.flush()
        command = peer.read("command")
        assert command["name"] == "begin_capture" and command["args"] == {"target_id": "payload"}
        peer.send("receipt", ref=command["id"])
        peer.send("result", ref=command["id"], result="target_set")
        assert host.reply() == {"capture": "target_set"}
        assert host.ask("consume") == {"consumed": True}
        assert peer.read("put")["entity"]["fields"]["fuel_liters"] == 75
        refill = dict(id="button", entity_id="tank-1", name="request_refill", args={"liters": 10},
                      at=peer.grant["at"], token=peer.grant["token"])
        peer.send("event", **refill)
        assert peer.read("put")["entity"]["fields"]["fuel_liters"] == 85
        assert peer.read("committed")["result"] == "refilled"
        peer.send("event", **refill)
        assert peer.read("committed")["result"] == "refilled"
        state = host.ask()
        assert state["tank"]["fuel_liters"] == 85 and state["reports"] == 1
        peer.close()
    print("PASS vessel command, tank refill and duplicate receipt without a second edit")


def mounted_rebind(host):
    with host:
        old = disconnect_open(host)
        assert host.ask()["valve_writer"] == "elixir"
        assert host.ask("fallback") == {"closed": True}
        host.until(lambda s: s["owner"] == "host")
        second = TankPeer(host)
        state = host.ask()
        assert state["bodies"] == ["ship"] and state["valve_writer"] == "unreal"
        assert second.fields == {"fuel_liters": 45, "valve_requested_open": False,
                                 "valve_actual_open": False}
        second.sample(old, True)
        assert second.read("error")["reason"] == "invalid_grant"
        assert not host.ask()["tank"]["valve_actual_open"]
        second.sample(second.grant, True)
        host.until(lambda s: s["tank"]["valve_actual_open"])
        second.close()
    print("PASS shared grant, one body, independent child ID, fallback and stale writer rejection")


def sibling_isolation(host):
    with host:
        first = TankPeer(host)
        assert first.children["tank-2"] == {"fuel_liters": 12, "valve_requested_open": False,
                                           "valve_actual_open": False}
        first.sample(first.grant, True)  # The second child's observation is missing.
        assert first.read("error")["reason"] == "invalid_properties"
        assert host.ask("mixed_edit") == {"denied": True}
        unchanged = host.ask()
        assert unchanged["sequence"] == 0 and unchanged["tank"] == first.fields
        assert unchanged["sibling"] == first.children["tank-2"]
        assert host.ask("open_valve") == {"requested": True}
        assert first.read("put")["entity"]["entity_id"] == "tank-1"
        first.sample(first.grant, True, False)
        opened = host.until(lambda s: s["tank"]["valve_actual_open"])
        assert opened["sibling"] == first.children["tank-2"]
        host.restart_with_closed_valve()
        first.close()
        second = TankPeer(host)
        assert second.session != first.session
        assert second.children == {
            "tank-1": {"fuel_liters": 45, "valve_requested_open": False, "valve_actual_open": False},
            "tank-2": {"fuel_liters": 15, "valve_requested_open": False, "valve_actual_open": True}}
        second.sample(first.grant, True, False, seq=777)
        assert second.read("error")["reason"] == "invalid_grant"
        restored = host.ask()
        assert restored["tank"] == second.fields and restored["sibling"] == second.children["tank-2"]
        assert host.ask("open_valve") == {"requested": True}
        second.read("put")
        second.sample(second.grant, True, True)
        reopened = host.until(lambda s: s["tank"]["valve_actual_open"])
        assert reopened["sibling"] == restored["sibling"] and reopened["bodies"] == ["ship"]
        second.close()
    print("PASS sibling isolation, atomic rejection, host restart and stale sequence 777")


def run():
    with tempfile.TemporaryDirectory() as folder:
        sibling_isolation(Host(folder, siblings=True))
    with tempfile.TemporaryDirectory() as folder:
        mounted_rebind(Host(folder, mounted=True))
    with tempfile.TemporaryDirectory() as folder:
        commands_and_refill(Host(folder, tank=True))
    with tempfile.TemporaryDirectory() as folder:
        restart_host(Host(folder, tank=True))
    with tempfile.TemporaryDirectory() as folder, Host(folder, tank=True) as host:
        old = disconnect_open(host)
        assert host.ask("fallback") == {"closed": True}
        assert host.ask()["tank"]["valve_actual_open"] is False
        host.until(lambda s: s["tank_seq"] == 0)
        second = TankPeer(host)
        assert second.fields == {"fuel_liters": 45, "valve_requested_open": False,
                                 "valve_actual_open": False}
        second.sample(old, True)
        assert second.read("error")["reason"] == "invalid_grant"
        assert host.ask()["tank"]["valve_actual_open"] is False
        second.sample(second.grant, True)
        host.until(lambda s: s["tank"]["valve_actual_open"])
        second.close()
    print("PASS valve handoff, disconnected host edits, rebind and stale grant rejection")
    for phase in ("before", "after"):
        with tempfile.TemporaryDirectory() as folder:
            crash_during_edit(Host(folder, tank=True), phase)


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("This suite requires enabled assertions")
    run()
