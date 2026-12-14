"""自动记账（订单号/商品内容/美团淘宝抖音代付/三层防重）与在线音乐（网易云/开源接口/自动下载入库）测试。"""
import shutil
from unittest.mock import AsyncMock, patch

import httpx
import pytest

from app import auto_ledger, db, music_online


@pytest.fixture(autouse=True)
def _clean_ledger_and_music(monkeypatch):
    monkeypatch.setenv('MUSIC_AUTO_DOWNLOAD', 'false')
    with db.connect() as c:
        c.execute("DELETE FROM records WHERE kind IN ('ledger', 'music')")
        c.execute("DELETE FROM media WHERE zone='music'")
        c.execute("DELETE FROM settings WHERE key='music_config'")
    with music_online._SEARCH_CACHE_LOCK:
        music_online._SEARCH_CACHE.clear()
    yield


# ── 自动记账测试 ──────────────────────────────────────────────────────────

def test_parse_meituan_taobao_douyin_daifu(client_a):
    # 1. 美团代付
    r1 = client_a.post('/api/ledger/parse', json={
        'text': '美团代付成功 实付 ¥38.50\n店铺名称：麦当劳（科技园店）\n商品名称：麦辣鸡腿堡双人套餐\n订单编号：MT2026120988776655',
    })
    assert r1.status_code == 200
    d1 = r1.json()
    assert d1['matched'] is True
    assert d1['amount'] == 38.5
    assert d1['pay_mode'] == 'meituan_daifu'
    assert d1['daifu_role'] == 'payer'
    assert d1['order_no'] == 'MT2026120988776655'
    assert '麦当劳' in d1['merchant']
    assert '麦辣鸡腿堡' in d1['item_name']
    assert d1['category'] == '餐饮'

    # 2. 淘宝帮付（请好友帮付）
    r2 = client_a.post('/api/ledger/parse', json={
        'text': '淘宝帮付 请好友帮我付 实付款 ￥199.00\n商品：冬季保暖毛绒睡衣情侣款\n订单号：TB2026120900112233',
    })
    assert r2.status_code == 200
    d2 = r2.json()
    assert d2['matched'] is True
    assert d2['amount'] == 199.0
    assert d2['pay_mode'] == 'taobao_daifu'
    assert d2['daifu_role'] == 'requester'
    assert d2['order_no'] == 'TB2026120900112233'
    assert '睡衣' in d2['item_name']

    # 3. 抖音帮付
    r3 = client_a.post('/api/ledger/parse', json={
        'text': '抖音帮付成功 已帮TA付款 66.80元\n商品名称：手工曲奇饼干礼盒\n订单编号：DY6988776655443322',
    })
    assert r3.status_code == 200
    d3 = r3.json()
    assert d3['matched'] is True
    assert d3['amount'] == 66.8
    assert d3['pay_mode'] == 'douyin_daifu'
    assert d3['daifu_role'] == 'payer'
    assert d3['order_no'] == 'DY6988776655443322'


