"""Deliberate mutations used to prove the comparator catches response defects.

Each mutation takes a real recorded response pair (baseline vs baseline) and
introduces one realistic defect into the candidate side.  The comparator must
report at least one non-whitelisted difference for every mutation.  A final
control pair with identical responses must not be flagged.
"""
from __future__ import annotations

import copy
import json
from typing import Any, Callable

from tests.go_parity.comparator import Fixture, compare_exchanges


def _fixture(status: int = 200, headers: dict[str, str] | None = None, body: Any = None) -> Fixture:
    if not isinstance(body, (bytes, bytearray)):
        body = json.dumps(body, ensure_ascii=False).encode("utf-8")
    defaults = {"content-type": "application/json; charset=utf-8", "cache-control": "no-store"}
    if headers:
        defaults.update({k.lower(): v for k, v in headers.items()})
    return Fixture(method="GET", path="/api/x", status=status, headers=defaults, body=bytes(body))


def _me_body() -> dict[str, Any]:
    return {
        "user": {
            "id": "dadffd0f164d49a68f8c576f7b3f01df",
            "username": "parity_lover1",
            "name": "小兔",
            "admin": 1,
            "avatar": "11111111111111111111111111111111",
            "bubble_skin": "",
            "bubble_fg": "",
            "bubble_swap": None,
        },
        "users": [
            {"id": "dadffd0f164d49a68f8c576f7b3f01df", "username": "parity_lover1", "name": "小兔", "admin": 1, "avatar": "", "bubble_skin": "", "bubble_fg": "", "bubble_swap": None},
            {"id": "17249700bc7f439f9bd79d9b368c2e05", "username": "parity_lover2", "name": "小熊", "admin": 0, "avatar": "", "bubble_skin": "", "bubble_fg": "", "bubble_swap": False},
        ],
        "space": {"name": "校验用恋爱空间", "since": "2023-05-20", "cover": "22222222222222222222222222222222", "theme": "sky", "motion": True, "timezone": "Asia/Shanghai", "chat_bg": "photo", "chat_bg_media": "33333333333333333333333333333333", "chat_bg_dim": 40, "cover_pos": {"x": 50.0, "y": 40.0, "z": 1.5}},
        "unread": 5,
        "chat_unread": 2,
        "ntfy_topic": None,
        "ntfy_server": None,
    }


def _records_body() -> list[dict[str, Any]]:
    return [
        {"id": "aaaa0000000000000000000000000001", "kind": "post", "author": "dadffd0f164d49a68f8c576f7b3f01df", "body": {"content": "动态一", "media": ["m1"]}, "created": 1704004320.0, "updated": 1704004320.0, "deleted": None, "published": 1704004320.0, "client_id": None, "likes": ["u2"], "comments": [{"id": "c1", "record_id": "aaaa0000000000000000000000000001", "author": "u2", "content": "评论一", "created": 1704004999.0}], "media": [{"id": "m1", "name": "a.png", "mime": "image/png", "size": 123, "status": "ready", "preview": None}]},
        {"id": "aaaa0000000000000000000000000002", "kind": "question", "author": "dadffd0f164d49a68f8c576f7b3f01df", "body": {"title": "问"}, "created": 1704004000.0, "updated": 1704004000.0, "deleted": None, "published": 1704004000.0, "client_id": None, "likes": [], "comments": [], "answers": [{"record_id": "aaaa0000000000000000000000000002", "author": "u1", "content": "答"}], "answer_count": 2, "media": []},
        {"id": "aaaa0000000000000000000000000003", "kind": "habit", "author": "dadffd0f164d49a68f8c576f7b3f01df", "body": {"title": "喝水"}, "created": 1704003000.0, "updated": 1704003000.0, "deleted": None, "published": 1704003000.0, "client_id": None, "likes": [], "comments": [], "checks": [{"record_id": "aaaa0000000000000000000000000003", "author": "u1", "day": "2026-12-27"}], "media": []},
    ]


def _photos_body() -> dict[str, Any]:
    return {
        "items": [
            {"id": "m1", "name": "a.png", "mime": "image/png", "owner": "u1", "status": "ready", "preview": None, "record_id": "r1", "date": "2024-03-01", "caption": "说明", "created": 1704004320.0, "taken_at": None, "has_gps": False},
            {"id": "m2", "name": "b.png", "mime": "image/png", "owner": "u1", "status": "ready", "preview": None, "record_id": "r2", "date": "", "caption": "", "created": 1704004300.0, "taken_at": 1704000000.0, "has_gps": True},
        ],
        "next_cursor": "eyJzIjoidXBsb2FkIn0",
        "has_more": True,
        "total": 5,
    }


