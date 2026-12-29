"""Check authenticated DB reads and private Nginx routing evidence."""
import http.client
import json
from pathlib import Path
import sys
import time


def upstream(nonce, offset):
    with open('/audit/routes.log', 'rb') as log:
        log.seek(offset)
        # Busy routes may append hundreds of other probes during a single request.
        deadline = time.monotonic() + 1.0
        while time.monotonic() < deadline:
            row = log.readline()
            if row.endswith(b'\n') and row.startswith(nonce.encode() + b' '):
                return row.decode().strip().split(' ', 1)[1]
            if not row:
                time.sleep(.01)
    raise RuntimeError('no private route evidence')


def verify(target, nonce):
    cfg = json.loads(Path('/private/probe.json').read_text())
    for network, host in zip((99, 98), (cfg['public'], cfg['lan'])):
        expected = f"10.{network}.0.{4 if target == 'go' else 2}:1314"
        for path in ('/api/me', '/api/records?limit=1'):
            offset = Path('/audit/routes.log').stat().st_size
            conn = http.client.HTTPConnection('10.97.0.3', 1314, timeout=12)
            try:
                conn.request('GET', path, headers={
                    'Host': host, 'X-Candidate-Probe': nonce,
                    'Cookie': 'love_session=' + cfg['session'],
                })
                response = conn.getresponse()
                if response.status != 200 or response.getheader('X-Drill-Upstream') or response.getheader('X-Drill-Route'):
                    raise RuntimeError(f'bad response on {network}: {response.status}')
                if not json.loads(response.read()) or upstream(nonce, offset) != expected:
                    raise RuntimeError(f'unverified backend on {network}')
            finally:
                conn.close()
    print('verified', target, 'authenticated 200 on both networks')


if __name__ == '__main__':
    verify(*sys.argv[1:])
