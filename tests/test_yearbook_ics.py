"""小年报的深度统计、日历导出、聊天的引用/置顶字段。"""
import datetime as dt

DEEP_KEYS = ('active_days', 'streak', 'best_month', 'best_weekday',
             'top_kind', 'mood_top', 'words', 'interactions')


def test_yearbook_has_deep_stats(client_a):
    r = client_a.get('/api/yearbook')
    assert r.status_code == 200, r.text
    data = r.json()
    for key in DEEP_KEYS:
        assert key in data, key
    assert isinstance(data['active_days'], int)
    assert isinstance(data['streak'], int)
    assert isinstance(data['words'], list)
    assert isinstance(data['interactions'], int)
    assert data['best_month'] is None or 1 <= data['best_month']['month'] <= 12
    assert data['best_weekday'] is None or 0 <= data['best_weekday']['weekday'] <= 6


def test_yearbook_streak_counts_consecutive_days(client_a):
    # Keep all three records in the default reporting year, even on January 1–3.
    today = dt.date(dt.date.today().year, 1, 4)
    for offset in (1, 2, 3):
        day = (today - dt.timedelta(days=offset)).isoformat()
        r = client_a.post('/api/records', json={'kind': 'post', 'body': {'content': f'连续第{offset}天', 'date': day}})
        assert r.status_code == 200, r.text
    data = client_a.get('/api/yearbook').json()
    assert data['streak'] >= 3
    assert data['active_days'] >= 3


def test_yearbook_words_are_chinese_bigrams(client_a):
    for _ in range(10):
        r = client_a.post('/api/records', json={'kind': 'post', 'body': {'content': '樱花樱花'}})
        assert r.status_code == 200, r.text
    words = client_a.get('/api/yearbook').json()['words']
    assert any(w['w'] == '樱花' for w in words), words


def test_ics_export_contains_anniversary(client_a):
    r = client_a.post('/api/records', json={'kind': 'anniversary',
                                            'body': {'title': '在一起的日子', 'date': '2026-05-20', 'annual': True}})
    assert r.status_code == 200, r.text
    r = client_a.get('/api/export/ics')
    assert r.status_code == 200, r.text
    assert r.headers['content-type'].startswith('text/calendar')
    assert "filename*=UTF-8''" in r.headers['content-disposition']
    body = r.text
    assert body.startswith('BEGIN:VCALENDAR') and 'END:VCALENDAR' in body
    assert 'SUMMARY:在一起的日子' in body
    assert 'DTSTART;VALUE=DATE:20260520' in body
    assert 'RRULE:FREQ=YEARLY' in body


def test_chat_reply_and_pin(client_a):
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': '今晚吃什么'}})
    assert r.status_code == 200, r.text
    quoted = r.json()['id']
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {
        'content': '吃面吧', 'reply_to': {'id': quoted, 'text': '今晚吃什么'}, 'pinned': True}})
    assert r.status_code == 200, r.text
    record = r.json()
    assert record['body']['reply_to']['id'] == quoted
    assert record['body']['pinned'] is True


def test_chat_reply_rejects_bad_shape(client_a):
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': 'x', 'reply_to': 'nope'}})
    assert r.status_code == 422
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': 'x', 'reply_to': {'id': ''}}})
    assert r.status_code == 422
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': 'x', 'pinned': 'yes'}})
    assert r.status_code == 422


def test_chat_location_message(client_a):
    """聊天里的「位置」：只存归一化后的经纬度，越界或形状不对一律 422。"""
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {
        'content': '', 'location': {'lat': '31.230416', 'lng': 121.473701}}})
    assert r.status_code == 200, r.text
    record = r.json()['body']['location']
    assert record == {'lat': 31.23042, 'lng': 121.4737}
    for bad in ('nope', {'lat': 'x', 'lng': 1}, {'lat': 91, 'lng': 0}, {'lat': 0, 'lng': 181}):
        r = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': '', 'location': bad}})
        assert r.status_code == 422, f'{bad} 应该被拒绝'


