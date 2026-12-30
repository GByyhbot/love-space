#!/bin/sh
# Run on the Compose host. Only the final rename opens general traffic.
set -eu
cd "$(dirname "$0")"
case "${1:-}" in go|py) ;; *) exit 2 ;; esac
exec 9>gate/change.lock
flock -n 9 || { echo 'another switch is running' >&2; exit 1; }
dc() { docker compose "$@" 9>&-; }
off() {
    rm -f gate/go.enabled gate/preview-*
    date +%s >gate/last-off.tmp
    mv gate/last-off.tmp gate/last-off
}
probe() {
    dc exec -T client python /lab/probe.py "$1" "$2"
}
nonce=$(od -An -N16 -tx1 /dev/urandom | tr -d ' \n')
test "${#nonce}" = 32
if [ "$1" = py ]; then
    off
    probe py "$nonce"
    exit 0
fi
trap 'off' EXIT
trap 'exit 1' INT TERM HUP
dc exec -T guard nginx -t -c /lab/nginx.conf
if [ -f gate/last-off ]; then
    wait_for=$((11 + $(cat gate/last-off) - $(date +%s)))
    if [ "$wait_for" -gt 0 ]; then sleep "$wait_for" 9>&-; fi
fi
rm -f gate/preview-*
: >"gate/preview-$nonce"
probe go "$nonce"
mv "gate/preview-$nonce" gate/go.enabled
trap - EXIT INT TERM HUP
echo 'verified Go routes enabled'
