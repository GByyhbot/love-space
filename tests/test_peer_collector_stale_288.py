"""L2 定位断联检测后端护栏（2026-11-29 施工令）。

覆盖：
1. /api/peer/collector-state 鉴权、校验、持久读写、未上报默认 None 休眠；
2. EVENTS 允许 peer_alert 写入企业微信通道；db.notice 精准发本人不发伴侣；quiet 静默窗保留；
3. 四项武装条件逐条反证（任一不满足绝不告警）；
4. 日间 (07:00-23:00 45m) vs 夜间 (90m) 阈值边界；
5. 文案分型（state_updated 同步停 vs 仅 updated 停）；
6. 武装锁防刷屏（首报 1 条、未恢复满 12h 复报 1 条、此后不再报）；
7. 新点位 <300s 恢复自动销警（重武装 + 补发含中断时长通知 + 下次再断能复触发）；
8. worker.maintenance() 步骤隔离（_check_peer_collector_stale 异常不影响其它维护步）。
"""
import datetime as dt
import json
from zoneinfo import ZoneInfo

import pytest
from fastapi.testclient import TestClient

from app import db, peer, worker
from app.main import EVENTS, app

HEADERS = {'X-Love-Space': '1'}
TZ = ZoneInfo('Asia/Shanghai')


def _ts(year, month, day, hour, minute=0):
    return dt.datetime(year, month, day, hour, minute, tzinfo=TZ).timestamp()


def _uid(client):
    return client.get('/api/me').json()['user']['id']


@pytest.fixture
def anon():
    with TestClient(app, base_url='https://testserver') as c:
        yield c


@pytest.fixture(autouse=True)
def _clean_peer_l2(client_a, client_b):
    db.init()
    uid_a = _uid(client_a)
    uid_b = _uid(client_b)
    with db.connect() as c:
        if db.setting(c, 'space') is None:
            db.set_setting(c, 'space', {'name': '测试', 'since': '', 'timezone': 'Asia/Shanghai'})
        saved_settings = {u: peer.load_settings(c, u) for u in (uid_a, uid_b)}
        for u in (uid_a, uid_b):
            c.execute('DELETE FROM app_state WHERE key IN (?, ?)',
                      (peer.collector_expected_key(u), peer.collector_stale_state_key(u)))
            c.execute('DELETE FROM peer_location_latest WHERE user=?', (u,))
        c.execute("DELETE FROM notices WHERE event='peer_alert'")
        c.execute("DELETE FROM channels WHERE name LIKE 'l2-test-%'")
    yield
    with db.connect() as c:
        for u, st in saved_settings.items():
            peer.save_settings(c, u, st)
            c.execute('DELETE FROM app_state WHERE key IN (?, ?)',
                      (peer.collector_expected_key(u), peer.collector_stale_state_key(u)))
            c.execute('DELETE FROM peer_location_latest WHERE user=?', (u,))
        c.execute("DELETE FROM notices WHERE event='peer_alert'")
        c.execute("DELETE FROM channels WHERE name LIKE 'l2-test-%'")


def _arm_user(c, uid, *, updated_ts, state_updated_ts=None, expected=True, policy=None):
    if policy is None:
        policy = {'location_level': 'exact', 'global_off': False, 'paused_until': None}
    peer.save_settings(c, uid, {'policy': policy})
    if expected is not None:
        peer.save_collector_expected(c, uid, expected, now_ts=updated_ts)
    if updated_ts is not None:
        c.execute(
            'INSERT INTO peer_location_latest(user,lat,lng,acc,speed,updated,state_updated) '
            'VALUES (?,?,?,?,?,?,?) '
            'ON CONFLICT(user) DO UPDATE SET updated=excluded.updated,state_updated=excluded.state_updated',
            (uid, 36.66, 101.52, 10.0, 0.0, updated_ts, state_updated_ts),
        )


def _alerts_for(c, uid):
    return c.execute(
        "SELECT id, user_id, title FROM notices WHERE event='peer_alert' AND user_id=? ORDER BY created",
        (uid,),
    ).fetchall()


# ── 1. 端点与渠道白名单 ─────────────────────────────────────────────────

