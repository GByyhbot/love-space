#!/bin/sh
# Disposable Linux CI runner only. No registry pushes or published ports.
set -eu
test "${GITHUB_ACTIONS:-}" = true
test "${RUNNER_OS:-}" = Linux
base=$PWD
stage=$(mktemp -d)
export COMPOSE_PROJECT_NAME="pair-${GITHUB_RUN_ID}-${GITHUB_RUN_ATTEMPT}"
export PY_IMAGE=local/python-candidate GO_IMAGE=local/go-candidate GUARD_IMAGE=nginx:1.28-alpine
docker pull "$GUARD_IMAGE"
cd "$stage"
tar -xf "$base/bundle/gate.tar"
cp candidate/switch.sh candidate/compose.yaml .
mkdir gate bin audit
cp candidate/probe.py "$base/contracts/tests/candidate/cold_start.py" bin/
# The parent is mode 0700. Bind only empty children to the unprivileged seed process.
mkdir -m 0777 data private guard
touch env
chmod 0666 env
docker run --rm --network none --read-only --tmpfs /tmp --tmpfs /logs:uid=1000,gid=1001 \
    -w /srv --user 1000:1001 -e PYTHONPATH=/srv -e DATA_DIR=/data -e RUN_WORKER=false \
    -v "$base/contracts/tests:/srv/tests:ro" -v "$stage/candidate:/srv/candidate:ro" \
    -v "$stage/data:/data" -v "$stage/private:/stage/private" -v "$stage/guard:/stage/guard" \
    -v "$stage/env:/stage/env" --entrypoint python "$PY_IMAGE" /srv/tests/candidate/seed_images.py
trap 'docker compose down --timeout 5' EXIT
docker compose up --pull never -d py client
for i in $(seq 1 60); do
    if docker compose exec -T py python -c 'import urllib.request as u; assert u.urlopen("http://127.0.0.1:1314/health", timeout=2).status == 200' 2>/dev/null; then
        ready=1
        break
    fi
    sleep 1
done
test "${ready:-}" = 1
docker compose up --pull never -d go guard
sleep 3
for service in py go guard; do
    case "$service" in py) tag=$PY_IMAGE ;; go) tag=$GO_IMAGE ;; guard) tag=$GUARD_IMAGE ;; esac
    actual=$(docker inspect -f '{{.Image}}' "$(docker compose ps -q "$service")")
    test "$actual" = "$(docker image inspect -f '{{.Id}}' "$tag")"
    echo "$service $actual" >>"$base/bundle/images.txt"
done
sh switch.sh py
sh switch.sh go
docker compose pause go
docker compose exec -T client python /lab/cold_start.py
docker compose unpause go
docker compose stop -t 3 go
sh switch.sh py
sh switch.sh py
if sh switch.sh go 2>failed-probe.log; then exit 1; fi
test ! -f gate/go.enabled
test -s gate/last-off
docker compose start go
sh switch.sh go
sh switch.sh py
echo 'PASS paired images: authenticated reads, stop, rollback twice, unavailable rejection, restart'
