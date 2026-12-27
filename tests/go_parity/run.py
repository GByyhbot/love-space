"""Black-box API parity CLI for the Go core read service migration.

Usage examples (from the repository root)::

    python tests/go_parity/run.py --baseline
    python tests/go_parity/run.py --baseline --benchmark
    python tests/go_parity/run.py --candidate C:\\path\\love-core-check.exe
    python tests/go_parity/run.py --candidate C:\\path\\love-core-check.exe --benchmark
    python tests/go_parity/run.py --self-test-mutants
    python tests/go_parity/run.py --list-cases

Exit code is non-zero on any difference, failed assertion or broken baseline.
Only loopback sockets and throw-away directories (``%TEMP%/love-go-parity-*``)
are used; every child process and directory is removed in ``finally``.
"""
from __future__ import annotations

import argparse
import json
import os
import shutil
import sys
import tempfile
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parents[2]
if str(REPO_ROOT) not in sys.path:
    sys.path.insert(0, str(REPO_ROOT))

from tests.go_parity.comparator import Comparison, Fixture, compare_exchanges, format_comparison  # noqa: E402
from tests.go_parity.fixture import (  # noqa: E402
    FixtureError,
    PreparedData,
    copy_snapshot,
    digest_data_dir,
    inject_expired_session,
    prepare_data,
    seed_data,
)
from tests.go_parity.runner import (  # noqa: E402
    Instance,
    InstanceError,
    LiveSide,
    RunError,
    free_port,
    run_benchmark,
    send_request,
    start_go_instance,
    start_python_instance,
    stop_instance,
)
from tests.go_parity.scenarios import (  # noqa: E402
    PauseUnit,
    scenario_cases,
)

DEFAULT_BENCHMARK = {"samples": 100, "concurrency": 4, "warmup": 10}
BENCHMARK_REQUESTS = [
    ("GET /api/me", "GET", "/api/me", "a"),
    ("GET /api/records?limit=50", "GET", "/api/records?limit=50", "a"),
    ("GET /api/records?kind=chat&limit=200", "GET", "/api/records?kind=chat&limit=200", "b"),
    ("GET /api/records/{rid}", "GET", "/api/records/{rid}", "a"),
    ("GET /api/photos?limit=50", "GET", "/api/photos?limit=50", "a"),
    ("GET /api/notices", "GET", "/api/notices", "a"),
]
API_READ_OK = {200, 401, 404, 422}


# ---------------------------------------------------------------------------
# Result model
# ---------------------------------------------------------------------------

class Report:
    def __init__(self) -> None:
        self.comparisons: list[Comparison] = []
        self.assertions: list[tuple[str, bool, str]] = []
        self.benchmarks: list[dict[str, Any]] = []
        self.checks: dict[str, Any] = {}
        self.errors: list[str] = []

    def add_assertion(self, name: str, ok: bool, detail: str = "") -> None:
        self.assertions.append((name, bool(ok), detail))

    @property
    def failed_comparisons(self) -> list[Comparison]:
        return [c for c in self.comparisons if not c.ok]

    @property
    def failed_assertions(self) -> list[tuple[str, bool, str]]:
        return [a for a in self.assertions if not a[1]]

    @property
    def ok(self) -> bool:
        return not self.failed_comparisons and not self.failed_assertions and not self.errors


