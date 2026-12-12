"""一起看全链路测试：时间轴同步、邀请卡、VPN 代理路由、Node.js HPP 1.0 沙箱执行、AES 图床解密、HLS 改写与 Happy Capy。"""
import httpx
import pytest
from cryptography.hazmat.primitives import padding as sym_padding
from cryptography.hazmat.primitives.ciphers import Cipher, algorithms, modes

from app import db, dramas, hpp_host

HEADERS = {'X-Love-Space': '1'}

SAMPLE_HPP_PLUGIN = r"""
export const meta = {
  id: 'demo.hpp.test',
  name: '测试影视',
  version: '1.2.3',
  protocol: 1,
  mature: false,
  defaultHeaders: { Referer: 'https://demo.example.com/' },
};

export default hg => {
  return {
    home: {
      async getSections(params, ctx) {
        const res = await hg.http.fetch({
          url: 'https://demo.example.com/home',
          signal: ctx.signal,
          cache: { ttlSec: 60 },
        });
        const doc = hg.html.parse(res.data);
        const items = doc.select('div.card:has(a.title)').map(el => ({
          id: el.attr('data-id'),
          title: el.first('a.title').text(),
          type: 'series',
          cover: {
            url: el.first('img').attr('src'),
            transform: {
              type: 'aes-cbc',
              key: hg.codec.base64Encode(hg.codec.utf8Encode('1234567890abcdef')),
              iv: hg.codec.base64Encode(hg.codec.utf8Encode('abcdef1234567890')),
              padding: 'pkcs7',
            },
          },
        }));
        return { items: [{ id: 'hot', title: '热播', items }], next: null };
      },
    },
    catalog: {
      async getCategories() {
        return { items: [{ id: 'movie', label: '电影' }, { id: 'series', label: '剧集' }] };
      },
      async list(params) {
        const prev = await hg.storage.get('seen_count');
        await hg.storage.set('seen_count', (prev || 0) + 1, { ttlSec: 600 });
        const digest = hg.crypto.digest('sha256', String(params.categoryId || 'all'));
        return {
          items: [{ id: 'vid/01', title: `分类片(${digest.length})`, type: 'movie' }],
          next: null,
        };
      },
    },
    search: {
      async search(params) {
        return {
          items: [{ id: 'vid/01', title: `搜到:${params.query}`, type: 'series' }],
          next: null,
        };
      },
    },
    media: {
      async getDetail(params) {
        const seen = await hg.storage.get('seen_count');
        return {
          id: params.id,
          title: '测试剧集',
          type: 'series',
          description: `seen=${seen || 0}`,
          playlists: [{
            id: 'main',
            label: '默认线路',
            episodes: [
              { id: 'ep1', index: 1, label: '第1集' },
              { id: 'ep2', index: 2, label: '第2集' },
            ],
          }],
        };
      },
      async resolvePlayback(params) {
        return {
          servers: [{ id: 's1', label: '主线' }, { id: 's2', label: '备线' }],
          streams: [{
            url: `https://cdn.example.com/${params.episodeId || 'ep1'}/master.m3u8`,
            kind: 'media',
            format: 'hls',
            label: '1080P',
            serverId: params.serverId || 's1',
            headers: { Referer: 'https://cdn.example.com/' },
          }],
        };
      },
    },
  };
};
"""


def _encrypt_aes_cbc(raw: bytes, key: bytes, iv: bytes) -> bytes:
    padder = sym_padding.PKCS7(128).padder()
    padded = padder.update(raw) + padder.finalize()
    cipher = Cipher(algorithms.AES(key), modes.CBC(iv))
    encryptor = cipher.encryptor()
    return encryptor.update(padded) + encryptor.finalize()