def test_chat_song_message(client_a):
    """聊天里分享一首歌：只存摘要 + 音频媒体 id，空歌名/野路径一律 422。"""
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {
        'content': '', 'song': {'title': ' 晚安 ', 'artist': '陈奕迅', 'mid': 'abc123'}}})
    assert r.status_code == 200, r.text
    assert r.json()['body']['song'] == {'title': '晚安', 'artist': '陈奕迅', 'mid': 'abc123',
                                        'src': '', 'art': '', 'dur': 0}
    for bad in ('nope', {'title': ''}, {'title': 'x', 'mid': '../etc/passwd'}, {'title': 'x' * 121}):
        r = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': '', 'song': bad}})
        assert r.status_code == 422, f'{bad} 应该被拒绝'


def test_chat_song_online_preview(client_a):
    """在线搜来的歌没有本地媒体 id，只有 30 秒试听地址：只放行 Apple 家域名。

    白名单挡的是「把 body.song 当成任意 URL 跳板」——洗不掉就整条拒收，
    不能留一个空地址的卡片。
    """
    url = 'https://audio-ssl.itunes.apple.com/itunes-assets/AudioPreview/x.m4a'
    r = client_a.post('/api/records', json={'kind': 'chat', 'body': {
        'content': '', 'song': {'title': '晴天', 'artist': '周杰伦', 'src': url, 'dur': 269}}})
    assert r.status_code == 200, r.text
    song = r.json()['body']['song']
    assert song['src'] == url and song['dur'] == 269 and song['mid'] == ''
    for bad in ('http://audio-ssl.itunes.apple.com/x.m4a',
                'https://evil.example/x.mp3',
                'https://itunes.apple.com.evil.example/x.m4a'):
        r = client_a.post('/api/records', json={'kind': 'chat', 'body': {
            'content': '', 'song': {'title': '坏地址', 'src': bad}}})
        assert r.status_code == 422, f'{bad} 应该被拒绝'


def test_music_endpoints_guard(client_a):
    """在线搜歌的两个端点：空关键词不打外网，试听转发只认 Apple 域名。"""
    assert client_a.get('/api/music/search?q=').json()['items'] == []
    for bad in ('https://evil.example/x.mp3', 'http://audio-ssl.itunes.apple.com/x.m4a', 'not-a-url'):
        assert client_a.get('/api/music/stream', params={'u': bad}).status_code == 400


def test_reply_and_pin_dropped_for_non_chat(client_a):
    r = client_a.post('/api/records', json={'kind': 'post', 'body': {
        'content': '普通动态', 'reply_to': {'id': 'abc', 'text': '引用的'}, 'pinned': True}})
    assert r.status_code == 200, r.text
    body = r.json()['body']
    assert 'reply_to' not in body
    assert 'pinned' not in body


def test_chat_pin_toggle_keeps_recalled(client_a):
    rid = client_a.post('/api/records', json={'kind': 'chat', 'body': {'content': '置顶我'}}).json()['id']
    assert client_a.post(f'/api/records/{rid}/pin').json()['pinned'] is True
    assert client_a.post(f'/api/records/{rid}/recall').status_code == 200
    # 撤回后再取消置顶：recalled 不能被置顶接口顺手洗掉（这正是单开端点的原因）
    assert client_a.post(f'/api/records/{rid}/pin').json()['pinned'] is False
    row = [x for x in client_a.get('/api/records?kind=chat&limit=100').json() if x['id'] == rid][0]
    assert row['body']['recalled'] is True


def test_pin_rejects_non_chat(client_a):
    rid = client_a.post('/api/records', json={'kind': 'post', 'body': {'content': '普通动态'}}).json()['id']
    assert client_a.post(f'/api/records/{rid}/pin').status_code == 400

def test_yearbook_streak_stops_at_new_year(client_a):
    for day in ('2020-12-30', '2020-12-31', '2021-01-01'):
        response = client_a.post('/api/records', json={
            'kind': 'post', 'body': {'content': '跨年', 'date': day}})
        assert response.status_code == 200, response.text
    for year, count in [(2020, 2), (2021, 1)]:
        data = client_a.get(f'/api/yearbook?year={year}').json()
        assert data['streak'] == count
        assert data['active_days'] == count
