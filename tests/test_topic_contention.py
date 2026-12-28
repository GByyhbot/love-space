import sqlite3
import threading
from concurrent.futures import ThreadPoolExecutor

from app.db import ensure_push_topic


def test_concurrent_first_topic(tmp_path):
    path = tmp_path / 'synthetic.db'
    barrier = threading.Barrier(8, timeout=15)
    with sqlite3.connect(path) as db:
        db.execute('PRAGMA journal_mode=WAL')
        db.execute('CREATE TABLE push_topics(user_id TEXT PRIMARY KEY, topic TEXT UNIQUE, created REAL)')
    db.close()

    def provision(_):
        conn = sqlite3.connect(path, timeout=15)
        conn.row_factory = sqlite3.Row
        # All workers observe a missing row before any insert can proceed.
        arrived = False
        def trace(sql):
            nonlocal arrived
            if sql.startswith('INSERT INTO push_topics') and not arrived:
                arrived = True
                barrier.wait()
        conn.set_trace_callback(trace)
        try:
            with conn:
                topic = ensure_push_topic(conn, 'a')
            assert arrived and not barrier.broken
            return topic
        finally:
            conn.close()

    with ThreadPoolExecutor(8) as pool:
        topics = list(pool.map(provision, range(8)))
    assert len(set(topics)) == 1
    conn = sqlite3.connect(path)
    conn.row_factory = sqlite3.Row
    try:
        before = tuple(conn.execute('SELECT * FROM push_topics').fetchone())
        assert before[1] == ensure_push_topic(conn, 'a') == topics[0]
        assert tuple(conn.execute('SELECT * FROM push_topics').fetchone()) == before
        assert ensure_push_topic(conn, 'b') != topics[0]
    finally:
        conn.close()
