"""2.8.7 道路吸附（高德 v4/grasproad/driving）+ 去毛刺 + 交通方式分档。

设计要点：
- 仅在 exact 档、仅对 car 段（剔除静止点对后的中位速度 > 7.0 m/s）外呼高德 grasproad；
- 外部 Key 仅从环境变量 AMAP_WEB_KEY 读取，绝不写入日志、异常、响应或客户端；
- 任何超时 / 网络 / 鉴权 / 业务错一律优雅回退原展示点列，不抛异常、不阻塞轨迹接口；
- 去毛刺先按单调前向投影插值赋时，优先走判据 C（隐含速度 > 45 m/s），无时间戳退判据 A（折返 ≤700 m 且间隙 ≤30 m）。
"""

from __future__ import annotations

import hashlib
import json
import math
import os
import sqlite3
import threading
import time

SNAP_CACHE_VERSION = 'v1'
MAX_POINTS_PER_CHUNK = 500
WALK_MAX_MPS = 2.5
BIKE_MAX_MPS = 7.0
STILL_FILTER_MPS = 0.5

SPUR_SPEED_LIMIT_MPS = 45.0
SPUR_GAP_M = 30.0
SPUR_FALLBACK_MAX_LEN_M = 700.0
SPUR_MAX_ROUNDS = 32

SEG_FAIL_COOLDOWN_SEC = 300.0
GLOBAL_AUTH_COOLDOWN_SEC = 600.0
TOTAL_SNAP_BUDGET_SEC = 10.0
HTTP_TIMEOUT_SEC = 6.0

ONGOING_TAIL_WINDOW_SEC = 900.0
TAIL_THROTTLE_SEC = 180.0
TAIL_THROTTLE_MAX_NEW_PTS = 5

AUTH_ERROR_CODES = frozenset({'10001', '10003', '10004', '10044'})
GRASPROAD_URL = 'https://restapi.amap.com/v4/grasproad/driving'

_CACHE_LOCK = threading.Lock()
_SEG_FAIL_UNTIL: dict[tuple[str, str, str], float] = {}
_SEG_FAIL_MAX = 256
_GLOBAL_COOLDOWN_UNTIL: float = 0.0
_TAIL_SNAP_CACHE: dict[tuple[str, str, float], dict] = {}
_TAIL_SNAP_MAX = 64


def reset_runtime_state() -> None:
    """清空进程内存态负缓存、全局熔断与末段节流缓存（单测隔离用）。"""
    global _GLOBAL_COOLDOWN_UNTIL
    with _CACHE_LOCK:
        _SEG_FAIL_UNTIL.clear()
        _GLOBAL_COOLDOWN_UNTIL = 0.0
        _TAIL_SNAP_CACHE.clear()