def test_auto_ledger_dedup_by_order_no_and_enrichment(client_a, client_b):
    # 第一笔：通知先到，无订单号、无商品名，只有金额与渠道
    r1 = client_a.post('/api/ledger/auto', json={
        'amount': 42.5,
        'date': '2026-12-09',
        'merchant': '霸王茶姬',
        'source_app': 'wechat',
        'pay_mode': 'meituan_daifu',
        'daifu_role': 'payer',
        'scope': 'shared',
    })
    assert r1.status_code == 200
    j1 = r1.json()
    assert j1['duplicate'] is False
    rid = j1['record']['id']
    assert j1['record']['body']['pay_mode'] == 'meituan_daifu'

    # 第二笔：屏幕无障碍 3 秒后抓到同一笔（带订单号和商品名称）→ 不新建，自动补全到原记录！
    r2 = client_a.post('/api/ledger/auto', json={
        'amount': 42.5,
        'date': '2026-12-09',
        'order_no': 'MT2026120999887766',
        'merchant': '霸王茶姬',
        'item_name': '伯牙绝弦大杯×2',
        'source_app': 'meituan',
        'pay_mode': 'meituan_daifu',
        'daifu_role': 'payer',
    })
    assert r2.status_code == 200
    j2 = r2.json()
    assert j2['duplicate'] is True
    assert j2['enriched'] is True
    assert j2['record']['id'] == rid
    assert j2['record']['body']['order_no'] == 'MT2026120999887766'
    assert j2['record']['body']['item_name'] == '伯牙绝弦大杯×2'

    # 第三笔：另一方（client_b，代付发起方）提交同订单号 → 跨用户按 order_no 精确防重！
    r3 = client_b.post('/api/ledger/auto', json={
        'amount': 42.5,
        'date': '2026-12-09',
        'order_no': 'MT2026120999887766',
        'merchant': '霸王茶姬',
        'pay_mode': 'meituan_daifu',
        'daifu_role': 'requester',
    })
    assert r3.status_code == 200
    j3 = r3.json()
    assert j3['duplicate'] is True
    assert j3['reason'] == 'order_no'

    # 账本总数仍为 1
    recs = client_a.get('/api/records', params={'kind': 'ledger'}).json()
    assert len(recs) == 1


def test_personal_and_shared_ledger_separation(client_a, client_b):
    # A 记一笔个人账单 → 仅 A 可见，B 不可见
    ra = client_a.post('/api/ledger/auto', json={
        'amount': 18.0,
        'date': '2026-12-09',
        'merchant': '瑞幸咖啡',
        'scope': 'personal',
    })
    assert ra.status_code == 200
    rid_a = ra.json()['record']['id']
    assert ra.json()['record']['body']['scope'] == 'personal'

    # B 记一笔个人账单 → 仅 B 可见，A 不可见
    rb = client_b.post('/api/ledger/auto', json={
        'amount': 25.0,
        'date': '2026-12-09',
        'merchant': '喜茶',
        'scope': 'personal',
    })
    assert rb.status_code == 200
    rid_b = rb.json()['record']['id']

    a_ids = {r['id'] for r in client_a.get('/api/records', params={'kind': 'ledger'}).json()}
    b_ids = {r['id'] for r in client_b.get('/api/records', params={'kind': 'ledger'}).json()}
    assert rid_a in a_ids and rid_b not in a_ids
    assert rid_b in b_ids and rid_a not in b_ids

    # A 把个人账单转为共同账单 → 双方均可见
    r_promote = client_a.put(f'/api/records/{rid_a}', json={
        'kind': 'ledger',
        'body': {**ra.json()['record']['body'], 'scope': 'shared'},
    })
    assert r_promote.status_code == 200
    b_ids_after = {r['id'] for r in client_b.get('/api/records', params={'kind': 'ledger'}).json()}
    assert rid_a in b_ids_after


def test_music_config_persistence_and_cookie_masking(client_a):
    r0 = client_a.get('/api/music/config')
    assert r0.status_code == 200

    r1 = client_a.put('/api/music/config', json={
        'provider': 'gdstudio',
        'api_base': 'http://netease-api:3000',
        'netease_cookie': 'MUSIC_U=secret_token_123',
        'quality': 'exhigh',
        'auto_download': True,
    })
    assert r1.status_code == 200
    d1 = r1.json()
    assert d1['provider'] == 'gdstudio'
    assert d1['api_base'] == 'http://netease-api:3000'
    assert d1['quality'] == 'exhigh'
    assert d1['has_cookie'] is True
    assert 'secret_token_123' not in str(d1)

    # 清除 Cookie
    r2 = client_a.put('/api/music/config', json={'clear_cookie': True, 'api_base': ''})
    assert r2.status_code == 200
    assert r2.json()['has_cookie'] is False
    assert r2.json()['api_base'] == ''


# ── 在线音乐（网易云/开源 + 自动下载入库）测试 ──────────────────────────────

