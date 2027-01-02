#!/bin/sh
set -eu
# Runs inside a temporary, networkless Nginx container.
mkdir -p /audit
cat >/tmp/test.conf <<'EOF'
events {}
http {
 include /probe/observe.inc;
 server {
  listen 127.0.0.1:2314;
  access_log off;
  if ($http_x_media_request_id !~ "^[0-9a-f]{32}$") { return 400; }
  return 502;
 }
 server {
  listen 127.0.0.1:1314;
  location = /api/watch/image { include /probe/trace.inc; proxy_pass http://127.0.0.1:2314; proxy_next_upstream off; }
  location = /api/drama-part { include /probe/trace.inc; proxy_pass http://127.0.0.1:2314; proxy_next_upstream off; }
  location /api/drama-part/ { include /probe/trace.inc; proxy_pass http://127.0.0.1:2315; proxy_next_upstream off; }
  location / { return 200 ok; }
 }
}
EOF
nginx -t -c /tmp/test.conf
nginx -c /tmp/test.conf
for url in '/api/watch/image?token=hidden' '/api/drama-part?t=hidden' '/api/drama-part/hidden' '/api/me' '/api/status' '/media/hidden' '/apk/download' '/static/hidden';do
 wget --header 'X-Media-Request-ID: hidden' -qO- "http://127.0.0.1:1314$url" >/dev/null || :
done
nginx -s quit -c /tmp/test.conf
test "$(wc -l </audit/business.jsonl)" -eq 6
test "$(grep -c '"status":502' /audit/business.jsonl)" -eq 3
test "$(grep -c '"upstream_status":"502"' /audit/business.jsonl)" -eq 3
test "$(grep -c '"header_seconds":"-"' /audit/business.jsonl)" -eq 1
for r in watch_image drama_part api_other media_other apk;do grep -q "\"route\":\"$r\"" /audit/business.jsonl;done
! grep -q 'hidden' /audit/business.jsonl || exit 1
cat /audit/business.jsonl
