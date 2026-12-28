"""Process management, live HTTP driver, parity runner and benchmarks.

Only the Python standard library is used here so the suite can drive any Go
binary without sharing a package ecosystem with it.
"""
from __future__ import annotations

import json
import os
import subprocess
import sys
import threading
import time
from collections import deque
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Iterable

from .comparator import (
    DEFAULT_MASK_PATHS,
    DEFAULT_MASK_PATTERNS,
    DEFAULT_WHITELIST,
    Comparison,
    Fixture,
    compare_exchanges,
)
from .http_client import HttpError, Session, TransportError
from .scenarios import AdaptiveUnit, CompareUnit, PauseUnit

DELAY_MS = 1200
READY_TIMEOUT = 90.0

PYTHON_ENV_DEFAULTS = {
    "RUN_WORKER": "false",
    "WATCH_SERVER_HPP": "0",
    "NTFY_ENABLED": "0",
    "SETUP_TOKEN": "",
    "PUBLIC_URL": "",
    "TRUSTED_PROXY_IPS": "",
    "PROXY_AUTH_RULES": "",
    "PYTHONUNBUFFERED": "1",
    "PYTHONDONTWRITEBYTECODE": "1",
}


class InstanceError(RuntimeError):
    """A server process could not start / stop / answer."""


class RunError(RuntimeError):
    """A request or scenario step could not be executed."""


def free_port() -> int:
    import socket

    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as sock:
        sock.bind(("127.0.0.1", 0))
        return int(sock.getsockname()[1])


@dataclass
class Instance:
    kind: str  # "python" | "go"
    proc: subprocess.Popen[bytes]
    port: int
    base_url: str
    data_dir: Path
    log_path: Path
    extra_env: dict[str, str] = field(default_factory=dict)
    _log_handle: Any = None

    def log_tail(self, limit: int = 4000) -> str:
        try:
            return self.log_path.read_text(encoding="utf-8", errors="replace")[-limit:]
        except OSError:
            return ""

    def alive(self) -> bool:
        return self.proc.poll() is None


def _wait_ready(instance: Instance, kind: str, timeout: float) -> None:
    """Poll the documented readiness endpoint until it answers 200."""
    deadline = time.monotonic() + timeout
    last_error = ""
    session = Session(instance.base_url, timeout=2.0)
    while time.monotonic() < deadline:
        if not instance.alive():
            raise InstanceError(
                f"{kind} process exited with {instance.proc.returncode} before becoming ready; "
                f"log tail:\n{instance.log_tail(3000)}"
            )
        try:
            if kind == "go":
                response = session.get("/healthz")
                if response.status == 200:
                    try:
                        if response.json() == {"ok": True}:
                            return
                    except Exception:  # noqa: BLE001
                        pass
                last_error = f"HTTP {response.status} {response.body[:120]!r}"
            else:
                response = session.get("/health")
                if response.status == 200 and _json_has_status_ok(response):
                    return
                last_error = f"HTTP {response.status} {response.body[:120]!r}"
        except HttpError as exc:
            last_error = f"{exc.__class__.__name__}: {exc}"
        time.sleep(0.15)
    raise InstanceError(
        f"{kind} did not become ready within {timeout:.0f}s ({last_error}); "
        f"log tail:\n{instance.log_tail(3000)}"
    )


def _json_has_status_ok(response: Any) -> bool:
    try:
        return response.json().get("status") == "ok"
    except Exception:  # noqa: BLE001
        return False


def _env_for(kind: str, data_dir: Path, extra_env: dict[str, str] | None = None) -> dict[str, str]:
    env = os.environ.copy()
    for name in ("DATA_DIR", "LISTEN_ADDR", "LOVE_VERSION", "LOVE_BUILD", "LOVE_APK_VERSION", "NTFY_ENABLED"):
        env.pop(name, None)
    if kind == "python":
        env.update(PYTHON_ENV_DEFAULTS)
    else:
        env["RUN_WORKER"] = "false"
    env["DATA_DIR"] = str(data_dir)
    if extra_env:
        env.update(extra_env)
    return env