def test_music_url_whitelist_and_ssrf_block(monkeypatch):
    assert music_online.music_url('https://music.163.com/song/media/outer/url?id=186016.mp3')
    assert music_online.music_url('http://p1.music.126.net/abc/123.jpg').startswith('https://')
    assert music_online.music_url('https://music-api.gdstudio.xyz/api.php?types=url')
    assert music_online.music_url('https://audio-ssl.itunes.apple.com/test.m4a')
    # SSRF 拦截
    assert music_online.music_url('http://127.0.0.1:8080/secret') == ''
    assert music_online.music_url('https://evil.example.com/a.mp3') == ''

    # 配置自建 MUSIC_API_BASE 后，允许该主机 http 访问
    monkeypatch.setenv('MUSIC_API_BASE', 'http://netease-api:3000')
    assert music_online.music_url('http://netease-api:3000/song/url/v1?id=1') == 'http://netease-api:3000/song/url/v1?id=1'


def test_music_search_netease_and_auto_import_dedup(client_a):
    fake_mp3 = _silent_mp3(269)
    fake_search_items = [{
        'id': '186016',
        'provider': 'netease',
        'title': '晴天',
        'artist': '周杰伦',
        'album': '叶惠美',
        'preview': 'https://music.163.com/song/media/outer/url?id=186016.mp3',
        'art': 'https://p1.music.126.net/cover.jpg?param=300y300',
        'dur': 269,
    }]

    with patch.object(music_online, '_search_netease_direct', new=AsyncMock(return_value=fake_search_items)):
        rs = client_a.get('/api/music/search', params={'q': '晴天'})
        assert rs.status_code == 200
        js = rs.json()
        assert js['provider'] == 'netease'
        assert len(js['items']) == 1
        assert js['items'][0]['id'] == '186016'

    # 模拟下载音频流：第一条候选返回 HTML（模拟外链 VIP 拦截），第二条返回真 MP3
    class _FakeStreamResp:
        def __init__(self, status_code, content_type, body):
            self.status_code = status_code
            self.headers = {'content-type': content_type}
            self._body = body

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def aiter_bytes(self, chunk_size=65536):
            yield self._body

    def _fake_stream(self, method, url, **kwargs):
        if 'vip-blocked' in url:
            return _FakeStreamResp(200, 'text/html', b'<html>404 Not Found</html>' * 100)
        return _FakeStreamResp(200, 'audio/mpeg', fake_mp3)

    with patch.object(
        music_online,
        'resolve_audio_candidates',
        new=AsyncMock(return_value=[
            'https://music.163.com/vip-blocked.mp3',
            'https://music.163.com/song/media/outer/url?id=186016.mp3',
        ]),
    ), patch.object(httpx.AsyncClient, 'stream', new=_fake_stream):
        r_imp1 = client_a.post('/api/music/import', json={
            'title': '晴天',
            'artist': '周杰伦',
            'provider': 'netease',
            'song_id': '186016',
            'src': 'https://music.163.com/song/media/outer/url?id=186016.mp3',
            'dur': 269,
            'add_to_playlist': True,
        })
        assert r_imp1.status_code == 200
        d1 = r_imp1.json()
        assert d1['deduplicated'] is False
        assert d1['mid']
        assert d1['record_id']

        # 验证已落盘到 media（zone='music'）并出现在音乐库中
        with db.connect() as c:
            mrow = c.execute('SELECT * FROM media WHERE id=?', (d1['mid'],)).fetchone()
            assert mrow is not None
            assert mrow['zone'] == 'music'
            assert mrow['mime'] == 'audio/mpeg'
            assert db.original_path(mrow) == db.DATA / 'media' / 'music' / '周杰伦 - 晴天.mp3'
            assert db.original_path(mrow).read_bytes() == fake_mp3
        music_recs = client_a.get('/api/records', params={'kind': 'music'}).json()
        assert len(music_recs) == 1
        assert music_recs[0]['body']['title'] == '晴天'

        # 再次使用同一首歌 → 自动去重，不重复下载、不重复建歌单条目
        r_imp2 = client_a.post('/api/music/import', json={
            'title': '晴天',
            'artist': '周杰伦',
            'provider': 'netease',
            'song_id': '186016',
            'src': 'https://music.163.com/song/media/outer/url?id=186016.mp3',
            'dur': 269,
            'add_to_playlist': True,
        })
        assert r_imp2.status_code == 200
        d2 = r_imp2.json()
        assert d2['deduplicated'] is True
        assert d2['mid'] == d1['mid']
        assert len(client_a.get('/api/records', params={'kind': 'music'}).json()) == 1


