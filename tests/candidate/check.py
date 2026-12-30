"""Offline host tests for a candidate checkout, with no access to a Docker daemon."""
from pathlib import Path
import shutil
import os
import subprocess
import sys
import tempfile
import time
import re

source = Path(sys.argv[1]) / 'candidate'
conf = (source/'guard.conf.template').read_text()
assert 'add_header' not in conf and conf.count('non_idempotent') == 1
assert 'non_idempotent' in conf.split('location @go_lookup {')[1]
assert 'proxy_request_buffering on;' in conf
patterns = re.findall(r'^    ~(.+) ([123]);$', conf, re.M)
assert len(patterns) == 3
for line in ('GET:/api/me', 'GET:/api/me?x=/api/notices', 'GET:/api/me?'):
    assert [v for p,v in patterns if re.search(p,line)] == ['3']
assert 'error_page 420 = @go_me;' in conf and 'if ($choice = 3) { return 420; }' in conf
for route, delay in [('me','1s'), ('get','5s'), ('lookup','5s')]:
    block = conf.split('location @go_'+route+' {')[1].split('}')[0]
    assert 'proxy_connect_timeout 250ms;' in block
    assert 'proxy_read_timeout '+delay+';' in block
    assert 'proxy_send_timeout '+delay+';' in block
    assert 'proxy_next_upstream_tries 2;' in block
    assert ('non_idempotent' in block) == (route == 'lookup')
for line in ('GET:/api/photos?limit=50','GET:/api/records/abc-12','POST:/api/photos/by-ids',
             'POST:/api/photos/duplicates?test=1'):
    assert [v for p,v in patterns if re.search(p,line)] == ['2' if line.startswith('POST') else '1']
for line in ('HEAD:/api/me','GET:/api/me/','GET:/api//me','POST:/api/records',
             'GET:/api/records/a/like','POST:/api/photos/by-ids/','GET:/api/%6de','POST:/api/notices/read'):
    assert not any(re.search(p,line) for p,_ in patterns)

with tempfile.TemporaryDirectory() as tmp:
    root = Path(tmp)
    gate = root/'gate'
    gate.mkdir()
    shutil.copy(source/'switch.sh',root)
    fake = root/'docker'
    fake.write_text("""#!/bin/sh
case "$*" in
  *probe.py*go*) test -z "$FAIL" || exit 3
                 if [ -n "$WAIT" ]; then sleep 2; fi ;;
esac
exit 0
""")
    fake.chmod(0o700)
    def run(action, **extra):
        return subprocess.Popen(['sh','switch.sh',action],cwd=root,
            env=dict(os.environ, PATH=tmp+':'+os.environ['PATH'], **extra))
    enabled = gate/'go.enabled'
    assert run('go', FAIL='yes').wait()!=0
    assert not enabled.exists() and int((gate/'last-off').read_text())>0
    (gate/'last-off').write_text('0')
    proc=run('go', WAIT='yes')
    for _ in range(100):
        if list(gate.glob('preview-*')):
            break
        time.sleep(.01)
    assert list(gate.glob('preview-*')) and not enabled.exists()
    assert run('go').wait()!=0
    proc.kill()
    proc.wait()
    assert run('py').wait()==0 and not list(gate.glob('preview-*'))
    (gate/'last-off').write_text('0')
    assert run('go').wait()==0 and enabled.exists()
    assert run('py').wait()==run('py').wait()==0 and not enabled.exists()
print('PASS exact routes, scoped replay, failed probe, mutual exclusion, SIGKILL recovery, repeat rollback')

# Validate the real peer/token renderer without printing secrets.
import runpy
render = runpy.run_path(str(source/'render.py'))['render']
env = {'GUARD_'+name+'_TOKEN':str(i)*48 for i,name in enumerate(('LUCKY','ECS','IEPOSE','CF'))}
env.update({'GUARD_'+name+'_PEER':'10.97.0.10' for name in ('LUCKY','ECS','CF')})
actual = render(conf,env)
assert '${' not in actual and 'proxy_set_header Host $http_host;' in actual
for key, bad in [('GUARD_CF_TOKEN','short'), ('GUARD_CF_TOKEN','0'*48),
                 ('GUARD_CF_PEER','not-an-address')]:
    try:
        render(conf,dict(env, **{key:bad}))
    except ValueError:
        continue
    raise AssertionError(key)
print('PASS validated render, no unresolved settings, invalid peers and duplicate tokens rejected')

# The matching entry can follow a burst of unrelated requests.
with tempfile.TemporaryDirectory() as tmp:
    from unittest.mock import patch
    probe = runpy.run_path(str(source/'probe.py'))
    nonce = 'f' * 32
    audit = Path(tmp)/'routes.log'
    audit.write_text(('0' * 32 + ' 10.99.0.2:1314\n') * 500 + nonce + ' 10.99.0.4:1314\n')
    with patch('builtins.open', side_effect=lambda *a: audit.open('rb')):
        assert probe['upstream'](nonce, 0) == '10.99.0.4:1314'
        try:
            probe['upstream']('1' * 32, 0)
        except RuntimeError:
            pass
        else:
            raise AssertionError('missing nonce accepted')
print('PASS concurrent audit scan and missing nonce rejection')

subprocess.run([sys.executable, str(Path(__file__).with_name("versions.py")), sys.argv[1]], check=True)
