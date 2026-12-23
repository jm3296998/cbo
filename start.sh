#!/bin/bash
set -e

echo "Starting X-UI + nginx reverse proxy..."

# nginx همیشه روی پورت ثابت 3000 گوش می‌دهد
export NGINX_PORT=3000

cd /usr/local/x-ui

echo "Applying panel settings via x-ui CLI..."
./x-ui setting -port 2053 -webBasePath /managepanel/ || true

echo "Building nginx.conf for fixed port: $NGINX_PORT"
envsubst '${NGINX_PORT}' < /etc/nginx/nginx.conf.template > /etc/nginx/nginx.conf

echo "Starting x-ui in background..."
./x-ui &
X_UI_PID=$!

sleep 2

# اگر اطلاعات Cloudflare Tunnel تنظیم شده باشد، تونل را به صورت خودکار راه‌اندازی می‌کند
if [[ -n "${CF_TUNNEL_TOKEN:-}" ]]; then
    echo "Starting cloudflared using CF_TUNNEL_TOKEN..."
    mkdir -p /etc/cloudflared
    chmod 700 /etc/cloudflared
    (umask 077 && printf '%s' "${CF_TUNNEL_TOKEN}" > /etc/cloudflared/tunnel.token)
    chmod 600 /etc/cloudflared/tunnel.token
    PROTO_FLAG=""
    if [[ -n "${CF_PROTOCOL:-}" && "${CF_PROTOCOL}" != "auto" ]]; then
        PROTO_FLAG="--protocol ${CF_PROTOCOL}"
    fi
    # shellcheck disable=SC2086
    cloudflared tunnel --no-autoupdate ${PROTO_FLAG} run --token-file /etc/cloudflared/tunnel.token >> /var/log/cloudflared-tunnel.log 2>&1 &
elif [[ -n "${CF_HOSTNAME:-}" && ( -n "${CF_API_TOKEN:-}" || ( -n "${CF_API_KEY:-}" && -n "${CF_EMAIL:-}" ) ) ]]; then
    echo "Configuring and starting Cloudflare Tunnel for ${CF_HOSTNAME} -> 127.0.0.1:${NGINX_PORT}..."
    LOCAL_PORT="${NGINX_PORT}" /usr/local/bin/setup-cf-tunnel.sh --non-interactive --no-service || {
        echo "[WARN] Cloudflare Tunnel auto-setup failed. You can retry inside the container with: setup-cf-tunnel.sh"
    }
elif [[ -f /etc/cloudflared/tunnel.token ]]; then
    echo "Starting cloudflared from existing /etc/cloudflared/tunnel.token..."
    cloudflared tunnel --no-autoupdate run --token-file /etc/cloudflared/tunnel.token >> /var/log/cloudflared-tunnel.log 2>&1 &
fi

echo "Starting nginx in foreground on port $NGINX_PORT..."
nginx -t
exec nginx -g "daemon off;"