def test_collector_state_endpoint_and_wecom_channel(anon, client_a, client_b):
    assert anon.get('/api/peer/collector-state').status_code == 401
    assert anon.put('/api/peer/collector-state', headers=HEADERS, json={'expected': True}).status_code == 401

    r0 = client_a.get('/api/peer/collector-state')
    assert r0.status_code == 200
    assert r0.json() == {'expected': None, 'updated_at': None}

    assert client_a.put('/api/peer/collector-state', headers=HEADERS, json={'expected': 'yes'}).status_code == 422

    r1 = client_a.put('/api/peer/collector-state', headers=HEADERS, json={'expected': True})
    assert r1.status_code == 200
    body = r1.json()
    assert body['expected'] is True and isinstance(body['updated_at'], float) and body['updated_at'] > 0

    r2 = client_a.get('/api/peer/collector-state')
    assert r2.status_code == 200 and r2.json()['expected'] is True

    assert 'peer_alert' in EVENTS
    rc = client_a.post('/api/channels', headers=HEADERS, json={
        'kind': 'wecom',
        'name': 'l2-test-wecom',
        'config': {'url': 'https://qyapi.weixin.qq.com/cgi-bin/webhook/send?key=dummy-only'},
        'events': ['peer_alert'],
        'enabled': True,
        'quiet_start': 22,
        'quiet_end': 8,
    })
    assert rc.status_code == 200, rc.text

    uid_a, uid_b = _uid(client_a), _uid(client_b)
    now_day = _ts(2026, 11, 29, 14, 50)
    with db.connect() as c:
        _arm_user(c, uid_a, updated_ts=now_day - 80 * 60, state_updated_ts=now_day - 80 * 60)
        actions = peer.check_collector_stale(c, now_day)
        assert len(actions) == 1
        assert len(_alerts_for(c, uid_a)) == 1
        assert len(_alerts_for(c, uid_b)) == 0, '精准发机主本人，绝不发给伴侣'
        deliv = c.execute(
            'SELECT d.status, ch.owner FROM deliveries d JOIN channels ch ON d.channel_id=ch.id '
            "JOIN notices n ON d.notice_id=n.id WHERE n.event='peer_alert'",
        ).fetchall()
        assert len(deliv) == 1 and deliv[0]['owner'] == uid_a and deliv[0]['status'] == 'pending'


# ── 2. 四项武装条件逐条反证 ──────────────────────────────────────────────

def test_four_arming_conditions_disproved_individually(client_a):
    uid = _uid(client_a)
    now_day = _ts(2026, 11, 29, 14, 50)
    stale_ts = now_day - 80 * 60

    # (a) 从未上报 collector_expected → 永不武装（休眠）
    with db.connect() as c:
        _arm_user(c, uid, updated_ts=stale_ts, state_updated_ts=stale_ts, expected=None)
        assert peer.check_collector_stale(c, now_day) == []
        assert len(_alerts_for(c, uid)) == 0

    # (b) 显式上报 expected=False → 不告警
    with db.connect() as c:
        _arm_user(c, uid, updated_ts=stale_ts, state_updated_ts=stale_ts, expected=False)
        assert peer.check_collector_stale(c, now_day) == []
        assert len(_alerts_for(c, uid)) == 0

    # (c) 策略停用 (halted: global_off=True / paused_until > now) → 不告警
    with db.connect() as c:
        _arm_user(c, uid, updated_ts=stale_ts, state_updated_ts=stale_ts, expected=True,
                  policy={'location_level': 'exact', 'global_off': True})
        assert peer.check_collector_stale(c, now_day) == []
        _arm_user(c, uid, updated_ts=stale_ts, state_updated_ts=stale_ts, expected=True,
                  policy={'location_level': 'exact', 'paused_until': now_day + 3600})
        assert peer.check_collector_stale(c, now_day) == []
        assert len(_alerts_for(c, uid)) == 0

    # (d) location_level == 'off' → 不告警
    with db.connect() as c:
        _arm_user(c, uid, updated_ts=stale_ts, state_updated_ts=stale_ts, expected=True,
                  policy={'location_level': 'off'})
        assert peer.check_collector_stale(c, now_day) == []
        assert len(_alerts_for(c, uid)) == 0

    # (e) peer_location_latest.updated 缺失 → 不告警
    with db.connect() as c:
        c.execute('DELETE FROM peer_location_latest WHERE user=?', (uid,))
        _arm_user(c, uid, updated_ts=None, expected=True)
        assert peer.check_collector_stale(c, now_day) == []
        assert len(_alerts_for(c, uid)) == 0


