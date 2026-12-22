"""无外网回归。只模拟解析器和最底层 HTTP 发送，保留 httpx 真实跳转流程。"""
import asyncio
import smtplib
import socket

import httpx
import pytest
from fastapi import HTTPException

from app import dramas, hpp_host, main, music_online, net_guard, notifications


def dns(monkeypatch, answers):
    seen = []

    def lookup(host, port, **kwargs):
        seen.append(host)
        return [(socket.AF_INET6 if ':' in ip else socket.AF_INET, 1, 6, '', (ip, port))
                for ip in answers[host]]
    monkeypatch.setattr(socket, 'getaddrinfo', lookup)
    return seen


def run_get(transport, url, **kwargs):
    async def run():
        async with httpx.AsyncClient(transport=transport, follow_redirects=True, trust_env=False) as client:
            return await client.get(url, **kwargs)
    return asyncio.run(run())


@pytest.mark.parametrize('answers', [[], ['127.0.0.1'], ['1.1.1.1', 'fd00::1'],
                                     ['::ffff:192.168.1.3'], ['169.254.169.254'], ['100.100.100.200']])
def test_initial_request_fails_closed(monkeypatch, answers):
    dns(monkeypatch, {'media.test': answers})

    async def forbidden(*args):
        pytest.fail('尚未通过地址检查')
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', forbidden)
    with pytest.raises(httpx.ConnectError):
        run_get(net_guard.PublicTransport(), 'https://media.test/file')


def test_redirects_recheck_host_and_keep_original_url(monkeypatch):
    answers = {'cdn.test': ['1.1.1.1']}
    seen = dns(monkeypatch, answers)
    sent = []

    async def send(self, req):
        sent.append(req)
        answers['cdn.test'] = ['10.0.0.3']
        return httpx.Response(302, headers={'location': '/next'})
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', send)
    with pytest.raises(httpx.ConnectError):
        run_get(net_guard.PublicTransport(), 'https://cdn.test:8443/first?q=1',
                headers={'Host': 'wrong.test', 'Proxy-Authorization': 'discard'})
    assert seen == ['cdn.test', 'cdn.test']
    req, = sent
    assert str(req.url) == 'https://1.1.1.1:8443/first?q=1'
    assert req.headers['host'] == 'cdn.test:8443'
    assert req.extensions['sni_hostname'] == 'cdn.test'
    assert 'proxy-authorization' not in req.headers


def test_fallback_only_uses_prevalidated_addresses(monkeypatch):
    seen = dns(monkeypatch, {'dual.test': ['2606:4700:4700::1111', '1.1.1.1']})
    attempts = []

    async def send(self, req):
        attempts.append(req.url.host)
        if len(attempts) == 1:
            raise httpx.ConnectError('unavailable')
        return httpx.Response(206, content=b'ok')
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', send)
    response = run_get(net_guard.PublicTransport(), 'https://dual.test/song')
    assert response.status_code == 206 and response.url.host == 'dual.test'
    assert attempts == ['1.1.1.1', '2606:4700:4700::1111'] and seen == ['dual.test']


def test_music_private_permission_is_exact_and_not_inherited(monkeypatch):
    monkeypatch.setenv('MUSIC_API_BASE', 'http://music.test:3000')
    dns(monkeypatch, {'music.test': ['172.30.0.3'], 'public.test': ['1.1.1.1']})
    sent = []

    async def send(self, req):
        sent.append(req.url.host)
        if req.url.host == '1.1.1.1':
            return httpx.Response(302, headers={'location': 'http://music.test:3000/'})
        return httpx.Response(200, content=b'ok')
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', send)
    assert run_get(music_online.music_transport(), 'http://music.test:3000/search').status_code == 200
    for url in ('http://music.test:3001/', 'https://music.test:3000/', 'https://public.test/'):
        with pytest.raises(httpx.ConnectError):
            run_get(music_online.music_transport(), url)
    assert sent == ['172.30.0.3', '1.1.1.1']


def test_hpp_cannot_use_drama_service_exception(monkeypatch):
    monkeypatch.setenv('CAPY_BASE', 'http://capy.test:8788')
    dns(monkeypatch, {'capy.test': ['192.168.1.5']})

    async def send(self, req):
        assert req.url.host == '192.168.1.5'
        return httpx.Response(200, json={'ok': True})
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', send)

    async def run():
        async with hpp_host._make_client(follow_redirects=False) as client:
            with pytest.raises(httpx.ConnectError):
                await client.get('http://capy.test:8788/')
        async with dramas._client(capy=True) as client:
            assert (await client.get('http://capy.test:8788/')).status_code == 200
    asyncio.run(run())