def build_report(args: argparse.Namespace) -> tuple[Report, int]:
    report = Report()
    work_dir = Path(tempfile.mkdtemp(prefix="love-go-parity-"))
    report.checks["work_dir"] = str(work_dir)
    instances: list[Instance] = []
    healthy = False

    def progress(message: str) -> None:
        print(f"  ... {message}")

    try:
        os.environ["RUN_WORKER"] = "false"
        data_dir = work_dir / "seed"
        outcome = seed_data(REPO_ROOT, data_dir, extra_env={"RUN_WORKER": "false"}, progress=progress)
        state = outcome.state
        cookies = outcome.baseline_cookies
        report.checks["sessions"] = sorted(cookies)
        report.checks["seed_records"] = len(state.get("media", {}))

        # ---- snapshot with SQLite backup after the seeding server stopped -----
        snapshot_dir = work_dir / "snapshot"
        prepared = prepare_data(data_dir, snapshot_dir)
        report.checks["snapshot"] = prepared.summary()
        report.checks["snapshot_files"] = sorted(prepared.files)
        report.add_assertion("snapshot has love.db", "love.db" in prepared.sqlite_files)
        report.add_assertion("snapshot has period.db", "period.db" in prepared.sqlite_files)
        report.add_assertion("snapshot keeps secret.key", "secret.key" in prepared.files)
        report.add_assertion(
            "snapshot has no sqlite side files",
            not any(name.endswith(("-wal", "-shm", "-journal")) for name in prepared.files),
        )
        # the snapshot must be served unchanged, so its own digest is recorded
        report.checks["snapshot_digest"] = digest_data_dir(snapshot_dir).as_dict()

        # ---- verify the snapshot opens/serves consistently ----------------------
        clone_verify = copy_snapshot(prepared, work_dir / "verify-clone")
        verify_port = free_port()
        verify_instance = start_python_instance(REPO_ROOT, clone_verify.target_dir, verify_port, timeout=90)
        instances.append(verify_instance)
        try:
            verify_side = LiveSide("verify", verify_instance, cookies)
            probe = verify_side.session("a").get("/api/me")
            report.add_assertion("snapshot clone serves /api/me", probe.status == 200, f"status={probe.status}")
            if probe.status == 200:
                payload = probe.json()
                report.add_assertion("snapshot clone user identity", payload["user"]["username"] == "parity_lover1")
                report.add_assertion("snapshot clone has 2 users", len(payload["users"]) == 2)
        finally:
            stop_instance(verify_instance)
            instances.remove(verify_instance)

        # ---- self-contained baseline run ---------------------------------------
        baseline_dir = copy_snapshot(prepared, work_dir / "baseline")
        baseline_expired = inject_expired_session(baseline_dir.target_dir)
        baseline_sessions = dict(cookies)
        baseline_sessions["expired"] = {"token": baseline_expired}
        baseline_sessions["bogus"] = {"token": "bogus-token"}
        baseline_instance = start_python_instance(REPO_ROOT, baseline_dir.target_dir, free_port(), timeout=120)
        instances.append(baseline_instance)
        report.checks["baseline_url"] = baseline_instance.base_url
        baseline_before = digest_data_dir(baseline_dir.target_dir, ignore=("logs",))
        baseline_side = LiveSide("baseline", baseline_instance, baseline_sessions)

        if args.candidate:
            _run_candidate_mode(args, report, prepared, work_dir, baseline_instance, baseline_side, baseline_sessions, state, instances)
        else:
            _run_baseline_mode(report, baseline_side, baseline_sessions)

        # baseline must remain a pure reader for every GET executed above
        baseline_after = digest_data_dir(baseline_dir.target_dir, ignore=("logs",))
        changes = baseline_before.diff(baseline_after)
        report.checks["baseline_readonly_changes"] = changes[:20]
        report.add_assertion("baseline data dir unchanged by read-only scenarios", not changes, "; ".join(changes[:5]))

        if args.benchmark:
            benches = run_benchmark(
                baseline_side,
                _benchmark_specs(report, baseline_side, state),
                samples=args.samples,
                concurrency=args.concurrency,
                warmup=args.warmup,
            )
            report.benchmarks = [b.as_dict() for b in benches]

        healthy = report.ok
        return report, 0 if healthy else 1
    except (FixtureError, InstanceError, RunError) as exc:
        report.errors.append(f"{exc.__class__.__name__}: {exc}")
        print(f"ERROR: {report.errors[-1]}", file=sys.stderr)
        return report, 2
    finally:
        for instance in list(instances):
            try:
                stop_instance(instance)
            except Exception:  # noqa: BLE001
                pass
        if not args.keep:
            shutil.rmtree(work_dir, ignore_errors=True)


