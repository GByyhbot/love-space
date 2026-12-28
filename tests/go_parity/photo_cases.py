"""Extra live comparisons. Run python -m tests.go_parity.photo_cases --candidate PATH."""
import argparse
import hashlib
import tempfile
from contextlib import ExitStack, closing
from pathlib import Path

from .common import RequestSpec
from .comparator import compare_exchanges, format_comparison
from .fixture import (
    _love_db, _original_path, copy_snapshot, digest_data_dir, inject_expired_session,
    make_png, prepare_data, seed_data,
)
from .runner import (
    LiveSide, send_request, start_go_instance, start_python_instance, stop_instance,
)


def add_photos(seed, state):
    files = []
    originals = []
    with closing(_love_db(seed)) as db, db:
        for i, mid in enumerate([*state["album_photos"], state["shared_album_photo"]]):
            data = make_png(12, 12, (i, 80, 100)) + bytes(11000 + i * 100)
            files.append({"size": len(data), "digest": hashlib.sha256(data).hexdigest()})
            db.execute(
                "UPDATE media SET gps_lat=?,gps_lng=?,taken_at=?,size=? WHERE id=?",
                (31.2 + i * 0.00005, 121.5, 1700000000.0 + i * 0.25, len(data), mid),
            )
            row = db.execute("SELECT * FROM media WHERE id=?", (mid,)).fetchone()
            originals.append((_original_path(row, seed).relative_to(seed), data))
    return files, originals


def check_validation(sides):
    """Keep the 15 joint audit requests separate from the original 157."""
    cases = []
    for key in ("photos?limit", "records?limit", "photos/map?zoom"):
        for value in ("4", "4.0", "%204%20", "x"):
            spec = RequestSpec("GET", f"/api/{key}={value}", credentials="a")
            cases.append((spec, 422 if value == "x" else 200))
    cases.append((RequestSpec("GET", "/api/records?limit=x&include_album_only=x&before=x",
                              credentials="a"), 422))
    for path in ("by-ids", "duplicates"):
        cases.append((RequestSpec("POST", f"/api/photos/{path}", credentials="a",
                                  body=b"null", headers={"Content-Type": "application/json"}), 422))
    assert len(cases) == 15
    failures = []
    for spec, expected in cases:
        ref, candidate = [send_request(side, spec) for side in sides]
        result = compare_exchanges(ref, candidate, label=spec.path)
        if ref.status != expected:
            failures.append(f"{spec.path}: Python returned {ref.status}, expected {expected}")
        elif not result.ok:
            failures.append(format_comparison(result))
    if failures:
        raise AssertionError(f"{len(failures)}/15 validation failures\n" + "\n".join(failures))
    print("15/15 joint audit validation comparisons passed")

    for path in ("photos", "records"):
        for value, expected in (("4_0", 200), ("4_0.00", 200), ("4__0", 422), ("4.0_0", 422)):
            spec = RequestSpec("GET", f"/api/{path}?limit={value}", credentials="a")
            ref, candidate = [send_request(side, spec) for side in sides]
            assert ref.status == expected, (spec.path, ref.status)
            result = compare_exchanges(ref, candidate, label=spec.path)
            if not result.ok:
                raise AssertionError(format_comparison(result))
    print("8/8 decimal separator comparisons passed")


def run(root, binary):
    repo = Path(__file__).resolve().parents[2]
    seed = root / "seed"
    outcome = seed_data(repo, seed, extra_env={"RUN_WORKER": "false"})
    state = outcome.state
    first, second, private = state["album_photos"]
    files, originals = add_photos(seed, state)
    snapshot = prepare_data(seed, root / "snapshot")
    for path, data in originals:
        target = snapshot.target_dir / path
        target.parent.mkdir(parents=True, exist_ok=True)
        target.write_bytes(data)

    count = 0
    with ExitStack() as stack:
        sides = []
        before = {}
        for name in ("python", "go"):
            folder = copy_snapshot(snapshot, root / name).target_dir
            sessions = {k: dict(v) for k, v in outcome.baseline_cookies.items()}
            sessions["expired"] = {"token": inject_expired_session(folder)}
            instance = (start_python_instance(repo, folder) if name == "python"
                        else start_go_instance(binary, folder))
            stack.callback(stop_instance, instance)
            sides.append(LiveSide(name, instance, sessions))
            before[folder] = digest_data_dir(folder, ignore=("logs",))

        def check(path, body=None, user="b", expected=200, **kwargs):
            nonlocal count
            spec = RequestSpec("GET" if body is None else "POST", "/api/photos" + path,
                               json_body=body, credentials=user, **kwargs)
            ref, candidate = [send_request(side, spec) for side in sides]
            result = compare_exchanges(ref, candidate, label=f"{user} {path}")
            if not result.ok:
                raise AssertionError(format_comparison(result))
            if ref.status != expected:
                raise AssertionError((path, ref.status, expected))
            count += 1
            return ref.json()

        plain = state["album_plain"]
        personal = state["album_personal"]
        for zoom in (4, 16, 20):
            points = check(f"/map?album={plain}&zoom={zoom}&min_lng=121.501")
            assert points["total_with_gps"] == 2
            assert points["clusters"][0]["photo_ids"] == [second, first]
        assert check("/map?album=" + personal)["total_with_gps"] == 0
        assert check("/map?album=" + personal, user="a")["total_with_gps"] == 1
        assert check("/map?max_lng=121.501")["total_with_gps"] == 0
        check("?sort=upload&sort=", expected=422)
        check("/map?min_lat=x&zoom=y", expected=422)
        check("/by-ids", [], expected=422)
        check("/duplicates", {"files": [dict(files[0], size=1.0)]}, expected=422)
        page = check(f"?album={plain}&sort=taken&limit=1")
        assert page["items"][0]["id"] == second
        tail = check(f"?album={plain}&sort=taken&limit=1&cursor=" + page["next_cursor"])
        assert tail["items"][0]["id"] == first
        for user in ("a", "b"):
            picked = check("/by-ids", {"ids": [private, first, "missing", second,
                                               state["shared_album_photo"], first]}, user)
            assert [p["id"] for p in picked] == [second, first, first]
            assert all("_gps_lat" not in p and "_gps_lng" not in p for p in picked)
            hits = check("/duplicates", {"files": files}, user)
            assert hits == {"complete": True, "duplicates": sorted(f["digest"] for f in files[:2])}
        assert check("/by-ids", {"ids": ["missing"] * 500 + [first]}) == []
        check("/duplicates", {"files": [files[0]] * 101}, expected=422)
        check("/duplicates", {"files": [dict(files[0], size=True)]}, expected=422)
        for path, body in [("/map", None), ("/by-ids", {"ids": [first]}), ("/duplicates", {"files": files})]:
            for user in (None, "expired"):
                check(path, body, user, 401)
            if body:
                check(path, body, expected=403, headers={"Origin": "https://outside.invalid"})
                check(path, body, expected=403, headers={"X-Love-Space": "0"})
        check_validation(sides)
        for folder, digest in before.items():
            changes = digest.diff(digest_data_dir(folder, ignore=("logs",)))
            if changes:
                raise AssertionError((folder.name, changes))
    print(f"{count} extra photo comparisons passed, both data directories unchanged")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="love-photo-cases-") as tmp:
        run(Path(tmp), args.candidate.resolve())
