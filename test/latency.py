"""Ordered, fixed-delay loopback stream for the mounted UE regression (#9)."""
from collections import deque
from contextlib import contextmanager
import select
import socket
import tempfile
import threading
import time
from types import SimpleNamespace

from driver import Host


@contextmanager
def delayed_link(upstream, delay=.560):
    """Accept exactly one client. A reconnect must fail the continuity test."""
    stop = threading.Event()
    failures = []

    def relay(listener):
        while not stop.is_set():
            if not select.select([listener], [], [], .1)[0]:
                continue
            client, _ = listener.accept()
            with client, socket.create_connection(("127.0.0.1", upstream), timeout=5) as server:
                peers = {client: server, server: client}
                for sock in peers:
                    sock.settimeout(2)
                    sock.setsockopt(socket.IPPROTO_TCP, socket.TCP_NODELAY, 1)
                queued = deque()
                while not stop.is_set():
                    while queued and queued[0][0] <= time.monotonic():
                        _, target, data = queued.popleft()
                        target.sendall(data)
                    wait = min(.1, max(0., queued[0][0] - time.monotonic())) if queued else .1
                    for sock in select.select(list(peers), [], [], wait)[0]:
                        data = sock.recv(65536)
                        if not data:
                            return
                        # Schedule on receipt. Sleeping per packet would throttle
                        # the stream to less than two checkpoints per second.
                        queued.append((time.monotonic() + delay, peers[sock], data))
            return

    def worker(listener):
        try:
            relay(listener)
        except (ConnectionResetError, BrokenPipeError, ConnectionAbortedError):
            pass  # Terminating the game tears down both sockets.
        except Exception as error:
            failures.append(error)

    with socket.socket() as listener:
        listener.bind(("127.0.0.1", 0))
        listener.listen(1)
        task = threading.Thread(target=worker, args=(listener,), daemon=True)
        task.start()
        try:
            yield listener.getsockname()[1]
        finally:
            stop.set()
            task.join(timeout=8)
            if task.is_alive():
                raise TimeoutError("Loopback relay failed to stop")
            if failures:
                raise failures[0]


if __name__ == "__main__":
    if not __debug__:
        raise RuntimeError("This suite requires enabled assertions")
    from tank import TankPeer

    with tempfile.TemporaryDirectory() as folder, Host(folder, mounted=True) as host:
        with delayed_link(host.port) as port:
            peer = TankPeer(SimpleNamespace(port=port, mounted=True, siblings=False))
            started = time.monotonic()
            peer.send("ping", id="a")
            peer.send("ping", id="b")
            assert peer.read("pong")["ref"] == "a"
            assert peer.read("pong")["ref"] == "b"
            elapsed = time.monotonic() - started
            assert 1.10 <= elapsed < 2.20, elapsed
            peer.sample(peer.grant, True)
            host.until(lambda s: s["tank"]["valve_actual_open"])
            peer.close()
    print(f"PASS two ordered pongs in {elapsed:.3f} s and a delayed mounted checkpoint")