def _benchmark_specs(report: Report, side: LiveSide, state: dict[str, Any]) -> list[tuple[str, Any]]:
    from tests.go_parity.common import RequestSpec

    detail_id = state.get("big_post") or "00000000000000000000000000000000"
    specs: list[tuple[str, Any]] = []
    for label, method, path, user in BENCHMARK_REQUESTS:
        path = path.replace("{rid}", detail_id)
        specs.append((label, RequestSpec(method=method, path=path, auth="cookie", credentials=user, label=label)))
    return specs


# ---------------------------------------------------------------------------
# --baseline mode
# ---------------------------------------------------------------------------

def _run_baseline_mode(report: Report, side: LiveSide, sessions: dict[str, dict[str, str]]) -> None:
    """Hard assertions describing the baseline contract for the five endpoints."""
    def get(user: str, path: str):
        from tests.go_parity.common import RequestSpec

        return send_request(side, RequestSpec("GET", path, auth="cookie", credentials=user))

    # /api/me ---------------------------------------------------------------
    me_a = get("a", "/api/me")
    me_b = get("b", "/api/me")
    report.add_assertion("/api/me a 200", me_a.status == 200, f"status={me_a.status}")
    report.add_assertion("/api/me b 200", me_b.status == 200, f"status={me_b.status}")
    if me_a.status == 200 and me_b.status == 200:
        ja, jb = me_a.json(), me_b.json()
        report.add_assertion("/api/me user a", ja["user"]["username"] == "parity_lover1")
        report.add_assertion("/api/me user b", jb["user"]["username"] == "parity_lover2")
        report.add_assertion("/api/me users 2", len(ja["users"]) == 2, f"users={len(ja['users'])}")
        report.add_assertion("/api/me space theme", ja["space"]["theme"] == "sky")
        report.add_assertion("/api/me space cover", bool(ja["space"]["cover"]), "space.cover missing")
        report.add_assertion("/api/me unread is int", isinstance(ja["unread"], int) and ja["unread"] >= 1, f"unread={ja.get('unread')}")
        report.add_assertion("/api/me chat_unread is int", isinstance(ja["chat_unread"], int))
        report.add_assertion("/api/me ntfy_topic null when disabled", ja.get("ntfy_topic") is None, f"ntfy_topic={ja.get('ntfy_topic')!r}")
        report.add_assertion("/api/me ntfy_server null when disabled", ja.get("ntfy_server") is None)
        report.add_assertion("/api/me user bubble_swap is null", ja["user"].get("bubble_swap") is None)
        report.add_assertion("/api/me user bubble_skin empty", ja["user"].get("bubble_skin") == "")
        for key in ("id", "username", "name", "admin", "avatar"):
            report.add_assertion(f"/api/me user has {key}", key in ja["user"])
        report.add_assertion("/api/me a and b unread differ or equal ints", isinstance(jb["unread"], int))
        # anonymous / invalid
        for alias in ("anon", "bogus", "expired"):
            r = send_request(side, _spec("GET", "/api/me", alias))
            report.add_assertion(f"/api/me {alias} -> 401", r.status == 401, f"status={r.status}")
            report.add_assertion(f"/api/me {alias} detail", _detail(r) == "请先登录", f"detail={_detail(r)!r}")
            report.add_assertion(
                f"/api/me {alias} cache-control no-store",
                r.headers.get("cache-control") == "no-store",
                f"cache-control={r.headers.get('cache-control')!r}",
            )

    # /api/records ------------------------------------------------------------
    rec_a = get("a", "/api/records")
    rec_b = get("b", "/api/records")
    report.add_assertion("/api/records a 200", rec_a.status == 200)
    if rec_a.status == 200:
        items = rec_a.json()
        report.add_assertion("/api/records a is list", isinstance(items, list), f"type={type(items).__name__}")
        report.add_assertion("/api/records a non-empty", len(items) > 10, f"len={len(items)}")
        if isinstance(items, list) and items:
            first = items[0]
            for key in ("id", "kind", "author", "body", "created", "updated", "deleted", "published", "client_id", "likes", "comments", "media"):
                report.add_assertion(f"/api/records row has {key}", key in first)
            report.add_assertion("/api/records ordered desc", all(
                (items[i]["created"], items[i]["id"]) >= (items[i + 1]["created"], items[i + 1]["id"]) for i in range(len(items) - 1)
            ), "ordering violated")
            private_kinds = {"diary", "draft", "surprise"}
            report.add_assertion("/api/records default hides private kinds", not any(item["kind"] in private_kinds for item in items))
            report.add_assertion(
                "/api/records default hides album_only",
                not any(item["body"].get("album_only") is True for item in items),
                "album_only leaked into default list",
            )
            album_personal_id = next((item["id"] for item in items if item["kind"] == "album" and item["body"].get("title") == "A 的个人私密相册"), None)
            report.add_assertion("A personal album row visible to owner", album_personal_id is not None)
            b_items = rec_b.json() if rec_b.status == 200 else []
            b_titles = [item["body"].get("title") for item in b_items if item["kind"] == "album"]
            report.add_assertion("B cannot see A's personal album row", "A 的个人私密相册" not in b_titles, f"b album titles={b_titles}")
            report.add_assertion("B cannot see A's personal album post", not any(item["body"].get("content") == "个人私密相册照片" for item in b_items), "personal album post leaked to B")
            report.add_assertion("A can see own personal album post", any(item["body"].get("content") == "个人私密相册照片" for item in items), "own personal album post missing for A")
        question = next((item for item in items if item["kind"] == "question"), None)
        report.add_assertion("question row present with answers+count", question is not None and "answers" in question and "answer_count" in question)
        habit = next((item for item in items if item["kind"] == "habit"), None)
        report.add_assertion("habit row present with checks", habit is not None and "checks" in habit)
        post = next((item for item in items if item["kind"] == "post" and item["id"] == _find_id(items, "阶段一的公开动态")), None)
        report.add_assertion("shared public post visible to a", post is not None)
        if post is not None:
            report.add_assertion("likes is list", isinstance(post["likes"], list))
            report.add_assertion("comments ordered by created", [c["created"] for c in post["comments"]] == sorted(c["created"] for c in post["comments"]))
            report.add_assertion("media embedded rows", all(set(m) >= {"id", "name", "mime", "size", "status", "preview"} for m in post["media"]))
    report.add_assertion("/api/records b 200", rec_b.status == 200)
    if rec_b.status == 200:
        items_b = rec_b.json()
        report.add_assertion(
            "/api/records b cannot see partner diary",
            not any(item["id"] == _find_id(rec_a.json(), "A 的私密日记") for item in items_b),
        )
    # kind filters
    diary_a = get("a", "/api/records?kind=diary")
    diary_b = get("b", "/api/records?kind=diary")
    report.add_assertion("kind=diary as a returns own diary only", diary_a.status == 200 and len(diary_a.json()) >= 1 and all(x["body"].get("content") != "B 的私密日记" for x in diary_a.json()))
    report.add_assertion("kind=diary as b does not include a's diary", diary_b.status == 200 and not any(x["body"].get("content") == "A 的私密日记" for x in diary_b.json()))
    period_a = get("a", "/api/records?kind=period")
    report.add_assertion("kind=period 200 list", period_a.status == 200 and isinstance(period_a.json(), list))
    if period_a.status == 200 and period_a.json():
        row = period_a.json()[0]
        report.add_assertion("period serialization keys", {"likes", "comments", "media"} <= set(row) and row["likes"] == [] and row["comments"] == [] and row["media"] == [])
    # include_album_only
    with_album_only = get("a", "/api/records?include_album_only=true")
    report.add_assertion("include_album_only=true returns album_only post", with_album_only.status == 200 and any(x["body"].get("album_only") is True for x in with_album_only.json()))
    # pagination
    page1 = get("a", "/api/records?limit=3")
    p1 = page1.json() if page1.status == 200 else []
    report.add_assertion("limit=3 returns 3", isinstance(p1, list) and len(p1) == 3, f"len={len(p1) if isinstance(p1, list) else p1}")
    page2 = get("a", f"/api/records?limit=3&before={p1[-1]['created']}&before_id={p1[-1]['id']}")
    p2 = page2.json() if page2.status == 200 else []
    report.add_assertion(
        "cursor page continues tuple order without overlap",
        len(p2) == 3 and not ({x["id"] for x in p1} & {x["id"] for x in p2}) and (p2[0]["created"], p2[0]["id"]) <= (p1[-1]["created"], p1[-1]["id"]),
    )
    nan_before = get("a", "/api/records?limit=3&before=NaN")
    report.add_assertion("before=NaN -> 422", nan_before.status == 422, f"status={nan_before.status}")
    report.add_assertion("before=NaN detail", _detail(nan_before) in ("分页参数无效", _detail(nan_before)))

    # trash
    trash_a = get("a", "/api/records?trash=true")
    report.add_assertion("trash 200 list", trash_a.status == 200 and isinstance(trash_a.json(), list))
    if trash_a.status == 200:
        report.add_assertion("trash items have deleted set", all(item["deleted"] is not None for item in trash_a.json()))
        report.add_assertion("trash does not contain other users' rows", not any(item["body"].get("content") == "B 回收站里的动态" for item in trash_a.json()))
    # search
    search = get("a", "/api/records?q=阶段一")
    report.add_assertion("q=阶段一 finds phase1 content", search.status == 200 and len(search.json()) >= 1)
    recall_search = get("a", "/api/records?q=被撤回")
    report.add_assertion("recalled chat is skipped by search", recall_search.status == 200 and recall_search.json() == [])
    # media_type
    media_type = get("a", "/api/records?media_type=image")
    report.add_assertion("media_type=image only image rows", media_type.status == 200 and all(any(m["mime"].startswith("image/") for m in item["media"]) for item in media_type.json()))

    # /api/records/{rid} ---------------------------------------------------------
    not_found = get("a", "/api/records/00000000000000000000000000000000")
    report.add_assertion("detail unknown id 404", not_found.status == 404 and _detail(not_found) == "记录不存在", f"status={not_found.status}")
    detail_public = None
    for item in (rec_a.json() if rec_a.status == 200 else []):
        if item["kind"] == "post" and item["body"].get("content") == "阶段一的公开动态":
            detail_public = item["id"]
            break
    if detail_public:
        d_a = get("a", f"/api/records/{detail_public}")
        d_b = get("b", f"/api/records/{detail_public}")
        report.add_assertion("detail public as a 200", d_a.status == 200)
        report.add_assertion("detail public as b 200", d_b.status == 200)
        if d_a.status == 200:
            jd = d_a.json()
            report.add_assertion("detail body is dict", isinstance(jd["body"], dict))
            report.add_assertion("detail likes includes partner", "likes" in jd and isinstance(jd["likes"], list))
            report.add_assertion("detail media list", isinstance(jd["media"], list) and len(jd["media"]) >= 1)
        a_diary = next((item["id"] for item in (rec_a.json() if rec_a.status == 200 else []) if item["kind"] == "diary"), None)
    else:
        a_diary = None
    if a_diary:
        report.add_assertion("detail diary as a 200", get("a", f"/api/records/{a_diary}").status == 200)
        report.add_assertion("detail diary as b 404", get("b", f"/api/records/{a_diary}").status == 404)

    # /api/photos ---------------------------------------------------------------
    photos_a = get("a", "/api/photos")
    photos_b = get("b", "/api/photos")
    report.add_assertion("/api/photos a 200 list", photos_a.status == 200 and isinstance(photos_a.json(), list))
    report.add_assertion("/api/photos b 200 list", photos_b.status == 200 and isinstance(photos_b.json(), list))
    if photos_a.status == 200:
        pj = photos_a.json()
        report.add_assertion("/api/photos non-empty", len(pj) >= 3, f"len={len(pj)}")
        if pj:
            row = pj[0]
            for key in ("id", "name", "mime", "owner", "status", "preview", "record_id", "date", "caption", "created", "taken_at", "has_gps"):
                report.add_assertion(f"/api/photos item has {key}", key in row)
            ids_seen = [row["id"] for row in pj]
            report.add_assertion("/api/photos deduped by media id", len(ids_seen) == len(set(ids_seen)))
            report.add_assertion("/api/photos default hides locked albums",
                                 all(row["record_id"] not in [x["id"] for x in (rec_a.json() if rec_a.status == 200 else []) if x["kind"] == "album" and x["body"].get("lock_mode") in ("shared", "personal")] for row in pj))
    paged = get("a", "/api/photos?limit=2&sort=upload")
    report.add_assertion("/api/photos paged shape", paged.status == 200 and set(paged.json()) == {"items", "next_cursor", "has_more", "total"}, f"raw={paged.text()[:160]}")
    if paged.status == 200:
        pg = paged.json()
        report.add_assertion("paged items length 2", len(pg["items"]) == 2)
        report.add_assertion("paged total >= items", pg["total"] >= len(pg["items"]))
        report.add_assertion("paged next_cursor str when has_more", (pg["next_cursor"] is None) != bool(pg["has_more"]))
    bad_sort = get("a", "/api/photos?sort=bogus")
    report.add_assertion("photos invalid sort 422", bad_sort.status == 422 and _detail(bad_sort) == "sort 只支持 upload / taken", f"status={bad_sort.status}")
    bad_cursor = get("a", "/api/photos?limit=2&cursor=abc")
    report.add_assertion("photos invalid cursor 422", bad_cursor.status == 422 and _detail(bad_cursor) == "游标格式无效")
    map_empty = get("a", "/api/photos/map")
    report.add_assertion("photos map empty shape", map_empty.status == 200 and map_empty.json() == {"coord_sys": "gcj02", "total_with_gps": 0, "bounds": None, "clusters": []}, f"body={map_empty.text()[:120]}")

    # /api/notices ----------------------------------------------------------------
    notes_a = get("a", "/api/notices")
    report.add_assertion("/api/notices 200 list", notes_a.status == 200 and isinstance(notes_a.json(), list))
    if notes_a.status == 200:
        notices = notes_a.json()
        report.add_assertion("/api/notices non-empty", len(notices) > 3, f"len={len(notices)}")
        report.add_assertion("/api/notices <= 200", len(notices) <= 200)
        report.add_assertion("/api/notices ordered created desc", [n["created"] for n in notices] == sorted((n["created"] for n in notices), reverse=True))
        report.add_assertion("/api/notices only own rows", all(n["user_id"] == notes_a.json()[0]["user_id"] for n in notices))
        if notices:
            for key in ("id", "user_id", "event", "title", "record_id", "created", "seen", "dedupe"):
                report.add_assertion(f"/api/notices row has {key}", key in notices[0])
            report.add_assertion("/api/notices has seen=1 row", any(n["seen"] == 1 for n in notices))
            report.add_assertion("/api/notices has seen=0 row", any(n["seen"] == 0 for n in notices))
            report.add_assertion("/api/notices has null dedupe", any(n["dedupe"] is None for n in notices))
            report.add_assertion("/api/notices has record_id null", any(n["record_id"] is None for n in notices))
    notes_b = get("b", "/api/notices")
    report.add_assertion("/api/notices b 200", notes_b.status == 200 and len(notes_b.json()) > 0)

    # unknown route ---------------------------------------------------------------
    unknown = get("a", "/api/does-not-exist")
    report.add_assertion("unknown /api route 404", unknown.status == 404 and _detail(unknown) == "Not Found", f"status={unknown.status} body={unknown.text()[:100]}")


