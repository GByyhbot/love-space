"""回归测试（3.8.4）：/api/peer/track 与 /api/peer/usage-daily 非法日历日期返回 422。"""
import pytest


@pytest.mark.parametrize('path', ['/api/peer/track', '/api/peer/usage-daily'])
@pytest.mark.parametrize('bad_date', ['2026-02-31', '2026-13-01', '2026-00-10', '2026-99-99'])
def test_peer_invalid_calendar_date_returns_422(client_a, path, bad_date):
    r = client_a.get(path, params={'date': bad_date})
    assert r.status_code == 422, f'{path}?date={bad_date} -> {r.status_code}: {r.text}'


@pytest.mark.parametrize('path', ['/api/peer/track', '/api/peer/usage-daily'])
def test_peer_valid_calendar_date_returns_200(client_a, client_b, path):
    r = client_a.get(path, params={'date': '2026-02-28'})
    assert r.status_code == 200, f'{path} -> {r.status_code}: {r.text}'
    assert r.json()['date'] == '2026-02-28'
