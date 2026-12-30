"""Linux image regression. Run only in the isolated client with Go paused."""
import http.client
import json
from pathlib import Path
import secrets
import time

from probe import upstream


def main():
    cfg = json.loads(Path('/private/probe.json').read_text())
    for net, host in [(99, cfg['public']), (98, cfg['lan'])]:
        nonce = secrets.token_hex(16)
        offset = Path('/audit/routes.log').stat().st_size
        conn = http.client.HTTPConnection('10.97.0.3', 1314, timeout=3)
        start = time.monotonic()
        try:
            conn.request('GET', '/api/me?bootstrap=1', headers={
                'Host': host, 'X-Candidate-Probe': nonce,
                'Cookie': 'love_session=' + cfg['session'],
            })
            response = conn.getresponse()
            body = json.loads(response.read())
            elapsed = time.monotonic() - start
            assert response.status == 200 and body['user']['id']
            assert 0.9 < elapsed < 3, elapsed
            assert upstream(nonce, offset) == f'10.{net}.0.4:1314, 10.{net}.0.2:1314'
            print('PASS bootstrap fallback', net, round(elapsed, 3))
        finally:
            conn.close()


if __name__ == '__main__':
    main()