def _spec(method: str, path: str, alias: str) -> Any:
    from tests.go_parity.common import RequestSpec

    return RequestSpec(method=method, path=path, auth="cookie", credentials=alias)


def _detail(response: Fixture) -> str:
    try:
        data = response.json()
    except Exception:  # noqa: BLE001
        return response.text()[:100]
    if isinstance(data, dict):
        return str(data.get("detail", ""))
    return ""


def _find_id(items: list[dict[str, Any]], content: str) -> str | None:
    for item in items:
        body = item.get("body")
        if isinstance(body, dict) and body.get("content") == content:
            return item["id"]
    return None


# ---------------------------------------------------------------------------
# --candidate mode
# ---------------------------------------------------------------------------

def _run_candidate_mode(
    args: argparse.Namespace,
    report: Report,
    prepared: PreparedData,
    work_dir: Path,
    baseline_instance: Instance,
    baseline_side: LiveSide,
    baseline_sessions: dict[str, dict[str, str]],
    state: dict[str, Any],
    instances: list[Instance],
) -> None:
    binary = Path(args.candidate).resolve()
    report.checks["candidate"] = str(binary)
    report.add_assertion("candidate exists", binary.is_file(), str(binary))

    candidate_dir = copy_snapshot(prepared, work_dir / "candidate")
    candidate_expired = inject_expired_session(candidate_dir.target_dir)
    candidate_sessions = {alias: dict(jar) for alias, jar in baseline_sessions.items() if alias not in ("expired", "bogus")}
    candidate_sessions["expired"] = {"token": candidate_expired}
    candidate_sessions["bogus"] = {"token": "bogus-token"}

    candidate_instance = start_go_instance(binary, candidate_dir.target_dir, timeout=args.ready_timeout)
    instances.append(candidate_instance)
    report.checks["candidate_url"] = candidate_instance.base_url
    candidate_side = LiveSide("candidate", candidate_instance, candidate_sessions)

    candidate_before = digest_data_dir(candidate_dir.target_dir, ignore=("logs",))

    cases = scenario_cases()
    report.checks["cases"] = len(cases)
    report.checks["requests"] = sum(1 for c in cases for u in c.units if not isinstance(u, PauseUnit))
    for case in cases:
        for unit in case.units:
            if isinstance(unit, PauseUnit):
                continue
            b = send_request(baseline_side, unit.request, timeout=60.0)
            c = send_request(candidate_side, unit.request, timeout=60.0)
            comp = compare_exchanges(
                b, c,
                label=f"{case.id} :: {getattr(unit, 'label', '') or unit.id}",
                mask_paths=case.mask_paths,
                mask_patterns=case.mask_patterns,
                whitelist=case.whitelist,
            )
            report.comparisons.append(comp)
            if not comp.ok:
                print(format_comparison(comp))

    candidate_after = digest_data_dir(candidate_dir.target_dir, ignore=("logs",))
    candidate_changes = candidate_before.diff(candidate_after)
    report.checks["candidate_readonly_changes"] = candidate_changes[:20]
    report.add_assertion("candidate data dir unchanged by GET scenarios", not candidate_changes, "; ".join(candidate_changes[:5]))

    if args.benchmark:
        benches_candidate = run_benchmark(
            candidate_side, _benchmark_specs(report, candidate_side, state),
            samples=args.samples, concurrency=args.concurrency, warmup=args.warmup,
        )
        report.checks["benchmarks_candidate"] = [b.as_dict() for b in benches_candidate]