# ── 3. 日间/夜间阈值边界与文案分型 ───────────────────────────────────────

def test_day_night_thresholds_and_message_classification(client_a):
    uid = _uid(client_a)

    # 日间 14:00 (默认 30m 档): 74m 不触发，75m 触发
    day_now = _ts(2026, 11, 29, 14, 0)
    with db.connect() as c:
        _arm_user(c, uid, updated_ts=day_now - 74 * 60, state_updated_ts=day_now - 74 * 60)
        assert peer.check_collector_stale(c, day_now) == []

        _arm_user(c, uid, updated_ts=day_now - 75 * 60, state_updated_ts=day_now - 75 * 60)
        acts = peer.check_collector_stale(c, day_now)
        assert len(acts) == 1 and acts[0]['kind'] == 'process'
        assert '进程/服务疑似已停止，请打开 App 恢复' in acts[0]['title']

    # 清除后测试仅 updated 停跳（state_updated 仍新鲜）
    with db.connect() as c:
        c.execute('DELETE FROM app_state WHERE key=?', (peer.collector_stale_state_key(uid),))
        c.execute("DELETE FROM notices WHERE event='peer_alert'")
        _arm_user(c, uid, updated_ts=day_now - 80 * 60, state_updated_ts=day_now - 5 * 60)
        acts = peer.check_collector_stale(c, day_now)
        assert len(acts) == 1 and acts[0]['kind'] == 'location_only'
        assert '后台定位权限或 GPS 信号疑似中断' in acts[0]['title']

    # 夜间 02:00 / 23:30 (30m 档): 89m 与 149m 不触发，150m 触发
    with db.connect() as c:
        c.execute('DELETE FROM app_state WHERE key=?', (peer.collector_stale_state_key(uid),))
        c.execute("DELETE FROM notices WHERE event='peer_alert'")
        night_02 = _ts(2026, 11, 29, 2, 0)
        _arm_user(c, uid, updated_ts=night_02 - 89 * 60, state_updated_ts=night_02 - 89 * 60)
        assert peer.check_collector_stale(c, night_02) == []

        night_2330 = _ts(2026, 11, 29, 23, 30)
        _arm_user(c, uid, updated_ts=night_2330 - 149 * 60, state_updated_ts=night_2330 - 149 * 60)
        assert peer.check_collector_stale(c, night_2330) == []

        _arm_user(c, uid, updated_ts=night_2330 - 150 * 60, state_updated_ts=night_2330 - 150 * 60)
        acts = peer.check_collector_stale(c, night_2330)
        assert len(acts) == 1 and acts[0]['kind'] == 'process'

    # 60 分钟省电档: 日间 135m / 夜间 240m
    with db.connect() as c:
        c.execute('DELETE FROM app_state WHERE key=?', (peer.collector_stale_state_key(uid),))
        c.execute("DELETE FROM notices WHERE event='peer_alert'")
        peer.save_collector_expected(c, uid, True, now_ts=day_now, sample_interval_min=60)
        c.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                  (day_now - 134 * 60, day_now - 134 * 60, uid))
        assert peer.check_collector_stale(c, day_now) == []
        c.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                  (day_now - 135 * 60, day_now - 135 * 60, uid))
        acts = peer.check_collector_stale(c, day_now)
        assert len(acts) == 1 and acts[0]['action'] == 'alert'

        c.execute('DELETE FROM app_state WHERE key=?', (peer.collector_stale_state_key(uid),))
        c.execute("DELETE FROM notices WHERE event='peer_alert'")
        c.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                  (night_02 - 239 * 60, night_02 - 239 * 60, uid))
        assert peer.check_collector_stale(c, night_02) == []
        c.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                  (night_02 - 240 * 60, night_02 - 240 * 60, uid))
        acts = peer.check_collector_stale(c, night_02)
        assert len(acts) == 1 and acts[0]['action'] == 'alert'
        peer.save_collector_expected(c, uid, True, now_ts=day_now, sample_interval_min=30)


