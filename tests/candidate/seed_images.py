"""Executed by the paired Python image only, with a fresh private CI volume."""
import json
from pathlib import Path
import secrets

from candidate.render import render
from tests.go_parity.fixture import seed_data


root = Path('/stage')
result = seed_data(Path('/srv'), Path('/data'), phase1_only=True,
                   extra_env={'RUN_WORKER': 'false', 'NTFY_ENABLED': '0'})
settings = {}
rules = []
for name, host in [('LUCKY', 'love-space.yangyuhui.xyz:4019'), ('IEPOSE', 'love-space.iepose.cn'),
                   ('ECS', 'love.350921.xyz'), ('CF', 'love.yangyuhui.xyz')]:
    token = secrets.token_urlsafe(36)
    settings[f'GUARD_{name}_TOKEN'] = token
    settings[f'GUARD_{name}_PEER'] = '10.97.0.10'
    rules.append('10.99.0.3|' + host + '|' + token)
# Only socket peers and test hostnames change. No external DNS or host ports.
template = Path('/srv/candidate/guard.conf.template').read_text()
template = template.replace(r'~^192\.168\.31\.[0-9]+\|192\.168\.31\.95:1314$', '10.97.0.10|love.lan')
template = template.replace('love.yangyuhui.xyz', 'cf.test')
(root/'guard/nginx.conf').write_text(render(template, settings))
(root/'env').write_text('RUN_WORKER=false\nNTFY_ENABLED=1\nNTFY_SERVER=https://127.0.0.1\n'
                         'DATA_DIR=/data\nTRUSTED_PROXY_IPS=\nPROXY_AUTH_RULES='
                         + ','.join(rules).replace('love.yangyuhui.xyz', 'cf.test') + '\n')
(root/'private/probe.json').write_text(json.dumps({
    'public': 'cf.test', 'lan': 'love.lan', 'session': result.baseline_cookies['a']['love_session'],
}))
