#!/bin/sh
# Edge service: single-port reverse proxy with env-driven config.
set -u

PORT="${PORT:-8080}"
PANEL_PORT=2053
INBOUND_PORT=10000
XUI_BIN=/app/x-ui
echo "[boot] x-ui binary: ${XUI_BIN:-NOT FOUND}"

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
# strip leading/trailing slashes from paths
PANEL_PATH="$(echo "$PANEL_PATH" | sed 's:^/*::; s:/*$::')"
WS_PATH="$(echo "$WS_PATH" | sed 's:^/*::; s:/*$::')"

# --- nginx: decoy at /, panel under /$PANEL_PATH/, WS inbound at /$WS_PATH ---
cat > /etc/nginx/http.d/app.conf <<EOF
server {
    listen ${PORT};
    server_name _;

    location = / {
        root /var/www/html;
        try_files /index.html =404;
    }

    location /${PANEL_PATH}/ {
        proxy_pass http://127.0.0.1:${PANEL_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header X-Real-IP \$remote_addr;
        proxy_set_header X-Forwarded-For \$proxy_add_x_forwarded_for;
        proxy_set_header X-Forwarded-Proto https;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
    }

    location = /${WS_PATH} {
        proxy_pass http://127.0.0.1:${INBOUND_PORT};
        proxy_http_version 1.1;
        proxy_set_header Host \$host;
        proxy_set_header Upgrade \$http_upgrade;
        proxy_set_header Connection "upgrade";
        proxy_read_timeout 86400s;
        proxy_send_timeout 86400s;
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

# --- start panel (it starts Xray itself once the inbound exists) ---
cd /app && "$XUI_BIN" run &
cd /
XUI_PID=$!

# wait for the panel API
i=0
until curl -s -o /dev/null "http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}/"; do
  i=$((i + 1))
  if [ "$i" -gt 60 ]; then echo "[boot] panel did not come up in 60s"; break; fi
  sleep 1
done

# --- seed the VLESS/WS inbound if it is not there yet ---
COOKIES="$(mktemp)"
BASE="http://127.0.0.1:${PANEL_PORT}/${PANEL_PATH}"
csrf() {
  curl -s -b "$COOKIES" -c "$COOKIES" "$BASE/$1" \
    | grep -oE 'name="csrf-token" content="[^"]+"' | cut -d'"' -f4
}
TOKEN="$(csrf "")"
echo "[boot] csrf token length: ${#TOKEN}"
LOGIN="$(curl -s -b "$COOKIES" -c "$COOKIES" -H "X-CSRF-Token: $TOKEN" -X POST "$BASE/login" \
  -d "username=${PANEL_USER}&password=${PANEL_PASS}")"
echo "[boot] login: $LOGIN"
TOKEN2="$(csrf "panel/")"
[ -n "$TOKEN2" ] && TOKEN="$TOKEN2"
echo "[boot] csrf token2 length: ${#TOKEN}"

EXISTS="$(curl -s -b "$COOKIES" -H "X-CSRF-Token: $TOKEN" "$BASE/panel/api/inbounds/list" \
  | jq -r --arg p "$INBOUND_PORT" \
      '[.obj[]? | select(.port == ($p | tonumber))] | length' 2>/dev/null)"

if [ "$EXISTS" != "1" ]; then
  SETTINGS="{\"clients\":[{\"id\":\"${CLIENT_UUID}\",\"flow\":\"\",\"email\":\"me\",\"limitIp\":0,\"totalGB\":0,\"expiryTime\":0,\"enable\":true,\"tgId\":\"\",\"subId\":\"\"}],\"decryption\":\"none\",\"fallbacks\":[]}"
  STREAM="{\"network\":\"ws\",\"security\":\"none\",\"wsSettings\":{\"acceptProxyProtocol\":false,\"path\":\"/${WS_PATH}\",\"headers\":{}}}"
  SNIFFING='{"enabled":true,"destOverride":["http","tls","quic"],"metadataOnly":false,"routeOnly":false}'
  RESULT="$(curl -s -b "$COOKIES" -H "X-CSRF-Token: $TOKEN" -X POST "$BASE/panel/api/inbounds/add" \
    --data-urlencode "up=0" \
    --data-urlencode "down=0" \
    --data-urlencode "total=0" \
    --data-urlencode "remark=personal-ws" \
    --data-urlencode "enable=true" \
    --data-urlencode "expiryTime=0" \
    --data-urlencode "listen=127.0.0.1" \
    --data-urlencode "port=${INBOUND_PORT}" \
    --data-urlencode "protocol=vless" \
    --data-urlencode "settings=${SETTINGS}" \
    --data-urlencode "streamSettings=${STREAM}" \
    --data-urlencode "sniffing=${SNIFFING}")"
  echo "[boot] inbound add: $RESULT"
else
  echo "[boot] inbound already present"
fi
rm -f "$COOKIES"

# --- print connection info to the log (read it in the dashboard) ---
echo "================ PANEL READY ================"
echo "Panel path : /${PANEL_PATH}/"
echo "Panel user : ${PANEL_USER}"
if [ -n "$GENERATED" ]; then
  echo "Panel pass : ${PANEL_PASS}"
  echo "WS path    : /${WS_PATH}"
  echo "Client UUID: ${CLIENT_UUID}"
  echo ">>> These were GENERATED. Save them as env vars"
  echo ">>> (PANEL_USER/PANEL_PASS/PANEL_PATH/WS_PATH/CLIENT_UUID)"
  echo ">>> or they change on every cold start."
fi
if [ -n "${PUBLIC_HOST:-}" ]; then
  echo "Client link:"
  echo "vless://${CLIENT_UUID}@${PUBLIC_HOST}:443?type=ws&security=tls&path=%2F${WS_PATH}&host=${PUBLIC_HOST}&sni=${PUBLIC_HOST}#personal"
fi
echo "============================================="

# --- nginx in foreground; if the panel dies, take the container down too ---
nginx -g 'daemon off;' &
NGINX_PID=$!
trap 'kill $XUI_PID $NGINX_PID 2>/dev/null; exit 0' TERM INT
while kill -0 "$XUI_PID" 2>/dev/null && kill -0 "$NGINX_PID" 2>/dev/null; do
  sleep 5
done
echo "[boot] a process exited, shutting down"
kill "$XUI_PID" "$NGINX_PID" 2>/dev/null
exit 1
