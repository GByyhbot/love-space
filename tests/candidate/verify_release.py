"""Run only against disposable databases. Never follow an APK redirect."""
import argparse
import http.client
import json
from pathlib import Path
import tempfile

from tests.go_parity.fixture import SeedServer
from tests.go_parity.runner import start_go_instance, stop_instance

ROOT = Path(__file__).resolve().parents[2]


def verify(binary, configured, expected):
    with tempfile.TemporaryDirectory() as tmp:
        db = Path(tmp) / "data"
        with SeedServer(ROOT, db):
            pass
        instance = start_go_instance(binary, db, extra_env=configured)
        conn = http.client.HTTPConnection("127.0.0.1", instance.port, timeout=15)
        try:
            conn.request("GET", "/api/status")
            response = conn.getresponse()
            assert response.status == 200
            status = json.load(response)
            actual = [status[k] for k in ("version", "build", "apk_version")]
            assert actual == expected, actual
            tag = "app-v" + expected[2]
            url = "https://github.com/GByyhbot/love-space/releases/download/" + tag + "/app-arm64-v8a-release.apk"
            assert status["apk_url_direct"] == url
            for path in ("/apk/download", "/apk/download?direct=1"):
                conn.request("GET", path)
                response = conn.getresponse()
                response.read()
                assert response.status == 302 and response.getheader("Location") == url
            print("PASS status and two redirects", actual)
        finally:
            conn.close()
            stop_instance(instance)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("old", type=Path)
    parser.add_argument("pinned", type=Path)
    parser.add_argument("overlay", type=Path)
    args = parser.parse_args()
    env = json.loads(args.overlay.read_text())["services"]["love-go"]["environment"]
    keys = ("LOVE_VERSION", "LOVE_BUILD", "LOVE_APK_VERSION")
    expected = [env[k] for k in keys]
    assert set(env) == set(keys) and expected[2] != "0.0.0"
    blank = dict.fromkeys(keys, "")
    verify(args.old, blank, ["dev", "local", "0.0.0"])
    verify(args.old, env, expected)
    verify(args.pinned, blank, expected)
    verify(args.pinned, env, expected)
    verify(args.old, blank, ["dev", "local", "0.0.0"])