def start_python_instance(
    repo_root: str | Path,
    data_dir: str | Path,
    port: int,
    *,
    extra_env: dict[str, str] | None = None,
    python_executable: str | None = None,
    timeout: float = READY_TIMEOUT,
) -> Instance:
    repo = Path(repo_root).resolve()
    data = Path(data_dir)
    logs = data.parent / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    log_path = logs / f"python-{port}-{int(time.time() * 1000)}.log"
    log_handle = log_path.open("wb")
    env = _env_for("python", data, extra_env)
    cmd = [
        python_executable or sys.executable,
        "-m",
        "uvicorn",
        "app.main:app",
        "--host",
        "127.0.0.1",
        "--port",
        str(port),
        "--no-proxy-headers",
    ]
    proc = subprocess.Popen(
        cmd,
        cwd=str(repo),
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=log_handle,
        stderr=subprocess.STDOUT,
    )
    instance = Instance(
        kind="python", proc=proc, port=port, base_url=f"http://127.0.0.1:{port}",
        data_dir=data, log_path=log_path, extra_env=extra_env or {}, _log_handle=log_handle,
    )
    try:
        _wait_ready(instance, "python", timeout)
    except Exception:
        stop_instance(instance)
        raise
    return instance


def start_go_instance(
    go_binary: str | Path,
    data_dir: str | Path,
    *,
    extra_env: dict[str, str] | None = None,
    timeout: float = READY_TIMEOUT,
) -> Instance:
    binary = Path(go_binary).resolve()
    if not binary.is_file():
        raise InstanceError(f"Go binary not found: {binary}")
    data = Path(data_dir)
    logs = data.parent / "logs"
    logs.mkdir(parents=True, exist_ok=True)
    log_path = logs / f"go-{int(time.time() * 1000)}.log"
    log_handle = log_path.open("wb")
    env = _env_for("go", data, extra_env)
    env["LISTEN_ADDR"] = "127.0.0.1:0"
    cmd = [sys.executable, str(binary)] if binary.suffix.lower() == ".py" else [str(binary)]
    proc = subprocess.Popen(
        cmd,
        cwd=str(binary.parent),
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=log_handle,
    )
    assert proc.stdout is not None
    port: list[int] = []

    def read_stdout() -> None:
        buf = b""
        while True:
            chunk = proc.stdout.read(1)  # type: ignore[union-attr]
            if not chunk:
                break
            buf += chunk
            while b"\n" in buf:
                raw, buf = buf.split(b"\n", 1)
                text = raw.decode("utf-8", errors="replace").rstrip("\r")
                if not text:
                    continue
                try:
                    log_handle.write(text.encode("utf-8") + b"\n")
                    log_handle.flush()
                except Exception:  # noqa: BLE001
                    pass
                if not port:
                    found = parse_listen_port(text)
                    if found:
                        port.append(found)

    reader = threading.Thread(target=read_stdout, daemon=True)
    reader.start()
    deadline = time.monotonic() + timeout
    while not port and time.monotonic() < deadline:
        if proc.poll() is not None:
            raise InstanceError(
                f"go process exited with {proc.returncode} before reporting a listen address; "
                f"log tail:\n{_read_tail(log_path)}"
            )
        time.sleep(0.05)
    if not port:
        kill_tree(instance=None, proc=proc)
        raise InstanceError(
            f"go process did not report its listen address on stdout within {timeout:.0f}s; "
            f"log tail:\n{_read_tail(log_path)}"
        )
    instance = Instance(
        kind="go", proc=proc, port=port[0], base_url=f"http://127.0.0.1:{port[0]}",
        data_dir=data, log_path=log_path, extra_env=extra_env or {}, _log_handle=log_handle,
    )
    try:
        _wait_ready(instance, "go", max(1.0, deadline - time.monotonic()))
    except Exception:
        stop_instance(instance)
        raise
    return instance