def test_watch_sync_source_switch_and_invite_card(client_a, client_b):
    # 1. 上传视频并校验 media 可见性同步
    r = client_a.put('/api/watch', json={
        'source_type': 'hpp',
        'plugin_id': 'nonexistent.plugin',
        'item_id': '1',
    }, headers=HEADERS)
    assert r.status_code == 404

    # 2. 写入 watch_invite 聊天卡片
    bad_inv = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'chat',
        'body': {'watch_invite': {'v': 99}},
        'client_id': db.uid(),
    })
    assert bad_inv.status_code == 422

    inv = client_a.post('/api/records', headers=HEADERS, json={
        'kind': 'chat',
        'body': {'watch_invite': {'v': 1, 'title': '庆余年', 'source_label': '测试源'}},
        'client_id': db.uid(),
    })
    assert inv.status_code == 200, inv.text
    assert inv.json()['body']['watch_invite'] == {'v': 1, 'title': '庆余年', 'source_label': '测试源'}

    # 对方应收到定制邀请通知标题
    notices = client_b.get('/api/notices').json()
    assert any('邀请你一起看视频' in n['title'] for n in notices)


def test_watch_proxy_config_and_smart_routing():
    # 校验非法代理拒绝 + 合法代理保存 + 智能预设判定
    with pytest.raises(hpp_host.HppError) as exc_info:
        hpp_host.validate_proxy_url('ftp://192.168.31.1:7890')
    assert exc_info.value.status == 400

    with db.connect() as c:
        cfg = hpp_host.save_proxy_config(c, {
            'proxy_url': 'http://192.168.31.8:7890',
            'default_mode': 'direct',
            'manifest_use_proxy': True,
        })
        assert cfg['effective_proxy_url'] == 'http://192.168.31.8:7890'

        # VPN 推荐源在 inherit 模式下自动走代理
        url_vpn, use_vpn, mode_vpn = hpp_host.effective_proxy_decision(cfg, 'cg91.source')
        assert use_vpn is True and url_vpn == 'http://192.168.31.8:7890' and mode_vpn == 'inherit'

        # 国内直连推荐源在 inherit 模式下保持直连
        url_dir, use_dir, _ = hpp_host.effective_proxy_decision(cfg, 'kxyy.source')
        assert use_dir is False and url_dir is None

        # 单插件显式覆盖：强制直连 / 强制代理
        cfg2 = hpp_host.save_proxy_config(c, {
            'plugin_proxy': {'cg91.source': 'direct', 'kxyy.source': 'proxy'},
        })
        assert hpp_host.effective_proxy_decision(cfg2, 'cg91.source') == (None, False, 'direct')
        assert hpp_host.effective_proxy_decision(cfg2, 'kxyy.source') == ('http://192.168.31.8:7890', True, 'proxy')


