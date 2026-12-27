"""Request matrix for the five Go-migrated read endpoints and their neighbours.

Every :class:`Case` is an ordered list of units.  A unit is either

* ``CompareUnit`` – a plain HTTP request replayed identically on both servers;
* ``AdaptiveUnit`` – a request whose target path/body is filled from an id the
  server under test returned earlier in the same case (so the request works on
  each side's own rows);
* ``PauseUnit`` – a real-time pause (used for relative-age fields).

Aliases available to response-side lookups are harvested into an alias
context dict keyed by :mod:`tests.go_parity.common` conventions.
"""
from __future__ import annotations

from typing import Any, Callable

from .common import (
    AdaptiveUnit,
    Case,
    CompareUnit,
    PauseUnit,
    RequestSpec,
    json_request,
    raw_request,
)
from .comparator import Fixture

HOST = "127.0.0.1"


# ---------------------------------------------------------------------------
# Small builders
# ---------------------------------------------------------------------------

def get(path: str, *, auth: str = "cookie", credentials: str | None = "a", headers: dict[str, str] | None = None,
        label: str = "") -> CompareUnit:
    unit_id = f"GET {path}"
    return CompareUnit(id=_uid(unit_id, label), request=json_request("GET", path, auth=auth, credentials=credentials,
                                                                      headers=headers, label=label),
                       label=label or unit_id)


def req(method: str, path: str, body: Any = None, *, auth: str = "cookie", credentials: str | None = "a",
        headers: dict[str, str] | None = None, label: str = "", raw: bytes | str | None = None) -> CompareUnit:
    unit_id = f"{method} {path}"
    if raw is not None:
        spec = raw_request(method, path, raw, auth=auth, credentials=credentials, headers=headers, label=label or unit_id)
    else:
        spec = json_request(method, path, body, auth=auth, credentials=credentials, headers=headers, label=label or unit_id)
    return CompareUnit(id=_uid(unit_id, label), request=spec, label=label or unit_id)


def _uid(unit_id: str, label: str) -> str:
    return f"{unit_id} [{label}]" if label else unit_id


def _normalize_unique(units: list[Any]) -> list[Any]:
    """Make unit ids unique inside one case (two unlabeled requests may share a path)."""
    seen: dict[str, int] = {}
    for unit in units:
        if isinstance(unit, PauseUnit):
            continue
        base = unit.id
        count = seen.get(base, 0) + 1
        seen[base] = count
        if count > 1:
            unit.id = f"{base} #{count}"
    return units


def case(case_id: str, title: str, description: str, units: list[Any], *, group: str = "read", **extra: Any) -> Case:
    return Case(id=case_id, title=title, description=description, units=_normalize_unique(units), group=group, **extra)


def pause(case_id: str, ms: int) -> PauseUnit:
    return PauseUnit(id=f"pause:{case_id}:{ms}", ms=ms)


# ---------------------------------------------------------------------------
# Harvest helpers
# ---------------------------------------------------------------------------

def _harvest_list(ctx: dict[str, str], alias: str, fixture: Fixture) -> None:
    try:
        data = fixture.json()
    except Exception:  # noqa: BLE001
        return
    if isinstance(data, list) and data and isinstance(data[0], dict) and "id" in data[0]:
        ctx[alias] = data[0]["id"]


def _harvest_field(alias: str, *path: str) -> Callable[[Fixture, Any, dict[str, str]], None]:
    def harvest(fixture: Fixture, _side: Any, ctx: dict[str, str]) -> None:
        try:
            data = fixture.json()
        except Exception:  # noqa: BLE001
            return
        for key in path:
            if isinstance(data, dict):
                data = data.get(key)
            else:
                return
        if isinstance(data, str) and data:
            ctx[alias] = data

    return harvest


