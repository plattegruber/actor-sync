"""Exercise the demo on loopback with an independent protocol implementation."""
import json
import math
from pathlib import Path
import socket
import time
import uuid

fixture = json.loads((Path(__file__).parents[1] / "fixtures/v1.json").read_text())


class Runtime:
    def __init__(self, port=4141):
        deadline = time.monotonic() + 15
        while True:
            try:
                self.socket = socket.create_connection(("127.0.0.1", port), timeout=3)
                break
            except ConnectionRefusedError:
                if time.monotonic() >= deadline:
                    raise
                time.sleep(.1)
        self.stream = self.socket.makefile("rb")
        self.session = ""
        self.send("hello", **{k: fixture["hello"][k] for k in ("role", "key", "schemas")})
        self.session = self.read("welcome")["session"]
        self.rev = self.read("begin")["rev"]
        self.ship = self.read("item")["entity"]
        assert self.ship["entity_id"] == "ship"
        self.send("ready", ref=self.read("end")["id"])

    def send(self, kind, **data):
        data.update(v=1, kind=kind, session=self.session, world="demo", id=data.get("id", uuid.uuid4().hex))
        self.socket.sendall((json.dumps(data) + "\n").encode())

    def read(self, kind):
        msg = json.loads(self.stream.readline(65536))
        assert msg["kind"] == kind, msg
        return msg

    def close(self):
        self.stream.close()
        self.socket.close()


if __name__ == "__main__":
    first = Runtime()
    first.send("acquire", group="flight", rev=first.rev)
    grant = first.read("grant")
    pose = grant["bodies"]["ship"]
    sample = dict(group="flight", token=grant["token"], seq=1,
                  at=grant["at"], bodies=grant["bodies"])
    first.send("sample", **sample)
    first.send("ping")
    first.read("pong")
    first.close()
    time.sleep(5.3)
    second = Runtime()
    current = second.ship["motion"]
    expected = pose["p"][0] + (current["at"] - pose["at"]) / 100
    assert math.isclose(current["p"][0], expected, abs_tol=.01, rel_tol=0)
    second.send("sample", **dict(sample, seq=2))
    assert second.read("error")["reason"] == "invalid_grant"
    second.close()
    print(f"Recovered one ship at {expected:.2f} m. Stale writer rejected.")