def test_hpp_runner_end_to_end_with_aes_image_and_hls(client_a):
    # 准备加密 PNG 图片与模拟上游站点
    png_bytes = b'\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDRfake-png-payload'
    enc_img = _encrypt_aes_cbc(png_bytes, b'1234567890abcdef', b'abcdef1234567890')
    seen_headers = []

    def _handler(request: httpx.Request) -> httpx.Response:
        u = str(request.url)
        seen_headers.append((u, dict(request.headers)))
        if u == 'https://demo.example.com/home':
            html = (
                '<html><body>'
                '<div class="card" data-id="vid/01"><a class="title">测试剧集</a>'
                '<img src="https://img.example.com/poster.enc"></div>'
                '<div class="card" data-id="skip"><span>无标题</span></div>'
                '</body></html>'
            )
            return httpx.Response(200, text=html)
        if u == 'https://img.example.com/poster.enc':
            return httpx.Response(200, content=enc_img, headers={'content-type': 'application/octet-stream'})
        if u == 'https://cdn.example.com/ep1/master.m3u8':
            m3u8 = (
                '#EXTM3U\n'
                '#EXT-X-KEY:METHOD=AES-128,URI="enc.key"\n'
                '#EXTINF:5.0,\n'
                'seg0.ts\n'
            )
            return httpx.Response(200, text=m3u8, headers={'content-type': 'application/vnd.apple.mpegurl'})
        if u == 'https://cdn.example.com/ep1/seg0.ts':
            return httpx.Response(200, content=b'TS-SEGMENT-BYTES', headers={'content-type': 'video/mp2t'})
        if u == 'https://cdn.example.com/ep1/enc.key':
            return httpx.Response(200, content=b'0123456789abcdef', headers={'content-type': 'application/octet-stream'})
        return httpx.Response(404)

    prev_transport = hpp_host._transport
    hpp_host._transport = httpx.MockTransport(_handler)
    try:
        # 写入并登记插件
        pfile = hpp_host._plugin_file_path('demo.hpp.test')
        pfile.write_text(SAMPLE_HPP_PLUGIN, encoding='utf-8')
        with db.connect() as c:
            cfg = hpp_host.load_hpp_config(c)
            cfg['plugins']['demo.hpp.test'] = {
                'id': 'demo.hpp.test',
                'name': '测试影视',
                'version': '1.2.3',
                'description': 'demo',
                'sub_id': hpp_host.DEFAULT_SUB_ID,
                'enabled': True,
                'mature': False,
                'caps': ['home', 'categories', 'catalog', 'search', 'detail', 'playback'],
                'default_headers': {'Referer': 'https://demo.example.com/'},
                'meta': {'defaultHeaders': {'Referer': 'https://demo.example.com/'}},
                'user_settings': {},
                'updated_at': 1,
            }
            hpp_host.save_hpp_config(c, cfg)

        # 1. home + AES-CBC 图片代理验证
        r_home = client_a.get('/api/watch/hpp/demo.hpp.test/home')
        assert r_home.status_code == 200, r_home.text
        secs = r_home.json()['sections']
        assert len(secs) == 1 and len(secs[0]['items']) == 1
        cover_proxy = secs[0]['items'][0]['cover']
        assert cover_proxy.startswith('/api/watch/image?t=')

        r_img = client_a.get(cover_proxy)
        assert r_img.status_code == 200
        assert r_img.content == png_bytes
        assert r_img.headers['content-type'].startswith('image/png')

        # 2. categories + catalog.list + hg.storage 持久化验证
        r_cats = client_a.get('/api/watch/hpp/demo.hpp.test/categories')
        assert r_cats.status_code == 200
        assert [c['id'] for c in r_cats.json()['categories']] == ['movie', 'series']

        r_list = client_a.get('/api/watch/hpp/demo.hpp.test/list', params={'category': 'movie'})
        assert r_list.status_code == 200
        assert '分类片(32)' == r_list.json()['items'][0]['title']

        # 3. 带斜杠的不透明 id 走 query param 详情 + 读回 storage 计数
        r_detail = client_a.get('/api/watch/hpp/demo.hpp.test/detail', params={'id': 'vid/01'})
        assert r_detail.status_code == 200, r_detail.text
        assert r_detail.json()['description'] == 'seen=1'

        # 4. 聚合搜索
        r_agg = client_a.get('/api/watch/search', params={'q': '庆余年'})
        assert r_agg.status_code == 200
        assert any(g['plugin_id'] == 'demo.hpp.test' and '搜到:庆余年' in g['items'][0]['title']
                   for g in r_agg.json()['groups'])

        # 5. 播放解析 + HLS 改写 + 分片/密钥代理
        r_pb = client_a.get('/api/watch/hpp/demo.hpp.test/playback',
                            params={'media_id': 'vid/01', 'episode_id': 'ep1'})
        assert r_pb.status_code == 200, r_pb.text
        pb = r_pb.json()
        stream_proxy = pb['streams'][0]['proxy_url']
        assert stream_proxy.startswith('/api/watch/stream?t=')

        r_m3u8 = client_a.get(stream_proxy)
        assert r_m3u8.status_code == 200
        m3u8_text = r_m3u8.text
        assert '/api/watch/part?t=' in m3u8_text
        part_urls = [ln for ln in m3u8_text.splitlines() if ln.startswith('/api/watch/part?t=')]
        assert len(part_urls) == 1
        r_seg = client_a.get(part_urls[0])
        assert r_seg.status_code == 200
        assert r_seg.content == b'TS-SEGMENT-BYTES'

        # 6. PUT /api/watch 选择 HPP 片源并验证时间外推
        r_put = client_a.put('/api/watch', json={
            'source_type': 'hpp',
            'plugin_id': 'demo.hpp.test',
            'item_id': 'vid/01',
            'playlist_id': 'main',
            'episode_id': 'ep1',
            'episode_label': '第1集',
            'title': '测试剧集',
            'playing': True,
            'position': 10.0,
        }, headers=HEADERS)
        assert r_put.status_code == 200, r_put.text
        assert client_a.get('/api/watch').json()['plugin_id'] == 'demo.hpp.test'
    finally:
        hpp_host._transport = prev_transport


