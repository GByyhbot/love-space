"""Launch the unmodified Python app on one bound loopback socket for parity tests."""
import os
import socket

import uvicorn


def serve(*, candidate=False):
    from app.main import app

    if candidate:
        @app.get("/healthz")
        def healthz():
            return {"ok": True}

    host, port = os.environ["LISTEN_ADDR"].rsplit(":", 1)
    if host != "127.0.0.1":
        raise ValueError("Parity servers only support loopback")
    config = uvicorn.Config(app, proxy_headers=False, log_level="warning")
    with socket.socket() as sock:
        sock.bind((host, int(port)))
        print(f"listen={host}:{sock.getsockname()[1]}", flush=True)
        uvicorn.Server(config).run(sockets=[sock])


if __name__ == "__main__":
    serve()