def test_lyrics_lookup_and_privacy(client_a, monkeypatch):
    monkeypatch.setattr(music_online, 'get_api_base', lambda: 'https://catalog.test')
    monkeypatch.setattr(music_online, 'get_provider', lambda: 'netease')
    requests = []

    async def fake_get(self, url, **kwargs):
        requests.append((url, kwargs['params']))
        return music_online.httpx.Response(
            200, request=music_online.httpx.Request('GET', url),
            json={'code': 200, 'lrc': {'lyric': '[00:01.00]A'}, 'tlyric': {'lyric': '[00:01.00]甲'}})

    monkeypatch.setattr(music_online.httpx.AsyncClient, 'get', fake_get)
    for params in ({'id': 'private title'}, {'id': '234', 'provider': 'itunes'}):
        assert client_a.get('/api/music/lyrics', params=params).json()['lrc'] == ''
    assert not requests
    result = client_a.get('/api/music/lyrics', params={'id': '42'})
    assert result.json() == {'lrc': '[00:01.00]A', 'translation': '[00:01.00]甲'}
    assert requests == [('https://catalog.test/lyric', {'id': '42'})]

    with music_online._LYRICS_CACHE_LOCK:
        music_online._LYRICS_CACHE.clear()

    async def broken_get(self, url, **kwargs):
        raise music_online.httpx.ConnectTimeout('timeout')

    monkeypatch.setattr(music_online.httpx.AsyncClient, 'get', broken_get)
    assert client_a.get('/api/music/lyrics?id=42').status_code == 502


def test_lyrics_fallback_by_title_and_lrclib(client_a, monkeypatch):
    with music_online._LYRICS_CACHE_LOCK:
        music_online._LYRICS_CACHE.clear()
    monkeypatch.setattr(music_online, '_search_netease_direct', AsyncMock(return_value=[]))
    monkeypatch.setattr(music_online, '_search_gdstudio', AsyncMock(return_value=[]))
    monkeypatch.setattr(
        music_online,
        '_fetch_lrclib_lyric',
        AsyncMock(return_value={'lrc': '[00:05.00]故事的小黄花', 'translation': ''}),
    )
    res = client_a.get('/api/music/lyrics', params={'title': '晴天', 'artist': '周杰伦'})
    assert res.status_code == 200
    assert '故事的小黄花' in res.json()['lrc']


