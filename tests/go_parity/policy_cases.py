"""Live policy checks on disposable copies, isolated from the read-only comparison."""
import re
from contextlib import ExitStack, closing

from .common import RequestSpec
from .comparator import compare_exchanges, format_comparison
from .fixture import _love_db, copy_snapshot
from .version_cases import check_versions
from .runner import LiveSide, send_request, start_go_instance, start_python_instance, stop_instance


def seed_writes(folder, users):
    with closing(_love_db(folder)) as db, db:
        for tag, uid in users.items():
            db.execute("INSERT INTO comments VALUES(?,?,?,?,?)",
                       ("comment-" + tag, tag + "-open-post", uid, "own", 1))
            db.execute("INSERT INTO notices(id,user_id,event,title,created) VALUES(?,?,'peer','test',1)",
                       ("note-" + tag, uid))
            db.execute("INSERT INTO channels(id,owner,kind,name,config,events,enabled) "
                       "VALUES(?,?,'wecom','offline','{}','[]',0)", ("channel-" + tag, uid))
            db.execute("INSERT INTO deliveries(id,notice_id,channel_id,status,attempts,next_at,error) "
                       "VALUES(?,?,?,'failed',3,1,'offline')",
                       ("delivery-" + tag, "note-" + tag, "channel-" + tag))


def state(folder):
    with closing(_love_db(folder)) as db:
        return [tuple(r) for r in db.execute(
            "SELECT c.id,c.owner,d.status,d.attempts,d.error FROM channels c "
            "LEFT JOIN deliveries d ON c.id=d.channel_id WHERE c.id IN ('channel-a','channel-b') "
            "ORDER BY c.id")]


def run_policy(root, repo, binary, snapshot, cookies, users):
    from .route_inventory import collect

    base, full = collect(False), collect(True)
    hpp = sorted(k for k in full.keys() - base.keys()
                 if not k.startswith("MOUNT "))
    assert len(hpp) == 18
    count = 0
    for flag, enabled in ((" Off ", False), ("1", True)):
        with ExitStack() as stack:
            sides, folders = [], []
            for name, start, source in (("python", start_python_instance, repo),
                                        ("go", start_go_instance, binary)):
                folder = copy_snapshot(snapshot, root / f"policy-{name}-{enabled}").target_dir
                seed_writes(folder, users)
                instance = start(source, folder, extra_env={
                    "WATCH_SERVER_HPP": flag,
                    "LOVE_VERSION": "v4.2.1-7-gabcdef0" if enabled else "3.8.7",
                    "LOVE_BUILD": "abcdef0-20261230",
                    "LOVE_APK_VERSION": "v3.8.7-1-gabcdef0" if enabled else "3.8.7",
                    "APK_GITHUB_REPO": "GByyhbot/love-space",
                    "APK_ASSET_NAME": "app-arm64-v8a-release.apk",
                    "APK_PROXY_PREFIX": "https://mirror.example/" if enabled else "",
                })
                stack.callback(stop_instance, instance)
                sides.append(LiveSide(name, instance, cookies))
                folders.append(folder)

            check_versions(sides, enabled)

            def check(method, path, user, status, headers=None, body=None):
                nonlocal count
                spec = RequestSpec(method, path, credentials=user, headers=headers or {}, json_body=body)
                ref, go = [send_request(side, spec) for side in sides]
                assert ref.status == status, (method, path, ref.status, status)
                comparison = compare_exchanges(ref, go, label=method + " " + path)
                if not comparison.ok:
                    raise AssertionError(format_comparison(comparison))
                count += 1

            for key in hpp:
                method, path = key.split(" ", 1)
                check(method, re.sub(r"\{[^}]+\}", "test", path), None, 401 if enabled else 404)
            check("GET", "/api/watch/image", None, 401)
            check("POST", "/api/proxy", None, 401)
            for who in ("a", "b", None):
                check("POST", "/api/proxy", who, 403, {"Origin": "https://invalid.example"})

            def assert_ownership(owner, seen, deleted):
                for folder in folders:
                    with closing(_love_db(folder)) as db:
                        row = db.execute("SELECT seen FROM notices WHERE id=? AND user_id=?",
                                         ("note-" + owner, users[owner])).fetchone()
                        assert row and row[0] == seen
                        record = db.execute("SELECT deleted IS NOT NULL FROM records "
                                            "WHERE id=? AND author=?",
                                            (owner + "-private-1-post", users[owner])).fetchone()
                        assert record and record[0] == deleted

            expected = [("channel-" + tag, users[tag], "failed", 3, "offline") for tag in "ab"]
            for owner, other in (("a", "b"), ("b", "a")):
                notice = f"/api/notices/note-{owner}/read"
                post = f"/api/records/{owner}-private-1-post"
                assert_ownership(owner, 0, False)
                comment = f"/api/comments/comment-{owner}"
                check("DELETE", comment, other, 404)
                check("POST", post + "/comments", other, 404, body={"content": "blocked"})
                check("POST", post + "/like", other, 404)
                for folder in folders:
                    with closing(_love_db(folder)) as db:
                        assert db.execute("SELECT count(*) FROM comments WHERE id=?",
                                          ("comment-" + owner,)).fetchone()[0] == 1
                        for table in ("likes", "comments"):
                            assert not db.execute(f"SELECT 1 FROM {table} WHERE record_id=?",
                                                  (owner + "-private-1-post",)).fetchone()
                check("DELETE", comment, owner, 200)
                check("POST", notice, other, 404)
                check("DELETE", post, other, 404)
                assert_ownership(owner, 0, False)
                check("POST", notice, owner, 200)
                check("DELETE", post, owner, 200)
                assert_ownership(owner, 1, True)
                check("POST", post + "/restore", other, 404)
                check("POST", post + "/purge", other, 404)
                assert_ownership(owner, 1, True)
                check("POST", post + "/restore", owner, 200)
                assert_ownership(owner, 1, False)

                retry = f"/api/deliveries/delivery-{owner}/retry"
                channel = f"/api/channels/channel-{owner}"
                for actor, code in ((other, 200), ("expired", 401), (None, 401)):
                    check("POST", retry, actor, code)
                    check("DELETE", channel, actor, code)
                    for folder in folders:
                        assert state(folder) == expected
                check("POST", retry, owner, 200)
                expected[0] = ("channel-" + owner, users[owner], "pending", 0, None)
                for folder in folders:
                    assert state(folder) == expected
                check("DELETE", channel, owner, 200)
                expected.pop(0)
                for folder in folders:
                    assert state(folder) == expected
            # Expire both previously successful logins. Every protected write must
            # stop at authentication before parsing the request or performing I/O.
            for folder in folders:
                with closing(_love_db(folder)) as db, db:
                    db.execute("UPDATE sessions SET expires=1")
            active = full if enabled else base
            writes = [key for key, (_, auth) in active.items()
                      if auth == "登录" and key.split()[0] in {"POST", "PUT", "DELETE", "PATCH"}]
            assert len(writes) == (82 if enabled else 76), len(writes)
            for key in sorted(writes):
                method, path = key.split(" ", 1)
                for actor in ("a", "b"):
                    check(method, re.sub(r"\{[^}]+\}", "123", path), actor, 401)
            print(f"HPP={enabled}: {len(writes)} protected writes, both sessions expired")
    print(f"PASS {count} Origin, HPP and owner-scoped write comparisons")
