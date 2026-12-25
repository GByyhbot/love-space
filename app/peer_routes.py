"""定位、设备状态与陪伴设置。主动报备由 report_routes 独立处理。"""
import datetime as dt
import math
import re
from zoneinfo import ZoneInfo

from fastapi import APIRouter, Body, Depends, HTTPException, Request, Response

from . import db, peer, peer_agg, peer_home, peer_places
from .db import connect, now, uid
from .security import current_user

router = APIRouter()


# ── 2.8.0 定位守护（docs/location-guard-plan.md 拍板定案）────────────────


def _bump_peer(c):
    """推进 peer 状态版本（SSE 第 7 段 peer 事件；不 bump content_revision）。"""
    c.execute("UPDATE app_state SET value=value+1 WHERE key='peer_revision'")


@router.get('/api/peer/places')
def my_map_places(response: Response, user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    with connect() as c:
        return peer_places.snapshot(c, user['id'])


@router.put('/api/peer/places')
def edit_map_place(response: Response, body: dict = Body(default=...), user=Depends(current_user)):
    response.headers['Cache-Control'] = 'private, no-store'
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        state = peer_places.change(c, user['id'], body, now())
        _bump_peer(c)
        return state


@router.get('/api/peer/home')
def peer_home_get(user=Depends(current_user)):
    with connect() as c:
        return {'enabled': peer_home.load(c, user['id']) is not None}


@router.put('/api/peer/home')
def peer_home_put(body: dict = Body(default=...), user=Depends(current_user)):
    enabled = body.get('enabled')
    if not isinstance(enabled, bool):
        raise HTTPException(422, '请确认到家提醒设置')
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        if enabled:
            if not peer_home.allowed(c, user['id']):
                raise HTTPException(422, '请先开启精确定位和事件共享')
            if not peer_home.set_here(c, user['id'], now()):
                raise HTTPException(422, '请在家中静止，等待获取准确定位后重试')
        else:
            peer_places.change(c, user['id'], {'kind': 'home', 'delete': True}, now())
    return {'enabled': enabled}


@router.post('/api/peer/location')
def peer_location(request: Request, body: dict = Body(default=...),
                  user=Depends(current_user)):
    """批量上报轨迹点 + 可选最新状态（App 自适应采样攒批：≤50 条/批）。

    points: [{id, ts, lat, lng, acc?, speed?, backfill?}]（client_id 幂等）
    latest: {lat, lng, acc, speed, battery, charging, net, wifi} 可选
    上报者自身定位共享开关关闭 → 422 拒（App 侧停采后不应再发，后端兜底）。
    成功 bump peer_revision（对方地图标记刷新），不 bump content_revision。
    """
    points = body.get('points') or []
    if not isinstance(points, list) or len(points) > peer.LOCATION_BATCH_MAX:
        raise HTTPException(422, f'轨迹点一次最多 {peer.LOCATION_BATCH_MAX} 条')
    samples = []
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        policy = peer.load_policy(c, user['id'])
        halt = peer.halt_state(policy)
        if halt['halted']:
            raise HTTPException(
                422, '报备已关闭' if halt['reason'] == 'off' else '报备已暂停')
        if policy.get('location_level') == 'off':
            raise HTTPException(422, '定位共享已关闭，请先在守护设置中开启')
        # street 档：落库前**网格化**（服务端兜底版，端侧已先圆整一次）——
        # 「仅街区」就不该在库里留下原始坐标，哪怕是防意外的第二道。
        street = policy.get('location_level') == 'street'
        accepted = 0
        for pt in points:
            if not isinstance(pt, dict):
                continue
            pid = str(pt.get('id') or '')
            if not pid or not isinstance(pt.get('lat'), (int, float)) \
                    or not isinstance(pt.get('lng'), (int, float)):
                continue
            dup = c.execute('SELECT 1 FROM peer_location_points WHERE id=?',
                            (pid,)).fetchone()
            if dup:
                continue  # client_id 幂等：补传重发不落重复点
            plat, plng = float(pt['lat']), float(pt['lng'])
            if not (-90 <= plat <= 90 and -180 <= plng <= 180):
                continue
            try:
                ts = db.ts_to_sec(pt.get('ts'))
            except (TypeError, ValueError, OverflowError):
                continue
            if not math.isfinite(ts) or ts <= 0:
                continue
            if any(v is not None and (not isinstance(v, (int, float)) or not math.isfinite(v))
                   for v in (pt.get('acc'), pt.get('speed'))):
                continue
            if street:
                plat, plng = peer_agg.grid_round(plat), peer_agg.grid_round(plng)
            raw_pt_place = pt.get('place_name')
            pt_place = raw_pt_place.strip()[:80] if isinstance(raw_pt_place, str) else ''
            # 2.8.10 换源：源标识落 src 列（白名单，未知值一律按 native）。
            # 客户端按「实际生效的源」上报 provider；老版本不带 → native。
            pt_src = peer.point_src(pt)
            raw_trig = pt.get('trigger')
            pt_trigger = raw_trig.strip()[:16] if isinstance(raw_trig, str) else ''
            c.execute('INSERT INTO peer_location_points'
                      '(id,user,ts,lat,lng,acc,speed,backfill,place_name,src,trigger,created) '
                      'VALUES (?,?,?,?,?,?,?,?,?,?,?,?)',
                      # 写侧归一：任何版本客户端发毫秒进来都按秒落库（ts>1e11 → /1000）
                      (pid, user['id'], ts, plat,
                       plng, pt.get('acc'), pt.get('speed'),
                       1 if pt.get('backfill') else 0, pt_place, pt_src, pt_trigger, now()))
            accepted += 1
            if not street:
                samples.append(dict(pt, ts=ts, lat=plat, lng=plng))
        if samples:
            peer_home.observe(c, user['id'], samples, now())
        latest = body.get('latest')
        received = now()
        stamp = latest.get('ts', received) if isinstance(latest, dict) else None
        try:
            stamp = min(db.ts_to_sec(stamp), received) if type(stamp) in (int, float) else 0
        except (ValueError, OverflowError):
            stamp = 0
        if (stamp > 0 and isinstance(latest, dict) and isinstance(latest.get('lat'), (int, float))
                and isinstance(latest.get('lng'), (int, float))
                and -90 <= latest['lat'] <= 90 and -180 <= latest['lng'] <= 180):
            llat, llng = float(latest['lat']), float(latest['lng'])
            if street:
                llat, llng = peer_agg.grid_round(llat), peer_agg.grid_round(llng)
            raw_place = latest.get('place_name')
            place_name = raw_place.strip()[:80] if isinstance(raw_place, str) else ''
            c.execute('INSERT INTO peer_location_latest'
                      '(user,lat,lng,acc,speed,battery,charging,net,wifi,place_name,updated) '
                      'VALUES (?,?,?,?,?,?,?,?,?,?,?) '
                      'ON CONFLICT(user) DO UPDATE SET lat=excluded.lat,'
                      'lng=excluded.lng,acc=excluded.acc,speed=excluded.speed,'
                      'battery=excluded.battery,charging=excluded.charging,'
                      'net=excluded.net,wifi=excluded.wifi,'
                      'place_name=excluded.place_name,updated=excluded.updated '
                      'WHERE excluded.updated >= peer_location_latest.updated',
                      (user['id'], llat, llng,
                       latest.get('acc'), latest.get('speed'),
                       latest.get('battery'), latest.get('charging'),
                       latest.get('net'), latest.get('wifi'), place_name, stamp))
        _bump_peer(c)
    return {'ok': True, 'accepted': accepted}


@router.post('/api/peer/events')
def peer_events(request: Request, body: dict = Body(default=...),
                user=Depends(current_user)):
    """批量报备事件（≤100/批，动态流恒全量）。

    events: [{id, type, ts, summary}]
    关键类型（DEFAULT_PUSH_TYPES，逐项开关二期接）写通知中心（非 chat 类，
    计入铃铛口径）并置 pushed=1；其余入流不推送。
    """
    events = body.get('events') or []
    if not isinstance(events, list) or len(events) > peer.EVENTS_BATCH_MAX:
        raise HTTPException(422, f'事件一次最多 {peer.EVENTS_BATCH_MAX} 条')
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        if not peer.load_settings(c, user['id'])['events']:
            raise HTTPException(422, '报备动态已关闭')
        accepted = 0
        for ev in events:
            eid = str(ev.get('id') or '')
            etype = str(ev.get('type') or '')
            if not eid or not etype or not isinstance(ev.get('ts'), (int, float)):
                continue
            if c.execute('SELECT 1 FROM peer_events WHERE id=?', (eid,)).fetchone():
                continue
            summary = str(ev.get('summary') or '')[:200]
            push = etype in peer.DEFAULT_PUSH_TYPES
            c.execute('INSERT INTO peer_events'
                      '(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,?,?)',
                      (eid, user['id'], etype, float(ev['ts']), summary,
                       1 if push else 0, now()))
            if push:
                db.notice(c, 'peer', summary, actor=user['id'])
            accepted += 1
        _bump_peer(c)
    return {'ok': True, 'accepted': accepted}


@router.post('/api/peer/sos')
def peer_sos(request: Request, user=Depends(current_user)):
    """紧急求助（二期紧急强提醒的后端承载）：pushed=2 强推送口径，
    写通知中心 + 事件流；对方端经 SSE peer 事件拉起全屏强提醒。"""
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        eid = uid()
        c.execute('INSERT INTO peer_events'
                  '(id,user,type,ts,summary,pushed,created) VALUES (?,?,?,?,?,?,?)',
                  (eid, user['id'], 'sos', now(), '紧急求助', 2, now()))
        db.notice(c, 'peer', '对方发起了紧急求助！', actor=user['id'])
        _bump_peer(c)
    return {'ok': True, 'id': eid}


@router.get('/api/peer/status')
def peer_status(user=Depends(current_user)):
    """双方最新状态 + 四类共享开关 + 分档政策 + 对方关闭态明示。

    2.8.7 全量：对方**停用**（全局关闭/暂停中）→ `peer.halted` 明示，且
    快照里的敏感字段按对方 policy 裁剪后下发（网络/电量/正在使用）。
    """
    with connect() as c:
        mine = peer.load_settings(c, user['id'])
        pid = peer.peer_partner(c, user['id'])
        theirs = peer.load_settings(c, pid)
        my_policy = peer.load_policy(c, user['id'])
        peer_policy = peer.load_policy(c, pid)
        rows = c.execute('SELECT * FROM peer_location_latest WHERE user IN (?,?)',
                         (user['id'], pid)).fetchall()
        by_user = {r['user']: dict(r) for r in rows}
        # 读侧兜底：时间列按秒下发（ts>1e11 → /1000，见 db.ts_to_sec，不许删）
        for _row in by_user.values():
            for _k in ('updated', 'state_updated'):
                if _row.get(_k) is not None:
                    _row[_k] = db.ts_to_sec(_row[_k])
        peer_rev = c.execute(
            "SELECT value FROM app_state WHERE key='peer_revision'").fetchone()[0]
        current_app = peer_agg.current_app(c, pid, peer_policy)
        mine_current_app = peer_agg.current_app(c, user['id'], my_policy)
    mine_row = by_user.get(user['id'])
    peer_row = by_user.get(pid)
    halt = peer.halt_state(peer_policy)
    mine_halt = peer.halt_state(my_policy)
    if mine_halt['halted']:
        mine_current_app = None
    if halt['halted']:
        # 停用期间不返回任何历史敏感字段（只留关闭态所需的元信息）
        peer_row = None
        current_app = None
    else:
        if peer_row:
            peer_row = peer.trim_snapshot(peer_row, peer_policy)
    return {
        'revision': int(peer_rev),
        'mine': {'settings': mine, 'policy': my_policy,
                 'location': mine_row, 'enabled': mine['location'],
                 'current_app': mine_current_app,
                 'halted': mine_halt},
        'peer': {'settings': theirs, 'policy': peer_policy,
                 'location': peer_row,
                 'enabled': theirs['location'],
                 'closed_off': not theirs['location'],
                 'halted': halt,
                 'current_app': current_app,
                 # 对等口径：关闭态明示（不空白/不假故障）
                 },
    }


@router.get('/api/peer/track')
def peer_track(date: str = '', user=Depends(current_user)):
    """按日双方轨迹（轨迹页回放）。

    2.8.7 全量：按**各自属主**的 policy 裁剪——
    exact 给点列/距离/停留/分段；street 只给网格化停留点与街区级最新位置
    （**无点列**）；off 沿用既有 `closed_off`；停用给 `halted`。
    """
    with connect() as c:
        tz_default = peer_agg.space_tz(c)
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    try:
        dt.date.fromisoformat(day)
    except ValueError:
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        mine_on = peer.load_settings(c, user['id'])['track']
        pid = peer.peer_partner(c, user['id'])
        theirs_on = peer.load_settings(c, pid)['track']
        my_policy = peer.load_policy(c, user['id'])
        peer_policy = peer.load_policy(c, pid)
        mine_halt = peer.halt_state(my_policy)
        peer_halt = peer.halt_state(peer_policy)
        mine_body = (peer_agg.empty_track()
                     if (not mine_on or mine_halt['halted'])
                     else peer_agg.track_for(c, user['id'], day, my_policy))
        peer_places.label_stays(c, user['id'], mine_body)
        peer_body = (peer_agg.empty_track()
                     if (not theirs_on or peer_halt['halted'])
                     else peer_agg.track_for(c, pid, day, peer_policy))
    return {
        'date': day,
        'mine': {'closed_off': not mine_on, 'halted': mine_halt, **mine_body},
        'peer': {'closed_off': not theirs_on, 'halted': peer_halt, **peer_body},
    }


@router.get('/api/peer/state-daily')
def peer_state_daily(date: str = '', user=Depends(current_user)):
    """按日双方设备状态汇总（2.8.7 自动报备）：亮屏时长 / 解锁次数。

    口径与 `/api/peer/events?date=` 完全一致：空间时区切日、对方 `events`
    关闭时 `closed_off` 明示（对等口径，不给空白/假 0）。

    纯只读：不写任何表；**不读不写 `usage` 开关**（本阶段围栏——状态汇总
    与「应用使用时长」是两件事，别混）。
    """
    with connect() as c:
        tz_default = db.space_timezone(db.setting(c, 'space'))
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    try:
        dt.date.fromisoformat(day)
    except ValueError:
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        mine_on = peer.load_settings(c, user['id'])['events']
        pid = peer.peer_partner(c, user['id'])
        theirs_on = peer.load_settings(c, pid)['events']
        peer_policy = peer.load_policy(c, pid)
        halt = peer.halt_state(peer_policy)
        # 一套账：亮屏/解锁与手机页同源（reconcile_usage_day），不读可能漂移的汇总列
        my_led = peer_agg.reconcile_usage_day(c, user['id'], day, peer.load_policy(c, user['id']))
        peer_led = peer_agg.reconcile_usage_day(c, pid, day, peer_policy)
    usage_off = peer_policy.get('usage_level') == 'off'
    peer_hidden = (not theirs_on) or usage_off or halt['halted']
    return {
        'date': day,
        'mine': {
            # 自己一侧恒可读（events 关的是「不往外发」，不是「自己都看不到」）
            'screen_sec': int(my_led['screen_sec']),
            'unlocks': int(my_led['unlocks']),
        },
        'peer': {
            'closed_off': peer_hidden,
            'halted': halt,
            'screen_sec': (int(peer_led['screen_sec']) if not peer_hidden else 0),
            'unlocks': (int(peer_led['unlocks']) if not peer_hidden else 0),
        },
    }


@router.get('/api/peer/usage-daily')
def peer_usage_daily(date: str = '', user=Depends(current_user)):
    """按日双方应用使用汇总（手机页数据源；按属主 policy 裁剪）。

    停止/关闭 → 各自 `halted` / `closed_off` 明示；screen_only 只给亮屏与
    解锁；top5 档只给排行不给会话流；network 档控 SSID；全部同源同数
    （亮屏/解锁复用 `peer_usage_daily`，不造第二套口径）。
    """
    with connect() as c:
        tz_default = peer_agg.space_tz(c)
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    if not re.fullmatch(r'\d{4}-\d{2}-\d{2}', day):
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    try:
        dt.date.fromisoformat(day)
    except ValueError:
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        pid = peer.peer_partner(c, user['id'])
        my_policy = peer.load_policy(c, user['id'])
        peer_policy = peer.load_policy(c, pid)
        mine_body, mine_off = peer_agg.usage_daily_for(c, user['id'], day, my_policy)
        peer_body, peer_off = peer_agg.usage_daily_for(c, pid, day, peer_policy)
        peer_current = peer_agg.current_app(c, pid, peer_policy)
        mine_current = peer_agg.current_app(c, user['id'], my_policy)
    mine_halt = peer.halt_state(my_policy)
    peer_halt = peer.halt_state(peer_policy)
    return {
        'date': day,
        'mine': {
            'closed_off': mine_off or mine_halt['halted'],
            'halted': mine_halt,
            'current_app': (None if (mine_off or mine_halt['halted'])
                            else mine_current),
            **(mine_body if not (mine_off or mine_halt['halted']) else {}),
        },
        'peer': {
            'closed_off': peer_off or peer_halt['halted'],
            'halted': peer_halt,
            'current_app': (None if (peer_off or peer_halt['halted'])
                            else peer_current),
            **(peer_body if not (peer_off or peer_halt['halted']) else {}),
        },
    }


@router.get('/api/peer/policy-audit')
def peer_policy_audit(limit: int = 100, user=Depends(current_user)):
    """双方策略变更流水（只读、不可删；倒序，上限 100 条）。"""
    cap = max(1, min(int(limit or 100), 200))
    with connect() as c:
        pid = peer.peer_partner(c, user['id'])
        rows = peer.list_policy_audit(c, cap)
    return {
        'items': [dict(r, mine=r['user'] == user['id']) for r in rows],
        'peer_id': pid,
    }



@router.get('/api/peer/events')
def peer_events_list(date: str = '', user=Depends(current_user)):
    """按日双方报备事件流（动态流页；按属主 policy 裁剪，停用/关闭明示）。"""
    with connect() as c:
        tz_default = db.space_timezone(db.setting(c, 'space'))
    day = date or dt.datetime.now(tz_default).strftime('%Y-%m-%d')
    try:
        dt.date.fromisoformat(day)
    except ValueError:
        raise HTTPException(422, '日期格式应为 YYYY-MM-DD')
    with connect() as c:
        mine_on = peer.load_settings(c, user['id'])['events']
        pid = peer.peer_partner(c, user['id'])
        theirs_on = peer.load_settings(c, pid)['events']
        peer_policy = peer.load_policy(c, pid)
        halt = peer.halt_state(peer_policy)
        tz = db.space_timezone(db.setting(c, 'space'))
        start = dt.datetime.strptime(day, '%Y-%m-%d').replace(tzinfo=tz).timestamp()
        end = start + 86400
        rows = []
        if mine_on:
            for r in c.execute(
                    'SELECT id,user,type,ts,summary,pushed,created,source,scene,'
                    'note,place_name,client_id,ack_by,ack_emoji,ack_at,payload '
                    'FROM peer_events '
                    'WHERE user=? AND ts>=? AND ts<? ORDER BY ts DESC',
                    (user['id'], start, end)):
                item = peer.serialize_peer_event(r)
                item['mine'] = True
                rows.append(item)
        peer_rows = []
        if theirs_on and not halt['halted']:
            for r in c.execute(
                    'SELECT id,user,type,ts,summary,pushed,created,source,scene,'
                    'note,place_name,client_id,ack_by,ack_emoji,ack_at,payload '
                    'FROM peer_events '
                    'WHERE user=? AND ts>=? AND ts<? ORDER BY ts DESC',
                    (pid, start, end)):
                item = peer.trim_event(peer.serialize_peer_event(r), peer_policy)
                if item is not None:
                    peer_rows.append(item)
    return {'date': day,
            'mine': rows,
            'peer': {'closed_off': (not theirs_on) or halt['halted'],
                     'halted': halt,
                     'events': peer_rows}}


@router.get('/api/peer/settings')
def peer_settings_get(user=Depends(current_user)):
    """四类共享开关 + 分档 policy（v2；老客户端只读前四个键，行为不变）。"""
    with connect() as c:
        return {**peer.load_settings(c, user['id']),
                'policy': peer.load_policy(c, user['id'])}


@router.put('/api/peer/settings')
def peer_settings_put(body: dict = Body(default=...), user=Depends(current_user)):
    """四类共享开关（location/track/events/usage）+ 分档 policy 各自独立。

    2.8.7：policy 为事实源、四开关是投影（映射表见 `peer.SWITCH_MAP_DOC`）；
    每次策略变更落一行审计（双方可读、不可删），并把变更写进对方动态流。
    """
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        saved, changes, _rev = peer.save_settings_with_audit(
            c, user['id'], body or {})
        if not peer_home.allowed(c, user['id']):
            peer_places.change(c, user['id'], {'kind': 'arrival', 'enabled': False}, now())
        _bump_peer(c)
    return {**saved, 'changes': [d for _, d in changes]}


@router.get('/api/peer/collector-state')
def peer_collector_state_get(user=Depends(current_user)):
    """查询本机采集期望态（未上报过的用户返回 expected=None，巡检休眠）。"""
    with connect() as c:
        st = peer.load_collector_expected(c, user['id'])
        return st if st is not None else {'expected': None, 'updated_at': None}


@router.put('/api/peer/collector-state')
def peer_collector_state_put(body: dict = Body(default=...), user=Depends(current_user)):
    """端侧上报采集期望态（expected + 可选 sample_interval_min=30|60），供 L2 断联巡检武装。"""
    if not isinstance(body, dict) or not isinstance(body.get('expected'), bool):
        raise HTTPException(422, 'expected 必须为布尔值')
    mode = body.get('sampling_mode')
    if mode is not None and mode not in ('point', 'continuous'):
        raise HTTPException(422, 'sampling_mode 必须为 point 或 continuous')
    interval_min = body.get('sample_interval_min')
    if interval_min is not None and interval_min not in (30, 60):
        raise HTTPException(422, 'sample_interval_min 仅支持 30 或 60')
    with connect() as c:
        c.execute('BEGIN IMMEDIATE')
        return peer.save_collector_expected(
            c, user['id'], body['expected'], sample_interval_min=interval_min, sampling_mode=mode)