def parse_listen_port(line: str) -> int:
    """Extract the bound port from one candidate stdout line.

    Accepted shapes (any line printed while starting)::

        listen=127.0.0.1:5555   LISTEN_ADDR=127.0.0.1:5555   listening on 127.0.0.1:5555
        {"listen":"127.0.0.1:5555"}   {"address":"127.0.0.1:5555"}
        127.0.0.1:5555
    """
    text = line.strip()
    if not text:
        return 0
    candidates = [text]
    try:
        parsed = json.loads(text)
    except Exception:  # noqa: BLE001
        parsed = None
    if isinstance(parsed, dict):
        for key in ("listen", "addr", "address", "LISTEN_ADDR", "listen_addr", "listen_addr"):
            if key in parsed:
                candidates.append(str(parsed[key]))
    elif isinstance(parsed, str):
        candidates.append(parsed)
    for candidate in candidates:
        cleaned = candidate.replace("=", " ").replace('"', " ").replace(",", " ")
        for token in cleaned.split():
            if ":" not in token:
                continue
            host, _, port_text = token.rpartition(":")
            port_text = port_text.strip(";}")
            if not port_text.isdigit():
                continue
            if not host or host.strip("[]") in ("127.0.0.1", "localhost", "::1", "0.0.0.0", ""):
                value = int(port_text)
                if 1 <= value <= 65535:
                    return value
    return 0


def _read_tail(path: Path, limit: int = 4000) -> str:
    try:
        return path.read_text(encoding="utf-8", errors="replace")[-limit:]
    except OSError:
        return ""


def kill_tree(instance: Instance | None, proc: subprocess.Popen[bytes] | None = None) -> None:
    target = proc or (instance.proc if instance else None)
    if target is None:
        return
    if os.name == "nt":
        if target.poll() is None:
            subprocess.run(["taskkill", "/PID", str(target.pid), "/T", "/F"], capture_output=True)
    else:
        if target.poll() is None:
            try:
                target.kill()
            except Exception:  # noqa: BLE001
                pass
    try:
        target.wait(timeout=5)
    except Exception:  # noqa: BLE001
        pass


def stop_instance(instance: Instance | None, timeout: float = 12.0) -> None:
    """Gracefully terminate the process; fall back to a tree kill."""
    if instance is None:
        return
    proc = instance.proc
    if proc.poll() is None:
        try:
            proc.terminate()
        except Exception:  # noqa: BLE001
            pass
        try:
            proc.wait(timeout=timeout)
        except subprocess.TimeoutExpired:
            kill_tree(instance)
    if proc.poll() is None:
        kill_tree(instance)
    if instance._log_handle is not None:
        try:
            instance._log_handle.close()
        except Exception:  # noqa: BLE001
            pass
        instance._log_handle = None


# ---------------------------------------------------------------------------
# Live driver
# ---------------------------------------------------------------------------

@dataclass
class Exchange:
    status: int
    headers: dict[str, str]
    body: bytes

    def as_fixture(self, method: str, path: str) -> Fixture:
        return Fixture(method=method, path=path, status=self.status, headers={k.lower(): v for k, v in self.headers.items()}, body=self.body)


class LiveSide:
    """Drives one running server instance with per-user cookie jars."""

    def __init__(self, name: str, instance: Instance, sessions: dict[str, dict[str, str]]):
        self.name = name
        self.instance = instance
        self.sessions = sessions
        self.fixed_sessions: dict[str, Session] = {}

    def session(self, alias: str) -> Session:
        if alias not in self.fixed_sessions:
            jar = self.sessions.get(alias)
            cookies: dict[str, str] = {}
            if isinstance(jar, dict):
                if "love_session" in jar:
                    cookies["love_session"] = jar["love_session"]
                elif "token" in jar:
                    cookies["love_session"] = jar["token"]
            self.fixed_sessions[alias] = Session(self.instance.base_url, timeout=60.0, cookies=cookies)
        return self.fixed_sessions[alias]

    def fresh_session(self) -> Session:
        return Session(self.instance.base_url, timeout=60.0)

    def close(self) -> None:
        for session in self.fixed_sessions.values():
            session.close()
        self.fixed_sessions.clear()


