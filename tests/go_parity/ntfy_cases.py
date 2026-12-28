"""Live initialization checks on disposable copies, separate from the read-only matrix."""
import argparse
import re
import sqlite3
import tempfile
import time
from concurrent.futures import ThreadPoolExecutor
from contextlib import closing, contextmanager
from pathlib import Path

from .common import RequestSpec
from .comparator import compare_exchanges
from .fixture import copy_snapshot, digest_data_dir, prepare_data, seed_data
from .runner import LiveSide, send_request, start_go_instance, start_python_instance, stop_instance

REPO = Path(__file__).resolve().parents[2]
SERVER = "https://notify.invalid"


def state(folder):
    with closing(sqlite3.connect((folder / "love.db").as_uri() + "?mode=ro", uri=True)) as db:
        topics = {uid: (value, created) for uid, value, created in
                  db.execute("SELECT user_id, topic, created FROM push_topics")}
        rest = tuple(line for line in db.iterdump() if not line.startswith('INSERT INTO "push_topics"'))
    return topics, rest


@contextmanager
def running(folder, binary=None, enabled=True):
    env = {"NTFY_ENABLED": str(int(enabled)), "NTFY_SERVER": SERVER}
    instance = (start_go_instance(binary, folder, extra_env=env) if binary else
                start_python_instance(REPO, folder, extra_env=env))
    try:
        assert instance.announcement == f"listen=127.0.0.1:{instance.port}"
        yield instance
    finally:
        stop_instance(instance)


def run(root, binary):
    seed = root / "seed"
    outcome = seed_data(REPO, seed, phase1_only=True)
    snapshot = prepare_data(seed, root / "snapshot")
    py = copy_snapshot(snapshot, root / "python").target_dir
    go = copy_snapshot(snapshot, root / "go").target_dir
    uid = outcome.state["user_a"]

    def me(instance, user="a"):
        side = LiveSide(instance.kind, instance, outcome.baseline_cookies)
        response = send_request(side, RequestSpec("GET", "/api/me", credentials=user))
        assert response.status == (200 if user else 401)
        return response

    def check_new(folder, response, start):
        body = response.json()
        assert body["ntfy_server"] == SERVER
        topic = body["ntfy_topic"]
        assert re.fullmatch(r"[A-Za-z0-9_-]{32}", topic)
        rows, _ = state(folder)
        assert set(rows) == {uid} and rows[uid][0] == topic
        assert start <= rows[uid][1] <= time.time()
        return rows

    # Evaluate the Python side effect directly, then reuse its exact token in Go.
    with running(py) as instance:
        assert not state(py)[0]
        start = time.time()
        reference = me(instance)
        expected = check_new(py, reference, start)
        assert compare_exchanges(reference, me(instance)).ok
    existing = prepare_data(py, root / "existing").target_dir
    with running(existing, binary) as instance:
        assert compare_exchanges(reference, me(instance)).ok
        assert state(existing)[0] == expected

    original, rest = state(go)
    assert not original
    before = digest_data_dir(go)
    with running(go, binary, enabled=False) as instance:
        body = me(instance).json()
        assert body["ntfy_topic"] is None and body["ntfy_server"] is None
    assert not before.diff(digest_data_dir(go))

    # Two independent Go processes contend for one missing user. No worker or
    # startup task may provision it. All callers must see the committed value.
    with running(go, binary) as first, running(go, binary) as second:
        me(first, None)
        assert not before.diff(digest_data_dir(go))
        start = time.time()
        with ThreadPoolExecutor(max_workers=8) as pool:
            results = list(pool.map(me, [first, second] * 8))
        rows = check_new(go, results[0], start)
        assert all(compare_exchanges(results[0], result).ok for result in results)
    assert state(go) == (rows, rest)
    persisted = digest_data_dir(go)
    with running(go, binary) as restarted:
        assert compare_exchanges(results[0], me(restarted)).ok
        assert state(go) == (rows, rest)
    assert not persisted.diff(digest_data_dir(go))

    # The Python baseline must consume the Go-created row verbatim, including
    # after a second startup. No dynamic field is masked for this comparison.
    mirror = prepare_data(go, root / "mirror").target_dir
    for _ in range(2):
        with running(mirror) as instance:
            assert compare_exchanges(results[0], me(instance)).ok
            assert state(mirror)[0] == rows
    print("PASS: stdout, disabled, existing, missing, 16 calls / 2 processes, restart, Python round trip")


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--candidate", required=True, type=Path)
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="love-ntfy-") as tmp:
        run(Path(tmp), args.candidate.resolve())