def _silent_mp3(seconds):
    # MPEG-1 Layer III: 128 kb/s, 48 kHz, 1152 samples per 384-byte frame.
    # Round up to a whole frame so ffprobe's integer duration matches the selection.
    frame = b'\xff\xfb\x94\x00' + bytes(380)
    return frame * ((seconds * 48000 + 1151) // 1152)


@pytest.mark.skipif(not shutil.which('ffprobe'), reason='requires ffprobe (installed in CI)')
def test_import_samples_have_declared_duration(tmp_path):
    sample = tmp_path / 'track.mp3'
    for seconds in (30, 226, 240):
        sample.write_bytes(_silent_mp3(seconds))
        assert music_online._probe_music(sample)[0] == seconds
    with pytest.raises(RuntimeError, match='音频时长'):
        music_online._check_music_identity('夜曲', '周杰伦', 226, music_online._probe_music(sample))


def test_music_import_unblocks_30s_trial_clip(client_a):
    trial_mp3 = _silent_mp3(30)
    full_mp3 = _silent_mp3(226)

    class _FakeResp:
        def __init__(self, body):
            self.status_code = 200
            self.headers = {'content-type': 'audio/mpeg'}
            self._body = body

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def aiter_bytes(self, chunk_size=65536):
            yield self._body

    def _fake_stream(self, method, url, **kwargs):
        if 'kuwo.cn' in url:
            return _FakeResp(full_mp3)
        return _FakeResp(trial_mp3)

    with patch.object(
        music_online,
        'resolve_audio_candidates',
        new=AsyncMock(return_value=['https://music.163.com/song/media/outer/url?id=999999.mp3']),
    ), patch.object(
        music_online,
        '_resolve_unblock_candidates',
        new=AsyncMock(return_value=['https://sycdn.kuwo.cn/full_track.mp3']),
    ), patch.object(httpx.AsyncClient, 'stream', new=_fake_stream):
        r = client_a.post('/api/music/import', json={
            'title': '夜曲',
            'artist': '周杰伦',
            'provider': 'netease',
            'song_id': '999999',
            'dur': 226,
            'add_to_playlist': True,
        })
        assert r.status_code == 200
        mid = r.json()['mid']
        with db.connect() as c:
            mrow = c.execute('SELECT size FROM media WHERE id=?', (mid,)).fetchone()
            assert mrow['size'] == len(full_mp3)


def test_resolve_legacy_itunes_track_via_self_hosted_api(monkeypatch):
    import asyncio

    # 验证 allow_http_cdn 对合法解灰 CDN 放行，对内网 SSRF 仍拦截
    assert music_online.music_url('http://bd-er.kuwo.cn/track.mp3') == ''
    assert music_online.music_url('http://bd-er.kuwo.cn/track.mp3', allow_http_cdn=True) == 'http://bd-er.kuwo.cn/track.mp3'
    assert music_online.music_url('http://127.0.0.1:8080/secret', allow_http_cdn=True) == ''

    monkeypatch.setenv('MUSIC_API_BASE', 'http://netease-api:3000')
    # 模拟历史 iTunes 30 秒试听记录（无 provider / song_id），反查必须保留翻唱版本和歌手，不能信任未核验的裸链接
    def handle(req: httpx.Request):
        assert req.url.host == 'netease-api' and req.url.port == 3000
        path = req.url.path
        if path == '/cloudsearch':
            return httpx.Response(200, request=req, json={
                'result': {'songs': [{'id': 254589, 'name': '很爱很爱你 (翻唱版)', 'ar': [{'name': '郝嘉玺'}]}]},
            })
        if path == '/song/url/v1':
            return httpx.Response(200, request=req, json={
                'data': [{'id': 254589, 'url': 'https://music.163.com/trial.mp3', 'freeTrialInfo': {'start': 0, 'end': 30}, 'size': 480000}],
            })
        if path == '/song/url/match':
            return httpx.Response(200, request=req, json={
                'code': 200,
                'data': 'http://bd-er.kuwo.cn/full.mp3',
            })
        return httpx.Response(404, request=req)

    preview = 'https://audio-ssl.itunes.apple.com/itunes-assets/AudioPreview211/v4/test.m4a'

    async def _run():
        # 只模拟传输层，保留真实请求组装，同时隔离本机代理和网络。
        async with httpx.AsyncClient(transport=httpx.MockTransport(handle), trust_env=False) as client:
            return await music_online.resolve_audio_candidates(
                client,
                provider='',
                song_id='',
                fallback_url=preview,
                title='很爱很爱你 (翻唱版)',
                artist='郝嘉玺',
                include_unblock=False,
            )

    cands = asyncio.run(_run())
    assert 'http://bd-er.kuwo.cn/full.mp3' not in cands
    assert preview in cands
    assert 'https://music.163.com/song/media/outer/url?id=254589.mp3' in cands

    # 同时验证空 api_base 时 server_managed=True 且 get_api_base 回退到环境变量
    pub = music_online.get_public_config()
    assert pub['server_managed'] is True
    assert pub['api_base'] == ''
    assert music_online.get_api_base() == 'http://netease-api:3000'


def test_import_song_attaches_mid_to_existing_record(client_a):
    import asyncio
    import json

    fake_mp3 = _silent_mp3(240)
    with db.connect() as c:
        uid = c.execute('SELECT id FROM users LIMIT 1').fetchone()['id']
        rid = db.uid()
        ts = db.now()
        body = {
            'title': '旧歌回填测试',
            'content': '测试歌手',
            'song': {'title': '旧歌回填测试', 'artist': '测试歌手', 'mid': '', 'src': 'https://music.163.com/a.mp3', 'dur': 30},
        }
        c.execute(
            'INSERT INTO records(id,kind,author,body,created,updated,deleted,published)'
            ' VALUES (?,?,?,?,?,?,NULL,?)',
            (rid, 'music', uid, db.dumps(body), ts, ts, ts),
        )

    class _FakeResp:
        status_code = 200
        headers = {'content-type': 'audio/mpeg'}

        async def __aenter__(self):
            return self

        async def __aexit__(self, *args):
            return False

        async def aiter_bytes(self, chunk_size=65536):
            yield fake_mp3

    with patch.object(
        music_online,
        'resolve_audio_candidates',
        new=AsyncMock(return_value=['https://sycdn.kuwo.cn/full.mp3']),
    ), patch.object(httpx.AsyncClient, 'stream', return_value=_FakeResp()):
        res = asyncio.run(music_online.import_song_to_library(
            owner_id=uid,
            title='旧歌回填测试',
            artist='测试歌手',
            src='https://music.163.com/a.mp3',
            dur=240,
            add_to_playlist=False,
            target_record_id=rid,
        ))

    mid = res['mid']
    assert mid
    with db.connect() as c:
        row = c.execute('SELECT * FROM records WHERE id=?', (rid,)).fetchone()
        updated = json.loads(row['body'])
        assert updated['song']['mid'] == mid
        assert mid in updated['media']
        assert updated['dur'] == res['dur'] and updated['dur'] > 30
        assert updated['song']['dur'] == res['dur']


def test_music_search_cache_keeps_fallback_provider(client_a, monkeypatch):
    import asyncio

    monkeypatch.setattr(music_online, 'get_api_base', lambda: '')
    monkeypatch.delenv('MUSIC_PROVIDER', raising=False)
    monkeypatch.setattr(music_online, 'load_saved_config', lambda: {})
    monkeypatch.setattr(music_online, 'get_provider', lambda: 'netease')
    direct = AsyncMock(return_value=[])
    fallback = AsyncMock(return_value=[{'id': '11', 'title': '晚安', 'provider': 'itunes'}])
    monkeypatch.setattr(music_online, '_search_netease_direct', direct)
    monkeypatch.setattr(music_online, '_search_gdstudio', AsyncMock(return_value=[]))
    monkeypatch.setattr(music_online, '_search_itunes', fallback)

    async def search():
        return await music_online.search_online_music('晚安')

    first = asyncio.run(search())
    cached = asyncio.run(search())
    assert first['provider'] == cached['provider'] == 'itunes'
    assert cached['items'] == first['items']
    direct.assert_awaited_once()
    fallback.assert_awaited_once()


def test_wrong_track_is_not_saved_or_attached(client_a, monkeypatch, tmp_path):
    from contextlib import asynccontextmanager

    @asynccontextmanager
    async def stream(*args, **kwargs):
        yield httpx.Response(200, headers={'content-type': 'audio/mpeg'},
                             content=b'ID3' + b'0' * (1100 * 1024))

    monkeypatch.setattr(httpx.AsyncClient, 'stream', stream)
    monkeypatch.setattr(music_online, 'resolve_audio_candidates',
                        AsyncMock(return_value=['https://music.163.com/wrong.mp3']))
    monkeypatch.setattr(db, 'media_dir', lambda *args: tmp_path)
    monkeypatch.setattr(music_online, '_probe_music', lambda path: (177, '别的歌', '其他人'))
    response = client_a.post('/api/music/import', json={
        'title': '你懂得', 'artist': 'Xiao Shen Yang & 沈春阳',
        'provider': 'netease', 'song_id': '9988', 'dur': 177, 'add_to_playlist': True,
    })
    assert response.status_code == 502
    assert '歌名不符' in response.json()['detail']
    assert not list(tmp_path.iterdir())
    with db.connect() as c:
        assert not c.execute("SELECT 1 FROM records WHERE kind='music'").fetchone()
        assert not c.execute("SELECT 1 FROM media WHERE zone='music'").fetchone()