# ── 4. 武装锁单发 + 12h 温和复报封顶 + 恢复自动销警 ──────────────────────

def test_armed_lock_12h_cap_and_auto_recovery(client_a):
    uid = _uid(client_a)
    t0 = _ts(2026, 11, 29, 9, 0)

    with db.connect() as c:
        _arm_user(c, uid, updated_ts=t0, state_updated_ts=t0)
        # +75m 首报 1 条
        a1 = peer.check_collector_stale(c, t0 + 75 * 60)
        assert len(a1) == 1 and a1[0]['action'] == 'alert'
        assert len(_alerts_for(c, uid)) == 1

        # +90m, +150m 重复巡检绝不刷屏
        assert peer.check_collector_stale(c, t0 + 90 * 60) == []
        assert peer.check_collector_stale(c, t0 + 150 * 60) == []
        assert len(_alerts_for(c, uid)) == 1

        # 距首报差 1 秒未满 12h 不复报
        assert peer.check_collector_stale(c, t0 + 75 * 60 + 12 * 3600 - 1) == []

        # 满 12h 温和复报 1 条
        a2 = peer.check_collector_stale(c, t0 + 75 * 60 + 12 * 3600)
        assert len(a2) == 1 and a2[0]['action'] == 'remind_12h'
        assert len(_alerts_for(c, uid)) == 2

        # +24h / +36h 不再报（硬封顶 2 条）
        assert peer.check_collector_stale(c, t0 + 24 * 3600) == []
        assert peer.check_collector_stale(c, t0 + 36 * 3600) == []
        assert len(_alerts_for(c, uid)) == 2

        # 恢复：新点位距今 <300s → 销警重武装 + 补发恢复通知
        rec_ts = t0 + 125 * 60
        c.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                  (rec_ts, rec_ts, uid))
        a_rec = peer.check_collector_stale(c, rec_ts + 60)
        assert len(a_rec) == 1 and a_rec[0]['action'] == 'recovered'
        assert a_rec[0]['outage_min'] == 125
        assert a_rec[0]['title'] == '✅ 定位已恢复连接（本次中断约 125 分钟）'
        assert len(_alerts_for(c, uid)) == 3
        assert peer.load_collector_stale_state(c, uid)['armed'] is True

        # 再次断联 80 分钟能重新触发告警
        a_next = peer.check_collector_stale(c, rec_ts + 80 * 60)
        assert len(a_next) == 1 and a_next[0]['action'] == 'alert'
        assert len(_alerts_for(c, uid)) == 4


# ── 5. worker.maintenance 巡检步骤故障隔离 ──────────────────────────────

def test_maintenance_isolates_collector_stale_failure(monkeypatch):
    db.init()
    with db.connect() as c:
        if db.setting(c, 'space') is None:
            db.set_setting(c, 'space', {'name': '测试', 'since': '', 'timezone': 'Asia/Shanghai'})

    saved = {
        'last_at': worker._MAINT_STATE['last_at'],
        'steps': {k: dict(v) for k, v in worker._MAINT_STATE['steps'].items()},
    }
    try:
        ran = []
        monkeypatch.setattr(worker, 'schedule', lambda: ran.append('schedule'))
        monkeypatch.setattr(worker, 'cleanup', lambda: ran.append('cleanup'))
        monkeypatch.setattr(worker, '_peer_cleanup_step', lambda: ran.append('peer_cleanup'))
        monkeypatch.setattr(worker, '_backup_step', lambda: ran.append('backup'))

        def boom():
            raise RuntimeError('stale-patrol-boom')

        monkeypatch.setattr(worker, '_check_peer_collector_stale', boom)
        worker.maintenance()
        assert ran == ['schedule', 'cleanup', 'peer_cleanup', 'backup']
        assert worker._MAINT_STATE['last_at'] is not None
        assert 'peer_collector_stale' not in worker.maintenance_state()['maintenance_steps']
    finally:
        worker._MAINT_STATE['last_at'] = saved['last_at']
        worker._MAINT_STATE['steps'].clear()
        worker._MAINT_STATE['steps'].update(saved['steps'])
