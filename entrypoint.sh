#!/bin/sh
# Edge service: single-port reverse proxy with env-driven config.
set -u

PORT="${PORT:-8080}"
PANEL_PORT=2053
INBOUND_PORT=10000
XHTTP_PORT=10001
XUI_BIN=/app/x-ui

gen() { openssl rand -hex "$1"; }

# --- secrets: from env, or generated once and printed to the container log ---
GENERATED=""
if [ -z "${PANEL_USER:-}" ]; then PANEL_USER="u$(gen 4)"; GENERATED=1; fi
if [ -z "${PANEL_PASS:-}" ]; then PANEL_PASS="$(gen 12)"; GENERATED=1; fi
if [ -z "${PANEL_PATH:-}" ]; then PANEL_PATH="p-$(gen 8)"; GENERATED=1; fi
if [ -z "${WS_PATH:-}" ]; then WS_PATH="ws-$(gen 8)"; GENERATED=1; fi
if [ -z "${CLIENT_UUID:-}" ]; then
  CLIENT_UUID="$(cat /proc/sys/kernel/random/uuid)"
  GENERATED=1
fi
PANEL_PATH="$(echo "$PANEL_PATH" | sed 's:^/*::; s:/*$::')"
WS_PATH="$(echo "$WS_PATH" | sed 's:^/*::; s:/*$::')"
XHTTP_PATH="${WS_PATH}-x"

# best-effort kernel tuning; harmless when the container forbids it
sysctl -w net.ipv4.tcp_congestion_control=bbr >/dev/null 2>&1 || true
sysctl -w net.core.default_qdisc=fq >/dev/null 2>&1 || true
sysctl -w net.ipv4.tcp_fastopen=3 >/dev/null 2>&1 || true

# --- nginx: decoy at /, panel, WS and XHTTP inbounds; buffering OFF ---
cat > /etc/nginx/http.d/app.conf <<EOF
upstream panel_up {
    server 127.0.0.1:${PANEL_PORT};
    keepalive 8;
}
server {
    listen ${PORT};
    server_name _;
    tcp_nodelay on;
    sendfile on;
    gzip off;
    client_max_body_size 0;

    location = / {
        root /var/www/html;
        try_files /index.html =404;
    }

    location /${PANEL_PATH}/ {
        proxy_pass http://panel_up;
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
    }

    location = /${WS_PATH} {
        proxy_pass http://127.0.0.1:${INBOUND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_socket_keepalive on;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
    }

    location /${XHTTP_PATH} {
        proxy_pass http://127.0.0.1:${XHTTP_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Connection "";
        proxy_buffering off;
        proxy_request_buffering off;
        proxy_socket_keepalive on;
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
        chunked_transfer_encoding on;
    }

    location / {
        return 404;
    }
}
EOF

# --- panel settings (writes the DB; safe to re-apply every boot) ---
mkdir -p /etc/x-ui
"$XUI_BIN" setting -port "$PANEL_PORT" -username "$PANEL_USER" \
  -password "$PANEL_PASS" -webBasePath "/${PANEL_PATH}/" >/dev/null 2>&1 || true

# --- start panel (it starts Xray itself) ---
(cd /app && exec "$XUI_BIN" run) &
XUI_PID=$!

i=0
until curl -s -o /dev/null "http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/"; do
  i=$((i + 1))
  if [ "$i" -gt 60 ]; then echo "[boot] panel did not come up in 60s"; break; fi
  sleep 1
done

# --- seed inbounds if missing (WS + XHTTP, same client) ---
COOKIES="$(mktemp)"
BASE="http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"
csrf() {
  curl -s -b "$COOKIES" -c "$COOKIES" "$BASE/$1" \
    | grep -oE 'name="csrf-token" content="[^"]+"' | cut -d'"' -f4
}
TOKEN="$(csrf "")"
curl -s -b "$COOKIES" -c "$COOKIES" -H "X-CSRF-Token: $TOKEN" -X POST "$BASE/login" \
  -d "username=${PANEL_USER}&password=${PANEL_PASS}" >/dev/null
TOKEN2="$(csrf "panel/")"
[ -n "$TOKEN2" ] && TOKEN="$TOKEN2"