def _harvest_paths(prefix: str, candidates: list[tuple[str, str]]) -> Callable[[Fixture, Any, dict[str, str]], None]:
    """Register the server id found at a JSON path (first match per candidate)."""

    def harvest(fixture: Fixture, _side: Any, ctx: dict[str, str]) -> None:
        try:
            data = fixture.json()
        except Exception:  # noqa: BLE001
            return
        for alias, suffix in candidates:
            found = _lookup_suffix(data, suffix)
            if isinstance(found, str) and found:
                ctx[f"{prefix}{alias}"] = found

    return harvest


def _lookup_suffix(data: Any, suffix: str) -> Any:
    """Find first value whose JSON path ends with ``suffix`` (e.g. ``/body/media/0``)."""
    result: list[Any] = []

    def walk(value: Any, path: str) -> None:
        if result:
            return
        if path.endswith(suffix) and not isinstance(value, (dict, list)):
            result.append(value)
            return
        if isinstance(value, dict):
            for key, item in value.items():
                walk(item, f"{path}/{key}")
        elif isinstance(value, list):
            for index, item in enumerate(value):
                walk(item, f"{path}/{index}")

    walk(data, "")
    return result[0] if result else None


def adaptive(case_id: str, label: str, spec: RequestSpec, harvest: Callable[[Fixture, Any, dict[str, str]], None]) -> AdaptiveUnit:
    return AdaptiveUnit(id=f"{case_id}:{label}", label=label, request=spec, harvest=harvest)


def get_adaptive(case_id: str, label: str, path_template: str, harvest: Callable[[Fixture, Any, dict[str, str]], None],
                 *, auth: str = "cookie", credentials: str | None = "a") -> AdaptiveUnit:
    spec = json_request("GET", path_template, auth=auth, credentials=credentials, label=label)
    return adaptive(case_id, label, spec, harvest)


def post_adaptive(case_id: str, label: str, path_template: str, body_template: Any,
                  harvest: Callable[[Fixture, Any, dict[str, str]], None], *, auth: str = "cookie",
                  credentials: str | None = "a") -> AdaptiveUnit:
    spec = json_request("POST", path_template, body_template, auth=auth, credentials=credentials, label=label)
    return adaptive(case_id, label, spec, harvest)


# ---------------------------------------------------------------------------
# Shared groups
# ---------------------------------------------------------------------------

CORE_READ_PATHS = [
    ("/api/me", "GET"),
    ("/api/records", "GET"),
    ("/api/records/00000000000000000000000000000000", "GET"),
    ("/api/photos", "GET"),
    ("/api/notices", "GET"),
]


def auth_units() -> list[Any]:
    return [
        get("/api/me", auth="anon", label="me anonymous"),
        get("/api/records", auth="anon", label="records anonymous"),
        get("/api/records/00000000000000000000000000000000", auth="anon", label="record detail anonymous"),
        get("/api/photos", auth="anon", label="photos anonymous"),
        get("/api/notices", auth="anon", label="notices anonymous"),
        get("/api/me", credentials="bogus", label="me bogus token"),
        get("/api/records", credentials="bogus", label="records bogus token"),
        get("/api/me", credentials="expired", label="me expired session"),
        get("/api/records", credentials="expired", label="records expired session"),
        get("/api/photos", credentials="expired", label="photos expired session"),
        get("/api/notices", credentials="expired", label="notices expired session"),
    ]


def error_units() -> list[Any]:
    return [
        CompareUnit(
            id="GET /api/unknown [404]",
            request=RequestSpec("GET", "/api/does-not-exist", auth="cookie", credentials="a"),
            label="unknown api route 404",
        ),
        CompareUnit(
            id="GET /api/me/extra [404]",
            request=RequestSpec("GET", "/api/me/extra", auth="cookie", credentials="a"),
            label="unknown nested route 404",
        ),
        CompareUnit(
            id="GET /api/records/not-a-real-id [404]",
            request=RequestSpec("GET", "/api/records/not-a-real-id", auth="cookie", credentials="a"),
            label="record detail unknown id",
        ),
        CompareUnit(
            id="GET /api/records/{rid} [404]",
            request=RequestSpec("GET", "/api/records/00000000000000000000000000000000", auth="cookie", credentials="a"),
            label="record detail missing",
        ),
    ]