def _mutations() -> list[tuple[str, Fixture, Callable[[Fixture], Fixture]]]:
    def me() -> Fixture:
        return _fixture(body=_me_body())

    def notice_list() -> Fixture:
        return _fixture(body=[
            {"id": "n1", "user_id": "u1", "event": "chat", "title": "收到一条新消息", "record_id": "r1", "created": 1704004320.0, "seen": 0, "dedupe": None},
            {"id": "n2", "user_id": "u1", "event": "activity", "title": "对方许下了一份个人心愿", "record_id": "r2", "created": 1704004200.0, "seen": 1, "dedupe": None},
            {"id": "n3", "user_id": "u1", "event": "system", "title": "你们的双人空间已开启", "record_id": None, "created": 1704004100.0, "seen": 0, "dedupe": "x"},
        ])

    def rec() -> Fixture:
        body = _records_body()
        body[0]["likes"] = ["u1", "u2"]
        body[0]["comments"].append({"id": "c2", "record_id": "aaaa0000000000000000000000000001", "author": "u1", "content": "评论二", "created": 1704005000.0})
        return _fixture(body=body)

    def photo() -> Fixture:
        return _fixture(body=_photos_body())

    def notice() -> Fixture:
        return _fixture(body=[{"id": "n1", "user_id": "u1", "event": "chat", "title": "收到一条新消息", "record_id": "r1", "created": 1704004320.0, "seen": 0, "dedupe": None}])

    def not_found() -> Fixture:
        return _fixture(status=404, body={"detail": "记录不存在"})

    def unauthorized() -> Fixture:
        return _fixture(status=401, body={"detail": "请先登录"})

    def data_of(base: Fixture) -> Any:
        return copy.deepcopy(base.json())

    def same(base: Fixture, data: Any) -> Fixture:
        return _fixture(status=base.status, headers=base.headers, body=data)

    muts: list[tuple[str, Fixture, Callable[[Fixture], Fixture]]] = []
    muts.append(("status 200 -> 500", me(), lambda b: Fixture(b.method, b.path, 500, b.headers, b.body)))
    muts.append(("field missing (/api/me user.bubble_swap)", me(), lambda b: (lambda d: (d["user"].pop("bubble_swap"), same(b, d))[1])(data_of(b))))
    muts.append(("int serialized as string (unread)", me(), lambda b: (lambda d: (d.__setitem__("unread", "5"), same(b, d))[1])(data_of(b))))
    muts.append(("int serialized as float (unread 5.0)", me(), lambda b: (lambda d: (d.__setitem__("unread", 5.0), same(b, d))[1])(data_of(b))))
    muts.append(("null -> empty string (ntfy_topic)", me(), lambda b: (lambda d: (d.__setitem__("ntfy_topic", ""), same(b, d))[1])(data_of(b))))
    muts.append(("list order reversed (/api/notices)", notice_list(), lambda b: same(b, list(reversed(data_of(b))))))
    muts.append(("paged items order reversed", photo(), lambda b: (lambda d: (d["items"].reverse(), same(b, d))[1])(data_of(b))))
    muts.append(("content value changed", rec(), lambda b: (lambda d: (d[0]["body"].__setitem__("content", "篡改"), same(b, d))[1])(data_of(b))))
    muts.append(("nested likes/comments reordered", rec(), lambda b: (lambda d: (d[0]["likes"].reverse(), d[0]["comments"].reverse(), same(b, d))[2])(data_of(b))))
    muts.append(("array element dropped", rec(), lambda b: (lambda d: (d.pop(1), same(b, d))[1])(data_of(b))))
    muts.append(("error detail text changed", not_found(), lambda b: Fixture(b.method, b.path, b.status, b.headers, _fixture(body={"detail": "记录不存在啦"}).body)))
    muts.append(("status 404 -> 403", not_found(), lambda b: Fixture(b.method, b.path, 403, b.headers, b.body)))
    muts.append(("status 401 -> 403", unauthorized(), lambda b: Fixture(b.method, b.path, 403, b.headers, b.body)))
    muts.append(("cache-control header changed", me(), lambda b: Fixture(b.method, b.path, b.status, {**b.headers, "cache-control": "max-age=60"}, b.body)))
    muts.append(("security header added (x-frame-options)", me(), lambda b: Fixture(b.method, b.path, b.status, {**b.headers, "x-frame-options": "SAMEORIGIN"}, b.body)))
    muts.append(("content-type changed to text/html", me(), lambda b: Fixture(b.method, b.path, b.status, {**b.headers, "content-type": "text/html"}, b.body)))
    muts.append(("numeric precision changed (created +0.5)", rec(), lambda b: (lambda d: (d[0].__setitem__("created", 1704004320.5), same(b, d))[1])(data_of(b))))
    muts.append(("extra field added (detail)", not_found(), lambda b: _fixture(status=b.status, headers=b.headers, body={"detail": "记录不存在", "trace": "extra"})))
    muts.append(("non-JSON body on JSON response", rec(), lambda b: Fixture(b.method, b.path, b.status, b.headers, b"<html>oops</html>")))
    return muts


def run_mutants() -> list[dict[str, Any]]:
    """Return one result dict per mutation (``caught`` means a non-whitelisted diff was reported)."""
    results: list[dict[str, Any]] = []
    for name, baseline, mutator in _mutations():
        candidate = mutator(baseline)
        comparison = compare_exchanges(baseline, candidate, label=name)
        results.append({
            "name": name,
            "caught": not comparison.ok,
            "diff_count": len(comparison.diffs),
            "detail": f"{len(comparison.diffs)} diff(s): " + "; ".join(f"{d.kind} {d.path}" for d in comparison.diffs[:3]),
        })
    # control: identical responses must be reported as equal, AND a whitelisted
    # dynamic field must not fail the comparison.
    same_pair = compare_exchanges(_fixture(body=_me_body()), _fixture(body=_me_body()), label="control")
    results.append({
        "name": "control: identical responses",
        "caught": same_pair.ok,
        "diff_count": len(same_pair.diffs),
        "detail": "control passed (no diff)" if same_pair.ok else f"unexpected diffs: {same_pair.diffs[:2]}",
    })
    white_a = _fixture(body={"created": 1704004320.0, "id": "x"})
    white_b = _fixture(body={"created": 1704004999.0, "id": "x"})
    white_comp = compare_exchanges(white_a, white_b, label="control whitelist", whitelist={"/created": "dynamic timestamp"})
    results.append({
        "name": "control: whitelisted dynamic field tolerated",
        "caught": white_comp.ok and len(white_comp.whitelisted) == 1,
        "diff_count": len(white_comp.diffs),
        "detail": f"whitelisted={len(white_comp.whitelisted)}",
    })
    return results