def test_happy_capy_token_and_default_enabled(client_a, monkeypatch):
    from app import watch_shared

    monkeypatch.setattr(watch_shared, 'effective_proxy_decision', lambda *a, **kw: (None, True, 'test'))
    captured_auth = []

    def _capy_handler(request: httpx.Request) -> httpx.Response:
        u = str(request.url)
        captured_auth.append((u, request.headers.get('authorization')))
        if '/api/v1/providers?' in u or u.endswith('/api/v1/providers'):
            return httpx.Response(200, json={
                'providers': [
                    {
                        'id': 'hongguo',
                        'title': '红果短剧',
                        'capabilities': ['browse', 'detail', 'playback'],
                        'categories': [{'id': 'short', 'title': '短剧'}],
                    },
                    {
                        'id': 'hanime1',
                        'title': 'Hanime1',
                        'capabilities': ['browse', 'detail', 'playback'],
                        'categories': [{'id': 'lifan', 'title': '里番'}],
                    },
                ],
            })
        if '/api/v1/diagnostics' in u:
            return httpx.Response(200, json={'results': {}})
        if '/api/v1/components/catalog' in u:
            return httpx.Response(200, json={'components': []})
        if '/api/v1/providers/hongguo/browse' in u:
            return httpx.Response(200, json={
                'items': [{'id': 'hg-1', 'title': '红果一号', 'cover': 'https://cdn.example.com/capy.jpg'}],
                'page': 1, 'pageCount': 1, 'total': 1,
            })
        return httpx.Response(404)

    prev_t = dramas._transport
    dramas._transport = httpx.MockTransport(_capy_handler)
    dramas._providers.clear()
    dramas._diagnostics.clear()
    dramas._components.clear()
    dramas._list_cache.clear()
    try:
        # 替换默认服务为带 token 的测试地址
        with db.connect() as c:
            db.set_setting(c, dramas.SETTING_KEY, {
                'services': [{'id': 'capy', 'name': 'Capy', 'base': 'http://192.168.31.95:8788', 'token': 'sec-tok-1'}],
            })
        r = client_a.get('/api/drama-sources?refresh=true')
        assert r.status_code == 200, r.text
        svcs = r.json()['services']
        assert svcs[0]['online'] is True
        assert svcs[0]['has_token'] is True
        # 未手工自定义 enabled 时，所有可用组件默认全部启用
        assert all(p['enabled'] is True for p in svcs[0]['providers'])
        assert any('token=sec-tok-1' in u and auth == 'Bearer sec-tok-1' for u, auth in captured_auth)

        # 未显式保存 enabled 前，直接请求红果列表放行
        r_list = client_a.get('/api/dramas/capy/hongguo')
        assert r_list.status_code == 200
        assert r_list.json()['items'][0]['title'] == '红果一号'

        cover = r_list.json()['items'][0]['poster']
        assert cover.startswith('/api/watch/image?t=')
        signed = hpp_host._verify_token(hpp_host.PURPOSE_WATCH_IMG, cover.split('t=', 1)[1])
        assert signed['u'] == 'https://cdn.example.com/capy.jpg'
        assert signed['pid'] == 'capy:hongguo' and signed['p'] is True

        monkeypatch.setattr(watch_shared, 'effective_proxy_decision', lambda *a, **kw: (None, False, 'direct'))
        direct = client_a.get('/api/dramas/capy/hongguo').json()['items'][0]
        assert direct['poster'] == signed['u']

        # 显式关闭 hanime1 后仍保留红果
        r_en = client_a.put('/api/drama-sources/enabled', json={'enabled': ['capy:hongguo']}, headers=HEADERS)
        assert r_en.status_code == 200
        assert client_a.get('/api/dramas/capy/hanime1').status_code == 403

        # 未传 category 时自动补全首个分类（适配 Happy Capy browse 必填 category）
        browse_urls = [u for u, _ in captured_auth if '/api/v1/providers/hongguo/browse' in u]
        assert any('category=short' in u for u in browse_urls)
    finally:
        dramas._transport = prev_t