# ---------------------------------------------------------------------------
# /api/me
# ---------------------------------------------------------------------------

def me_cases() -> list[Case]:
    return [
        case(
            "me-auth",
            "/api/me authentication",
            "Anonymous, bogus and expired cookies are rejected with 401 and the same error envelope as the baseline.",
            auth_units(),
            group="auth",
        ),
        case(
            "me-baseline",
            "/api/me for both users",
            "Full payload for default user and default user: user, users, space, unread counters, ntfy fields and null handling.",
            [
                get("/api/me", label="me as admin"),
                get("/api/me", credentials="b", label="me as partner"),
                get("/api/me?ignored=1", label="me ignores query string"),
            ],
        ),
    ]


# ---------------------------------------------------------------------------
# /api/notices
# ---------------------------------------------------------------------------

def notices_cases() -> list[Case]:
    return [
        case(
            "notices-auth",
            "/api/notices authentication",
            "Anonymous / invalid / expired sessions.",
            [
                get("/api/notices", auth="anon"),
                get("/api/notices", credentials="bogus"),
                get("/api/notices", credentials="expired"),
            ],
            group="auth",
        ),
        case(
            "notices-baseline",
            "/api/notices for both users",
            "Ordering by created DESC, LIMIT 200, field set (id, user_id, event, title, record_id, created, seen, dedupe), seen flags and null dedupe.",
            [
                get("/api/notices", label="notices as admin"),
                get("/api/notices", credentials="b", label="notices as partner"),
                get("/api/notices?limit=5", label="notices ignores limit param"),
            ],
        ),
    ]


# ---------------------------------------------------------------------------
# /api/records/{rid} detail
# ---------------------------------------------------------------------------

def record_detail_cases() -> list[Case]:
    return [
        case(
            "detail-auth",
            "record detail authentication",
            "Anonymous / invalid / expired session.",
            [
                get("/api/records/00000000000000000000000000000000", auth="anon"),
                get("/api/records/00000000000000000000000000000000", credentials="bogus"),
                get("/api/records/00000000000000000000000000000000", credentials="expired"),
            ],
            group="auth",
        ),
        case(
            "detail-types",
            "/api/records/{rid} per record kind",
            "Every kind in the fixture: body JSON, likes, comments, answers (<=2 visible / count), checks, media rows, publish/album/ledger flags.",
            [
                get(f"/api/records/{alias}", label=f"detail {alias}")
                for alias in [
                    "big_post", "public_post", "album_only_post", "album_plain", "album_shared",
                    "album_personal", "album_posts_plain1", "diary_a", "diary_b", "draft_a",
                    "surprise_a", "ledger_personal", "ledger_shared", "question", "habit",
                    "trip_a", "trip_b", "anniversary", "anniversary_lunar", "wish", "mood",
                    "note", "music", "personal_wish", "trashed_post", "trashed_b",
                    "album_deleted", "deleted_post",
                ]
            ],
        ),
        case(
            "detail-likes-comments",
            "record detail interactions ordering",
            "Likes array order and comments ordering by created ASC with ids; both users see the same enrichment.",
            [
                get("/api/records/{public_post}", label="likes/comments as admin"),
                get("/api/records/{public_post}", credentials="b", label="likes/comments as partner"),
                get("/api/records/{question}", label="question answers as admin"),
                get("/api/records/{question}", credentials="b", label="question answers as partner"),
                get("/api/records/{habit}", label="habit checks as admin"),
                get("/api/records/{habit}", credentials="b", label="habit checks as partner"),
            ],
        ),
    ]


def record_detail_alias(path: str) -> str:
    return path


# ---------------------------------------------------------------------------
# /api/records list
# ---------------------------------------------------------------------------