def substitute(value: Any, ctx: dict[str, str]) -> Any:
    """Replace ``{alias}`` / ``{id:alias}`` placeholders with learned ids."""
    if isinstance(value, dict):
        return {key: substitute(item, ctx) for key, item in value.items()}
    if isinstance(value, list):
        return [substitute(item, ctx) for item in value]
    if isinstance(value, str):
        if "{" in value and "}" in value:
            try:
                if value.count("{") == 1 and value.startswith("{") and value.endswith("}"):
                    key = value[1:-1]
                    if key.startswith("id:"):
                        key = key[3:]
                    if key in ctx:
                        return ctx[key]
                return value.format(**ctx)
            except (KeyError, IndexError, ValueError):
                return value
        return value
    return value


def send_request(
    side: LiveSide,
    spec: Any,
    *,
    alias_ctx: dict[str, str] | None = None,
    timeout: float = 60.0,
    record_cookies: bool = False,
) -> Fixture:
    ctx = alias_ctx or {}
    path = substitute(spec.path, ctx)
    headers = {key: substitute(value, ctx) for key, value in (spec.headers or {}).items()}
    body: bytes | None
    if spec.json_body is not None:
        body = json.dumps(substitute(spec.json_body, ctx), ensure_ascii=False, separators=(",", ":")).encode("utf-8")
        if not any(key.lower() == "content-type" for key in headers):
            headers["Content-Type"] = "application/json"
    elif spec.body is not None:
        body = substitute(spec.body, ctx) if isinstance(spec.body, str) else spec.body
        if isinstance(body, str):
            body = body.encode("utf-8")
    else:
        body = None
    is_write = spec.method.upper() in ("POST", "PUT", "PATCH", "DELETE")
    if is_write and path != "/api/proxy" and spec.auth != "skipped":
        if not any(key.lower() == "x-love-space" for key in headers):
            headers["X-Love-Space"] = "1"
    if spec.auth == "cookie" and spec.credentials:
        session = side.session(spec.credentials)
    else:
        session = side.fresh_session()
    try:
        response = session.request(
            spec.method, path, headers=headers, body=body, timeout=timeout,
            record_cookies=record_cookies,
        )
    except (HttpError, TransportError) as exc:
        raise RunError(f"[{side.name}] {spec.method} {path}: {exc}") from exc
    return Fixture(
        method=spec.method.upper(),
        path=path,
        status=response.status,
        headers=response.headers_dict(),
        body=response.body,
    )


def unit_label(unit: Any) -> str:
    return getattr(unit, "label", "") or getattr(unit, "id", "")


def execute_cases(
    side: LiveSide,
    cases: Iterable[Any],
    *,
    skew: float = 0.0,
    pause_scale: float = 1.0,
    echo_ids: bool = False,
) -> dict[str, Any]:
    """Execute all cases on one server; returns per-case fixtures keyed by unit id."""
    results: dict[str, Any] = {}
    for case in cases:
        ctx: dict[str, str] = {}
        fixtures: dict[str, Fixture] = {}
        order: list[str] = []
        for unit in case.units:
            if isinstance(unit, PauseUnit):
                time.sleep(unit.ms / 1000.0 / max(1.0, pause_scale))
                continue
            if isinstance(unit, CompareUnit):
                fixture = send_request(side, unit.request, alias_ctx=ctx)
            elif isinstance(unit, AdaptiveUnit):
                fixture = send_request(side, unit.request, alias_ctx=ctx)
                unit.harvest(fixture, side, ctx)
            else:
                raise RunError(f"unknown unit {type(unit).__name__}")
            fixtures[unit.id] = fixture
            order.append(unit.id)
        results[case.id] = {"fixtures": fixtures, "order": order}
    return results


def run_one(
    baseline: LiveSide,
    candidate: LiveSide,
    cases: Iterable[Any],
    *,
    max_diffs: int = 12,
) -> tuple[list[Comparison], dict[str, Any]]:
    baseline_results = execute_cases(baseline, cases)
    candidate_results = execute_cases(candidate, cases)
    comparisons: list[Comparison] = []
    for case in cases:
        base_fixtures = baseline_results[case.id]["fixtures"]
        cand_fixtures = candidate_results[case.id]["fixtures"]
        for unit in case.units:
            if isinstance(unit, PauseUnit):
                continue
            b = base_fixtures[unit.id]
            c = cand_fixtures[unit.id]
            compare_kwargs = {
                "mask_paths": DEFAULT_MASK_PATHS + case.mask_paths,
                "mask_patterns": DEFAULT_MASK_PATTERNS + case.mask_patterns,
                "whitelist": {**DEFAULT_WHITELIST, **case.whitelist},
            }
            comp = compare_exchanges(b, c, label=f"{case.id} :: {unit_label(unit)}", **compare_kwargs)
            comparisons.append(comp)
    return comparisons, {"baseline": baseline_results, "candidate": candidate_results}