def test_watch_sources_auto_syncs_when_plugins_empty(client_a, monkeypatch):
    synced = {'calls': 0}

    async def _fake_sync(sub_id=None):
        synced['calls'] += 1
        with db.connect() as c:
            cfg = hpp_host.load_hpp_config(c)
            cfg['plugins']['auto.synced.test'] = {
                'id': 'auto.synced.test',
                'name': '自动同步插件',
                'version': '1.0.0',
                'description': '首次加载自动拉取',
                'url': 'https://example.com/auto.js',
                'sub_id': hpp_host.DEFAULT_SUB_ID,
                'enabled': True,
                'mature': False,
                'caps': ['home', 'search'],
                'default_headers': {},
                'meta': {},
                'user_settings': {},
                'updated_at': 123,
            }
            hpp_host.save_hpp_config(c, cfg)
        return {'ok': True, 'synced': 1, 'total_plugins': 1, 'errors': []}

    async def _fake_catalog(c, refresh=False):
        return {'services': []}

    monkeypatch.setattr(hpp_host, 'sync_subscription', _fake_sync)
    monkeypatch.setattr(dramas, 'catalog', _fake_catalog)

    with db.connect() as c:
        cfg = hpp_host.load_hpp_config(c)
        cfg['plugins'] = {}
        hpp_host.save_hpp_config(c, cfg)

    r1 = client_a.get('/api/watch/sources')
    assert r1.status_code == 200, r1.text
    assert synced['calls'] == 1
    plugins = r1.json()['hpp']['plugins']
    assert len(plugins) == 1
    assert plugins[0]['id'] == 'auto.synced.test'

    # 已有插件时不再重复自动同步
    r2 = client_a.get('/api/watch/sources')
    assert r2.status_code == 200
    assert synced['calls'] == 1


def test_local_android_selection_does_not_require_server_install(client_a, client_b):
    body = {'source_type': 'hpp', 'local_plugin': True, 'plugin_id': 'android.only',
            'item_id': 'ep-1', 'playing': False}
    result = client_a.put('/api/watch', json=body, headers=HEADERS)
    assert result.status_code == 200
    shared = client_b.get('/api/watch').json()
    assert shared['plugin_id'] == 'android.only' and 'local_plugin' not in shared
    for invalid in ({'plugin_id': '../bad'}, {'item_id': ''}, {'source_type': 'media'}):
        assert client_a.put('/api/watch', json={**body, **invalid}, headers=HEADERS).status_code == 400


def test_server_catalog_exposes_only_enabled_public_fields(client_a, monkeypatch):
    monkeypatch.setattr(hpp_host, 'hpp_catalog_payload', lambda c: {'plugins': [
        {'id': 'demo', 'enabled': True, 'name': 'Demo', 'user_settings': {'token': 'secret'}},
        {'id': 'hidden', 'enabled': False},
    ]})
    assert client_a.get('/api/watch/hpp/catalog').json() == {'plugins': [{'id': 'demo', 'name': 'Demo'}]}


def test_server_hpp_can_be_disabled_without_disabling_capy():
    # Separate import so the production route table in the current test process is untouched.
    import os
    import subprocess
    import sys

    probe = '''
from app.main import app
paths = app.openapi()['paths']
assert '/api/watch' in paths and '/api/watch/image' in paths
assert '/api/dramas/{sid}/{provider}' in paths
assert not any(p.startswith('/api/watch/hpp/') for p in paths)
assert not any(p.startswith('/api/watch/proxy') for p in paths)
'''
    subprocess.run([sys.executable, '-c', probe], check=True, timeout=30,
                   env={**os.environ, 'WATCH_SERVER_HPP': '0'})
