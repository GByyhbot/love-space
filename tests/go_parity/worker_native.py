"""Isolated Python -> native Go -> Python worker handover; all data synthetic."""
import os, sys, tempfile, time, subprocess, json, secrets, hashlib
from pathlib import Path
from http.client import HTTPConnection

def check(binary, data):
    os.environ.update(DATA_DIR=str(data), BACKUP_PASSWORD=secrets.token_hex(24),
                      BACKUP_EXTRA_DIR='', PUBLIC_URL='', RUN_WORKER='false', NTFY_ENABLED='0')
    from app import db, security, backups, worker, period
    data.mkdir(exist_ok=True)
    db.init()
    period.init()
    security.cipher()
    now=time.time()
    with db.connect() as c:
        for uid in ('A','B'):
            c.execute("INSERT INTO users(id,username,name,password,created) VALUES(?,?,?,'x',?)",(uid,uid,uid,now))
        c.execute("INSERT INTO sessions VALUES('expired','A',?)",(now-1,))
        c.execute("INSERT INTO records(id,kind,author,body,created,updated) VALUES('wish','wish','A',?,?,?)",(json.dumps(dict(target='2020-01-01')),now,now))
        c.execute("INSERT INTO records(id,kind,author,body,created,updated) VALUES('hidden','surprise','A',?,?,?)",(db.body_encode('surprise','hidden',{'publish_at':now-60,'text':'test'}),now,now))
        db.set_setting(c,'last_backup',now)
        db.set_setting(c,'last_backup_manual',now)
    # Python baseline owns the first round, then yields before starting Go.
    worker.maintenance()
    with db.connect() as c:
        db.set_setting(c,'last_backup',now-90000)
        c.execute("INSERT INTO sessions VALUES('expired2','A',?)",(now-2,))
        c.execute("INSERT INTO records(id,kind,author,body,created,updated) VALUES('hidden2','surprise','A',?,?,?)",(db.body_encode('surprise','hidden2',{'publish_at':now-60,'text':'test'}),now,now))
        c.execute("INSERT INTO records(id,kind,author,body,created,updated,deleted) VALUES('trash','post','A',?,?,?,?)",(json.dumps({'media':['a'*32]}),now,now,now))
        for mid in ('a'*32,'b'*32):
            c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,zone) VALUES(?,'A','test','image/jpeg',1,'.jpg',?,'inbox')",(mid,now-90001))
            folder=db.media_dir('inbox','image/jpeg',now-90001)
            folder.mkdir(parents=True,exist_ok=True)
            (folder/(mid+'.jpg')).write_bytes(b'x')
        c.execute("INSERT INTO notices VALUES('n','A','chat','test',NULL,?,1,NULL)",(now,))
        c.execute("INSERT INTO push_outbox(id,notice_id,user_id,topic,title,next_at) VALUES('skip','n','A','synthetic','test',0)")
        for src in ('auto','manual'):
            c.execute("INSERT INTO peer_events(id,user,type,ts,summary,created,source) VALUES(?,'A','report',?,'test',?,?)",(src,now,now-16*86400,src))
        c.execute("INSERT INTO peer_location_latest(user,lat,lng,updated) VALUES('A',0,0,?)",(now-86400,))
        c.execute("INSERT INTO app_state(key,value) VALUES('peer_collector_expected:A',?)",(json.dumps(dict(expected=True)),))
        if '--large' in sys.argv:
            size=740378710
            mid='c'*32
            c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,zone,attached,status) VALUES(?,'A','blob','video/mp4',?,'.mp4',?,'inbox',1,'original')",(mid,size,now))
            directory=db.media_dir('inbox','video/mp4',now)
            directory.mkdir(parents=True,exist_ok=True)
            with (directory/(mid+'.mp4')).open('wb') as f:
                f.truncate(size)
    replica=data.parent/(data.name+'-replica')
    replica.mkdir()
    os.environ['BACKUP_EXTRA_DIR']=str(replica)
    def start():
        return subprocess.Popen([binary],env=dict(os.environ,LISTEN_ADDR='127.0.0.1:0',RUN_WORKER='true'),stdout=subprocess.PIPE,text=True)
    old=data/'backups'/'.building-123456'
    old.mkdir(parents=True)
    (old/'.love-backup-lock').touch()
    (old/'snapshot.partial').write_bytes(b'partial')
    os.utime(old,(now-7200,now-7200))
    guard=os.environ.get('TEST_LEGACY_GUARD')
    if guard:
        with subprocess.Popen([guard,sys.executable,'-c','from app import worker;print("ready",flush=True);input()'],stdin=subprocess.PIPE,stdout=subprocess.PIPE,text=True) as legacy:
            assert legacy.stdout.readline().strip()=='ready'
            blocked=start()
            try:
                assert blocked.wait(timeout=5)!=0
            finally:
                if blocked.poll() is None: blocked.kill();blocked.wait()
                legacy.communicate(input='ok\n',timeout=5)
            assert legacy.returncode==0
        print('legacy first: Go rejected')
    p=start()
    try:
        line=p.stdout.readline()
        assert line.startswith('listen='),line
        addr=line.strip().split('=')[1]
        for _ in range(900):
            h=HTTPConnection(addr,timeout=5);h.request('GET','/api/status')
            res=h.getresponse();raw=res.read();h.close()
            assert res.status==200,res.status
            state=json.loads(raw)
            if state.get('last_maintenance_at'):break
            time.sleep(.2)
        assert state.get('last_maintenance_at'),list(state)
        print(state['maintenance_steps'])
        assert all(v['last_ok'] for v in state['maintenance_steps'].values())
        other=start()
        try:
            assert other.wait(timeout=8)!=0
        finally:
            if other.poll() is None:other.kill();other.wait()
        assert not old.exists()
        if guard:
            assert subprocess.run([guard,'/bin/true'],timeout=5).returncode!=0
            print('Go first: legacy rejected')
        with db.connect() as c:
            assert db.setting(c,'last_backup')>=now
            assert db.setting(c,'last_backup_manual')==now
            assert c.execute("SELECT count(*) FROM sessions").fetchone()[0]==0
            assert c.execute("SELECT count(*) FROM notices WHERE event='wish'").fetchone()[0]==2
            assert c.execute("SELECT kind FROM records WHERE id='hidden2'").fetchone()[0]=='post'
            assert {r[0] for r in c.execute("SELECT id FROM media")}==({'a'*32,'c'*32} if '--large' in sys.argv else {'a'*32})
            assert [r[0] for r in c.execute("SELECT id FROM peer_events")]==['manual']
            assert c.execute("SELECT count(*) FROM notices WHERE event='peer_alert' AND user_id='B'").fetchone()[0]==0
        for _ in range(100):
            with db.connect() as c:
                if c.execute("SELECT status FROM push_outbox WHERE id='skip'").fetchone()[0]=='skipped':
                    break
            time.sleep(.1)
        else:
            raise AssertionError("seen notification not skipped")
        package,=(data/'backups').glob('backup-*.zip.enc')
        def digest(p):
            with p.open('rb') as r:
                return hashlib.file_digest(r,'sha256').hexdigest()
        assert digest(package)==digest(replica/package.name)
        print("archive bytes", package.stat().st_size, "replica identical")
        backups.verify_backup(package,os.environ['BACKUP_PASSWORD'],expected_key=(data/'secret.key').read_bytes())
        print('verified Go backup by Python restore')
    finally:
        if p.poll() is None:p.terminate()
        p.wait(timeout=15)
    if guard:
        subprocess.run([guard,sys.executable,'-c','from app import worker;worker.maintenance()'],check=True,timeout=20)
        print("guarded rollback completed")
    else:
        worker.maintenance()
    assert len(list((data/'backups').glob('backup-*.zip.enc')))==1
    with db.connect() as c:
        assert c.execute("SELECT count(*) FROM notices WHERE event='wish'").fetchone()[0]==2
    print('PASS Python -> Go -> Python, lock, retention, dedupe, restore')

if __name__=='__main__':
    with tempfile.TemporaryDirectory() as tmp:
        check(str(Path(sys.argv[1]).resolve()),Path(tmp)/'data')
