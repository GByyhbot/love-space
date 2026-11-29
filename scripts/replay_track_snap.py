"""只读真库回放脚本：用生产 track_for + track_snap 对指定用户某天出全套对账数字。

要点：
- 以 `file:<db>?mode=ro` 只读打开生产库副本，不修改生产库；
- 将目标用户的当日点位/最新位置/围栏复制到内存 SQLite 库（含 peer_track_snap_cache），
  直接跑生产代码 `peer_agg.track_for`；
- 统计原始里程、纠偏后（剔毛刺前）里程、剔毛刺后里程、毛刺明细、按档汇总、二次零外呼缓存命中。
"""

from __future__ import annotations

import argparse
import os
import sqlite3
import sys
from pathlib import Path

_root = '/srv' if Path('/srv/app').exists() else str(Path(__file__).resolve().parent.parent)
if _root not in sys.path:
    sys.path.append(_root)

from app import peer_agg, track_snap  # noqa: E402

EXACT_POLICY = {
    'location_level': 'exact',
    'network_level': 'ssid',
    'battery': True,
    'usage_level': 'full',
    'events': True,
}


def _copy_user_day_to_memory(src_db_path: str, user_query: str, day: str) -> tuple[sqlite3.Connection, str]:
    src = sqlite3.connect(f'file:{src_db_path}?mode=ro', uri=True)
    src.row_factory = sqlite3.Row
    row = src.execute(
        'SELECT id, username, name FROM users WHERE id=? OR username=? OR name=?',
        (user_query, user_query, user_query),
    ).fetchone()
    if not row:
        src.close()
        raise SystemExit(f'user not found: {user_query}')
    uid = row['id']

    mem = sqlite3.connect(':memory:')
    mem.row_factory = sqlite3.Row
    mem.executescript('''
        CREATE TABLE settings(key TEXT PRIMARY KEY, value TEXT);
        CREATE TABLE users(id TEXT PRIMARY KEY, username TEXT, name TEXT);
        CREATE TABLE peer_location_points(
            id TEXT PRIMARY KEY, user TEXT NOT NULL, ts REAL NOT NULL,
            lat REAL NOT NULL, lng REAL NOT NULL, acc REAL, speed REAL,
            backfill INTEGER NOT NULL DEFAULT 0, created REAL NOT NULL,
            place_name TEXT DEFAULT ''
        );
        CREATE TABLE peer_location_latest(
            user TEXT PRIMARY KEY, lat REAL NOT NULL, lng REAL NOT NULL,
            acc REAL, speed REAL, battery INTEGER, charging INTEGER,
            net TEXT, wifi TEXT, updated REAL NOT NULL, place_name TEXT DEFAULT ''
        );
        CREATE TABLE peer_places(
            id TEXT PRIMARY KEY, name TEXT NOT NULL,
            lat REAL NOT NULL, lng REAL NOT NULL, radius REAL NOT NULL DEFAULT 150,
            created REAL NOT NULL
        );
        CREATE TABLE peer_track_snap_cache(
            user TEXT NOT NULL, day TEXT NOT NULL, seg_hash TEXT NOT NULL,
            raw_count INTEGER NOT NULL, snapped_json TEXT NOT NULL,
            snapped_distance_m REAL NOT NULL, spur_pruned INTEGER NOT NULL DEFAULT 0,
            created REAL NOT NULL, PRIMARY KEY(user, day, seg_hash)
        );
    ''')

    space_row = src.execute("SELECT value FROM settings WHERE key='space'").fetchone()
    if space_row:
        mem.execute("INSERT INTO settings(key, value) VALUES ('space', ?)", (space_row['value'],))
    mem.execute('INSERT INTO users(id, username, name) VALUES (?,?,?)',
                (row['id'], row['username'], row['name']))

    # Check schema columns for peer_location_points & latest (place_name may or may not exist)
    pcols = {r[1] for r in src.execute('PRAGMA table_info(peer_location_points)').fetchall()}
    lcols = {r[1] for r in src.execute('PRAGMA table_info(peer_location_latest)').fetchall()}
    start, end = peer_agg.day_bounds(mem, day)
    pn_expr = "COALESCE(place_name, '')" if 'place_name' in pcols else "''"
    pts = src.execute(
        f'SELECT id, user, ts, lat, lng, acc, speed, backfill, created, {pn_expr} AS place_name '
        f'FROM peer_location_points WHERE user=? AND ((ts>=? AND ts<?) OR (ts>=? AND ts<?))',
        (uid, start, end, start * 1000.0, end * 1000.0),
    ).fetchall()
    for p in pts:
        mem.execute(
            'INSERT INTO peer_location_points(id,user,ts,lat,lng,acc,speed,backfill,created,place_name) '
            'VALUES (?,?,?,?,?,?,?,?,?,?)',
            tuple(p),
        )
    lpn_expr = "COALESCE(place_name, '')" if 'place_name' in lcols else "''"
    lat_row = src.execute(
        f'SELECT user, lat, lng, acc, speed, battery, charging, net, wifi, updated, {lpn_expr} AS place_name '
        f'FROM peer_location_latest WHERE user=?',
        (uid,),
    ).fetchone()
    if lat_row:
        mem.execute(
            'INSERT INTO peer_location_latest(user,lat,lng,acc,speed,battery,charging,net,wifi,updated,place_name) '
            'VALUES (?,?,?,?,?,?,?,?,?,?,?)',
            tuple(lat_row),
        )
    for pl in src.execute('SELECT id, name, lat, lng, radius, created FROM peer_places').fetchall():
        mem.execute('INSERT INTO peer_places(id,name,lat,lng,radius,created) VALUES (?,?,?,?,?,?)', tuple(pl))
    mem.commit()
    src.close()
    return mem, uid


