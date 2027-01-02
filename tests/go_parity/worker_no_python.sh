#!/bin/sh
# Run with sh on a Linux Docker host. Only a fresh anonymous volume is shared.
set -eu
image=$(docker image inspect "$1" --format '{{.Id}}')
test -f "$2"
vol=$(docker volume create)
trap 'docker volume rm "$vol" >/dev/null' EXIT
export BACKUP_PASSWORD="$(od -An -N24 -tx1 /dev/urandom | tr -d ' \n')"
test -n "$BACKUP_PASSWORD"
run() {
    docker run --rm -i --read-only --network none --pull never --memory 512m \
        --tmpfs /tmp:size=64m --mount "type=volume,src=$vol,dst=/fixture" \
        --user 0:0 -e DATA_DIR=/fixture -e BACKUP_PASSWORD -e NTFY_ENABLED=0 \
        -e PYTHONDONTWRITEBYTECODE=1 -e BACKUP_EXTRA_DIR= "$@"
}
run -e RUN_WORKER=false --entrypoint python3 "$image" - <<'PY'
import subprocess,time
from app import db,period,security
db.init()
period.init()
security.cipher()
now=time.time()
folder=db.media_dir('timeline','image/jpeg',now)
folder.mkdir(parents=True,exist_ok=True)
mid=db.uid()
src=folder/(mid+'.jpg')
subprocess.run(['ffmpeg','-loglevel','error','-f','lavfi','-i','color=blue:size=240x120','-frames:v','1','-threads','1',str(src)],check=True)
with db.connect() as c:
    c.execute("INSERT INTO users(id,username,name,password,created) VALUES('A','A','A','x',?)",(now,))
    c.execute("INSERT INTO sessions VALUES('expired','A',?)",(now-5,))
    c.execute("INSERT INTO media(id,owner,name,mime,size,ext,created,zone,attached,status) VALUES(?,'A','test','image/jpeg',?,'.jpg',?,'timeline',1,'pending')",(mid,src.stat().st_size,now))
PY
run --tmpfs /usr/local:ro,size=1m --tmpfs /srv:ro,size=1m -w /fixture \
    -v "$2:/worker:ro" -e RUN_WORKER=true -e LISTEN_ADDR=127.0.0.1:0 \
    --entrypoint sh "$image" -eu <<'SH'
for exe in python python3; do
    if command -v "$exe"; then exit 1; fi
done
test ! -e /srv/app
echo "PASS python, python3 and /srv/app unavailable"
/worker &
pid=$!
for n in $(seq 1 45); do
    kill -0 "$pid"
    if ls backups/backup-*.zip.enc >/dev/null 2>&1; then break; fi
    sleep 1
done
sleep 4
kill -TERM "$pid"
wait "$pid"
SH
run -e RUN_WORKER=false --entrypoint python3 "$image" - <<'PY'
from pathlib import Path
from app import db,backups
import os
root=Path('/fixture')
archive,=(root/'backups').glob('backup-*.zip.enc')
backups.verify_backup(archive,os.environ['BACKUP_PASSWORD'],expected_key=(root/'secret.key').read_bytes())
with db.connect() as c:
    assert db.setting(c,'last_backup')>0
    assert c.execute('SELECT COUNT(*) FROM sessions').fetchone()[0]==0
    row=c.execute('SELECT status,preview FROM media').fetchone()
    assert row[0]=='ready' and row[1]
print('PASS verified automated backup, cleanup and media after Go exit')
PY
