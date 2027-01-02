"""Run in a networkless FFmpeg-equipped test container with a synthetic database."""
import os
import secrets
import subprocess
import sys
import tempfile
import time
import json
from pathlib import Path
from http.client import HTTPConnection


def exercise(binary, root):
    os.environ.update(DATA_DIR=str(root), BACKUP_PASSWORD=secrets.token_hex(24),
                      BACKUP_EXTRA_DIR='', RUN_WORKER='false', NTFY_ENABLED='0')
    from app import db, period, security
    db.init()
    period.init()
    security.cipher()
    now = time.time()
    generated = {}
    with db.connect() as c:
        c.execute("INSERT INTO users(id,username,name,password,created) VALUES('A','A','A','x',?)",(now,))
        db.set_setting(c, 'last_backup', now)
        for kind, ext, source, options in [
            ('image/jpeg','.jpg','color=blue:size=240x120',['-frames:v','1']),
            ('video/mp4','.mp4','color=white:size=160x120:rate=10',['-t','1','-c:v','libx264']),
            ('audio/wav','.wav','anullsrc=sample_rate=44100',['-t','1']),
        ]:
            mid = db.uid()
            folder = db.media_dir('timeline', kind, now)
            folder.mkdir(parents=True,exist_ok=True)
            src = folder / (mid+ext)
            subprocess.run(['ffmpeg','-loglevel','error','-f','lavfi','-i',source,'-threads','1',*options,str(src)],check=True)
            generated[mid] = (kind,folder,src)
            c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,zone,attached,status) VALUES(?,'A','test',?,?,?,?,'timeline',1,'pending')",
                      (mid,kind,src.stat().st_size,ext,now))
    p = subprocess.Popen([binary],env=dict(os.environ,LISTEN_ADDR='127.0.0.1:0',RUN_WORKER='true'),stdout=subprocess.PIPE,text=True)
    try:
        addr=p.stdout.readline().strip().split('=')[1]
        for _ in range(120):
            with db.connect() as c:
                rows = c.execute("SELECT id,status,preview,duration FROM media").fetchall()
            if all(r['status'] not in ('processing','pending') for r in rows):
                break
            time.sleep(.25)
        assert len(rows)==3
        for r in rows:
            mid=r['id']
            kind,folder,src=generated[mid]
            assert r['status']=='ready', (kind,r['status'])
            assert src.is_file() and (folder/r['preview']).stat().st_size>0
            if kind.startswith('video'):
                assert (folder/(mid+'.preview.jpg')).stat().st_size>0
            if not kind.startswith('image'):
                assert .95 < r['duration'] < 1.2
            print('PASS',kind, 'preview + original')
        def status():
            h=HTTPConnection(addr,timeout=5)
            h.request('GET','/api/status')
            result=json.load(h.getresponse())
            h.close()
            return result
        first=status()
        assert first['pending_media']==0
        for _ in range(80):
            last=status()
            if last['last_maintenance_at']!=first['last_maintenance_at']:
                break
            time.sleep(1)
        assert last['last_maintenance_at']>first['last_maintenance_at']
        for name,step in first['maintenance_steps'].items():
            assert last['maintenance_steps'][name]['last_ok']>step['last_ok']
        print('PASS two native maintenance rounds',first['last_maintenance_at'],last['last_maintenance_at'])
    finally:
        if p.poll() is None:
            p.terminate()
        assert p.wait(timeout=15)==0


if __name__=='__main__':
    with tempfile.TemporaryDirectory() as tmp:
        exercise(str(Path(sys.argv[1]).resolve()),Path(tmp))
