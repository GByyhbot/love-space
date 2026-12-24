"""3.7.7 网络稳定性专项后端 SSE 回归测试。"""
import sqlite3

from app import db, event_routes


def test_sse_stream_closes_cleanly_on_sqlite_busy_and_unregisters_waiter(client_a, monkeypatch):
    def busy_probe(*args, **kwargs):
        raise sqlite3.OperationalError('database is locked')

    before = len(db._sse_waiters)
    monkeypatch.setattr(event_routes, '_sse_probe', busy_probe)

    with client_a.stream('GET', '/api/events') as res:
        assert res.status_code == 200
        assert res.headers.get('x-accel-buffering') == 'no'
        assert res.headers.get('x-content-type-options') == 'nosniff'
        body = ''.join(res.iter_text())

    assert 'retry: 3000' in body
    assert len(db._sse_waiters) == before
