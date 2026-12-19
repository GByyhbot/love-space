"""本人的地图收藏。只按登录身份访问，坐标沿用高德 GCJ-02。"""
import json

from fastapi import HTTPException

from . import db, peer_agg, peer_home


def _key(user_id):
    return f'peer_map_places:{user_id}'


def _point(value):
    if not isinstance(value, dict):
        raise HTTPException(422, '请在地图上选择位置')
    lat, lng = value.get('lat'), value.get('lng')
    if (type(lat) not in (int, float) or type(lng) not in (int, float)
            or not -85 <= lat <= 85 or not -180 <= lng <= 180 or (lat == 0 and lng == 0)):
        raise HTTPException(422, '位置无效，请重新选点')
    return {'lat': float(lat), 'lng': float(lng)}


def read(c, user_id):
    row = c.execute('SELECT value FROM app_state WHERE key=?', (_key(user_id),)).fetchone()
    places = json.loads(row['value']) if row else {}
    active = peer_home.load(c, user_id)
    # 3.4.0 的家只有围栏记录。保留原坐标，不暴露离家状态和时间。
    if active:
        places['home'] = {'lat': active['lat'], 'lng': active['lng']}
    return {'home': places.get('home'), 'work': places.get('work'), 'arrival': bool(active)}


def snapshot(c, user_id):
    result = read(c, user_id)
    row = c.execute('SELECT lat,lng FROM peer_location_latest WHERE user=?', (user_id,)).fetchone()
    try:
        result['center'] = _point(dict(row)) if row else None
    except HTTPException:
        result['center'] = None
    return result


def change(c, user_id, body, now):
    places = read(c, user_id)
    kind = body.get('kind')
    if kind == 'arrival':
        enabled = body.get('enabled')
        if type(enabled) is not bool or (enabled and not places['home']):
            raise HTTPException(422, '请先在地图上设置家')
        if enabled and not peer_home.allowed(c, user_id):
            raise HTTPException(422, '请先开启位置和事件共享')
        if enabled != places['arrival']:
            places['arrival'] = enabled
            _reset(c, user_id, places, now)
    elif kind in ('home', 'work'):
        if body.get('delete') is True:
            places[kind] = None
        else:
            places[kind] = _point(body.get('point'))
        if kind == 'home':
            _reset(c, user_id, places, now)
    else:
        raise HTTPException(422, '请选择家或单位')
    data = {k: places[k] for k in ('home', 'work') if places[k]}
    if data:
        c.execute('INSERT INTO app_state(key,value) VALUES (?,?) '
                  'ON CONFLICT(key) DO UPDATE SET value=excluded.value',
                  (_key(user_id), db.dumps(data)))
    else:
        c.execute('DELETE FROM app_state WHERE key=?', (_key(user_id),))
    return snapshot(c, user_id)


def _reset(c, user_id, places, now):
    home = places['home']
    state = dict(home, last=now, away=False) if home and places['arrival'] else None
    peer_home.save(c, user_id, state)


def label_stays(c, user_id, track):
    if track.get('level') != 'exact' or not track.get('stays'):
        return
    places = read(c, user_id)
    for stay in track['stays']:
        candidates = []
        for key, label in [('home', '家'), ('work', '单位')]:
            p = places[key]
            if p:
                d = peer_agg.haversine_m(stay['lat'], stay['lng'], p['lat'], p['lng'])
                if d <= peer_home.ENTER_M:
                    candidates.append((d, label))
        if candidates:
            stay['place_name'] = min(candidates)[1]
