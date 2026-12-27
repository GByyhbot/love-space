"""Response comparison engine for the black-box parity suite.

Compares two observed HTTP exchanges (baseline vs candidate) and reports every
difference as a list of :class:`Diff`.  Only values that are documented as
dynamic (time-like fields) are normalised; everything else must match exactly,
including JSON value types (``1`` vs ``1.0`` vs ``True``), ordering and
field presence.
"""
from __future__ import annotations

import json
import re
from dataclasses import dataclass
from typing import Any, Iterable

# Header names normalised before comparison (transport details).
DEFAULT_IGNORED_HEADERS: frozenset[str] = frozenset(
    {
        "date",
        "server",
        "connection",
        "keep-alive",
        "transfer-encoding",
        "content-length",
        "content-encoding",
        "x-process-time",
        "x-request-id",
        "via",
        "etag",
        "last-modified",
        "expires",
        "age",
    }
)

# Headers that are compared.  ``content-type`` compares the media type only.
MEANINGFUL_HEADERS: tuple[str, ...] = (
    "cache-control",
    "content-type",
    "pragma",
    "expires",
    "vary",
    "www-authenticate",
    "retry-after",
    "x-content-type-options",
    "x-frame-options",
    "referrer-policy",
    "content-security-policy",
    "strict-transport-security",
    "set-cookie",
    "allow",
    "x-accel-buffering",
    "location",
)

# JSON paths (suffix match) that legitimately change between two servers or
# between two requests.  Keys are compared as ``/segment/segment`` without
# array indices.  This is intentionally narrow: one entry per dynamic field.
DEFAULT_MASK_PATHS: tuple[str, ...] = ()

# Patterns applied to free-form string values that legitimately embed the
# wall clock or opaque data.
DEFAULT_MASK_PATTERNS: tuple[tuple[str, str], ...] = ()

# Whitelist of dynamic fields (documented in docs/go-contracts.md): a JSON
# path suffix whose value differs from the baseline is reported as
# ``whitelisted`` instead of an error.  Also documented in the generated
# report.
DEFAULT_WHITELIST: dict[str, str] = {}


@dataclass(frozen=True)
class Fixture:
    """One recorded HTTP response."""

    method: str
    path: str
    status: int
    headers: dict[str, str]
    body: bytes

    def json(self) -> Any:
        return json.loads(self.body.decode("utf-8"))

    def text(self) -> str:
        return self.body.decode("utf-8", errors="replace")

    @property
    def text_body(self) -> str:
        return self.text()


@dataclass(frozen=True)
class Diff:
    """A single difference between two responses."""

    kind: str  # status | header | type | missing | unexpected | value | order | body | length
    path: str
    baseline: Any = None
    candidate: Any = None
    message: str = ""

    def as_dict(self) -> dict[str, Any]:
        return {
            "kind": self.kind,
            "path": self.path,
            "baseline": _short(self.baseline),
            "candidate": _short(self.candidate),
            "message": self.message,
        }


@dataclass
class Comparison:
    label: str
    diffs: list[Diff]
    whitelisted: list[Diff]
    warnings: list[str]

    @property
    def ok(self) -> bool:
        return not self.diffs


def _short(value: Any, limit: int = 160) -> Any:
    if isinstance(value, (dict, list)):
        text = json.dumps(value, ensure_ascii=False, sort_keys=True)
    else:
        text = value
    if isinstance(text, str) and len(text) > limit:
        return text[:limit] + f"...<{len(text)} chars>"
    return text


def json_type(value: Any) -> str:
    """JSON type name with numeric distinction (int vs float) and bool apart."""
    if value is None:
        return "null"
    if isinstance(value, bool):
        return "bool"
    if isinstance(value, int):
        return "int"
    if isinstance(value, float):
        return "float"
    if isinstance(value, str):
        return "string"
    if isinstance(value, list):
        return "array"
    if isinstance(value, dict):
        return "object"
    return type(value).__name__


def normalize_header_value(name: str, value: str) -> str:
    if name == "content-type":
        return value.split(";")[0].strip().lower()
    return value.strip()


def compare_headers(
    baseline: dict[str, str],
    candidate: dict[str, str],
    label: str = "",
    ignored: Iterable[str] = DEFAULT_IGNORED_HEADERS,
) -> list[Diff]:
    del label
    diffs: list[Diff] = []
    ignored_set = {h.lower() for h in ignored}
    base = {k.lower(): v for k, v in baseline.items()}
    cand = {k.lower(): v for k, v in candidate.items()}
    for name in MEANINGFUL_HEADERS:
        if name in ignored_set:
            continue
        b = base.get(name)
        c = cand.get(name)
        if b is None and c is None:
            continue
        if b is None:
            diffs.append(
                Diff("header", name, None, c, f"candidate added header {name!r} absent in baseline")
            )
            continue
        if c is None:
            diffs.append(
                Diff("header", name, b, None, f"candidate dropped header {name!r}")
            )
            continue
        compare = name in ("cache-control", "content-security-policy", "vary", "set-cookie")
        if compare:
            b_norm = _normalize_header(name, b)
            c_norm = _normalize_header(name, c)
            if b_norm != c_norm:
                diffs.append(Diff("header", name, b, c, f"header {name!r} differs"))
        else:
            if normalize_header_value(name, b) != normalize_header_value(name, c):
                diffs.append(Diff("header", name, b, c, f"header {name!r} differs"))
    return diffs