def replay(db_path: str, user_query: str, day: str) -> int:
    key_present = bool(os.environ.get('AMAP_WEB_KEY', '').strip())
    mem, uid = _copy_user_day_to_memory(db_path, user_query, day)
    track_snap.reset_runtime_state()

    # Instrument call_grasproad to capture pre-prune distance, spur details, and exact call count.
    orig_call = track_snap.call_grasproad
    orig_prune = track_snap.prune_snapped_spurs
    call_log = {'count': 0}
    prune_log = []

    def wrapped_call(payload, key, *, timeout_sec=track_snap.HTTP_TIMEOUT_SEC):
        call_log['count'] += 1
        return orig_call(payload, key, timeout_sec=timeout_sec)

    def wrapped_prune(snapped_pts, raw_pts=None, **kw):
        pre_m = track_snap.polyline_distance_m(snapped_pts)
        pruned, details = orig_prune(snapped_pts, raw_pts, **kw)
        post_m = track_snap.polyline_distance_m(pruned)
        prune_log.append({
            'pre_pts': len(snapped_pts),
            'post_pts': len(pruned),
            'pre_m': pre_m,
            'post_m': post_m,
            'drop_m': pre_m - post_m,
            'details': details,
        })
        return pruned, details

    track_snap.call_grasproad = wrapped_call
    track_snap.prune_snapped_spurs = wrapped_prune
    try:
        tr1 = peer_agg.track_for(mem, uid, day, EXACT_POLICY)
        calls_first = call_log['count']
        call_log['count'] = 0
        tr2 = peer_agg.track_for(mem, uid, day, EXACT_POLICY)
        calls_second = call_log['count']
    finally:
        track_snap.call_grasproad = orig_call
        track_snap.prune_snapped_spurs = orig_prune

    pts = tr1['points']
    stays = tr1['stays']
    stays_obj, ranges = peer_agg.cluster_stays_with_ranges(pts)
    runs = [r for r in track_snap.extract_moving_runs(pts, ranges) if len(r[2]) >= 2]
    raw_moving_m = sum(track_snap.polyline_distance_m(r[2]) for r in runs)

    print(f'== Replay {user_query} (uid={uid}) {day} | AMAP_WEB_KEY_PRESENT={key_present} ==')
    print(f'  filtered_points={len(pts)} | stays={len(stays)} | moving_segs(>=2)={len(runs)}')
    for idx, r in enumerate(runs, 1):
        kind, med = track_snap.classify_transport(r[2])
        print(f'  seg{idx}: pts={len(r[2])} raw_seg_m={track_snap.polyline_distance_m(r[2]):.1f} '
              f'median_mps={med:.2f} -> transport={kind}')
    for idx, pl in enumerate(prune_log, 1):
        print(f'  snap_seg{idx}: {pl["pre_pts"]}->{pl["post_pts"]} pts | '
              f'pre_prune={pl["pre_m"]:.1f} m -> post_prune={pl["post_m"]:.1f} m '
              f'(drop={pl["drop_m"]:.1f} m) | spurs={len(pl["details"])}')
        for sidx, sp in enumerate(pl['details'], 1):
            print(f'    spur{sidx}: {sp}')

    pre_total = sum(p['pre_m'] for p in prune_log) if prune_log else raw_moving_m
    post_total = sum(p['post_m'] for p in prune_log) if prune_log else raw_moving_m
    print(f'  SEGMENT_TOTALS: raw={raw_moving_m:.1f} m -> pre_prune={pre_total:.1f} m -> '
          f'post_prune={post_total:.1f} m (drop={pre_total - post_total:.1f} m)')
    print(f'  API_OUTPUT: distance_m={tr1["distance_m"]} | display_distance_m={tr1["display_distance_m"]} '
          f'| snapped={tr1["snapped"]} | summary={tr1["transport_summary"]}')
    for s in tr1['transport_segments']:
        print(f'    transport_seg: {s}')
    sum_modes = round(sum(tr1['transport_summary'].values()), 1)
    disp_total = round(peer_agg.total_distance_m(tr1['display_points']), 1)
    print(f'  IDENTITIES: sum(summary)={sum_modes} == display_distance_m={tr1["display_distance_m"]} '
          f'== total_distance_m(display_points)={disp_total}')
    print(f'  CALLS: first_call={calls_first} | second_call={calls_second} (cache hit check)')
    assert tr1['display_points'] == tr2['display_points'], 'second call output mismatch'
    assert calls_second == 0, f'expected 0 external calls on 2nd call, got {calls_second}'
    return 0


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument('--db', required=True)
    ap.add_argument('--user', required=True)
    ap.add_argument('--day', required=True)
    args = ap.parse_args()
    return replay(args.db, args.user, args.day)


if __name__ == '__main__':
    raise SystemExit(main())