def test_cookie_request_does_not_replay_on_redirect(monkeypatch):
    dns(monkeypatch, {'music.test': ['1.1.1.1']})
    sent = []

    async def send(self, req):
        sent.append(req.url.host)
        return httpx.Response(307, headers={'location': 'https://other.test/'})
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', send)

    async def run():
        async with httpx.AsyncClient(transport=music_online.music_transport(), follow_redirects=True) as client:
            return await music_online._ncm_api_call(client, 'https://music.test', '/search', {}, 'test')
    assert asyncio.run(run()).status_code == 307 and len(sent) == 1


def test_notification_https_and_smtp(monkeypatch):
    monkeypatch.setenv('NOTIFY_ALLOWED_PRIVATE_HOSTS', ' MAIL.test ')
    answers = {'mail.test': ['192.168.1.2']}
    dns(monkeypatch, answers)
    sent = []

    def send(self, req):
        sent.append((req.url.host, req.extensions['sni_hostname']))
        return httpx.Response(200)
    monkeypatch.setattr(httpx.HTTPTransport, 'handle_request', send)
    notifications.send('webhook', {'url': 'https://mail.test/push'}, 'title', 'body', 'event')
    assert sent == [('192.168.1.2', 'mail.test')]
    monkeypatch.setattr(smtplib.SMTP, '_get_socket', lambda self, host, port, timeout: host)
    assert notifications.CheckedSMTP()._get_socket('mail.test', 587, 1) == '192.168.1.2'
    answers['mail.test'] = ['169.254.169.254']
    with pytest.raises(ValueError):
        notifications.check_host('mail.test')
    with pytest.raises(httpx.ConnectError):
        notifications.send('webhook', {'url': 'https://mail.test/push'}, 'title', 'body', 'event')


def test_proxy_configuration_and_url_validation(monkeypatch):
    monkeypatch.delenv('WATCH_PROXY', raising=False)
    with pytest.raises(ValueError):
        net_guard.watch_transport('http://proxy.test:8888')
    for url in ['https://user@service.test/', 'https://service.test:0/']:
        with pytest.raises(HTTPException):
            main._ai_proxy_target(url)
    dns(monkeypatch, {'none.test': []})
    with pytest.raises(HTTPException):
        main._ai_proxy_target('https://none.test/')


def test_same_host_scheme_change_cannot_gain_lan_permission(monkeypatch):
    answers = {'service.test': ['1.1.1.1']}
    dns(monkeypatch, answers)
    monkeypatch.setenv('MUSIC_API_BASE', 'http://service.test')

    async def send(self, req):
        assert req.url.host == '1.1.1.1'
        answers['service.test'] = ['10.0.0.1']
        return httpx.Response(302, headers={'location': 'http://service.test/next'})
    monkeypatch.setattr(httpx.AsyncHTTPTransport, 'handle_async_request', send)
    with pytest.raises(httpx.ConnectError):
        run_get(music_online.music_transport(), 'https://service.test/')


def test_music_env_cookie_stays_with_configured_server(monkeypatch):
    monkeypatch.setenv('MUSIC_API_BASE', 'https://music.test')
    monkeypatch.setenv('NETEASE_COOKIE', 'fixture-only')
    monkeypatch.setattr(music_online, 'load_saved_config', lambda: {})
    assert music_online.get_netease_cookie() == 'fixture-only'
    monkeypatch.setattr(music_online, 'load_saved_config', lambda: {'api_base': 'https://other.test'})
    assert not music_online.get_netease_cookie()


def test_watch_proxy_policy_is_explicit(monkeypatch):
    monkeypatch.setenv('WATCH_PROXY', 'http://proxy.test:8888')
    with pytest.raises(hpp_host.HppError) as error:
        hpp_host._make_client(proxy_url='http://other.test:8000')
    assert error.value.status == 403
    transport = net_guard.watch_transport('http://proxy.test:8888')
    assert transport.tunnel and not transport.private_origins
    asyncio.run(transport.aclose())


def test_smtp_tls_keeps_original_hostname(monkeypatch):
    dns(monkeypatch, {'mail.test': ['1.1.1.1']})
    monkeypatch.setattr(smtplib.SMTP, '_get_socket', lambda self, host, port, timeout: host)
    client = notifications.CheckedSMTPSSL()
    client._host = 'mail.test'
    monkeypatch.setattr(client.context, 'wrap_socket', lambda sock, server_hostname: (sock, server_hostname))
    assert client._get_socket('mail.test', 465, 2) == ('1.1.1.1', 'mail.test')


def test_music_method_fallback_keeps_cookie_out_of_query():
    sent = []

    def handler(request):
        sent.append(request)
        return httpx.Response(405 if request.method == 'POST' else 200)

    async def run():
        async with httpx.AsyncClient(transport=httpx.MockTransport(handler)) as client:
            await music_online._ncm_api_call(client, 'https://music.test', '/search', {'id': 1}, 'fixture')
    asyncio.run(run())
    post, get = sent
    assert post.method == 'POST' and get.method == 'GET'
    assert 'cookie' not in get.url.params and get.headers['cookie'] == 'fixture'
    assert get.url.params['id'] == '1'