def _records_case(case_id: str, title: str, description: str, units: list[Any], **extra: Any) -> Case:
    return case(case_id, title, description, units, **extra)


def records_cases() -> list[Case]:
    cases: list[Case] = []

    cases.append(
        _records_case(
            "records-baseline",
            "/api/records default listing",
            "Default listing (no query params): non-private kinds, album_only excluded, ordering created DESC/id DESC, full body, likes/comments/answers/checks/media.",
            [
                get("/api/records", label="default as admin"),
                get("/api/records", credentials="b", label="default as partner"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-kinds",
            "/api/records kind filters",
            "Single kind, comma list, unknown kind, private kinds, post+album_only flag, unknown kind with comma separators.",
            [
                get("/api/records?kind=post", label="kind=post"),
                get("/api/records?kind=chat", label="kind=chat"),
                get("/api/records?kind=post,chat", label="kind=post,chat"),
                get("/api/records?kind=diary", label="kind=diary"),
                get("/api/records?kind=diary,draft,surprise", label="kind=private set"),
                get("/api/records?kind=period", label="kind=period"),
                get("/api/records?kind=post,period", label="kind=post,period"),
                get("/api/records?kind=ledger", label="kind=ledger"),
                get("/api/records?kind=album", label="kind=album"),
                get("/api/records?kind=nonexistent", label="unknown kind"),
                get("/api/records?kind=post&include_album_only=true", label="include album only"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-content-filters",
            "/api/records content filters",
            "author, date (json date field), invalid date, media_type (requires kind), exclusion lists.",
            [
                get("/api/records?author={b}", label="author=partner"),
                get("/api/records?author=unknown", label="author unknown"),
                get("/api/records?date=2024-02-14", label="date filter"),
                get("/api/records?date=2099-01-01", label="date no match"),
                get("/api/records?date=not-a-date", label="invalid date value"),
                get("/api/records?kind=post&date=2024-03-01", label="post + date"),
                get("/api/records?media_type=image", label="media_type=image"),
                get("/api/records?media_type=image&kind=post", label="media_type with kind"),
                get("/api/records?media_type=video", label="media_type=video"),
                get("/api/records?exclude=chat,post", label="exclude kind list"),
                get("/api/records?exclude=period", label="exclude period"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-search",
            "/api/records q search",
            "Case-insensitive content/title search, reply_to.text in chats, recalled chats skipped, missing body fields, unicode, punctuation.",
            [
                get("/api/records?q=动态", label="q content"),
                get("/api/records?q=阶段一", label="q phase1"),
                get("/api/records?q=回复那条", label="q chat"),  # no match expected for chat content
                get("/api/records?q=阶段一聊天一", label="q reply_to text search"),
                get("/api/records?q=QQQ", label="q mixed case"),
                get("/api/records?q=%25", label="q percent"),
                get("/api/records?q=", label="q empty"),
                get("/api/records?kind=chat&q=聊天", label="chat q"),
                get("/api/records?q=被撤回", label="recalled not searchable"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-pagination",
            "/api/records pagination",
            "limit clamp to 1000, before/before_id tuple cursor (created DESC, id DESC), negative limit, non numeric before, limit 0.",
            [
                get("/api/records?limit=5", label="limit=5"),
                get("/api/records?limit=1", label="limit=1"),
                get("/api/records?limit=0", label="limit=0"),
                get("/api/records?limit=-3", label="limit negative"),
                get("/api/records?limit=99999", label="limit clamp"),
                get("/api/records?limit=5&before=9999999999", label="before far future"),
                get("/api/records?limit=5&before=1.7e9", label="before query numeric"),
                get("/api/records?limit=5&before=abc", label="before not a number"),
                get("/api/records?limit=5&before=NaN", label="before NaN"),
                get("/api/records?limit=5&before=0&before_id=zzz", label="before_id without before time"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-trash",
            "/api/records trash",
            "trash=true only returns rows deleted by the current user; cross-user isolation; trash list ignores private visibility? (baseline rule).",
            [
                get("/api/records?trash=true", label="trash as admin"),
                get("/api/records?trash=true", credentials="b", label="trash as partner"),
                get("/api/records?trash=true&author={b}", label="trash author filter"),
                get("/api/records?trash=0", label="trash=0"),
                get("/api/records?trash=1", label="trash=1"),
                get("/api/records?trash=yes", label="trash=yes"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-private",
            "/api/records private and personal kinds for partner",
            "Partner must not see diaries/drafts/surprises/personal album posts/personal ledgers; each user sees their own.",
            [
                get("/api/records?kind=diary", credentials="b", label="diary as partner"),
                get("/api/records?kind=draft", credentials="b", label="draft as partner"),
                get("/api/records?kind=surprise", credentials="b", label="surprise as partner"),
                get("/api/records?kind=ledger", credentials="b", label="ledger as partner"),
                get("/api/records?kind=post", credentials="b", label="post as partner"),
                get("/api/records?include_album_only=true", credentials="b", label="album_only as partner"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-period",
            "/api/records period merge",
            "Period rows merged from period.db with created DESC sort; shared flag visibility; only period kind path; date filter uses start/date.",
            [
                get("/api/records?kind=period", credentials="b", label="period as partner"),
                get("/api/records?date=2024-01-01", label="date matches period start (json body contains date?)"),
                get("/api/records?author={b}", label="author partner with merged period"),
            ],
        )
    )

    cases.append(
        _records_case(
            "records-post-only",
            "/api/records post-only filter combination",
            "post list with album_only excluded and included; media_type on posts; q on long content.",
            [
                get("/api/records?kind=post", label="post default"),
                get("/api/records?kind=post&include_album_only=true", label="post include album_only"),
                get("/api/records?kind=post&media_type=image", label="post images"),
                get("/api/records?kind=post&q=长", label="post long content q"),
            ],
        )
    )

    return cases


# ---------------------------------------------------------------------------
# /api/photos
# ---------------------------------------------------------------------------

def photos_cases() -> list[Case]:
    return [
        case(
            "photos-auth",
            "/api/photos authentication",
            "Anonymous / bogus / expired.",
            [
                get("/api/photos", auth="anon"),
                get("/api/photos", credentials="bogus"),
                get("/api/photos", credentials="expired"),
            ],
            group="auth",
        ),
        case(
            "photos-baseline",
            "/api/photos default and filters",
            "List response (limit=0), album filter, locked/personal album hiding, dedupe order, field set incl. has_gps/taken_at nulls.",
            [
                get("/api/photos", label="photos all as admin"),
                get("/api/photos", credentials="b", label="photos all as partner"),
                get("/api/photos?album={album_plain}", label="album plain"),
                get("/api/photos?album={album_personal}", label="personal album as admin"),
                get("/api/photos?album={album_personal}", credentials="b", label="personal album as partner (hidden)"),
                get("/api/photos?album={album_shared}", label="shared locked album explicit"),
                get("/api/photos?album=does-not-exist", label="unknown album"),
                get("/api/photos?album=", label="empty album"),
                get("/api/photos", credentials="b", label="photos as partner (locked albums hidden)"),
            ],
        ),
        case(
            "photos-sort-paging",
            "/api/photos sort=upload|taken and cursor paging",
            "upload sort (created DESC, id ASC), taken sort (taken_at bullets), limit clamp 1..200, cursor round-trip, invalid cursor, mismatched sort.",
            [
                get("/api/photos?limit=2", label="limit=2 upload page1"),
                get("/api/photos?limit=2&sort=upload", label="sort upload page1"),
                get("/api/photos?limit=2&sort=taken", label="sort taken page1"),
                get("/api/photos?sort=bogus", label="invalid sort"),
                get("/api/photos?sort=&limit=3", label="empty sort"),
                get("/api/photos?limit=201", label="limit clamp"),
                get("/api/photos?limit=-1", label="negative limit clamp (list)"),
                get("/api/photos?limit=2&cursor=abc", label="invalid cursor"),
                get("/api/photos?limit=2&cursor=e30", label="cursor empty object"),
                get("/api/photos?limit=0", label="limit=0 legacy list"),
            ],
        ),
        case(
            "photos-map",
            "/api/photos/map grid aggregation",
            "Empty data (fixture has no GPS), bounds/cluster contract, zoom/bbox validation errors, GCJ-02 conversion not triggered.",
            [
                get("/api/photos/map", label="map default"),
                get("/api/photos/map?zoom=20", label="map zoom 20"),
                get("/api/photos/map?min_lat=30&max_lat=32&min_lng=120&max_lng=122", label="map bbox"),
                get("/api/photos/map?zoom=1", label="map zoom clamp low"),
                get("/api/photos/map?zoom=99", label="map zoom clamp high"),
                get("/api/photos/map?zoom=abc", label="map zoom invalid"),
                get("/api/photos/map?min_lat=NaN", label="map NaN"),
                get("/api/photos/map?album={album_plain}", label="map album filter"),
            ],
        ),
        case(
            "photos-by-ids",
            "/api/photos/by-ids",
            "Body ids array; empty list; non-list error; unknown ids skipped; taken-first ordering; request-time ids are echoed back so not alias-driven.",
            [
                CompareUnit(
                    id="POST /api/photos/by-ids [empty]",
                    request=json_request("POST", "/api/photos/by-ids", {"ids": []}, label="by-ids empty"),
                    label="by-ids empty",
                ),
                CompareUnit(
                    id="POST /api/photos/by-ids [not a list]",
                    request=json_request("POST", "/api/photos/by-ids", {"ids": "x"}, label="by-ids not list"),
                    label="by-ids not list",
                ),
                CompareUnit(
                    id="POST /api/photos/by-ids [no body]",
                    request=raw_request("POST", "/api/photos/by-ids", b"", headers={"Content-Type": "application/json"}, label="by-ids empty body"),
                    label="by-ids empty body",
                ),
                CompareUnit(
                    id="POST /api/photos/by-ids [missing key]",
                    request=json_request("POST", "/api/photos/by-ids", {}, label="by-ids missing ids"),
                    label="by-ids missing ids",
                ),
            ],
        ),
        case(
            "photos-duplicates",
            "/api/photos/duplicates",
            "Body validation (list length, digest format) and empty result for visible photos.",
            [
                CompareUnit(
                    id="POST /api/photos/duplicates [invalid]",
                    request=json_request("POST", "/api/photos/duplicates", {"files": []}, label="duplicates empty files"),
                    label="duplicates empty files",
                ),
                CompareUnit(
                    id="POST /api/photos/duplicates [non-list]",
                    request=json_request("POST", "/api/photos/duplicates", {"files": "x"}, label="duplicates non list"),
                    label="duplicates non list",
                ),
                CompareUnit(
                    id="POST /api/photos/duplicates [bad digest]",
                    request=json_request("POST", "/api/photos/duplicates", {"files": [{"size": 1, "digest": "zz"}]}, label="duplicates bad digest"),
                    label="duplicates bad digest",
                ),
                CompareUnit(
                    id="POST /api/photos/duplicates [valid digest miss]",
                    request=json_request("POST", "/api/photos/duplicates", {"files": [{"size": 123, "digest": "a" * 64}]}, label="duplicates valid miss"),
                    label="duplicates valid miss",
                ),
            ],
        ),
    ]


# ---------------------------------------------------------------------------
# Matrix assembly
# ---------------------------------------------------------------------------

def scenario_cases() -> list[Case]:
    cases: list[Case] = []
    cases.extend(me_cases())
    cases.extend(notices_cases())
    cases.extend(record_detail_cases())
    cases.extend(records_cases())
    cases.extend(photos_cases())
    return cases