def _normalize_header(name: str, value: str) -> str:
    """Order-insensitive comparison of list-like header values."""
    if name == "set-cookie":
        cookies = [item.strip() for item in value.split(",") if item.strip()]
        return "; ".join(sorted(cookies))
    parts = [part.strip() for part in value.split(",") if part.strip()]
    return "; ".join(sorted(parts)) if parts else value.strip()


def compare_json(
    baseline: Any,
    candidate: Any,
    path: str = "",
    *,
    mask_paths: Iterable[str] = DEFAULT_MASK_PATHS,
    mask_patterns: Iterable[tuple[str, str]] = DEFAULT_MASK_PATTERNS,
    whitelist: dict[str, str] | None = None,
    diffs: list[Diff] | None = None,
    whitelisted: list[Diff] | None = None,
    warnings: list[str] | None = None,
) -> tuple[list[Diff], list[Diff], list[str]]:
    """Recursively compare parsed JSON values."""
    ws_diffs = diffs if diffs is not None else []
    ws_white = whitelisted if whitelisted is not None else []
    ws_warn = warnings if warnings is not None else []
    masks = tuple(mask_paths)
    patterns = [(re.compile(pattern, re.MULTILINE), natural) for pattern, natural in mask_patterns]
    white = whitelist or {}

    def walk(b: Any, c: Any, current: str) -> None:
        if current:
            for suffix in masks:
                if current.endswith(suffix) or current == suffix:
                    return
        b_type = json_type(b)
        c_type = json_type(c)
        if b_type != c_type:
            # Special case: string containing a masked pattern on one side only.
            if isinstance(b, str) and isinstance(c, str):
                pass
            else:
                ws_diffs.append(
                    Diff("type", current or "/", _short(b), _short(c),
                         f"type mismatch: baseline {b_type} vs candidate {c_type}")
                )
                return
        if isinstance(b, str) and isinstance(c, str):
            if b != c:
                b_norm, c_norm = _apply_patterns(b, patterns), _apply_patterns(c, patterns)
                if b_norm == c_norm:
                    return
                reason = _whitelist_reason(current, white)
                if reason:
                    ws_white.append(Diff("value", current or "/", _short(b), _short(c), reason))
                    return
                ws_diffs.append(Diff("value", current or "/", _short(b), _short(c), "string differs"))
            return
        if isinstance(b, (int, float)) and not isinstance(b, bool):
            if b != c:
                reason = _whitelist_reason(current, white)
                if reason:
                    ws_white.append(Diff("value", current or "/", b, c, reason))
                    return
                ws_diffs.append(Diff("value", current or "/", b, c, "number differs"))
            return
        if b is None:
            if c is not None:
                ws_diffs.append(Diff("value", current or "/", b, c, "null differs"))
            return
        if isinstance(b, bool):
            if b != c:
                ws_diffs.append(Diff("value", current or "/", b, c, "bool differs"))
            return
        if isinstance(b, dict):
            _compare_objects(b, c, current, walk, ws_diffs, white, ws_white)
            return
        if isinstance(b, list):
            _compare_arrays(b, c, current, walk, ws_diffs)

    walk(baseline, candidate, path)
    return ws_diffs, ws_white, ws_warn


def _apply_patterns(text: str, patterns: list[tuple[re.Pattern[str], str]]) -> str:
    out = text
    for regex, natural in patterns:
        out = regex.sub(natural, out)
    return out


def _whitelist_reason(path: str, whitelist: dict[str, str]) -> str | None:
    if not whitelist:
        return None
    for suffix, reason in whitelist.items():
        if path == suffix or path.endswith(suffix):
            return reason
    return None


