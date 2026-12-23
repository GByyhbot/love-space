"""加密相册后端测试（共享加密相册 + 个人私密相册 + 双人同步密码）。"""
import io

import pytest
from PIL import Image

from app.main import connect

HEADERS = {'X-Love-Space': '1'}


@pytest.fixture(autouse=True)
def _isolate_upload_rate_limit():
    with connect() as c:
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'upload:%'")
    yield
    with connect() as c:
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'upload:%'")


def _png(color=(180, 120, 160)):
    buf = io.BytesIO()
    Image.new('RGB', (16, 16), color).save(buf, 'PNG')
    return buf.getvalue()


def _upload(client, name='p.png'):
    r = client.post('/api/media', headers=HEADERS, files={'file': (name, _png(), 'image/png')})
    assert r.status_code == 200, r.text
    return r.json()['id']


def test_album_lock_password_lifecycle_shared_and_personal(client_a, client_b):
    # 初始均未配置
    st_a = client_a.get('/api/album-lock/status', headers=HEADERS).json()
    assert st_a == {'shared_configured': False, 'personal_configured': False}

    # A 设置共享密码 → B 立即同步可见 shared_configured=True，但 B 的 personal 仍为 False
    r = client_a.post('/api/album-lock/password', headers=HEADERS, json={
        'scope': 'shared', 'password': '1234',
    })
    assert r.status_code == 200, r.text
    assert r.json()['shared_configured'] is True
    assert r.json()['personal_configured'] is False

    st_b = client_b.get('/api/album-lock/status', headers=HEADERS).json()
    assert st_b == {'shared_configured': True, 'personal_configured': False}

    # B 校验共享密码
    assert client_b.post('/api/album-lock/verify', headers=HEADERS, json={
        'scope': 'shared', 'password': '1234',
    }).json()['ok'] is True
    assert client_b.post('/api/album-lock/verify', headers=HEADERS, json={
        'scope': 'shared', 'password': '9999',
    }).json()['ok'] is False

    # A 设置个人密码，B 互不干扰
    assert client_a.post('/api/album-lock/password', headers=HEADERS, json={
        'scope': 'personal', 'password': 'abcd',
    }).status_code == 200
    assert client_b.get('/api/album-lock/status', headers=HEADERS).json()['personal_configured'] is False

    # 修改密码需校验原密码
    assert client_a.post('/api/album-lock/password', headers=HEADERS, json={
        'scope': 'personal', 'password': 'efgh', 'old_password': 'wrong',
    }).status_code == 403
    assert client_a.post('/api/album-lock/password', headers=HEADERS, json={
        'scope': 'personal', 'password': 'efgh', 'old_password': 'abcd',
    }).status_code == 200
    assert client_a.post('/api/album-lock/verify', headers=HEADERS, json={
        'scope': 'personal', 'password': 'efgh',
    }).json()['ok'] is True


