"""Live account isolation checks. Only disposable, independently cloned databases."""
import argparse
import hashlib
import json
import tempfile
from contextlib import ExitStack, closing
from pathlib import Path

from .common import RequestSpec
from .comparator import compare_exchanges
from .fixture import (
    ADMIN, PARTNER, PASSWORD, SeedServer, Writer, _love_db, _original_path,
    copy_snapshot, digest_data_dir, inject_expired_session, make_png, prepare_data,
)
from .runner import LiveSide, send_request, start_go_instance, start_python_instance, stop_instance

REPO = Path(__file__).resolve().parents[2]
PUBLIC = {"a-open", "b-open"}
ROUTES = {
    "/api/me": None,
    "/api/records": None,
    "/api/records/a-private": None,
    "/api/notices": None,
    "/api/photos": None,
    "/api/photos/map": None,
    "/api/photos/by-ids": {"ids": ["a-private-1"]},
    "/api/photos/duplicates": {"files": [{"size": 1, "digest": "0" * 64}]},
}


def seed_accounts(root):
    seed = root / "seed"
    with SeedServer(REPO, seed) as server:
        a, b = [Writer(server.base_url, None, tag) for tag in "ab"]
        a.request("POST", "/api/setup", json_body={**ADMIN, "password": PASSWORD})
        invite = a.json("POST", "/api/invite")
        b.request("POST", "/api/join", json_body={**PARTNER, "password": PASSWORD,
                                                 "token": invite["token"]})
        cookies = {w.tag: w.session.cookie_dict() for w in (a, b)}
        users = {w.tag: w.json("GET", "/api/me")["user"]["id"] for w in (a, b)}
    assert users["a"] != users["b"]
    cookies["expired"] = {"token": inject_expired_session(seed)}
    cookies["unknown"] = {"token": "not-issued"}
    files = {}
    originals = {}

    # Fixed timestamps and same-size originals make album selection, pagination
    # and digest matching observable without using any actual user files.
    with closing(_love_db(seed)) as db, db:
        def record(rid, kind, body, ts, deleted=None):
            db.execute("INSERT INTO records(id,kind,author,body,created,updated,published,deleted) "
                       "VALUES(?,?,?,?,?,?,?,?)", (rid, kind, users[rid[0]], json.dumps(body),
                                                  ts, ts, ts, deleted))

        for n, tag in enumerate("ab"):
            ts = 1700000000 + n * 100
            record(tag + "-private", "album", {"lock_mode": "personal"}, ts)
            record(tag + "-shared", "album", {"lock_mode": "shared"}, ts + 1)
            for i, suffix in enumerate(["open", "private-1", "private-2", "shared", "deleted", "orphan"]):
                mid = f"{tag}-{suffix}"
                data = make_png(10, 10, (10 + n, 20 + i, 100)).ljust(4096, b"\0")
                digest = hashlib.sha256(data).hexdigest()
                files[mid] = {"size": len(data), "digest": digest}
                db.execute(
                    "INSERT INTO media(id, owner, name, mime, size, ext, status, created, attached, "
                    "zone, taken_at, gps_lat, gps_lng) VALUES(?,?,?,'image/png',?,'.png','ready',?,"
                    "1,'album',?,?,?)",
                    (mid, users[tag], mid + ".png", len(data), ts + i, ts - i, -20.0 - n, -50.0 - i),
                )
                row = db.execute("SELECT * FROM media WHERE id=?", (mid,)).fetchone()
                originals[_original_path(row, seed).relative_to(seed)] = data
                if suffix == "orphan":
                    continue
                album = tag + "-private" if suffix.startswith("private") else (
                    mid if suffix == "shared" else "")
                record(mid + "-post", "post",
                       {"album": album, "media": [mid], "content": mid + " caption"},
                       ts + 10 + i, ts + 20 if suffix == "deleted" else None)
    assert len({f["digest"] for f in files.values()}) == len(files)
    snap = prepare_data(seed, root / "snapshot")
    for path, data in originals.items():
        target = snap.target_dir / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)
    return snap, cookies, users, files


