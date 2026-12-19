"""本人主动设置的到家提醒。围栏只存在服务端，接口只返回是否启用。"""
import json

from . import db, peer, peer_agg

MAX_AGE = 180
ENTER_M = 150
EXIT_M = 300
CONFIRM_SEC = 30
# Fresh stationary heartbeats can arrive about 15 minutes apart.
HEARTBEAT_GAP = 20 * 60


def key(user_id):
    return f'peer_home:{user_id}'


def load(c, user_id):
    row = c.execute('SELECT value FROM app_state WHERE key=?', (key(user_id),)).fetchone()
    return json.loads(row['value']) if row else None


def save(c, user_id, state):
    if state is None:
        c.execute('DELETE FROM app_state WHERE key=?', (key(user_id),))
        return
    c.execute('INSERT INTO app_state(key,value) VALUES (?,?) '
              'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
              (key(user_id), db.dumps(state)))


def allowed(c, user_id):
    p = peer.load_policy(c, user_id)
    return (not peer.halt_state(p)['halted'] and p['location_level'] == 'exact'
            and peer.load_settings(c, user_id)['events'])


def reliable(point, now):
    acc = point.get('acc')
    return (not str(point.get('id', '')).startswith('pl-hb-')
            and not point.get('backfill') and isinstance(acc, (int, float))
            and 0 < acc <= 50 and 0 <= now - point['ts'] <= MAX_AGE
            and -90 <= point['lat'] <= 90 and -180 <= point['lng'] <= 180)


def set_here(c, user_id, now):
    row = c.execute('SELECT id,lat,lng,ts,acc,speed,backfill FROM peer_location_points '
                    'WHERE user=? AND ts BETWEEN ? AND ? ORDER BY ts DESC LIMIT 1',
                    (user_id, now - MAX_AGE, now)).fetchone()
    if not row or not reliable(dict(row), now) or (row['speed'] or 0) > 2.5:
        return False
    save(c, user_id, dict(lat=row['lat'], lng=row['lng'], last=now, away=False))
    return True


def observe(c, user_id, points, now):
    state = load(c, user_id)
    if not state or not allowed(c, user_id):
        return
    for p in sorted(points, key=lambda pt: pt['ts']):
        ts = p['ts']
        if ts <= state['last'] or not reliable(p, now):
            continue
        if ts - state['last'] > HEARTBEAT_GAP:
            state.pop('since', None)
        state['last'] = ts
        distance = peer_agg.haversine_m(state['lat'], state['lng'], p['lat'], p['lng'])
        if state['away']:
            candidate = distance + p['acc'] <= ENTER_M and (p.get('speed') or 0) <= 2.5
        else:
            candidate = distance - p['acc'] >= EXIT_M
        if not candidate:
            state.pop('since', None)
            continue
        if ts - state.setdefault('since', ts) < CONFIRM_SEC:
            continue
        state.pop('since')
        state['away'] = not state['away']
        if state['away']:
            continue
        summary = 'TA 已到家（自动提醒）'
        c.execute('INSERT INTO peer_events(id,user,type,ts,summary,pushed,created) '
                  'VALUES (?,?,?,?,?,1,?)',
                  (db.uid(), user_id, 'arrive_place', ts, summary, now))
        db.notice(c, 'peer', summary, actor=user_id)
    save(c, user_id, state)