def test_locked_albums_hidden_from_all_photos_and_personal_isolated(client_a, client_b):
    # 建 3 个相册：普通、共享加密、A 的个人私密
    a_normal = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '普通相册'},
    }).json()['id']
    a_shared = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '共享秘密', 'lock_mode': 'shared'},
    }).json()['id']
    a_personal = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '我的私密', 'lock_mode': 'personal'},
    }).json()['id']

    # 相册列表：A 能看到全部 3 个；B 看不到 A 的个人私密相册
    albums_a = {x['id'] for x in client_a.get('/api/records?kind=album', headers=HEADERS).json()}
    albums_b = {x['id'] for x in client_b.get('/api/records?kind=album', headers=HEADERS).json()}
    assert {a_normal, a_shared, a_personal}.issubset(albums_a)
    assert a_normal in albums_b and a_shared in albums_b
    assert a_personal not in albums_b

    # B 不可往 A 的个人私密相册传图
    mid_b = _upload(client_b, 'b.png')
    deny = client_b.post('/api/records', headers=HEADERS, json={
        'kind': 'post', 'body': {'media': [mid_b], 'album': a_personal, 'album_only': True},
    })
    assert deny.status_code == 422

    # A 往三个相册各传 1 张图
    m_normal = _upload(client_a, 'n.png')
    m_shared = _upload(client_a, 's.png')
    m_personal = _upload(client_a, 'p.png')
    for mid, aid in [(m_normal, a_normal), (m_shared, a_shared), (m_personal, a_personal)]:
        assert client_a.post('/api/records', headers=HEADERS, json={
            'kind': 'post', 'body': {'media': [mid], 'album': aid, 'album_only': True},
        }).status_code == 200

    # 「全部照片」（album=''）：加密相册照片彻底隐藏，只剩普通相册图
    all_ids_a = {x['id'] for x in client_a.get('/api/photos', headers=HEADERS).json()}
    assert m_normal in all_ids_a
    assert m_shared not in all_ids_a
    assert m_personal not in all_ids_a

    # 指定共享加密相册：A/B 均可在解锁后按 album=<id> 拉取
    shared_ids_b = {x['id'] for x in client_b.get(f'/api/photos?album={a_shared}', headers=HEADERS).json()}
    assert shared_ids_b == {m_shared}

    # 指定 A 的个人私密相册：A 可拉取，B 拉取为空
    personal_ids_a = {x['id'] for x in client_a.get(f'/api/photos?album={a_personal}', headers=HEADERS).json()}
    personal_ids_b = {x['id'] for x in client_b.get(f'/api/photos?album={a_personal}', headers=HEADERS).json()}
    assert personal_ids_a == {m_personal}
    assert personal_ids_b == set()

    # 改名时不带 lock_mode 仍保留原加密标记
    r_rename = client_a.put(f'/api/records/{a_shared}', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '共享秘密改名'},
    })
    assert r_rename.status_code == 200
    assert r_rename.json()['body'].get('lock_mode') == 'shared'


def test_album_only_video_visible_in_album_and_uses_album_zone(client_a):
    """直传相册的图片与视频：落独立 album 目录（不共用 timeline），且直传视频在相册拉取可见、时光仍隐藏。"""
    from app import db

    # 1. 直传图片 → zone=album（data/media/album/image/YYYY-MM）
    mid_img = _upload(client_a, 'direct.png')
    r_img = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post', 'body': {'media': [mid_img], 'album_only': True},
    })
    assert r_img.status_code == 200, r_img.text

    # 2. 直传视频 → zone=album（data/media/album/video/YYYY-MM）
    fake_mp4 = b'\x00\x00\x00\x18ftypmp42\x00\x00\x00\x00mp42isom'
    r_vid_up = client_a.post(
        '/api/media',
        headers=HEADERS,
        files={'file': ('clip.mp4', fake_mp4, 'video/mp4')},
    )
    assert r_vid_up.status_code == 200, r_vid_up.text
    mid_vid = r_vid_up.json()['id']
    r_vid = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post', 'body': {'media': [mid_vid], 'album_only': True},
    })
    assert r_vid.status_code == 200, r_vid.text
    vid_rid = r_vid.json()['id']

    with connect() as c:
        row_img = c.execute('SELECT * FROM media WHERE id=?', (mid_img,)).fetchone()
        row_vid = c.execute('SELECT * FROM media WHERE id=?', (mid_vid,)).fetchone()
    assert row_img['zone'] == 'album'
    assert row_vid['zone'] == 'album'
    assert db.media_dir(row_img['zone'], row_img['mime'], row_img['created']).parts[-3:-1] == ('album', 'image')
    assert db.media_dir(row_vid['zone'], row_vid['mime'], row_vid['created']).parts[-3:-1] == ('album', 'video')

    # 时光页（默认不带 include_album_only）：不显示直传视频
    tl_ids = {x['id'] for x in client_a.get('/api/records?kind=post', headers=HEADERS).json()}
    assert vid_rid not in tl_ids

    # 相册页（带 include_album_only=true&media_type=video）：正常返回直传视频
    alb_vids = client_a.get(
        '/api/records?kind=post&media_type=video&include_album_only=true',
        headers=HEADERS,
    ).json()
    assert any(x['id'] == vid_rid for x in alb_vids)


