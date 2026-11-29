"""只读真库回放：验证 L2 定位断联巡检在真实数据上的两类场景与休眠状态。

要点：
- 以 `file:<db>?mode=ro` 只读打开生产库副本，绝不修改生产库；
- 复制目标用户/设置/app_state/channels/peer_location_latest 到内存 SQLite 库；
- 校验：(0) 未上报 collector_expected 时真库默认休眠；
  (1) 日间 50 min 停跳触发且仅触发 1 次（精准发给机主本人、复跑不刷屏）；
  (2) 夜间 50 min 停跳不触发（< 90 min 阈值）。
"""

from __future__ import annotations

import argparse
import datetime as dt
import os
import sqlite3
import sys
from pathlib import Path
from zoneinfo import ZoneInfo

_root = str(Path(__file__).resolve().parent.parent)
if _root not in sys.path:
    sys.path.append(_root)
if '/srv' not in sys.path and Path('/srv/app').exists():
    sys.path.append('/srv')

from app import peer  # noqa: E402


def _build_memory_db(src_db_path: str, user_query: str):
    src = sqlite3.connect(f'file:{src_db_path}?mode=ro', uri=True)
    src.row_factory = sqlite3.Row
    target = src.execute(
        'SELECT id, username, name FROM users WHERE id=? OR username=? OR name=?',
        (user_query, user_query, user_query),
    ).fetchone()
    if not target:
        src.close()
        raise SystemExit(f'user not found: {user_query}')

    mem = sqlite3.connect(':memory:')
    mem.row_factory = sqlite3.Row
    mem.executescript('''
        CREATE TABLE users(id TEXT PRIMARY KEY, username TEXT, name TEXT);
        CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE app_state(key TEXT PRIMARY KEY, value INTEGER NOT NULL DEFAULT 0);
        CREATE TABLE peer_location_latest(
            user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL,
            acc REAL, speed REAL, battery INTEGER, charging INTEGER,
            net TEXT, wifi TEXT, updated REAL NOT NULL,
            state_updated REAL, place_name TEXT DEFAULT ''
        );
        CREATE TABLE notices(
            id TEXT PRIMARY KEY, user_id TEXT NOT NULL, event TEXT NOT NULL,
            title TEXT NOT NULL, record_id TEXT, created REAL NOT NULL,
            seen INTEGER NOT NULL DEFAULT 0, dedupe TEXT UNIQUE
        );
        CREATE TABLE webpush_subscriptions(
            id TEXT PRIMARY KEY, user_id TEXT NOT NULL,
            endpoint_hash TEXT NOT NULL UNIQUE, payload TEXT NOT NULL,
            created REAL NOT NULL, updated REAL NOT NULL
        );
        CREATE TABLE webpush_outbox(
            id TEXT PRIMARY KEY, notice_id TEXT NOT NULL,
            subscription_id TEXT NOT NULL, user_id TEXT NOT NULL,
            status TEXT NOT NULL DEFAULT 'pending', attempts INTEGER NOT NULL DEFAULT 0,
            next_at REAL NOT NULL, sent_at REAL, error TEXT,
            UNIQUE(notice_id, subscription_id)
        );
        CREATE TABLE channels(
            id TEXT PRIMARY KEY, owner TEXT NOT NULL, kind TEXT NOT NULL,
            name TEXT NOT NULL, config TEXT NOT NULL, events TEXT NOT NULL,
            enabled INTEGER NOT NULL DEFAULT 1, quiet_start INTEGER NOT NULL DEFAULT 22,
            quiet_end INTEGER NOT NULL DEFAULT 8, interval INTEGER NOT NULL DEFAULT 300
        );
        CREATE TABLE deliveries(
            id TEXT PRIMARY KEY, notice_id TEXT NOT NULL,
            channel_id TEXT NOT NULL, status TEXT NOT NULL DEFAULT 'pending',
            attempts INTEGER NOT NULL DEFAULT 0, next_at REAL NOT NULL,
            sent_at REAL, error TEXT, UNIQUE(notice_id, channel_id)
        );
    ''')

    for r in src.execute('SELECT id, username, name FROM users'):
        mem.execute('INSERT INTO users VALUES (?,?,?)', (r['id'], r['username'], r['name']))
    for r in src.execute('SELECT key, value FROM settings'):
        mem.execute('INSERT INTO settings VALUES (?,?)', (r['key'], r['value']))
    for r in src.execute('SELECT key, value FROM app_state'):
        mem.execute('INSERT INTO app_state VALUES (?,?)', (r['key'], r['value']))
    for r in src.execute(
        'SELECT user, lat, lng, acc, speed, battery, charging, net, wifi, updated, '
        'state_updated, place_name FROM peer_location_latest'
    ):
        mem.execute(
            'INSERT INTO peer_location_latest VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
            (r['user'], r['lat'], r['lng'], r['acc'], r['speed'], r['battery'],
             r['charging'], r['net'], r['wifi'], r['updated'], r['state_updated'], r['place_name']),
        )
    src.close()
    return mem, target['id'], target['username']


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument('--db', default=os.environ.get('LOVE_DB', '/data/love.db'))
    ap.add_argument('--user', default='20010625')
    args = ap.parse_args()

    mem0, uid, uname = _build_memory_db(args.db, args.user)
    exp0 = peer.load_collector_expected(mem0, uid)
    dormant_actions = peer.check_collector_stale(mem0, dt.datetime.now(dt.timezone.utc).timestamp())
    print(f'PROD_STATE user={uname} ({uid}) collector_expected={exp0} dormant_actions={len(dormant_actions)}')
    mem0.close()

    tz = ZoneInfo('Asia/Shanghai')

    # Scenario 1: Daytime 14:00, 50m outage -> trigger once and only once
    mem1, uid1, uname1 = _build_memory_db(args.db, args.user)
    day_now = dt.datetime(2026, 11, 29, 14, 0, tzinfo=tz).timestamp()
    stale_50m = day_now - 50 * 60
    peer.save_collector_expected(mem1, uid1, True, now_ts=stale_50m)
    mem1.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                 (stale_50m, stale_50m, uid1))
    act1_a = peer.check_collector_stale(mem1, day_now)
    act1_b = peer.check_collector_stale(mem1, day_now + 60)
    owner_cnt = mem1.execute("SELECT COUNT(*) FROM notices WHERE event='peer_alert' AND user_id=?", (uid1,)).fetchone()[0]
    partner_cnt = mem1.execute("SELECT COUNT(*) FROM notices WHERE event='peer_alert' AND user_id<>?", (uid1,)).fetchone()[0]
    title1 = act1_a[0]['title'] if act1_a else ''
    print(f'SCENARIO_1_DAY_50M user={uname1} first_run={len(act1_a)} second_run={len(act1_b)} owner_notices={owner_cnt} partner_notices={partner_cnt} title={title1}')
    mem1.close()

    # Scenario 2: Nighttime 02:00, 50m outage -> 0 alerts (< 90m)
    mem2, uid2, uname2 = _build_memory_db(args.db, args.user)
    night_now = dt.datetime(2026, 11, 29, 2, 0, tzinfo=tz).timestamp()
    stale_night_50m = night_now - 50 * 60
    peer.save_collector_expected(mem2, uid2, True, now_ts=stale_night_50m)
    mem2.execute('UPDATE peer_location_latest SET updated=?, state_updated=? WHERE user=?',
                 (stale_night_50m, stale_night_50m, uid2))
    act2 = peer.check_collector_stale(mem2, night_now)
    total2 = mem2.execute("SELECT COUNT(*) FROM notices WHERE event='peer_alert'").fetchone()[0]
    print(f'SCENARIO_2_NIGHT_50M user={uname2} actions={len(act2)} notices={total2}')
    mem2.close()


if __name__ == '__main__':
    main()