# ---------------------------------------------------------------------------
# Benchmark
# ---------------------------------------------------------------------------

@dataclass
class BenchmarkResult:
    label: str
    samples: int
    errors: int
    p50_ms: float
    p95_ms: float
    mean_ms: float
    error_rate: float
    response_bytes: float
    responses_ok: int = 0

    def as_dict(self) -> dict[str, Any]:
        return {
            "label": self.label,
            "samples": self.samples,
            "errors": self.errors,
            "p50_ms": round(self.p50_ms, 3),
            "p95_ms": round(self.p95_ms, 3),
            "mean_ms": round(self.mean_ms, 3),
            "error_rate": round(self.error_rate, 6),
            "response_bytes": round(self.response_bytes, 1),
            "responses_ok": self.responses_ok,
        }


def percentile(sorted_values: list[float], pct: float) -> float:
    if not sorted_values:
        return 0.0
    if len(sorted_values) == 1:
        return float(sorted_values[0])
    index = (len(sorted_values) - 1) * (pct / 100.0)
    lower = int(index)
    upper = min(lower + 1, len(sorted_values) - 1)
    fraction = index - lower
    return float(sorted_values[lower] + (sorted_values[upper] - sorted_values[lower]) * fraction)


def run_benchmark(
    side: LiveSide,
    requests: list[tuple[str, Any]],
    *,
    samples: int,
    concurrency: int,
    warmup: int,
    timeout: float = 60.0,
    ok_status: tuple[int, ...] = (200,),
) -> list[BenchmarkResult]:
    """Measure latency / error rate / response bytes for a list of (label, request spec)."""
    results: list[BenchmarkResult] = []
    for label, spec in requests:
        for _ in range(max(0, warmup)):
            try:
                send_request(side, spec, timeout=timeout)
            except RunError:
                pass
        latencies: list[float] = []
        errors = 0
        bytes_total = 0
        ok_count = 0
        lock = threading.Lock()
        queue: deque[int] = deque(range(samples))

        def worker() -> None:
            nonlocal errors, bytes_total, ok_count
            while True:
                with lock:
                    if not queue:
                        return
                    queue.popleft()
                start = time.perf_counter()
                try:
                    fixture = send_request(side, spec, timeout=timeout)
                    elapsed = (time.perf_counter() - start) * 1000.0
                    count_bytes = len(fixture.body)
                except RunError:
                    elapsed = (time.perf_counter() - start) * 1000.0
                    with lock:
                        errors += 1
                    continue
                with lock:
                    latencies.append(elapsed)
                    bytes_total += count_bytes
                    if fixture.status in ok_status:
                        ok_count += 1
                    else:
                        errors += 1

        threads = [threading.Thread(target=worker, daemon=True) for _ in range(max(1, concurrency))]
        for thread in threads:
            thread.start()
        for thread in threads:
            thread.join()
        ordered = sorted(latencies)
        done = ok_count + errors
        results.append(
            BenchmarkResult(
                label=label,
                samples=samples,
                errors=errors,
                p50_ms=percentile(ordered, 50.0),
                p95_ms=percentile(ordered, 95.0),
                mean_ms=(sum(ordered) / len(ordered)) if ordered else 0.0,
                error_rate=(errors / done) if done else 1.0,
                response_bytes=(bytes_total / ok_count) if ok_count else 0.0,
                responses_ok=ok_count,
            )
        )
    return results


def baseline_cookie_sessions(sessions: Any) -> dict[str, dict[str, str]]:
    return sessions if isinstance(sessions, dict) else {}


def read_ready_request(*_args: Any, **_kwargs: Any) -> Any:
    raise NotImplementedError
