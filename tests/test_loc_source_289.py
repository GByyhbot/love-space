"""2.8.10 换源：点位标源 + 分源精度门（Muse 2026-11-30 21:30 裁定路线 1）。

三条硬断言（裁定第 4 项）：
1. acc=80 的 amap 点保留；
2. acc=80 的 native 点丢弃；
3. 缺 provider 字段的旧式上报落 native，且按 50 m 滤（向后兼容）。
"""

from __future__ import annotations

import pytest
from fastapi.testclient import TestClient

from app import db
from app.main import app
from app.peer_agg import acc_limit_for, filter_points

HEADERS = {'X-Love-Space': '1'}


def _pt(pid, ts, acc, src=None):
    row = {'id': pid, 'ts': ts, 'lat': 37.4052, 'lng': 101.2870,
           'acc': acc, 'speed': 0.0, 'place_name': ''}
    if src is not None:
        row['src'] = src
    return row


def test_amap_acc80_kept():
    kept = filter_points([_pt('a1', 1000.0, 80.0, 'amap')])
    assert len(kept) == 1, 'amap 点 acc=80 必须保留（阈值 100）'


def test_native_acc80_dropped():
    kept = filter_points([_pt('n1', 1000.0, 80.0, 'native')])
    assert kept == [], 'native 点 acc=80 必须丢弃（阈值 50）'


def test_missing_src_falls_back_to_native_limit():
    # 旧式行没有 src 字段：按 native 语义（50 m）
    assert acc_limit_for(_pt('x', 1000.0, 10.0)) == 50.0
    assert filter_points([_pt('x1', 1000.0, 80.0)]) == []
    assert len(filter_points([_pt('x2', 1000.0, 40.0)])) == 1


def test_unknown_src_treated_as_native():
    assert acc_limit_for(_pt('u', 1000.0, 10.0, 'gps')) == 50.0
    assert acc_limit_for(_pt('u2', 1000.0, 10.0, 'AMAP')) == 100.0  # 大小写不敏感


def test_speed_gate_same_for_both_sources():
    # 同 ts 差内的瞬移：两源都要丢（速度门不变）
    rows = [_pt('s1', 1000.0, 10.0, 'amap'), _pt('s2', 1001.0, 10.0, 'amap')]
    rows[1]['lat'] = 37.5  # 约 10 km / 1 s
    assert len(filter_points(rows)) == 1


def test_provider_mapping_whitelist():
    """客户端 provider → src 列值：只认 amap，其余（含缺失/垃圾值）一律 native。"""
    from app.peer import point_src

    assert point_src({'provider': 'amap'}) == 'amap'
    assert point_src({'provider': 'AMAP'}) == 'amap'
    assert point_src({'provider': 'native'}) == 'native'
    assert point_src({'provider': 'gps'}) == 'native'
    assert point_src({}) == 'native'
    assert point_src({'provider': None}) == 'native'


def test_src_column_default_is_native():
    """加列默认值：DDL 里必须带 DEFAULT 'native'（旧式 INSERT 不带该列 → native）。"""
    db.init()
    with db.connect() as c:
        cols = {r[1] for r in c.execute('PRAGMA table_info(peer_location_points)')}
        assert 'src' in cols, '迁移未加 src 列'
        ddl = c.execute(
            "SELECT sql FROM sqlite_master WHERE type='table' AND name='peer_location_points'"
        ).fetchone()['sql']
        assert "DEFAULT 'native'" in ddl.replace('DEFAULT "native"', "DEFAULT 'native'"), \
            f'src 列缺少 native 默认值：{ddl}'


def test_heartbeat_point_keeps_derived_source():
    """心跳补点（pl-hb-*）带派生源 provider=amap → 落 src=amap 且不被 50m 门冤杀。

    链路层：客户端由 HeartbeatProviderGate 选源（Kotlin 侧已单测），
    此处验后半段——上报体 provider → point_src → filter_points 全通。
    """
    from app.peer import point_src

    hb = {'id': 'pl-hb-1796000000000', 'ts': 1796000000, 'lat': 37.4052,
          'lng': 101.2870, 'acc': 3.8, 'speed': 0.0, 'provider': 'amap'}
    assert point_src(hb) == 'amap'
    row = _pt(hb['id'], 1796000000.0, 80.0, point_src(hb))
    assert len(filter_points([row])) == 1, 'amap 心跳点 acc=80 也应保留（100 m 门）'
