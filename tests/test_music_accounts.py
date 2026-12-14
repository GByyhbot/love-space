import asyncio
import base64
import hashlib
from unittest.mock import AsyncMock

import pytest

from app import db, music_login as login, music_online as music, lx_runtime as lx


@pytest.fixture
def configured(monkeypatch, client_a):
    monkeypatch.setenv('MUSIC_GO_API_BASE', 'http://go:8080')
    monkeypatch.setenv('MUSIC_KUGOU_API_BASE', 'http://kg:3000')
    monkeypatch.setenv('MUSIC_API_BASE', 'http://ncm:3000')
    monkeypatch.setattr(login, '_sessions', {})
    with db.connect() as c:
        saved = c.execute('SELECT value FROM settings WHERE key=?', (music._CONFIG_KEY,)).fetchone()
        c.execute('DELETE FROM settings WHERE key=?', (music._CONFIG_KEY,))
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'music-login-%'")
    yield
    with db.connect() as c:
        c.execute('DELETE FROM settings WHERE key=?', (music._CONFIG_KEY,))
        if saved:
            c.execute('INSERT INTO settings(key,value) VALUES (?,?)', (music._CONFIG_KEY, saved[0]))
        c.execute("DELETE FROM auth_attempts WHERE key LIKE 'music-login-%'")


def post(client, action, platform='kugou', **data):
    return client.post('/api/music/login', json=dict(platform=platform, action=action, **data))


def test_qr_poll_owner_expiry_and_credential_filter(configured, client_a, client_b, monkeypatch):
    mock = AsyncMock(side_effect=[
        {'data': {'key': 'privateKey', 'url': 'https://example.org/qr'}},
        {'data': {'status': 'scanned'}},
        {'data': {'status': 'success', 'cookie': 'never-return', 'extra': {'cookie_saved': 'true'}}},
    ])
    monkeypatch.setattr(login, '_call', mock)
    result = post(client_a, 'qr')
    assert 'privateKey' not in result.text
    assert base64.b64decode(result.json()['image']).startswith(b'\x89PNG')
    ticket = result.json()['ticket']
    assert post(client_b, 'poll', ticket=ticket).status_code == 410
    assert post(client_a, 'poll', ticket=ticket).json() == {'status': 'scanned'}
    assert post(client_a, 'poll', ticket=ticket).json() == {'status': 'success'}
    assert post(client_a, 'poll', ticket=ticket).status_code == 410


def test_netease_qr_encrypted_and_bound_to_server(configured, client_a, monkeypatch):
    monkeypatch.setattr(login, '_call', AsyncMock(side_effect=[
        {'data': {'unikey': 'key'}}, {'data': {'qrurl': 'https://example.org/login'}},
        {'code': 803, 'cookie': 'MUSIC_U=abc-secret; Path=/'},
    ]))
    ticket = post(client_a, 'qr', 'netease').json()['ticket']
    assert post(client_a, 'poll', 'netease', ticket=ticket).json() == {'status': 'success'}
    assert music.get_netease_cookie() == 'MUSIC_U=abc-secret'
    assert 'abc-secret' not in str(music.load_saved_config())
    music.save_config(api_base='https://example.org')
    assert not music.get_netease_cookie()
    assert post(client_a, 'qr', 'netease').status_code == 422


@pytest.mark.parametrize('platform', ['netease', 'kugou'])
def test_sms_verification(configured, client_a, monkeypatch, platform):
    replies = ([{'code': 200}, {'code': 200, 'cookie': 'MUSIC_U=demo'}] if platform == 'netease'
               else [{'status': 1}, {'status': 1, 'data': {'token': 'demo', 'userid': 12}}, {'status': 'ok'}])
    call = AsyncMock(side_effect=replies)
    monkeypatch.setattr(login, '_call', call)
    result = post(client_a, 'sms', platform, phone='13800000000')
    ticket = result.json()['ticket']
    assert post(client_a, 'sms', platform, phone='13800000000').status_code == 429
    assert post(client_a, 'verify', platform, ticket=ticket, code='123456').json() == {'status': 'success'}
    assert post(client_a, 'verify', platform, ticket=ticket, code='123456').status_code == 410
    if platform == 'kugou':
        assert 'token=demo' in call.call_args.args[2]['kugou']


def test_script_choice_and_resolution(configured, client_a, monkeypatch):
    config = client_a.get('/api/music/config').json()
    assert len(config['lx_scripts']) == 17
    assert client_a.put('/api/music/config', json={'lx_script':'../foo'}).status_code == 422
    assert client_a.put('/api/music/config', json={'lx_script':'fish'}).status_code == 200
    monkeypatch.setattr(music.music_lx, 'search', AsyncMock(return_value=[
        {'provider': 'kuwo', 'title': 'test', 'id': '77', 'artist': 'artist'}]))
    result = client_a.get('/api/music/search?q=demo&source=kuwo').json()['items'][0]
    assert result['provider'] == 'lx:fish:kuwo'
    resolve = AsyncMock(side_effect=['https://a.kuwo.cn/demo.mp3', 'https://localhost/a'])
    monkeypatch.setattr(lx, 'resolve', resolve)
    for expected in [['https://a.kuwo.cn/demo.mp3'], []]:
        assert asyncio.run(music.resolve_audio_candidates(None, provider=result['provider'],
                           song_id='77', title='test', artist='artist', include_unblock=True)) == expected
    assert resolve.call_args.args[:3] == ('fish', 'kuwo', '77')


def test_broker_rejects_private_network_and_tampering(monkeypatch):
    for url in ['http://example.org', 'https://127.0.0.1', 'https://[::1]', 'https://169.254.169.254']:
        with pytest.raises(ValueError):
            asyncio.run(lx._request({'url': url}))
    with pytest.raises(ValueError):
        lx._decode('fish', b'changed')
    monkeypatch.setitem(lx.SCRIPTS, 'test', {'blob': hashlib.sha1(b'blob 2\0ok').hexdigest()})
    assert lx._decode('test', b'ok') == 'ok'


def test_script_bridge_with_local_fixture():
    """Run only this local fixture with a stdin shim, never a third-party script."""
    import json
    import shutil
    import subprocess

    node = shutil.which('node')
    if not node:
        pytest.skip('node not installed')
    adapter = """
      import {Readable} from 'node:stream';
      globalThis.Deno = {
        stdin: {readable:Readable.toWeb(process.stdin)},
        stdout: {writeSync(bytes){process.stdout.write(bytes)}}
      };
      await import('./app/lx_runner.mjs');
    """
    fixture = """
      lx.send(lx.EVENT_NAMES.inited, {status:true,sources:{kw:{qualitys:['128k']}}});
      lx.on(lx.EVENT_NAMES.request, async ({source,info}) => {
        return 'https://a.kuwo.cn/' + source + '/' + info.musicInfo.rid + '/' + info.type;
      });
    """
    payload = dict(script=fixture, version='1', name='test', source='kw',
                   quality='320k', info={'rid':'77'})
    result = subprocess.run([node, '--input-type=module', '-e', adapter],
                            input=json.dumps(payload) + '\n', text=True,
                            capture_output=True, timeout=8, check=True)
    assert json.loads(result.stdout)['url'] == 'https://a.kuwo.cn/kw/77/128k'
