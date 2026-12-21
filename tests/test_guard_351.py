"""Offline tests, synthetic tokens only. No access to production addresses."""
import http.client
import json
import os
from pathlib import Path
import shutil
import socket
from string import Template
import subprocess
import threading
import time
from http.server import BaseHTTPRequestHandler, HTTPServer

import pytest

from app.proxy_check import check_routes

ROOT = Path(__file__).resolve().parents[1]
GUARD = ROOT / 'deploy/guard'
ENV = {f'GUARD_{line}_TOKEN': char * 48 for line, char in
       zip(('LUCKY', 'IEPOSE', 'CF', 'ECS'), 'abcd')}
ENV.update(GUARD_IMAGE='nginx:test', LOVE_IMAGE='love:test', GUARD_LUCKY_PEER='127.0.0.1',
           GUARD_CF_PEER='127.0.0.1', GUARD_ECS_PEER='127.0.0.1')


@pytest.mark.skipif(not shutil.which('docker'), reason='Compose required')
def test_guard_compose(monkeypatch):
    output = subprocess.check_output(
        ['docker', 'compose', '--env-file', '/dev/null', '-f', 'docker-compose.yml',
         '-f', 'deploy/guard/compose.guard.yml', 'config', '--format', 'json'],
        env={'PATH': os.environ['PATH'], 'HOME': str(Path.home()), **ENV}, cwd=ROOT)
    services = json.loads(output)['services']
    love, guard = services['love'], services['love-guard']
    assert not love.get('ports')
    assert {p['host_ip'] for p in guard['ports']} == {'127.0.0.1', '192.168.31.95'}
    assert guard['networks']['love-guard-net']['ipv4_address'] == '10.99.0.3'
    for key in ('PROXY_AUTH_RULES', 'TRUSTED_PROXY_IPS'):
        monkeypatch.setenv(key, love['environment'][key])
    checks, trusted = check_routes()
    assert not trusted and len(checks) == 4 and all(ok for _, ok in checks)


@pytest.mark.skipif(not shutil.which('nginx'), reason='nginx required')
def test_guard_routes(tmp_path):
    received = []

    class Handler(BaseHTTPRequestHandler):
        def do_GET(self):
            received.append(self.headers)
            self.send_response(204)
            self.end_headers()

    with HTTPServer(('127.0.0.1', 0), Handler) as backend:
        with socket.socket() as probe:
            probe.bind(('127.0.0.1', 0))
            port = probe.getsockname()[1]
        template = Template((GUARD / 'default.conf.template').read_text()).safe_substitute(ENV)
        template = template.replace('listen 1314', f'listen 127.0.0.1:{port}')
        for net in (98, 99):
            template = template.replace(f'10.{net}.0.2:1314', f'127.0.0.1:{backend.server_port}')
            template = template.replace(f'10.{net}.0.3', '127.0.0.1')
        template = template.replace('192.168.31.95|', '127.0.0.1|')
        template = template.replace(r'192\.168\.31\.', r'127\.0\.0\.')
        template = template.replace(r'127\.0\.0\.95:1314', r'192\.168\.31\.95:1314')
        dirs = ''.join(f'{name}_temp_path {tmp_path}/{name};' for name in
                       ('client_body', 'proxy', 'fastcgi', 'scgi', 'uwsgi'))
        config = tmp_path / 'nginx.conf'
        config.write_text('daemon off; master_process off; error_log stderr; pid nginx.pid; '
                          'events {} http { access_log off; ' + dirs + template + '}')
        args = ['nginx', '-e', 'stderr', '-p', str(tmp_path), '-c', str(config)]
        subprocess.run(args + ['-t'], check=True)
        threading.Thread(target=backend.serve_forever, daemon=True).start()
        proc = subprocess.Popen(args)
        try:
            for _ in range(100):
                with socket.socket() as sock:
                    if not sock.connect_ex(('127.0.0.1', port)):
                        break
                time.sleep(.02)

            def request(host, origin='https://example.invalid', source='127.0.0.1'):
                conn = http.client.HTTPConnection('127.0.0.1', port, timeout=3, source_address=(source, 0))
                try:
                    conn.request('GET', '/', headers={'Host': host, 'Origin': origin,
                                 'X-Love-Proxy-Token': 'discard', 'X-Real-IP': 'discard',
                                 'X-Forwarded-For': 'discard', 'X-Forwarded-Proto': 'discard'})
                    return conn.getresponse().status
                finally:
                    conn.close()

            for line, host in [('LUCKY', 'love-space.yangyuhui.xyz:4019'), ('CF', 'love.yangyuhui.xyz'),
                               ('ECS', 'love.350921.xyz'), ('IEPOSE', 'love-space.iepose.cn')]:
                assert request(host) == 204
                headers = received[-1]
                assert headers['X-Love-Proxy-Token'] == ENV[f'GUARD_{line}_TOKEN']
                assert headers['X-Forwarded-Host'] == host and headers['X-Forwarded-Proto'] == 'https'
                assert headers['Origin'] == 'https://example.invalid'
                assert not headers['X-Real-IP'] and not headers['X-Forwarded-For']
            lan = '192.168.31.95:1314'
            assert request(lan, 'http://' + lan) == 204
            assert received[-1]['Origin'] == 'https://love-space.iepose.cn'
            assert request(lan, source='127.0.0.2') == 204
            assert not received[-1]['X-Love-Proxy-Token'] and not received[-1]['X-Forwarded-Proto']
            assert request('love.yangyuhui.xyz', source='127.0.0.2') == 403
        finally:
            proc.terminate()
            proc.wait(timeout=5)
            backend.shutdown()