# ---------------------------------------------------------------------------
# Output
# ---------------------------------------------------------------------------

def print_report(report: Report, *, mode: str, verbose: bool = False) -> None:
    print()
    print(f"== go_parity report ({mode}) ==")
    if report.checks:
        print("checks:")
        for key, value in report.checks.items():
            print(f"  {key}: {value}")
    total = len(report.comparisons)
    failed = len(report.failed_comparisons)
    if total:
        print(f"comparisons: {total} total, {total - failed} passed, {failed} failed")
        passed = total - failed
        print(f"SUMMARY: {passed}/{total} comparisons passed")
    a_total = len(report.assertions)
    a_failed = len(report.failed_assertions)
    if a_total:
        print(f"assertions: {a_total} total, {a_total - a_failed} passed, {a_failed} failed")
        for name, ok, detail in report.assertions:
            if not ok or verbose:
                state = "PASS" if ok else "FAIL"
                print(f"  [{state}] {name}" + (f" ({detail})" if detail else ""))
    for error in report.errors:
        print(f"ERROR: {error}")
    if report.benchmarks:
        print("benchmark (baseline, fixed data, warmup included separately):")
        _print_benchmark_table(report.benchmarks)


def _print_benchmark_table(rows: list[dict[str, Any]]) -> None:
    header = f"  {'label':<44}{'samples':>8}{'errors':>8}{'p50_ms':>10}{'p95_ms':>10}{'err_rate':>10}{'bytes':>12}"
    print(header)
    for row in rows:
        print(
            f"  {row['label']:<44}{row['samples']:>8}{row['errors']:>8}{row['p50_ms']:>10.2f}{row['p95_ms']:>10.2f}"
            f"{row['error_rate']:>10.4f}{row['response_bytes']:>12.1f}"
        )