def haversine_m(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    r = 6371000.0
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dp = p2 - p1
    dl = math.radians(lng2 - lng1)
    a = (math.sin(dp / 2.0) ** 2
         + math.cos(p1) * math.cos(p2) * math.sin(dl / 2.0) ** 2)
    return 2.0 * r * math.asin(min(1.0, math.sqrt(a)))


def bearing_deg(lat1: float, lng1: float, lat2: float, lng2: float) -> float:
    p1 = math.radians(lat1)
    p2 = math.radians(lat2)
    dl = math.radians(lng2 - lng1)
    y = math.sin(dl) * math.cos(p2)
    x = math.cos(p1) * math.sin(p2) - math.sin(p1) * math.cos(p2) * math.cos(dl)
    return (math.degrees(math.atan2(y, x)) + 360.0) % 360.0


def polyline_distance_m(pts: list[dict]) -> float:
    if len(pts) < 2:
        return 0.0
    if 'x' in pts[0] and 'y' in pts[0]:
        return sum(
            math.hypot(float(b['x']) - float(a['x']), float(b['y']) - float(a['y']))
            for a, b in zip(pts, pts[1:])
        )
    return sum(
        haversine_m(float(a['lat']), float(a['lng']), float(b['lat']), float(b['lng']))
        for a, b in zip(pts, pts[1:])
    )


def extract_moving_runs(points: list[dict], stay_ranges: list[tuple]):
    """按 stay_ranges 索引边界切分移动段（绝不按时间戳重算第二套边界）。

    返回 [(seg_start_idx, seg_end_idx, seg_points, prev_stay_idx, next_stay_idx), ...]。
    """
    n = len(points)
    if n == 0:
        return []
    runs = []
    cursor = 0
    prev_stay_idx = None
    for idx, item in enumerate(stay_ranges or []):
        start_i, end_i = int(item[0]), int(item[1])
        if cursor < start_i:
            seg = [dict(p) for p in points[cursor:start_i]]
            runs.append((cursor, start_i - 1, seg, prev_stay_idx, idx))
        cursor = max(cursor, end_i + 1)
        prev_stay_idx = idx
    if cursor < n:
        seg = [dict(p) for p in points[cursor:n]]
        runs.append((cursor, n - 1, seg, prev_stay_idx, None))
    return runs


def classify_transport(seg_points: list[dict]) -> tuple[str, float]:
    """裁定 1：剔除 dt <= 0 与 < 0.5 m/s 静止点对后取中位速度定档。"""
    if len(seg_points) < 2:
        return 'walk', 0.0
    speeds = []
    for a, b in zip(seg_points, seg_points[1:]):
        dt = float(b['ts']) - float(a['ts'])
        if dt <= 0:
            continue
        v = haversine_m(float(a['lat']), float(a['lng']),
                        float(b['lat']), float(b['lng'])) / dt
        if v < STILL_FILTER_MPS:
            continue
        speeds.append(v)
    if not speeds:
        return 'walk', 0.0
    speeds.sort()
    med = speeds[len(speeds) // 2]
    if med < WALK_MAX_MPS:
        return 'walk', med
    if med <= BIKE_MAX_MPS:
        return 'bike', med
    return 'car', med


def segment_hash(seg_points: list[dict]) -> str:
    compact = [
        [round(float(p['ts']), 1), round(float(p['lat']), 6), round(float(p['lng']), 6)]
        for p in seg_points
    ]
    raw = json.dumps(compact, separators=(',', ':')).encode('utf-8')
    digest = hashlib.sha256(raw).hexdigest()[:24]
    return f'{SNAP_CACHE_VERSION}:{digest}'


def build_grasproad_payload(seg_points: list[dict]) -> list[dict]:
    """构造高德 v4/grasproad/driving 请求体；同秒重坐标先压重防 tm 重复。"""
    if not seg_points:
        return []
    deduped = [seg_points[0]]
    for p in seg_points[1:]:
        prev = deduped[-1]
        same_sec = int(float(p['ts'])) == int(float(prev['ts']))
        close = haversine_m(float(prev['lat']), float(prev['lng']),
                            float(p['lat']), float(p['lng'])) < 0.1
        if same_sec and close:
            continue
        if same_sec:
            # 不同位置落在同一整数秒：跳点避免 tm 重复触发 errcode=30001
            continue
        deduped.append(p)
    if len(deduped) < 2:
        return []

    out = []
    t0 = int(float(deduped[0]['ts']))
    for i, p in enumerate(deduped):
        lat, lng = float(p['lat']), float(p['lng'])
        if i + 1 < len(deduped):
            nlat, nlng = float(deduped[i + 1]['lat']), float(deduped[i + 1]['lng'])
            ag = bearing_deg(lat, lng, nlat, nlng)
            dts = max(1.0, float(deduped[i + 1]['ts']) - float(p['ts']))
            sp = haversine_m(lat, lng, nlat, nlng) / dts * 3.6
        else:
            plat, plng = float(deduped[i - 1]['lat']), float(deduped[i - 1]['lng'])
            ag = bearing_deg(plat, plng, lat, lng)
            sp = out[-1]['sp'] if out else 0.0
        tm = 0 if i == 0 else max(1, int(float(p['ts'])) - t0)
        out.append({
            'x': round(lng, 6),
            'y': round(lat, 6),
            'ag': round(ag, 1),
            'tm': tm,
            'sp': round(min(sp, 200.0), 1),
        })
    return out


def chunk_payload(payload: list[dict], size: int = MAX_POINTS_PER_CHUNK) -> list[list[dict]]:
    """按 ≤500 点切片，相邻片重叠 1 点，且保证每片首点 tm 重置后合理。"""
    if not payload:
        return []
    if len(payload) <= size:
        return [payload]
    chunks = []
    i = 0
    while i < len(payload):
        piece = [dict(item) for item in payload[i:i + size]]
        if i > 0 and piece:
            base_tm = int(piece[0]['tm'])
            for item in piece:
                item['tm'] = int(item['tm']) - base_tm
        chunks.append(piece)
        if i + size >= len(payload):
            break
        i += size - 1
    return chunks


def _merge_chunk_points(pieces: list[list[dict]]) -> list[dict]:
    merged: list[dict] = []
    for piece in pieces:
        if not piece:
            continue
        start_idx = 0
        if merged:
            last = merged[-1]
            first = piece[0]
            if haversine_m(last['lat'], last['lng'], first['lat'], first['lng']) < 1.0:
                start_idx = 1
        merged.extend(piece[start_idx:])
    return merged


def call_grasproad(
    payload: list[dict],
    key: str,
    *,
    timeout_sec: float = HTTP_TIMEOUT_SEC,
) -> tuple[list[dict] | None, str | None]:
    """外呼高德 grasproad/driving。异常永不向上抛出；日志/错误中绝不包含 Key。"""
    if not key or len(payload) < 2:
        return None, 'missing_key_or_points'
    try:
        import httpx
        with httpx.Client(
            timeout=httpx.Timeout(timeout_sec, connect=min(3.0, timeout_sec)),
            trust_env=False,
        ) as cli:
            r = cli.post(GRASPROAD_URL, params={'key': key}, json=payload)
        if r.status_code != 200:
            return None, f'http_{r.status_code}'
        j = r.json()
    except Exception as e:
        return None, type(e).__name__

    errcode = j.get('errcode')
    infocode = str(j.get('infocode') or '').strip()
    if errcode not in (0, '0'):
        code = infocode or str(errcode or 'amap_error')
        return None, code

    raw_pts = (j.get('data') or {}).get('points') or []
    pts = []
    for item in raw_pts:
        try:
            pts.append({'lat': float(item['y']), 'lng': float(item['x'])})
        except (KeyError, TypeError, ValueError):
            continue
    if len(pts) < 2:
        return None, 'too_few_points'
    return pts, None


def _pt_ts(p: dict) -> float | None:
    if p.get('ts') is not None:
        return float(p['ts'])
    if p.get('t') is not None:
        return float(p['t'])
    return None


def _project_to_segment(px: float, py: float, ax: float, ay: float, bx: float, by: float) -> tuple[float, float]:
    dx = bx - ax
    dy = by - ay
    seg_len2 = dx * dx + dy * dy
    if seg_len2 <= 1e-12:
        return math.hypot(px - ax, py - ay), 0.0
    frac = ((px - ax) * dx + (py - ay) * dy) / seg_len2
    frac = max(0.0, min(1.0, frac))
    cx = ax + frac * dx
    cy = ay + frac * dy
    return math.hypot(px - cx, py - cy), frac


def assign_timestamps_monotonic(
    snapped_pts: list[dict],
    raw_pts: list[dict],
    *,
    window_ahead: int = 15,
) -> list[dict]:
    """按单调前向投影插值赋时：防真实往返绕行跳段压零 dt。"""
    if not snapped_pts:
        return []
    out = [dict(p) for p in snapped_pts]
    if not raw_pts or len(raw_pts) < 2:
        return out
    raw_ts = [_pt_ts(r) for r in raw_pts]
    if any(t is None for t in raw_ts):
        return out

    ts_key = 'ts' if 'ts' in raw_pts[0] else 't'
    is_xy = ('x' in out[0] and 'y' in out[0] and 'x' in raw_pts[0] and 'y' in raw_pts[0])
    if is_xy:
        rxy = [(float(r['x']), float(r['y'])) for r in raw_pts]
        sxy = [(float(s['x']), float(s['y'])) for s in out]
    else:
        lat0 = float(raw_pts[0]['lat'])
        lng0 = float(raw_pts[0]['lng'])
        cos0 = math.cos(math.radians(lat0))
        rxy = [((float(r['lng']) - lng0) * cos0 * 111320.0,
                (float(r['lat']) - lat0) * 111320.0) for r in raw_pts]
        sxy = [((float(s['lng']) - lng0) * cos0 * 111320.0,
                (float(s['lat']) - lat0) * 111320.0) for s in out]

    n_raw = len(raw_pts)
    cur_j = 0
    cur_frac = 0.0
    times: list[float] = []
    for sx, sy in sxy:
        best_score = float('inf')
        best_j = cur_j
        best_frac = cur_frac
        end_j = min(n_raw - 2, cur_j + window_ahead)
        for j in range(cur_j, end_j + 1):
            ax, ay = rxy[j]
            bx, by = rxy[j + 1]
            dd, frac = _project_to_segment(sx, sy, ax, ay, bx, by)
            if j == cur_j and frac < cur_frac:
                frac = cur_frac
                cx = ax + frac * (bx - ax)
                cy = ay + frac * (by - ay)
                dd = math.hypot(sx - cx, sy - cy)
            score = dd + 0.05 * (j - cur_j)
            if score < best_score:
                best_score = score
                best_j = j
                best_frac = frac
        t_j = float(raw_ts[best_j])
        t_n = float(raw_ts[best_j + 1])
        ti = t_j + (t_n - t_j) * best_frac
        if times and ti < times[-1]:
            ti = times[-1]
        times.append(ti)
        cur_j = best_j
        cur_frac = best_frac

    t_first = float(raw_ts[0])
    t_last = max(t_first, float(raw_ts[-1]))
    times[0] = t_first
    times[-1] = t_last
    for idx in range(1, len(times)):
        if times[idx] < times[idx - 1]:
            times[idx] = times[idx - 1]
        elif times[idx] > t_last:
            times[idx] = t_last

    for idx, item in enumerate(out):
        item[ts_key] = times[idx]
        if ts_key == 'ts' and 't' in item:
            item['t'] = times[idx]
    return out


def _dedup_consecutive(pts: list[dict], dist_fn) -> list[dict]:
    if not pts:
        return []
    out = [dict(pts[0])]
    for p in pts[1:]:
        if dist_fn(out[-1], p) < 1e-3:
            continue
        out.append(dict(p))
    return out


def prune_snapped_spurs(
    snapped_pts: list[dict],
    raw_pts: list[dict] | None = None,
    *,
    dist_fn=None,
    speed_limit: float = SPUR_SPEED_LIMIT_MPS,
    gap_m: float = SPUR_GAP_M,
    fallback_max_len_m: float = SPUR_FALLBACK_MAX_LEN_M,
) -> tuple[list[dict], list[dict]]:
    """① 连续重合点压重 → ② 单调投影插值赋时 → ③ 迭代毛刺剔除 → ④ 首尾锚定与非递减。"""
    if not snapped_pts:
        return [], []

    if dist_fn is None:
        if 'x' in snapped_pts[0] and 'y' in snapped_pts[0]:
            def _fn(a: dict, b: dict) -> float:
                return math.hypot(float(b['x']) - float(a['x']), float(b['y']) - float(a['y']))
        else:
            def _fn(a: dict, b: dict) -> float:
                return haversine_m(float(a['lat']), float(a['lng']), float(b['lat']), float(b['lng']))
        dist_fn = _fn

    pts = _dedup_consecutive(snapped_pts, dist_fn)
    has_raw_ts = bool(raw_pts and len(raw_pts) >= 2 and all(_pt_ts(r) is not None for r in raw_pts))
    if has_raw_ts:
        pts = assign_timestamps_monotonic(pts, raw_pts)
    has_ts = all(_pt_ts(p) is not None for p in pts)

    details: list[dict] = []
    for _ in range(SPUR_MAX_ROUNDS):
        n = len(pts)
        if n < 3:
            break
        cum = [0.0] * n
        for k in range(1, n):
            cum[k] = cum[k - 1] + dist_fn(pts[k - 1], pts[k])

        best_cand = None  # (plen, i, j, gap, implied_v, rule)
        for i in range(n - 2):
            for j in range(i + 2, n):
                gap = dist_fn(pts[i], pts[j])
                if gap > gap_m:
                    continue
                plen = cum[j] - cum[i]
                if plen <= max(2.0 * gap, 20.0):
                    continue
                if has_ts:
                    ti = _pt_ts(pts[i])
                    tj = _pt_ts(pts[j])
                    dt = (tj - ti) if (ti is not None and tj is not None) else 0.0
                    implied_v = (plen / dt) if dt > 1e-6 else float('inf')
                    if implied_v > speed_limit:
                        cand = (plen, i, j, gap, implied_v, 'C')
                        if best_cand is None or cand[0] > best_cand[0]:
                            best_cand = cand
                        break
                else:
                    if plen <= fallback_max_len_m:
                        cand = (plen, i, j, gap, None, 'A')
                        if best_cand is None or cand[0] > best_cand[0]:
                            best_cand = cand
                        break
        if best_cand is None:
            break
        plen, i, j, gap, implied_v, rule = best_cand
        pts = pts[:i + 1] + pts[j:]
        details.append({
            'path_len_m': round(plen, 1),
            'gap_m': round(gap, 1),
            'implied_v_mps': (round(implied_v, 1) if implied_v is not None and math.isfinite(implied_v)
                              else ('inf' if implied_v is not None else None)),
            'rule': rule,
        })

    if has_ts and pts:
        ts_key = 'ts' if 'ts' in pts[0] else 't'
        if has_raw_ts and raw_pts:
            pts[0][ts_key] = float(_pt_ts(raw_pts[0]))
            pts[-1][ts_key] = max(float(pts[0][ts_key]), float(_pt_ts(raw_pts[-1])))
        for k in range(1, len(pts)):
            cur_t = float(_pt_ts(pts[k]))
            prev_t = float(_pt_ts(pts[k - 1]))
            if cur_t < prev_t:
                pts[k][ts_key] = prev_t

    return pts, details


def _cache_read(c, user_id: str, day: str, seg_hash: str) -> dict | None:
    if c is None:
        return None
    try:
        row = c.execute(
            'SELECT raw_count, snapped_json, snapped_distance_m, spur_pruned '
            'FROM peer_track_snap_cache WHERE user=? AND day=? AND seg_hash=?',
            (user_id, day, seg_hash),
        ).fetchone()
    except sqlite3.OperationalError:
        return None
    if not row:
        return None
    try:
        snapped_pts = json.loads(row[1] if isinstance(row, tuple) else row['snapped_json'])
    except (ValueError, TypeError):
        return None
    if not isinstance(snapped_pts, list) or len(snapped_pts) < 2:
        return None
    dist_val = float(row[2] if isinstance(row, tuple) else row['snapped_distance_m'])
    pruned_val = int(row[3] if isinstance(row, tuple) else row['spur_pruned'])
    return {
        'snapped_pts': snapped_pts,
        'snapped_distance_m': dist_val,
        'spur_pruned': pruned_val,
    }


def _cache_write(
    c,
    user_id: str,
    day: str,
    seg_hash: str,
    raw_count: int,
    snapped_pts: list[dict],
    snapped_distance_m: float,
    spur_pruned: int,
    now: float,
) -> None:
    if c is None:
        return
    try:
        c.execute(
            'INSERT OR REPLACE INTO peer_track_snap_cache '
            '(user, day, seg_hash, raw_count, snapped_json, snapped_distance_m, spur_pruned, created) '
            'VALUES (?,?,?,?,?,?,?,?)',
            (user_id, day, seg_hash, int(raw_count),
             json.dumps(snapped_pts, separators=(',', ':')),
             float(snapped_distance_m), int(spur_pruned), float(now)),
        )
        # 立即提交缓存行释放 SQLite 排他写锁，避免后续路段外呼高德 HTTP 期间持锁长达 ~20s
        c.commit()
    except sqlite3.OperationalError:
        # 只读连接或无缓存表时静默跳过，不阻断接口
        pass


def snap_segment(
    c,
    user_id: str,
    day: str,
    seg_points: list[dict],
    *,
    is_ongoing_tail: bool = False,
    key: str | None = None,
    now: float | None = None,
    mono_now: float | None = None,
    budget_deadline: float | None = None,
) -> dict:
    """对单条移动段执行缓存查询 / 节流 / 分片吸附 / 去毛刺。永不抛异常。"""
    global _GLOBAL_COOLDOWN_UNTIL
    now_wall = float(time.time() if now is None else now)
    now_mono = float(time.monotonic() if mono_now is None else mono_now)
    api_key = (os.environ.get('AMAP_WEB_KEY', '') if key is None else key).strip()

    if len(seg_points) < 2:
        return {
            'snapped': False, 'points': [dict(p) for p in seg_points],
            'snapped_distance_m': polyline_distance_m(seg_points),
            'pre_prune_distance_m': polyline_distance_m(seg_points),
            'spur_pruned': 0, 'spur_details': [], 'api_calls': 0, 'cache_hit': False,
        }

    sh = segment_hash(seg_points)
    cached = _cache_read(c, user_id, day, sh)
    if cached is not None:
        pts = [dict(p) for p in cached['snapped_pts']]
        return {
            'snapped': True,
            'points': pts,
            'snapped_distance_m': cached['snapped_distance_m'],
            'pre_prune_distance_m': cached['snapped_distance_m'],
            'spur_pruned': cached['spur_pruned'],
            'spur_details': [],
            'api_calls': 0,
            'cache_hit': True,
        }

    tail_key = (str(user_id), str(day), round(float(seg_points[0]['ts']), 1))
    with _CACHE_LOCK:
        prev = _TAIL_SNAP_CACHE.get(tail_key) if is_ongoing_tail else None
    if prev is not None:
        delta_pts = len(seg_points) - int(prev['raw_count'])
        if (now_wall - float(prev['created'])) < TAIL_THROTTLE_SEC and 0 <= delta_pts < TAIL_THROTTLE_MAX_NEW_PTS:
            tail_raw = [dict(p) for p in seg_points[int(prev['raw_count']):]]
            combined = [dict(p) for p in prev['snapped_pts']] + tail_raw
            return {
                'snapped': True,
                'points': combined,
                'snapped_distance_m': polyline_distance_m(combined),
                'pre_prune_distance_m': polyline_distance_m(combined),
                'spur_pruned': int(prev['spur_pruned']),
                'spur_details': [],
                'api_calls': 0,
                'cache_hit': True,
                'throttled': True,
            }

    if not api_key:
        return {
            'snapped': False, 'points': [dict(p) for p in seg_points],
            'snapped_distance_m': polyline_distance_m(seg_points),
            'pre_prune_distance_m': polyline_distance_m(seg_points),
            'spur_pruned': 0, 'spur_details': [], 'api_calls': 0, 'cache_hit': False,
        }

    fail_key = (str(user_id), str(day), sh)
    with _CACHE_LOCK:
        global_cool = _GLOBAL_COOLDOWN_UNTIL
        seg_cool = _SEG_FAIL_UNTIL.get(fail_key, 0.0)
    if now_mono < global_cool or now_mono < seg_cool:
        return {
            'snapped': False, 'points': [dict(p) for p in seg_points],
            'snapped_distance_m': polyline_distance_m(seg_points),
            'pre_prune_distance_m': polyline_distance_m(seg_points),
            'spur_pruned': 0, 'spur_details': [], 'api_calls': 0, 'cache_hit': False,
        }

    if budget_deadline is not None and time.monotonic() >= budget_deadline:
        return {
            'snapped': False, 'points': [dict(p) for p in seg_points],
            'snapped_distance_m': polyline_distance_m(seg_points),
            'pre_prune_distance_m': polyline_distance_m(seg_points),
            'spur_pruned': 0, 'spur_details': [], 'api_calls': 0, 'cache_hit': False,
        }

    payload = build_grasproad_payload(seg_points)
    pieces = chunk_payload(payload, size=MAX_POINTS_PER_CHUNK)
    if not pieces:
        return {
            'snapped': False, 'points': [dict(p) for p in seg_points],
            'snapped_distance_m': polyline_distance_m(seg_points),
            'pre_prune_distance_m': polyline_distance_m(seg_points),
            'spur_pruned': 0, 'spur_details': [], 'api_calls': 0, 'cache_hit': False,
        }

    raw_pieces: list[list[dict]] = []
    api_calls = 0
    err_code = None
    for piece in pieces:
        if budget_deadline is not None:
            rem = budget_deadline - time.monotonic()
            if rem <= 0.05:
                err_code = 'budget_exceeded'
                break
            req_timeout = min(HTTP_TIMEOUT_SEC, rem)
        else:
            req_timeout = HTTP_TIMEOUT_SEC
        api_calls += 1
        got, err = call_grasproad(piece, api_key, timeout_sec=req_timeout)
        if err or not got:
            err_code = err or 'snap_failed'
            break
        raw_pieces.append(got)

    if err_code is not None or not raw_pieces:
        with _CACHE_LOCK:
            if err_code in AUTH_ERROR_CODES:
                _GLOBAL_COOLDOWN_UNTIL = now_mono + GLOBAL_AUTH_COOLDOWN_SEC
            else:
                if len(_SEG_FAIL_UNTIL) >= _SEG_FAIL_MAX:
                    expired = [k for k, t in _SEG_FAIL_UNTIL.items() if t <= now_mono]
                    for k in expired:
                        _SEG_FAIL_UNTIL.pop(k, None)
                    if len(_SEG_FAIL_UNTIL) >= _SEG_FAIL_MAX:
                        _SEG_FAIL_UNTIL.pop(next(iter(_SEG_FAIL_UNTIL)), None)
                _SEG_FAIL_UNTIL[fail_key] = now_mono + SEG_FAIL_COOLDOWN_SEC
        return {
            'snapped': False, 'points': [dict(p) for p in seg_points],
            'snapped_distance_m': polyline_distance_m(seg_points),
            'pre_prune_distance_m': polyline_distance_m(seg_points),
            'spur_pruned': 0, 'spur_details': [], 'api_calls': api_calls,
            'cache_hit': False, 'error': err_code,
        }

    merged = _merge_chunk_points(raw_pieces)
    pre_prune_m = polyline_distance_m(merged)
    pruned_pts, spur_details = prune_snapped_spurs(merged, seg_points)
    for pt in pruned_pts:
        pt.setdefault('acc', None)
        pt.setdefault('speed', None)
        pt.setdefault('place_name', '')
    post_prune_m = polyline_distance_m(pruned_pts)

    _cache_write(
        c, user_id, day, sh,
        len(seg_points), pruned_pts, post_prune_m, len(spur_details), now_wall,
    )
    if is_ongoing_tail:
        with _CACHE_LOCK:
            if len(_TAIL_SNAP_CACHE) >= _TAIL_SNAP_MAX:
                expired = [k for k, v in _TAIL_SNAP_CACHE.items() if (now_wall - float(v.get('created', 0))) >= TAIL_THROTTLE_SEC]
                for k in expired:
                    _TAIL_SNAP_CACHE.pop(k, None)
                if len(_TAIL_SNAP_CACHE) >= _TAIL_SNAP_MAX:
                    _TAIL_SNAP_CACHE.pop(next(iter(_TAIL_SNAP_CACHE)), None)
            _TAIL_SNAP_CACHE[tail_key] = {
                'created': now_wall,
                'raw_count': len(seg_points),
                'snapped_pts': [dict(p) for p in pruned_pts],
                'snapped_distance_m': post_prune_m,
                'spur_pruned': len(spur_details),
            }

    return {
        'snapped': True,
        'points': pruned_pts,
        'snapped_distance_m': post_prune_m,
        'pre_prune_distance_m': pre_prune_m,
        'spur_pruned': len(spur_details),
        'spur_details': spur_details,
        'api_calls': api_calls,
        'cache_hit': False,
    }
