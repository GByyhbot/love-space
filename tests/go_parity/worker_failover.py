"""Exercise native worker faults and subsequent restarts with synthetic fixtures only."""
import json
import os
import secrets
import subprocess
import sys
import tempfile
import time
from http.client import HTTPConnection
from pathlib import Path


def exercise(binary, root):
    data = root / 'data'
    replica = root / 'replica'
    data.mkdir()
    replica.mkdir()
    os.environ.update(DATA_DIR=str(data), BACKUP_EXTRA_DIR=str(replica),
                      BACKUP_PASSWORD='', BACKUP_EXTRA_MARKER='fixture-only',
                      RUN_WORKER='false', NTFY_ENABLED='0', PUBLIC_URL='')
    from app import db, period, security
    db.init()
    period.init()
    security.cipher()
    now = time.time()
    with db.connect() as c:
        for uid in ('A', 'B'):
            c.execute("INSERT INTO users(id,username,name,password,created) VALUES(?,?,?,'x',?)", (uid, uid, uid, now))
        db.set_setting(c, 'last_backup', now-200000)
        c.execute("INSERT INTO notices VALUES('n','A','test','demo',NULL,?,0,NULL)", (now,))
        # The provider can never be contacted. Sending rows are quarantined on reboot.
        c.execute("INSERT INTO channels(id,owner,kind,name,config,events) VALUES('q','A','ntfy','fake','','[]')")
        c.execute("INSERT INTO deliveries(id,notice_id,channel_id,status,next_at) VALUES('d','n','q','sending',0)")
        c.execute("INSERT INTO push_outbox(id,notice_id,user_id,topic,title,next_at,status) VALUES('p','n','A','test','x',0,'sending')")
        c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,zone,status) VALUES(?,'A','m','image/jpeg',1,'.jpg',?,'inbox','processing')", ('e'*32, now))
        c.execute("INSERT INTO peer_location_latest(user,lat,lng,updated) VALUES('A',0,0,?)", (now-86400,))
        c.execute("INSERT INTO app_state(key,value) VALUES('peer_collector_expected:A',?)", (json.dumps({'expected':True}),))
        c.execute("INSERT INTO app_state(key,value) VALUES('peer_settings:A',?)", (json.dumps({'policy':{'location_level':'precise'}}),))
    def run(password):
        p = subprocess.Popen([binary], env=dict(os.environ, LISTEN_ADDR='127.0.0.1:0', RUN_WORKER='true',
                                                BACKUP_PASSWORD=password), stdout=subprocess.PIPE, text=True)
        try:
            line = p.stdout.readline().strip()
            assert line.startswith('listen='), line
            for _ in range(200):
                h = HTTPConnection(line.split('=')[1], timeout=5)
                h.request('GET','/api/status')
                r = h.getresponse()
                state = json.load(r)
                h.close()
                assert r.status == 200
                if state['last_maintenance_at']:
                    return state
                time.sleep(.1)
            raise AssertionError('no heartbeat')
        finally:
            if p.poll() is None:
                p.terminate()
            p.wait(timeout=15)
    state = run('')
    assert state['backup_retry_at'] is not None
    assert not list((data/'backups').glob('*.zip*'))
    with db.connect() as c:
        retry = db.setting(c,'backup_retry_at')
        assert now+3599 < retry < now+3660
        assert db.setting(c,'last_backup') == now-200000
        assert c.execute("SELECT status FROM deliveries WHERE id='d'").fetchone()[0] == 'failed'
        pending = c.execute("SELECT status,next_at FROM push_outbox WHERE id='p'").fetchone()
        assert pending[0] == 'pending' and pending[1] >= now+58
        assert c.execute("SELECT status FROM media").fetchone()[0] == 'pending'
        assert c.execute("SELECT count(*) FROM notices WHERE event='backup'").fetchone()[0] == 4
        assert [r[0] for r in c.execute("SELECT user_id FROM notices WHERE event='peer_alert'")] == ['A']
        c.execute("DELETE FROM channels WHERE id='q'")
        c.execute("DELETE FROM push_outbox")
    print('PASS missing-password refusal, retry, stale-backup alerts, scoped collector, crash recovery')
    password = secrets.token_hex(24)
    run(password)
    assert not list((data/'backups').glob('*.zip*'))
    with db.connect() as c:
        assert db.setting(c,'backup_retry_at') == retry
        assert c.execute("SELECT count(*) FROM notices WHERE event='backup'").fetchone()[0] == 4
        db.set_setting(c,'backup_retry_at',0)
        c.execute("UPDATE peer_location_latest SET updated=? WHERE user='A'",(time.time(),))
    run(password)
    pkg, = (data/'backups').glob('*.zip.enc')
    assert not (replica/pkg.name).exists()
    with db.connect() as c:
        assert db.setting(c,'backup_retry_at') == 0
        anchor = db.setting(c,'last_backup')
        history = db.setting(c,'backup_health_v1')
        assert history[pkg.name]['replica'] == 'pending'
        assert history[pkg.name]['retry_at'] > time.time()+3500
        assert c.execute("SELECT count(*) FROM notices WHERE event='peer_alert' AND user_id='A'").fetchone()[0] == 2
        history[pkg.name]['retry_at'] = time.time()-1
        db.set_setting(c,'backup_health_v1',history)
    (replica/'.love-backup-target').write_text('fixture-only')
    run(password)
    assert pkg.read_bytes() == (replica/pkg.name).read_bytes()
    with db.connect() as c:
        assert db.setting(c,'last_backup') == anchor
        assert db.setting(c,'backup_health_v1')[pkg.name]['replica']=='verified'
    print('PASS cooldown, marker mismatch, replica retry without repack, collector recovery')


if __name__ == '__main__':
    with tempfile.TemporaryDirectory() as tmp:
        exercise(str(Path(sys.argv[1]).resolve()),Path(tmp))
