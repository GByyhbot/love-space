"""3.7.9 全模块回归专项测试：历史导入媒体保护、异常游标/参数防护、跨模块时区兼容。"""
import base64
import io
import json

from PIL import Image

from app import db, import_routes, worker


def _png_bytes():
    buf = io.BytesIO()
    Image.new('RGB', (8, 8), 'green').save(buf, 'PNG')
    return buf.getvalue()


def _b64(obj) -> str:
    raw = json.dumps(obj, separators=(',', ':')).encode()
    return base64.urlsafe_b64encode(raw).decode().rstrip('=')


def test_cleanup_preserves_imported_chat_media_after_30_days(client_a):
    uid = client_a.get('/api/me').json()['user']['id']
    mid = import_routes.save_import_media(uid, 'wechat.png', _png_bytes())
    assert mid is not None
    with db.connect() as c:
        row_before = c.execute('SELECT * FROM media WHERE id=?', (mid,)).fetchone()
        orig_path = db.original_path(row_before)
        old_ts = db.now() - 45 * 86400
        c.execute('UPDATE media SET created=? WHERE id=?', (old_ts, mid))
        iid = db.uid()
        c.execute(
            'INSERT INTO imports VALUES (?,?,?,?,?,?,?,?,?,?)',
            (iid, 'wechat', '历史聊天', uid, '["A","B"]', 'A', 1, old_ts, old_ts, old_ts),
        )
        c.execute(
            'INSERT INTO import_messages(import_id,sender,content,kind,sent_at,day,mine,media_id)'
            ' VALUES (?,?,?,?,?,?,?,?)',
            (iid, 'A', '[图片]', 'image', old_ts, '2026-10-01', 1, mid),
        )

    worker.cleanup()
    with db.connect() as c:
        assert c.execute('SELECT 1 FROM media WHERE id=?', (mid,)).fetchone() is not None
    assert orig_path.is_file()


def test_photos_cursor_rejects_malformed_and_non_dict_without_500(client_a):
    up = client_a.post('/api/media', files={'file': ('p.png', _png_bytes(), 'image/png')})
    assert up.status_code == 200
    mid = up.json()['id']
    post = client_a.post('/api/records', json={'kind': 'post', 'body': {'media': [mid]}})
    assert post.status_code == 200

    for bad in ('!!!not-base64!!!', _b64([1, 2, 3]), _b64({'s': 'upload', 'c': 'bad'}), _b64({'s': 'taken', 'ht': 'bad'})):
        res = client_a.get('/api/photos', params={'limit': 10, 'cursor': bad})
        assert res.status_code == 422, f'cursor={bad} returned {res.status_code}: {res.text}'


def test_photos_map_and_records_reject_nan_inf_params(client_a):
    assert client_a.get('/api/photos/map', params={'zoom': 'nan'}).status_code == 422
    assert client_a.get('/api/photos/map', params={'min_lat': 'inf'}).status_code == 422
    assert client_a.get('/api/records', params={'before': 'nan'}).status_code == 422
    assert client_a.get('/api/records', params={'before': 'inf'}).status_code == 422


def test_calendar_invalid_month_falls_back_cleanly(client_a):
    for bad in ('2026-99', '2026-00', '0000-01', 'invalid'):
        res = client_a.get('/api/calendar', params={'month': bad})
        assert res.status_code == 200, f'month={bad}: {res.text}'
        assert 'days' in res.json()


def test_invalid_or_empty_space_timezone_never_500s_across_modules(client_a):
    habit = client_a.post('/api/records', json={'kind': 'habit', 'body': {'title': '早睡'}})
    assert habit.status_code == 200
    hid = habit.json()['id']

    with db.connect() as c:
        orig_space = dict(db.setting(c, 'space', {}) or {})

    try:
        for bad_tz in ('', 'Mars/Olympus', None):
            with db.connect() as c:
                space = dict(orig_space)
                if bad_tz is None:
                    space.pop('timezone', None)
                else:
                    space['timezone'] = bad_tz
                db.set_setting(c, 'space', space)

            for path in ('/api/dashboard', '/api/weekly', '/api/yearbook', '/api/calendar', '/api/on-this-day'):
                res = client_a.get(path)
                assert res.status_code == 200, f'tz={bad_tz!r} path={path}: {res.text}'

            chk = client_a.post(f'/api/records/{hid}/check')
            assert chk.status_code == 200
            worker.schedule()
            worker.habit_reminders()
    finally:
        with db.connect() as c:
            db.set_setting(c, 'space', orig_space)