def test_migrate_album_only_media_from_timeline_to_album(client_a):
    """存量处于 timeline 目录的直传相册图片/视频，经 migrate_album_only_media 自动迁入 album 目录且对账平。"""
    from app import db

    # 创建一条普通时光图（应留在 timeline）和一条直传相册图（模拟老版本落在 timeline）
    m_tl = _upload(client_a, 'tl.png')
    assert client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post', 'body': {'content': '普通动态', 'media': [m_tl]},
    }).status_code == 200

    m_alb = _upload(client_a, 'legacy_alb.png')
    assert client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post', 'body': {'media': [m_alb], 'album_only': True},
    }).status_code == 200

    # 手工把 m_alb 放回 timeline 模拟旧版本存量
    with connect() as c:
        row = c.execute('SELECT * FROM media WHERE id=?', (m_alb,)).fetchone()
        alb_dir = db.media_dir('album', row['mime'], row['created'])
        tl_dir = db.media_dir('timeline', row['mime'], row['created'])
        tl_dir.mkdir(parents=True, exist_ok=True)
        for name in db._media_file_names(row):
            src = alb_dir / name
            if src.is_file():
                src.rename(tl_dir / name)
        c.execute("UPDATE media SET zone='timeline' WHERE id=?", (m_alb,))

    rep = db.migrate_album_only_media()
    assert rep['balanced'] is True
    assert rep['moved_rows'] >= 1
    assert rep['moved_files'] >= 1

    with connect() as c:
        r_tl = c.execute('SELECT * FROM media WHERE id=?', (m_tl,)).fetchone()
        r_alb = c.execute('SELECT * FROM media WHERE id=?', (m_alb,)).fetchone()
    assert r_tl['zone'] == 'timeline'
    assert r_alb['zone'] == 'album'
    assert (db.media_dir('album', r_alb['mime'], r_alb['created']) / (m_alb + r_alb['ext'])).is_file()

    # 幂等重跑：不再搬移
    rep2 = db.migrate_album_only_media()
    assert rep2['moved_rows'] == 0
    assert rep2['balanced'] is True




def test_private_restore_requires_album_and_preserves_visibility(client_a, client_b):
    album = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '私密恢复', 'lock_mode': 'personal'},
    }).json()['id']
    mid = _upload(client_a, 'recover.png')
    post = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post', 'body': {'album': album, 'album_only': True, 'media': [mid]},
    }).json()['id']
    base = '/api/records/'
    assert client_a.delete(base + album, headers=HEADERS).status_code == 200
    assert client_a.post(base + post + '/restore', headers=HEADERS).status_code == 409
    assert client_a.post(base + album + '/purge', headers=HEADERS).status_code == 409
    assert client_b.post(base + post + '/restore', headers=HEADERS).status_code == 404
    assert client_b.get(base + post, headers=HEADERS).status_code == 404
    assert client_a.post(base + album + '/restore', headers=HEADERS).status_code == 200
    assert client_a.get(base + post, headers=HEADERS).status_code == 404
    assert client_a.post(base + post + '/restore', headers=HEADERS).status_code == 200
    assert client_a.get(base + post, headers=HEADERS).json()['body']['album'] == album
    assert client_b.get(base + post, headers=HEADERS).status_code == 404
    assert mid not in {p['id'] for p in client_b.get('/api/photos', headers=HEADERS).json()}


def test_empty_deleted_private_album_can_still_be_purged(client_a):
    album = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'album', 'body': {'title': '空相册', 'lock_mode': 'personal'},
    }).json()['id']
    path = f'/api/records/{album}'
    assert client_a.delete(path, headers=HEADERS).status_code == 200
    assert client_a.post(path + '/purge', headers=HEADERS).status_code == 200
