"""Isolated Mix server used by the OS fault tests and the UE runner."""
import json
import os
from pathlib import Path
import queue
import shutil
import socket
import subprocess
import threading
import time

ROOT = Path(__file__).resolve().parents[1]


class Host:
    script = "test/driver.exs"

    def __init__(self, folder, tank=False, mounted=False, siblings=False, fleet_ms=None, fleet_size=60):
        self.fleet_size = fleet_size
        self.fleet_ms = fleet_ms
        self.siblings = siblings
        self.mounted = mounted or siblings
        self.tank = tank or self.mounted
        self.path = Path(folder) / "world.state"
        with socket.socket() as s:
            s.bind(("127.0.0.1", 0))
            self.port = s.getsockname()[1]

    def __enter__(self):
        return self.start()

    def start(self):
        self.messages = queue.Queue()
        mix = shutil.which("mix.bat" if os.name == "nt" else "mix")
        if not mix:
            raise RuntimeError("Add Elixir 1.18 and OTP 27 to PATH first.")
        mode = "siblings" if self.siblings else "mounted" if self.mounted else "tank"
        args = ["fleet", str(self.fleet_ms), str(self.fleet_size)] if self.fleet_ms else [mode] if self.tank else []
        self.process = subprocess.Popen(
            [mix, "run", self.script, str(self.path), str(self.port),
             *args],
            cwd=ROOT, stdin=subprocess.PIPE, stdout=subprocess.PIPE,
            text=True, encoding="utf8", errors="replace",
        )

        def reader(output, messages):
            for line in output:
                if line.startswith("SYNC "):
                    messages.put(json.loads(line[5:]))
                else:
                    print(line.rstrip(), flush=True)
            messages.put(None)

        threading.Thread(target=reader, args=(self.process.stdout, self.messages),
                         daemon=True).start()
        try:
            assert self.reply(60) == {"listening": True}
        except BaseException:
            self.stop()
            raise
        return self

    def reply(self, timeout=10):
        data = self.messages.get(timeout=timeout)
        if data is None:
            raise RuntimeError("Elixir service exited unexpectedly")
        return data

    def ask(self, command="status"):
        self.process.stdin.write(command + "\n")
        self.process.stdin.flush()
        return self.reply()

    def until(self, condition, timeout=15):
        deadline = time.monotonic() + timeout
        while True:
            state = self.ask()
            if condition(state):
                return state
            if time.monotonic() >= deadline:
                raise TimeoutError(f"Unexpected host state: {state}")
            time.sleep(.1)

    def kill(self):
        if os.name == "nt":
            subprocess.run(["taskkill", "/T", "/F", "/PID", str(self.process.pid)], check=True)
        else:
            self.process.kill()
        self.process.wait(timeout=10)

    def restart_with_closed_valve(self):
        """Keep the game running while the host store is edited offline."""
        assert self.tank
        self.kill()
        # Edit through an isolated host. The game cannot race the update by
        # connecting to the original port before the offline change commits.
        editor = Host(self.path.parent, tank=True, mounted=self.mounted, siblings=self.siblings)
        while editor.port == self.port:
            editor = Host(self.path.parent, tank=True, mounted=self.mounted, siblings=self.siblings)
        with editor:
            assert editor.ask()["tank"]["valve_actual_open"] is True
            assert editor.ask("fallback") == {"closed": True}
        self.start()

    def stop(self):
        if self.process.poll() is None:
            self.process.stdin.close()
            try:
                self.process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                self.kill()

    def __exit__(self, *args):
        self.stop()


class EntityHost(Host):
    script = "test/entity_driver.exs"
