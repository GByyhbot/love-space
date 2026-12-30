"""Value helpers and data classes shared by the parity suite."""
from __future__ import annotations

import re
from dataclasses import dataclass, field
from typing import Any

# Request-time ids produced by the baseline server (uuid4().hex -> 32 lowercase hex chars).
SERVER_ID_RE = re.compile(r"^[0-9a-f]{32}$")


def is_server_id(value: Any) -> bool:
    return isinstance(value, str) and bool(SERVER_ID_RE.match(value))


def find_server_ids(value: Any, path: str = "") -> list[tuple[str, str]]:
    """Return ``[(jsonpath, id), ...]`` for every 32-hex id embedded in ``value``."""
    out: list[tuple[str, str]] = []
    if isinstance(value, dict):
        for key, item in value.items():
            out.extend(find_server_ids(item, f"{path}/{key}" if path else f"/{key}"))
    elif isinstance(value, list):
        for index, item in enumerate(value):
            out.extend(find_server_ids(item, f"{path}/{index}"))
    elif is_server_id(value):
        out.append((path or "/", value))
    return out


def median(values: list[float]) -> float:
    if not values:
        return 0.0
    ordered = sorted(values)
    mid = len(ordered) // 2
    if len(ordered) % 2:
        return float(ordered[mid])
    return (float(ordered[mid - 1]) + float(ordered[mid])) / 2.0


# JSON object keys whose numeric values are wall-clock timestamps (seconds).
TIMESTAMP_KEYS = frozenset({"created", "updated", "deleted", "published", "expires", "publish_at", "ts", "at", "last_backup_time", "started_at", "last_maintenance_at"})
# JSON object keys whose numeric values are durations / relative ages (not timestamps).
RELATIVE_KEYS = frozenset({"age", "age_hours", "days_since", "days_left", "days_until", "backup_age_hours", "age_ms", "uptime", "latency_ms", "duration"})


def collect_wall_clock_values(value: Any, out: list[float] | None = None, key: str | None = None, path: str = "") -> list[float]:
    """Collect numeric wall-clock values (unix seconds or milliseconds) from a parsed JSON body."""
    out = out if out is not None else []
    if isinstance(value, dict):
        for k, item in value.items():
            child_path = f"{path}/{k}"
            if k in RELATIVE_KEYS or child_path.endswith("/age_hours"):
                continue
            collect_wall_clock_values(item, out, k, child_path)
    elif isinstance(value, list):
        for index, item in enumerate(value):
            collect_wall_clock_values(item, out, key, f"{path}/{index}")
    elif isinstance(value, (int, float)) and not isinstance(value, bool):
        if key is not None and key in TIMESTAMP_KEYS:
            out.append(float(value))
    return out


def shift_timestamps(value: Any, shift: float) -> Any:
    """Add ``shift`` seconds to wall-clock fields (``created``/``updated``/...).

    Used to emulate the clock difference of one instance relative to the
    baseline (for example the candidate runs on the same host but its "now"
    is shifted by the detected skew).  Relative fields (``age_hours``...) are
    intentionally not touched.
    """
    if not shift:
        return value
    if isinstance(value, dict):
        result = {}
        for k, item in value.items():
            if k in TIMESTAMP_KEYS and isinstance(item, (int, float)) and not isinstance(item, bool):
                result[k] = round(float(item) + shift, 3)
            else:
                result[k] = shift_timestamps(item, shift)
        return result
    if isinstance(value, list):
        return [shift_timestamps(item, shift) for item in value]
    return value


def shift_timestamp_string(text: str, shift: float) -> str:
    """Shift ISO-like timestamps (``2026-12-27T12:00:00Z``) inside a free-form string."""
    if not shift or not isinstance(text, str):
        return text
    import datetime as dt

    def repl(match: re.Match[str]) -> str:
        raw = match.group(0)
        try:
            normalized = raw.replace("Z", "+00:00")
            parsed = dt.datetime.fromisoformat(normalized)
        except ValueError:
            return raw
        if parsed.tzinfo is None:
            shifted = parsed + dt.timedelta(seconds=shift)
            return shifted.isoformat(timespec="milliseconds" if "." in raw else "seconds")
        shifted = parsed + dt.timedelta(seconds=shift)
        return shifted.astimezone(dt.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")

    return re.sub(r"\d{4}-\d{2}-\d{2}T\d{2}:\d{2}:\d{2}(?:\.\d+)?(?:Z|[+-]\d{2}:\d{2})", repl, text)


# ---------------------------------------------------------------------------
# Scenario data classes
# ---------------------------------------------------------------------------

@dataclass
class RequestSpec:
    """One HTTP request of the parity matrix.

    ``json_body`` may contain placeholders such as ``{big_post}`` or
    ``{id:big_post}`` which are substituted with the ids learned from the
    server side under test.  They are *not* JSON-encoded until the request is
    sent so the substitution works on the structured value (ids stay plain
    strings, never quoted).
    """

    method: str
    path: str
    body: bytes | None = None
    headers: dict[str, str] = field(default_factory=dict)
    json_body: Any = None
    label: str = ""
    auth: str = "cookie"  # cookie | anon | cookie_header
    credentials: str | None = "a"  # user alias for cookie auth

    def __post_init__(self) -> None:
        if self.json_body is not None and self.body is None and "Content-Type" not in self.headers:
            self.headers = {"Content-Type": "application/json", **self.headers}


@dataclass
class CompareUnit:
    id: str
    request: RequestSpec
    label: str = ""
    baseline_only: bool = False
    candidate_only: bool = False


@dataclass
class AdaptiveUnit:
    """A request whose target is derived from an id returned by the server under test."""

    id: str
    label: str
    request: RequestSpec
    harvest: Any  # Callable[[Fixture, LiveSide, dict[str, str]], None]


@dataclass
class PauseUnit:
    """Wall-clock pause between two requests (exercises the relative-age logic)."""

    id: str
    ms: int


@dataclass
class Case:
    """A self-contained scenario executed in the same order against both servers."""

    id: str
    title: str
    description: str
    units: list[Any] = field(default_factory=list)
    group: str = "read"
    mask_paths: tuple[str, ...] = ()
    mask_patterns: tuple[tuple[str, str], ...] = ()
    whitelist: dict[str, str] = field(default_factory=dict)
    adaptive: bool = False


def json_request(method: str, path: str, body: Any = None, *, auth: str = "cookie", credentials: str | None = "a",
                 headers: dict[str, str] | None = None, label: str = "") -> RequestSpec:
    return RequestSpec(method=method, path=path, json_body=body, auth=auth, credentials=credentials,
                       headers=dict(headers or {}), label=label)


def raw_request(method: str, path: str, body: bytes | str | None = None, *, auth: str = "cookie",
                credentials: str | None = "a", headers: dict[str, str] | None = None, label: str = "") -> RequestSpec:
    if isinstance(body, str):
        body = body.encode("utf-8")
    return RequestSpec(method=method, path=path, body=body, auth=auth, credentials=credentials,
                       headers=dict(headers or {}), label=label)