def _compare_objects(
    baseline: dict[str, Any],
    candidate: dict[str, Any],
    path: str,
    walk,
    diffs: list[Diff],
    whitelist: dict[str, str],
    whitelisted: list[Diff],
) -> None:
    b_keys = set(baseline)
    c_keys = set(candidate)
    missing = sorted(b_keys - c_keys)
    unexpected = sorted(c_keys - b_keys)
    for key in missing:
        reason = _whitelist_reason(f"{path}/{key}", whitelist)
        if reason:
            whitelisted.append(
                Diff("missing", f"{path}/{key}", _short(baseline[key]), None,
                     f"field missing in candidate: {reason}")
            )
        else:
            diffs.append(
                Diff("missing", f"{path}/{key}", _short(baseline[key]), None,
                     "field present in baseline missing in candidate")
            )
    for key in unexpected:
        reason = _whitelist_reason(f"{path}/{key}", whitelist)
        if reason:
            whitelisted.append(
                Diff("unexpected", f"{path}/{key}", None, _short(candidate[key]),
                     f"extra field in candidate: {reason}")
            )
        else:
            diffs.append(
                Diff("unexpected", f"{path}/{key}", None, _short(candidate[key]),
                     "field added by candidate")
            )
    for key in sorted(b_keys & c_keys):
        walk(baseline[key], candidate[key], f"{path}/{key}")


def _compare_arrays(
    baseline: list[Any],
    candidate: list[Any],
    path: str,
    walk,
    diffs: list[Diff],
) -> None:
    if len(baseline) != len(candidate):
        diffs.append(
            Diff("length", path or "/", len(baseline), len(candidate),
                 "array length differs")
        )
    for index in range(min(len(baseline), len(candidate))):
        walk(baseline[index], candidate[index], f"{path}/{index}")


def compare_exchanges(
    baseline: Fixture,
    candidate: Fixture,
    label: str = "",
    *,
    mask_paths: Iterable[str] = DEFAULT_MASK_PATHS,
    mask_patterns: Iterable[tuple[str, str]] = DEFAULT_MASK_PATTERNS,
    whitelist: dict[str, str] = DEFAULT_WHITELIST,
    ignored_headers: Iterable[str] = DEFAULT_IGNORED_HEADERS,
    body_compare: bool = True,
) -> Comparison:
    """Compare two :class:`Fixture` objects; JSON bodies parsed, others byte-exact."""
    diffs: list[Diff] = []
    whitelisted: list[Diff] = []
    warnings: list[str] = []

    if baseline.status != candidate.status:
        diffs.append(
            Diff("status", "", baseline.status, candidate.status,
                 f"HTTP status differs ({baseline.status} vs {candidate.status})")
        )
    diffs.extend(compare_headers(baseline.headers, candidate.headers, ignored=ignored_headers))

    if not body_compare:
        return Comparison(label, diffs, whitelisted, warnings)

    b_type = _content_type(baseline.headers)
    c_type = _content_type(candidate.headers)
    if b_type != c_type and "json" in b_type and "json" in c_type:
        diffs.append(Diff("header", "content-type", b_type, c_type, "content type differs"))
    is_json = "json" in b_type or "json" in c_type
    if is_json:
        try:
            b_json = baseline.json()
        except Exception as exc:  # noqa: BLE001
            diffs.append(Diff("body", "/", baseline.text()[:80], None, f"baseline body not JSON: {exc}"))
            return Comparison(label, diffs, whitelisted, warnings)
        try:
            c_json = candidate.json()
        except Exception as exc:  # noqa: BLE001
            diffs.append(Diff("body", "/", b_json, candidate.text()[:200], f"candidate body not JSON: {exc}"))
            return Comparison(label, diffs, whitelisted, warnings)
        compare_json(
            b_json,
            c_json,
            "",
            mask_paths=mask_paths,
            mask_patterns=mask_patterns,
            whitelist=whitelist,
            diffs=diffs,
            whitelisted=whitelisted,
            warnings=warnings,
        )
    else:
        if baseline.body != candidate.body:
            diffs.append(
                Diff("body", "/", len(baseline.body), len(candidate.body),
                     "non-JSON body bytes differ")
            )
    return Comparison(label, diffs, whitelisted, warnings)


def _content_type(headers: dict[str, str]) -> str:
    for key, value in headers.items():
        if key.lower() == "content-type":
            return value.split(";")[0].strip().lower()
    return ""


def format_comparison(comparison: Comparison, limit: int = 12) -> str:
    lines: list[str] = []
    if comparison.ok:
        lines.append(f"  [PASS] {comparison.label}")
        for white in comparison.whitelisted:
            lines.append(f"    (whitelisted) {white.path}: {white.message}")
        return "\n".join(lines)
    lines.append(f"  [FAIL] {comparison.label}")
    lines.append(f"    status/body differences: {len(comparison.diffs)}")
    for diff in comparison.diffs[:limit]:
        lines.append(
            f"      - {diff.kind} {diff.path}: {diff.message} "
            f"| baseline={diff.baseline!r} candidate={diff.candidate!r}"
        )
    if len(comparison.diffs) > limit:
        lines.append(f"      ... {len(comparison.diffs) - limit} more")
    for white in comparison.whitelisted[:limit]:
        lines.append(f"    (whitelisted) {white.path}: {white.message}")
    return "\n".join(lines)
