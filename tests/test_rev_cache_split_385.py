"""回归测试（3.8.5）：rev_cache 拆分——发聊天不击穿总览缓存，非聊天写入立即失效。"""
from app import db, rev_cache

HEADERS = {'X-Love-Space': '1'}


def _reset_cache():
    rev_cache._rev_cache['rev'] = -1
    rev_cache._rev_cache['data'] = {}


def _revs():
    with db.connect() as c:
        return {
            k: int(c.execute('SELECT value FROM app_state WHERE key=?', (k,)).fetchone()[0])
            for k in ('content_revision', 'chat_revision', 'overview_revision')
        }


def test_chat_and_chat_like_do_not_invalidate_overview_cache(client_a):
    _reset_cache()
    uid = client_a.get('/api/me').json()['user']['id']
    yb = client_a.get('/api/yearbook').json()
    client_a.get('/api/dashboard')
    client_a.get('/api/calendar')
    client_a.get('/api/on-this-day')

    sentinel = {'__sentinel__': True}
    yb_key = ('yearbook', uid, yb['year'])
    rev_cache._rev_cache['data'][yb_key] = sentinel
    before = _revs()

    # 发送聊天消息
    r_chat = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'chat',
        'body': {'content': '你好呀，这条消息不应该击穿总览缓存'},
    })
    assert r_chat.status_code == 200, r_chat.text
    chat_id = r_chat.json()['id']

    mid = _revs()
    assert mid['content_revision'] > before['content_revision']
    assert mid['chat_revision'] > before['chat_revision']
    assert mid['overview_revision'] == before['overview_revision']
    assert client_a.get('/api/yearbook').json().get('__sentinel__') is True

    # 点赞聊天消息同样不击穿总览缓存
    r_like = client_a.post(f'/api/records/{chat_id}/like', headers=HEADERS)
    assert r_like.status_code == 200, r_like.text
    after = _revs()
    assert after['content_revision'] > mid['content_revision']
    assert after['overview_revision'] == before['overview_revision']
    assert client_a.get('/api/yearbook').json().get('__sentinel__') is True

    # 清理
    client_a.delete(f'/api/records/{chat_id}', headers=HEADERS)


def test_post_comment_and_like_invalidate_overview_cache(client_a):
    _reset_cache()
    before_yb = client_a.get('/api/yearbook').json()
    before_rev = _revs()

    # 发动态 → overview_revision 推进，缓存失效，年报 total +1
    r_post = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'post',
        'body': {'title': '缓存失效验证', 'content': '动态正文'},
    })
    assert r_post.status_code == 200, r_post.text
    post_id = r_post.json()['id']
    after_post_rev = _revs()
    assert after_post_rev['overview_revision'] > before_rev['overview_revision']
    after_post_yb = client_a.get('/api/yearbook').json()
    assert after_post_yb['total'] == before_yb['total'] + 1

    # 发评论 → overview_revision 推进，缓存失效，interactions +1
    r_cmt = client_a.post(
        f'/api/records/{post_id}/comments',
        headers=HEADERS,
        json={'content': '一条评论'},
    )
    assert r_cmt.status_code == 200, r_cmt.text
    after_cmt_rev = _revs()
    assert after_cmt_rev['overview_revision'] > after_post_rev['overview_revision']
    after_cmt_yb = client_a.get('/api/yearbook').json()
    assert after_cmt_yb['interactions'] == after_post_yb['interactions'] + 1

    # 点赞动态 → overview_revision 推进，缓存失效，interactions +1
    r_like = client_a.post(f'/api/records/{post_id}/like', headers=HEADERS)
    assert r_like.status_code == 200, r_like.text
    after_like_rev = _revs()
    assert after_like_rev['overview_revision'] > after_cmt_rev['overview_revision']
    after_like_yb = client_a.get('/api/yearbook').json()
    assert after_like_yb['interactions'] == after_cmt_yb['interactions'] + 1

    # 清理
    client_a.delete(f'/api/records/{post_id}', headers=HEADERS)