settings_for() {
  echo "{\"clients\":[{\"id\":\"${CLIENT_UUID}\",\"flow\":\"\",\"email\":\"$1\",\"limitIp\":0,\"totalGB\":0,\"expiryTime\":0,\"enable\":true,\"tgId\":\"\",\"subId\":\"\"}],\"decryption\":\"none\",\"fallbacks\":[]}"
}
SNIFFING='{"enabled":true,"destOverride":["http","tls","quic"],"metadataOnly":false,"routeOnly":false}'
SOCKOPT='"sockopt":{"tcpFastOpen":true,"tcpKeepAliveInterval":30,"tcpCongestion":"bbr"}'

add_inbound() {
  # $1 port, $2 remark, $3 streamSettings json
  EXISTS="$(curl -s -b "$COOKIES" -H "X-CSRF-Token: $TOKEN" "$BASE/panel/api/inbounds/list" \
    | jq -r --arg p "$1" '[.obj[]? | select(.port == ($p | tonumber))] | length' 2>/dev/null)"
  if [ "$EXISTS" = "1" ]; then
    echo "[boot] inbound $2 already present"
    return
  fi
  RESULT="$(curl -s -b "$COOKIES" -H "X-CSRF-Token: $TOKEN" -X POST "$BASE/panel/api/inbounds/add" \
    --data-urlencode "up=0" \
    --data-urlencode "down=0" \
    --data-urlencode "total=0" \
    --data-urlencode "remark=$2" \
    --data-urlencode "enable=true" \
    --data-urlencode "expiryTime=0" \
    --data-urlencode "listen=127.0.0.1" \
    --data-urlencode "port=$1" \
    --data-urlencode "protocol=vless" \
    --data-urlencode "settings=$(settings_for "$2")" \
    --data-urlencode "streamSettings=$3" \
    --data-urlencode "sniffing=${SNIFFING}")"
  echo "[boot] inbound $2 add: $(echo "$RESULT" | head -c 120)"
}

add_inbound "$INBOUND_PORT" "personal-ws" \
  "{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"acceptProxyProtocol\":false,\"path\":\"/${WS_PATH}\",\"headers\":{}},${SOCKOPT}}"
add_inbound "$XHTTP_PORT" "personal-xhttp" \
  "{\"network\":\"xhttp\",\"security\":\"none\",\"xhttpSettings\":{\"path\":\"/${XHTTP_PATH}\",\"mode\":\"packet-up\",\"xPaddingBytes\":\"100-1000\"},${SOCKOPT}}"
rm -f "$COOKIES"

echo "================ PANEL READY ================"
echo "Panel path : /${PANEL_PATH}/"
echo "Panel user : ${PANEL_USER}"
if [ -n "$GENERATED" ]; then
  echo "Panel pass : ${PANEL_PASS}"
  echo "WS path    : /${WS_PATH}"
  echo "Client UUID: ${CLIENT_UUID}"
  echo ">>> GENERATED values: save them as env vars or they change on cold start."
fi
if [ -n "${PUBLIC_HOST:-}" ]; then
  echo "WS link    : vless://${CLIENT_UUID}@${PUBLIC_HOST}:443?type=ws&security=tls&path=%2F${WS_PATH}&host=${PUBLIC_HOST}&sni=${PUBLIC_HOST}&fp=chrome&alpn=h2,http/1.1#personal-ws"
  echo "XHTTP link : vless://${CLIENT_UUID}@${PUBLIC_HOST}:443?type=xhttp&security=tls&path=%2F${XHTTP_PATH}&host=${PUBLIC_HOST}&sni=${PUBLIC_HOST}&fp=chrome&alpn=h2,http/1.1&mode=packet-up#personal-xhttp"
fi
echo "============================================="

nginx -g 'daemon off;' &
NGINX_PID=$!
trap 'kill $XUI_PID $NGINX_PID 2>/dev/null; exit 0' TERM INT
while kill -0 "$XUI_PID" 2>/dev/null && kill -0 "$NGINX_PID" 2>/dev/null; do
  sleep 5
done
echo "[boot] a process exited, shutting down"
kill "$XUI_PID" "$NGINX_PID" 2>/dev/null
exit 1