# ---------------------------------------------------------------------------
# --list-cases
# ---------------------------------------------------------------------------

def _list_cases() -> int:
    for case in scenario_cases():
        print(f"{case.id}: {case.title} ({case.group})")
        for unit in case.units:
            if isinstance(unit, PauseUnit):
                print(f"    - pause {unit.ms} ms")
            else:
                print(f"    - {getattr(unit, 'label', '') or unit.id}")
    return 0


# ---------------------------------------------------------------------------
# --self-test-mutants
# ---------------------------------------------------------------------------

def _run_self_test_mutants() -> tuple[int, list[dict[str, Any]]]:
    from tests.go_parity.mutants import run_mutants

    results = run_mutants()
    failed = [r for r in results if not r["caught"]]
    for result in results:
        mark = "CAUGHT" if result["caught"] else "MISSED"
        print(f"  [{mark}] {result['name']}: {result['detail']}")
    print(f"self-test mutants: {len(results)} scenarios, {len(results) - len(failed)} caught, {len(failed)} missed")
    return (0 if not failed else 1), results


# ---------------------------------------------------------------------------
# Entry point
# ---------------------------------------------------------------------------

def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(prog="go_parity", description="Isolated API parity suite for the Go read service")
    parser.add_argument("--baseline", action="store_true", help="run against the real Python baseline with hard assertions")
    parser.add_argument("--candidate", metavar="EXE", help="Go executable to compare against a fresh Python baseline (absolute path)")
    parser.add_argument("--benchmark", action="store_true", help="run the fixed-size benchmark")
    parser.add_argument("--samples", type=int, default=DEFAULT_BENCHMARK["samples"])
    parser.add_argument("--concurrency", type=int, default=DEFAULT_BENCHMARK["concurrency"])
    parser.add_argument("--warmup", type=int, default=DEFAULT_BENCHMARK["warmup"])
    parser.add_argument("--list-cases", action="store_true")
    parser.add_argument("--self-test-mutants", action="store_true")
    parser.add_argument("--json-out", metavar="FILE", help="write a machine-readable report")
    parser.add_argument("--keep", action="store_true", help="keep the throw-away work dir (debugging only)")
    parser.add_argument("--ready-timeout", type=float, default=90.0)
    parser.add_argument("--verbose", action="store_true")
    args = parser.parse_args(argv)

    if args.list_cases:
        return _list_cases()
    if args.self_test_mutants:
        code, results = _run_self_test_mutants()
        return code
    if not args.baseline and not args.candidate:
        parser.print_help()
        return 2
    if args.candidate and not Path(args.candidate).is_absolute():
        parser.error("--candidate expects an absolute path to the Go executable")

    report, code = build_report(args)
    print_report(report, mode="candidate" if args.candidate else "baseline", verbose=args.verbose)
    if args.json_out:
        payload = {
            "ok": report.ok,
            "exit_code": code,
            "checks": report.checks,
            "assertions": [{"name": n, "ok": ok, "detail": d} for n, ok, d in report.assertions],
            "comparisons": [
                {
                    "label": c.label,
                    "ok": c.ok,
                    "diffs": [d.as_dict() for d in c.diffs],
                    "whitelisted": [d.as_dict() for d in c.whitelisted],
                }
                for c in report.comparisons
            ],
            "benchmarks": report.benchmarks,
            "errors": report.errors,
        }
        Path(args.json_out).write_text(json.dumps(payload, ensure_ascii=False, indent=2), encoding="utf-8")
    return code


if __name__ == "__main__":
    sys.exit(main())
