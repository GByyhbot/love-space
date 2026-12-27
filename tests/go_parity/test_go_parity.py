"""pytest entry points for the Go read-service parity suite.

Run from the repository root::

    python -m pytest -q tests/go_parity

The fast unit tests run anywhere; the integration tests start the real Python
baseline on loopback (they are skipped when the project's runtime
dependencies are not installed, as in a stripped CI container).
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
from pathlib import Path

import pytest

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))


def _fx(status: int = 200, headers: dict | None = None, body=None, method: str = "GET"):
    from tests.go_parity.comparator import Fixture

    if not isinstance(body, (bytes, bytearray)):
        body = json.dumps(body, ensure_ascii=False).encode("utf-8")
    base = {"content-type": "application/json; charset=utf-8", "cache-control": "no-store"}
    if headers:
        base.update({k.lower(): v for k, v in headers.items()})
    return Fixture(method=method, path="/api/x", status=status, headers=base, body=bytes(body))


# ---------------------------------------------------------------------------
# Comparator behaviour (pure unit tests, no server needed)
# ---------------------------------------------------------------------------

def test_comparator_flags_status_and_shape_differences():
    from tests.go_parity.comparator import compare_exchanges

    b = _fx(body={"a": 1, "b": [1, 2], "c": "x", "d": None})
    assert compare_exchanges(b, _fx(body={"a": 1, "b": [1, 2], "c": "x", "d": None})).ok
    assert not compare_exchanges(b, _fx(status=500, body={"a": 1, "b": [1, 2], "c": "x", "d": None})).ok
    assert not compare_exchanges(b, _fx(body={"a": 1, "b": [1, 2], "c": "x"})).ok  # missing key
    assert not compare_exchanges(b, _fx(body={"a": 1, "b": [1, 2], "c": "x", "d": None, "e": 1})).ok  # extra
    assert not compare_exchanges(b, _fx(body={"a": "1", "b": [1, 2], "c": "x", "d": None})).ok  # int vs str
    assert not compare_exchanges(b, _fx(body={"a": 1.0, "b": [1, 2], "c": "x", "d": None})).ok  # int vs float
    assert not compare_exchanges(b, _fx(body={"a": True, "b": [1, 2], "c": "x", "d": None})).ok  # bool vs int
    assert not compare_exchanges(b, _fx(body={"a": 1, "b": [2, 1], "c": "x", "d": None})).ok  # order
    assert not compare_exchanges(b, _fx(body={"a": 1, "b": [1], "c": "x", "d": None})).ok  # length
    assert not compare_exchanges(b, _fx(body={"a": 1, "b": [1, 2], "c": "x", "d": ""})).ok  # null vs ""


def test_comparator_headers_and_whitelist():
    from tests.go_parity.comparator import compare_exchanges

    b = _fx(body={"created": 1.0})
    c = _fx(headers={"cache-control": "max-age=60"}, body={"created": 1.0})
    comp = compare_exchanges(b, c)
    assert not comp.ok and any(d.kind == "header" for d in comp.diffs)

    c2 = _fx(headers={"content-type": "text/html"}, body={"created": 1.0})
    assert not compare_exchanges(b, c2).ok

    c3 = _fx(body={"created": 2.0})
    whitelisted = compare_exchanges(b, c3, whitelist={"/created": "dynamic timestamp"})
    assert whitelisted.ok and len(whitelisted.whitelisted) == 1

    ignored = compare_exchanges(b, _fx(headers={"server": "go"}, body={"created": 1.0}))
    assert ignored.ok


def test_comparator_non_json_body_and_content_type():
    from tests.go_parity.comparator import compare_exchanges

    html_b = _fx(headers={"content-type": "text/html"}, body=b"<html>hi</html>")
    html_c = _fx(headers={"content-type": "text/html"}, body=b"<html>hi</html>")
    assert compare_exchanges(html_b, html_c).ok
    assert not compare_exchanges(html_b, _fx(headers={"content-type": "text/html"}, body=b"<html>bye</html>")).ok


def test_comparator_mask_paths_and_patterns():
    from tests.go_parity.comparator import compare_exchanges

    b = _fx(body={"updated": 100.0, "detail": "token 1234"})
    c = _fx(body={"updated": 999.0, "detail": "token 5678"})
    comp = compare_exchanges(
        b, c,
        mask_paths=("/updated",),
        mask_patterns=((r"token \d+", "token <N>"),),
    )
    assert comp.ok, comp.diffs


def test_value_helpers():
    from tests.go_parity.common import find_server_ids, is_server_id, shift_timestamps

    payload = {"id": "a" * 32, "user": {"id": "dadffd0f164d49a68f8c576f7b3f01df"}, "nested": [{"id": "b" * 32}]}
    ids = find_server_ids(payload)
    assert ("/id", "a" * 32) in ids
    assert any(path.endswith("/nested/0/id") for path, _ in ids)
    assert is_server_id("a" * 32) and not is_server_id("dadffd0f-164d-49a6-8f8c-576f7b3f01df")
    shifted = shift_timestamps({"created": 1000.0, "other": 5.0, "nested": {"updated": 20.5}}, 60.0)
    assert shifted["created"] == 1060.0 and shifted["other"] == 5.0 and shifted["nested"]["updated"] == 80.5


def test_self_test_mutants_all_caught():
    from tests.go_parity.mutants import run_mutants

    results = run_mutants()
    missed = [r for r in results if not r["caught"]]
    assert not missed, missed
    assert len(results) >= 20


# ---------------------------------------------------------------------------
# Fixture / snapshot tests (no server process needed)
# ---------------------------------------------------------------------------

def test_prepare_data_uses_sqlite_backup_and_skips_side_files(tmp_path):
    import sqlite3

    from tests.go_parity.fixture import digest_data_dir, prepare_data

    source = tmp_path / "source"
    source.mkdir()
    db_path = source / "love.db"
    conn = sqlite3.connect(str(db_path))
    conn.execute("PRAGMA journal_mode=WAL")
    conn.execute("CREATE TABLE t (id INTEGER PRIMARY KEY, v TEXT)")
    conn.execute("INSERT INTO t (v) VALUES ('wal-row')")
    conn.commit()
    (source / "secret.key").write_bytes(b"k" * 44)
    (source / "media").mkdir()
    (source / "media" / "x.bin").write_bytes(b"data")
    try:
        snapshot = prepare_data(source, tmp_path / "snap")
    finally:
        conn.close()
    assert snapshot.sqlite_files == ["love.db"]
    assert sorted(snapshot.files) == ["love.db", "secret.key"]
    snap_db = tmp_path / "snap" / "love.db"
    assert snap_db.is_file()
    assert not (tmp_path / "snap" / "love.db-wal").exists()
    c = sqlite3.connect(str(snap_db))
    try:
        assert c.execute("PRAGMA integrity_check").fetchone()[0] == "ok"
        assert c.execute("SELECT v FROM t").fetchall() == [("wal-row",)]
        assert c.execute("PRAGMA journal_mode").fetchone()[0].lower() == "delete"
    finally:
        c.close()
    d1 = digest_data_dir(tmp_path / "snap")
    (tmp_path / "snap" / "secret.key").write_bytes(b"x" * 44)
    d2 = digest_data_dir(tmp_path / "snap")
    assert d1.files != d2.files
    assert len(d2) == 2


def test_prepare_data_rejects_empty_source(tmp_path):
    from tests.go_parity.fixture import PrepareError, prepare_data

    source = tmp_path / "source"
    source.mkdir()
    with pytest.raises(PrepareError):
        prepare_data(source, tmp_path / "snap")


def test_parse_listen_port_formats():
    from tests.go_parity.runner import parse_listen_port

    assert parse_listen_port("listen=127.0.0.1:5555") == 5555
    assert parse_listen_port("LISTEN_ADDR=127.0.0.1:4321") == 4321
    assert parse_listen_port("listening on 127.0.0.1:8080") == 8080
    assert parse_listen_port('{"listen":"127.0.0.1:6001"}') == 6001
    assert parse_listen_port('{"address": "127.0.0.1:7001"}') == 7001
    assert parse_listen_port("127.0.0.1:9000") == 9000
    assert parse_listen_port("http server started") == 0
    assert parse_listen_port("example.com:80") == 0


def test_scenario_catalog_unique_and_complete():
    from tests.go_parity.common import PauseUnit
    from tests.go_parity.scenarios import scenario_cases

    cases = scenario_cases()
    ids = [case.id for case in cases]
    assert len(ids) == len(set(ids))
    units = [u.id for c in cases for u in c.units if not isinstance(u, PauseUnit)]
    assert len(units) == len(set(units))
    paths = {u.request.path.split("?")[0] for c in cases for u in c.units if not isinstance(u, PauseUnit)}
    for prefix in ("/api/me", "/api/records", "/api/photos", "/api/notices"):
        assert any(p.startswith(prefix) for p in paths), prefix


def test_substitute_placeholders():
    from tests.go_parity.runner import substitute

    ctx = {"big_post": "abc123"}
    assert substitute("{big_post}", ctx) == "abc123"
    assert substitute("{id:big_post}", ctx) == "abc123"
    assert substitute("/api/records/{big_post}", ctx) == "/api/records/abc123"
    assert substitute({"album": "{big_post}"}, ctx) == {"album": "abc123"}
    assert substitute("{missing}", ctx) == "{missing}"


def test_http_client_target_encoding():
    from tests.go_parity.http_client import encode_target

    assert encode_target("/api/records?q=阶段一") == "/api/records?q=%E9%98%B6%E6%AE%B5%E4%B8%80"
    assert encode_target("/api/me?ignored=1") == "/api/me?ignored=1"


def test_http_client_against_stdlib_server():
    import http.server
    import threading

    from tests.go_parity.http_client import Session

    class Handler(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *args):  # silence
            pass

        def do_GET(self):  # noqa: N802
            if self.path == "/api/me":
                body = b'{"ok":true}'
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(body)))
                self.send_header("Set-Cookie", "love_session=abc; Path=/; HttpOnly")
                self.end_headers()
                self.wfile.write(body)
                return
            if self.path == "/chunked":
                self.send_response(200)
                self.send_header("Content-Type", "text/plain")
                self.send_header("Transfer-Encoding", "chunked")
                self.end_headers()
                for part in (b"hello ", b"world"):
                    self.wfile.write(f"{len(part):x}\r\n".encode() + part + b"\r\n")
                self.wfile.write(b"0\r\n\r\n")
                return
            body = b'{"detail":"Not Found"}'
            self.send_response(404)
            self.send_header("Content-Type", "application/json")
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)

    server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    port = server.server_address[1]
    thread = threading.Thread(target=server.serve_forever, daemon=True)
    thread.start()
    try:
        session = Session(f"http://127.0.0.1:{port}")
        r = session.get("/api/me")
        assert r.status == 200 and r.json() == {"ok": True}
        assert session.cookie_dict().get("love_session") == "abc"
        r2 = session.get("/chunked")
        assert r2.status == 200 and r2.body == b"hello world"
        r3 = session.get("/nope")
        assert r3.status == 404 and r3.json()["detail"] == "Not Found"
    finally:
        server.shutdown()
        server.server_close()


# ---------------------------------------------------------------------------
# Integration: real baseline (seeded, snapshot, assertions, read-only)
# ---------------------------------------------------------------------------

def _run_cli(*args: str, timeout: int = 900) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        [sys.executable, str(REPO_ROOT / "tests" / "go_parity" / "run.py"), *args],
        cwd=str(REPO_ROOT),
        env={**os.environ, "RUN_WORKER": "false"},
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def test_baseline_cli_end_to_end(tmp_path):
    """Full ``--baseline`` run against the real Python app (needs project deps)."""
    pytest.importorskip("fastapi")
    pytest.importorskip("uvicorn")
    out = tmp_path / "report.json"
    proc = _run_cli("--baseline", "--json-out", str(out))
    assert proc.returncode == 0, proc.stdout[-3000:] + "\n" + proc.stderr[-3000:]
    report = json.loads(out.read_text(encoding="utf-8"))
    assert report["ok"] is True
    names = [a["name"] for a in report["assertions"]]
    assert "/api/me a 200" in names and "/api/photos paged shape" in names and "/api/notices ordered created desc" in names
    assert report["checks"]["baseline_readonly_changes"] == []
    assert "love.db" in report["checks"]["snapshot_files"] and "period.db" in report["checks"]["snapshot_files"]
    assert "secret.key" in report["checks"]["snapshot_files"]
    assert not Path(report["checks"]["work_dir"]).exists()


def test_baseline_cli_benchmark_flag_smoke(tmp_path):
    """``--benchmark`` with tiny sample counts still reports every column."""
    pytest.importorskip("fastapi")
    out = tmp_path / "report.json"
    proc = _run_cli("--baseline", "--benchmark", "--samples", "3", "--concurrency", "2", "--warmup", "1",
                    "--json-out", str(out))
    assert proc.returncode == 0, proc.stdout[-3000:] + "\n" + proc.stderr[-3000:]
    report = json.loads(out.read_text(encoding="utf-8"))
    assert len(report["benchmarks"]) == 6
    row = report["benchmarks"][0]
    for key in ("label", "samples", "errors", "p50_ms", "p95_ms", "error_rate", "response_bytes"):
        assert key in row
    assert row["samples"] == 3 and row["errors"] == 0
    assert all(b["errors"] == 0 for b in report["benchmarks"])


def test_candidate_cli_no_mismatch_when_candidate_is_baseline(tmp_path):
    """Sanity: a candidate that is itself the Python baseline must diff nothing.

    This proves transport noise (server/date headers, trailing slashes, JSON
    key order) is normalised away before the real Go binary is evaluated.
    """
    pytest.importorskip("fastapi")
    repo_arg = str(REPO_ROOT)
    # A tiny standalone launcher that speaks the same stdout contract a Go
    # candidate must speak (one line: listen=127.0.0.1:<port>) and /healthz,
    # then serves the Python app itself.  It proves the comparison harness
    # reports zero differences for identical semantics.
    launcher_py = tmp_path / "fake_candidate.py"
    launcher_py.write_text(
        "import asyncio, os, socket, sys\n"
        f"repo = {repo_arg!r}\n"
        "sys.path.insert(0, repo)\n"
        "addr = os.environ.get('LISTEN_ADDR', '127.0.0.1:0')\n"
        "port = int(addr.rsplit(':', 1)[-1])\n"
        "if port == 0:\n"
        "    s = socket.socket(); s.bind(('127.0.0.1', 0)); port = s.getsockname()[1]; s.close()\n"
        "print(f'listen=127.0.0.1:{port}', flush=True)\n"
        "os.environ['RUN_WORKER'] = 'false'\n"
        "from app.main import app\n"
        "@app.get('/healthz')\n"
        "def healthz():\n"
        "    return {'ok': True}\n"
        "import uvicorn\n"
        "uvicorn.run(app, host='127.0.0.1', port=port, proxy_headers=False, log_level='warning')\n",
        encoding="utf-8",
    )
    if os.name == "nt":
        launcher = tmp_path / "fake_candidate.cmd"
        launcher.write_text(
            f"@echo off\r\n\"{sys.executable}\" \"{launcher_py}\"\r\n", encoding="ascii"
        )
        env_extra = {}
    else:
        launcher = launcher_py
        launcher.chmod(0o755)
        env_extra = {}
    out = tmp_path / "report.json"
    proc = subprocess.run(
        [sys.executable, str(REPO_ROOT / "tests" / "go_parity" / "run.py"),
         "--candidate", str(launcher), "--json-out", str(out), "--ready-timeout", "60"],
        cwd=str(REPO_ROOT),
        env={**os.environ, "RUN_WORKER": "false", **env_extra},
        capture_output=True,
        text=True,
        timeout=900,
    )
    assert proc.returncode == 0, proc.stdout[-5000:] + "\n" + proc.stderr[-5000:]
    report = json.loads(out.read_text(encoding="utf-8"))
    failed = [c["label"] for c in report["comparisons"] if not c["ok"]]
    assert report["ok"] is True, failed[:10]
    assert len(report["comparisons"]) == 157
    assert report["checks"]["candidate_readonly_changes"] == []