def run(root, binary):
    snap, cookies, users, files = seed_accounts(root)
    counts = {}
    with ExitStack() as stack:
        sides, before = [], {}
        for label in ("python", "go"):
            folder = copy_snapshot(snap, root / label).target_dir
            instance = (start_python_instance(REPO, folder) if label == "python"
                        else start_go_instance(binary, folder))
            stack.callback(stop_instance, instance)
            sides.append(LiveSide(label, instance, cookies))
            before[folder] = digest_data_dir(folder)

        def check(group, user, path, body=None, status=200, headers=None):
            req = RequestSpec("GET" if body is None else "POST", path, json_body=body,
                              credentials=user, headers=headers or {})
            ref, go = [send_request(side, req) for side in sides]
            assert ref.status == status and go.status == status, (group, path, ref.status, go.status)
            assert compare_exchanges(ref, go).ok, (group, path)
            if status == 401:
                assert go.json() == {"detail": "请先登录"}
                assert go.headers["cache-control"] == "no-store"
            counts[group] = counts.get(group, 0) + 1
            return go.json()

        for path, body in ROUTES.items():
            for user in (None, "expired", "unknown"):
                check("authentication", user, path, body, 401)

        for tag, other in [("a", "b"), ("b", "a")]:
            own, hidden = tag + "-private", other + "-private"
            inside = {own + "-1", own + "-2"}
            visible = check("photos", tag, "/api/photos")
            assert {p["id"] for p in visible} == PUBLIC
            assert {p["owner"] for p in visible} == set(users.values())
            assert check("photos", tag, "/api/photos?album=" + hidden) == []
            assert {p["id"] for p in check("photos", tag, "/api/photos?album=" + own)} == inside
            shared = check("photos", tag, "/api/photos?album=" + other + "-shared")
            assert [p["id"] for p in shared] == [other + "-shared"]

            for path, expected in [("", PUBLIC), ("?album=" + own, inside),
                                   ("?album=" + hidden, set()), ("?album=" + other + "-shared", {other + "-shared"})]:
                result = check("map", tag, "/api/photos/map" + path)
                assert result["total_with_gps"] == len(expected)
                assert {mid for c in result["clusters"] for mid in c["photo_ids"]} == expected
                if not expected:
                    assert result["bounds"] is None and not result["clusters"]
                elif expected == PUBLIC:
                    assert result["bounds"] == {"min_lat": -21.0, "max_lat": -20.0,
                                                "min_lng": -50.0, "max_lng": -50.0}
            assert check("map", tag, "/api/photos/map?max_lng=-50.5")["total_with_gps"] == 0

            picked = check("by_ids", tag, "/api/photos/by-ids", {"ids": [*files, "absent", "a-open"]})
            assert [p["id"] for p in picked] == ["b-open", "a-open", "a-open"]
            assert all("gps_lat" not in json.dumps(p) and "gps_lng" not in json.dumps(p) for p in picked)
            denied = [mid for mid in files if mid not in PUBLIC]
            assert check("by_ids", tag, "/api/photos/by-ids", {"ids": denied}) == []
            for requested, expected in [(list(files), PUBLIC), (denied, set())]:
                result = check("duplicates", tag, "/api/photos/duplicates",
                               {"files": [files[mid] for mid in requested]})
                assert result == {"complete": True, "duplicates": sorted(files[m]["digest"] for m in expected)}

            for sort in ("upload", "taken"):
                query = f"/api/photos?sort={sort}&limit=1"
                page = check("cursor", tag, query + "&album=" + own)
                cursor = page["next_cursor"]
                assert page["total"] == 2 and cursor and page["has_more"]
                tail = check("cursor", tag, query + "&album=" + own + "&cursor=" + cursor)
                assert {p["id"] for p in page["items"] + tail["items"]} == inside
                replay = check("cursor", other, query + "&album=" + own + "&cursor=" + cursor)
                assert replay == {"items": [], "next_cursor": None, "has_more": False, "total": 0}
                for album, allowed in [("", PUBLIC), (hidden, {hidden + "-1", hidden + "-2"})]:
                    reused = check("cursor", other, query + "&album=" + album + "&cursor=" + cursor)
                    assert reused["total"] == len(allowed)
                    assert all(p["id"] in allowed for p in reused["items"])
                check("cursor", "expired", query + "&cursor=" + cursor, status=401)

            for rid in (hidden, hidden + "-1-post"):
                assert check("records", tag, "/api/records/" + rid, status=404) == {"detail": "记录不存在"}
                assert check("records", other, "/api/records/" + rid)["id"] == rid
            for suffix in ("", "?kind=post&include_album_only=true", "?author=" + users[other],
                           "?kind=post&before=1800000000&before_id=" + hidden + "-1-post"):
                records = check("records", tag, "/api/records" + suffix)
                assert hidden not in json.dumps(records)

            def cookie(last):
                return {"Cookie": f"love_session={cookies[tag]['love_session']}; love_session={last}"}

            check("cookie", None, "/api/me", status=401, headers=cookie(cookies["expired"]["token"]))
            for invalid in ("", "invalid,value"):
                check("cookie", None, "/api/me", status=401, headers=cookie(invalid))
            identity = check("cookie", None, "/api/me", headers=cookie(cookies[other]["love_session"]))
            assert identity["user"]["id"] == users[other]
            repeated = check("query", tag, f"/api/records?kind=album&kind=post&author={users[other]}&author={users[tag]}")
            assert repeated and all(r["author"] == users[tag] and r["kind"] == "post" for r in repeated)
            assert check("query", tag, f"/api/photos?album={own}&album={hidden}") == []
            assert check("query", tag, f"/api/photos/map?album={own}&album={hidden}")["bounds"] is None
            check("query", tag, "/api/photos?limit=1&cursor=&cursor=bad", status=422)
        for folder, digest in before.items():
            assert not digest.diff(digest_data_dir(folder)), folder.name
    print(f"PASS {sum(counts.values())} dual isolation checks {counts}, both snapshots unchanged")
    # Import after defining ROUTES to avoid a cycle with the route scanner.
    from .policy_cases import run_policy
    run_policy(root, REPO, binary, snap, cookies, users)


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", type=Path, required=True)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="love-isolation-") as tmp:
        run(Path(tmp), args.candidate.resolve())
