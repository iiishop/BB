"""Business launcher for a prepared SHA. The parent exclusively controls admission."""

import inspect
import ipaddress
import os
import socket
import sys
import threading
from pathlib import Path

# Invoked by a different virtual environment with isolated imports.
sys.path.append(str(Path(__file__).parent))
from update_process import exclusive_lock


def main():
    checkout, sha, lock = sys.argv[1:]
    root = Path(checkout) / "server"
    sys.path[:0] = [str(root / "src"), str(root / "contract/src")]

    import uvicorn

    from bb_server.app import create_app

    if (
        not Path(sys.modules["bb_server.app"].__file__)
        .resolve()
        .is_relative_to((root / "src/bb_server").resolve())
    ):
        raise RuntimeError("Unexpected business source")

    # Keep the protocol isolated from application output, including accidental print calls.
    protocol = os.fdopen(os.dup(1), "wb", buffering=0)
    os.dup2(2, 1)
    live = threading.Event()
    dropped = threading.Event()

    def report(state):
        protocol.write(f"{state} {sha} {os.getpid()}\n".encode("ascii"))

    class Server(uvicorn.Server):
        async def startup(self, sockets=None):
            await super().startup(sockets=sockets)
            if self.started:
                report("ready")

    async def gate(scope, receive, send):
        kind = scope["type"]
        if kind == "lifespan" or live.is_set():
            return await app(scope, receive, send)
        if kind == "websocket":
            return await send({"type": "websocket.close", "code": 1013})
        await send(
            {
                "type": "http.response.start",
                "status": 503,
                "headers": [(b"retry-after", b"1")],
            }
        )
        await send({"type": "http.response.body", "body": b""})

    def control():
        try:
            if os.read(0, 1) == b"G":
                live.set()
                report("serving")
                os.read(0, 1)
        finally:
            live.clear()
            dropped.set()
            server.should_exit = True

    host = ipaddress.ip_address(os.environ["BB_HOST"])
    family = socket.AF_INET if host.version == 4 else socket.AF_INET6
    with exclusive_lock(lock), socket.socket(family, socket.SOCK_STREAM) as listener:
        if os.name == "nt":
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_EXCLUSIVEADDRUSE, 1)
        else:
            listener.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
        listener.bind((str(host), int(os.environ["BB_PORT"])))
        app = create_app(
            os.environ["BB_DATABASE_PATH"],
            os.environ["BB_AVATAR_DIRECTORY"],
            media_directory=os.environ["BB_MEDIA_DIRECTORY"],
            **(
                {"admin_database": os.environ["BB_VOICE_ADMIN_DATABASE_PATH"]}
                if os.environ.get("BB_VOICE_ADMIN_DATABASE_PATH")
                and "admin_database" in inspect.signature(create_app).parameters
                else {}
            ),
            maintenance_interval=float(
                os.environ.get("BB_SESSION_MAINTENANCE_SECONDS", "5")
            ),
        )
        app.state.federation_admitted = live.is_set
        server = Server(
            uvicorn.Config(
                gate,
                lifespan="on",
                access_log=False,
                timeout_graceful_shutdown=10,
            )
        )
        threading.Thread(target=control, daemon=True).start()
        server.run(sockets=[listener])
        if not dropped.is_set():
            raise RuntimeError("Business server exited")


if __name__ == "__main__":
    main()
