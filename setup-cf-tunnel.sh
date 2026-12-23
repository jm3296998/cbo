#!/usr/bin/env bash
set -euo pipefail

# ==============================================================================
# Cloudflare Tunnel Auto-Setup Script (Port 3000 - compatible with 3x-ui/nginx)
# Supports both:
#   1) Cloudflare API Token  (CF_API_TOKEN)             [Recommended]
#   2) Global API Key+Email  (CF_API_KEY + CF_EMAIL)    [Legacy]
# Works on Ubuntu/Debian/RHEL/CentOS/Alpine Linux and inside Docker containers.
# ==============================================================================

LOCAL_PORT="${LOCAL_PORT:-3000}"
CF_API_TOKEN="${CF_API_TOKEN:-}"
CF_API_KEY="${CF_API_KEY:-}"
CF_EMAIL="${CF_EMAIL:-}"
CF_ACCOUNT_ID="${CF_ACCOUNT_ID:-}"
CF_HOSTNAME="${CF_HOSTNAME:-}"
TUNNEL_NAME="${TUNNEL_NAME:-}"
CF_PROTOCOL="${CF_PROTOCOL:-auto}"       # auto | http2 | quic
CF_REPLACE_DNS="${CF_REPLACE_DNS:-false}"
NON_INTERACTIVE=false
NO_SERVICE=false

CONFIG_DIR="/etc/cloudflared"
TOKEN_FILE="${CONFIG_DIR}/tunnel.token"
META_FILE="${CONFIG_DIR}/tunnel-meta.env"
LOG_FILE="/var/log/cloudflared-tunnel.log"
PID_FILE="/var/run/cloudflared-tunnel.pid"
SERVICE_NAME="cloudflared-tunnel"
TMP_HEADER_FILE=""

cleanup() {
    if [[ -n "${TMP_HEADER_FILE}" && -f "${TMP_HEADER_FILE}" ]]; then
        rm -f "${TMP_HEADER_FILE}"
    fi
}
trap cleanup EXIT

log()  { printf '[INFO] %s\n' "$*"; }
ok()   { printf '[OK]   %s\n' "$*"; }
warn() { printf '[WARN] %s\n' "$*" >&2; }
err()  { printf '[ERR]  %s\n' "$*" >&2; exit 1; }

usage() {
    cat <<'EOF'
Usage: bash setup-cf-tunnel.sh [options]

Options:
  --non-interactive   Do not prompt; read all settings from environment variables
  --no-service        Run cloudflared in background instead of systemd/openrc
  --port PORT         Local port to expose (default: 3000)
  --protocol PROTO    Tunnel protocol: auto, http2, quic (default: auto)
  --help              Show this help message

Environment variables:
  CF_API_TOKEN        Cloudflare API Token (recommended)
  CF_API_KEY          Cloudflare Global API Key (requires CF_EMAIL)
  CF_EMAIL            Cloudflare account email (for Global API Key)
  CF_ACCOUNT_ID       Cloudflare Account ID (optional; auto-detected)
  CF_HOSTNAME         Domain/subdomain to connect (e.g. panel.example.com)
  TUNNEL_NAME         Tunnel name (optional; auto-generated from hostname)
  LOCAL_PORT          Local port to forward (default: 3000)
  CF_PROTOCOL         auto | http2 | quic (default: auto)
  CF_REPLACE_DNS      true to replace existing A/AAAA record with CNAME
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --non-interactive) NON_INTERACTIVE=true; shift ;;
        --no-service)      NO_SERVICE=true; shift ;;
        --port)            [[ $# -ge 2 ]] || err "Missing value for --port"; LOCAL_PORT="$2"; shift 2 ;;
        --protocol)        [[ $# -ge 2 ]] || err "Missing value for --protocol"; CF_PROTOCOL="$2"; shift 2 ;;
        --help|-h)         usage; exit 0 ;;
        *)                 err "Unknown option: $1 (use --help)" ;;
    esac
done

[[ "${LOCAL_PORT}" =~ ^[0-9]+$ ]] && (( LOCAL_PORT >= 1 && LOCAL_PORT <= 65535 )) \
    || err "Invalid port: ${LOCAL_PORT}"

case "${CF_PROTOCOL}" in
    auto|http2|quic) ;;
    *) err "Invalid protocol: ${CF_PROTOCOL} (use auto, http2, or quic)" ;;
esac

if [[ "${EUID}" -ne 0 ]]; then
    err "Please run this script as root (e.g. sudo bash $0)."
fi

# ------------------------------------------------------------------------------
# 1. Install dependencies (curl, jq, ca-certificates)
# ------------------------------------------------------------------------------
install_packages() {
    local missing=()
    for cmd in curl jq; do
        command -v "${cmd}" >/dev/null 2>&1 || missing+=("${cmd}")
    done
    if [[ ${#missing[@]} -eq 0 ]]; then
        return 0
    fi

    log "Installing missing packages: ${missing[*]} ..."
    if command -v apk >/dev/null 2>&1; then
        apk add --no-cache ca-certificates "${missing[@]}" >/dev/null
    elif command -v apt-get >/dev/null 2>&1; then
        DEBIAN_FRONTEND=noninteractive apt-get update -qq
        DEBIAN_FRONTEND=noninteractive apt-get install -y -qq ca-certificates "${missing[@]}" >/dev/null
    elif command -v dnf >/dev/null 2>&1; then
        dnf install -y -q ca-certificates "${missing[@]}" >/dev/null
    elif command -v yum >/dev/null 2>&1; then
        yum install -y -q ca-certificates "${missing[@]}" >/dev/null
    else
        err "Could not detect package manager. Please install: ${missing[*]}"
    fi
}

install_cloudflared() {
    if command -v cloudflared >/dev/null 2>&1; then
        ok "cloudflared already installed: $(cloudflared --version | head -n1)"
        return 0
    fi

    local arch raw_arch url
    raw_arch="$(uname -m)"
    case "${raw_arch}" in
        x86_64|amd64)   arch="amd64" ;;
        aarch64|arm64)  arch="arm64" ;;
        armv7l|armhf)   arch="arm" ;;
        i386|i686)      arch="386" ;;
        *)              err "Unsupported CPU architecture: ${raw_arch}" ;;
    esac

    url="https://github.com/cloudflare/cloudflared/releases/latest/download/cloudflared-linux-${arch}"
    log "Downloading cloudflared (${arch})..."
    curl -fsSL --retry 3 --connect-timeout 15 "${url}" -o /usr/local/bin/cloudflared.tmp \
        || err "Failed to download cloudflared from ${url}"
    chmod +x /usr/local/bin/cloudflared.tmp
    mv /usr/local/bin/cloudflared.tmp /usr/local/bin/cloudflared
    ok "cloudflared installed: $(/usr/local/bin/cloudflared --version | head -n1)"
}

install_packages
install_cloudflared

# ------------------------------------------------------------------------------
# 2. Collect Cloudflare credentials
# ------------------------------------------------------------------------------
AUTH_MODE=""

if [[ -n "${CF_API_TOKEN}" ]]; then
    AUTH_MODE="token"
elif [[ -n "${CF_API_KEY}" ]]; then
    AUTH_MODE="key"
    if [[ -z "${CF_EMAIL}" ]]; then
        if [[ "${NON_INTERACTIVE}" == true ]]; then
            err "CF_EMAIL is required when using CF_API_KEY."
        fi
        read -r -p "Cloudflare Account Email: " CF_EMAIL
    fi
else
    if [[ "${NON_INTERACTIVE}" == true ]]; then
        err "Set CF_API_TOKEN (or CF_API_KEY + CF_EMAIL) in environment variables."
    fi
    echo
    echo "============================================================"
    echo "  Cloudflare Tunnel Setup (local port: ${LOCAL_PORT})"
    echo "============================================================"
    echo "Select Cloudflare authentication method:"
    echo "  1) API Token (Recommended - needs Tunnel:Edit, DNS:Edit, Zone:Read)"
    echo "  2) Global API Key + Email"
    read -r -p "Choice [1/2] (default 1): " auth_choice
    auth_choice="${auth_choice:-1}"

    case "${auth_choice}" in
        1)
            AUTH_MODE="token"
            read -r -s -p "Enter Cloudflare API Token: " CF_API_TOKEN
            echo
            [[ -n "${CF_API_TOKEN}" ]] || err "API Token cannot be empty."
            ;;
        2)
            AUTH_MODE="key"
            read -r -p "Enter Cloudflare Account Email: " CF_EMAIL
            read -r -s -p "Enter Cloudflare Global API Key: " CF_API_KEY
            echo
            [[ -n "${CF_EMAIL}" && -n "${CF_API_KEY}" ]] || err "Email and Global API Key cannot be empty."
            ;;
        *)
            err "Invalid choice: ${auth_choice}"
            ;;
    esac
fi

# Strip accidental whitespace/newlines/control chars from pasted credentials
CF_API_TOKEN="$(printf '%s' "${CF_API_TOKEN}" | LC_ALL=C tr -cd 'a-zA-Z0-9._-')"
CF_API_KEY="$(printf '%s' "${CF_API_KEY}" | LC_ALL=C tr -cd 'a-zA-Z0-9._-')"
CF_EMAIL="$(printf '%s' "${CF_EMAIL}" | LC_ALL=C tr -cd '[:graph:]')"
CF_ACCOUNT_ID="$(printf '%s' "${CF_ACCOUNT_ID}" | LC_ALL=C tr -cd 'a-fA-F0-9')"

# Write curl auth header file with 0600 permissions so secrets never appear in `ps`
TMP_HEADER_FILE="$(mktemp)"
chmod 600 "${TMP_HEADER_FILE}"
if [[ "${AUTH_MODE}" == "token" ]]; then
    printf 'header = "Authorization: Bearer %s"\n' "${CF_API_TOKEN}" > "${TMP_HEADER_FILE}"
else
    {
        printf 'header = "X-Auth-Email: %s"\n' "${CF_EMAIL}"
        printf 'header = "X-Auth-Key: %s"\n' "${CF_API_KEY}"
    } > "${TMP_HEADER_FILE}"
fi

cf_api() {
    local method="$1"
    local endpoint="$2"
    local body="${3:-}"
    local resp

    if [[ -n "${body}" ]]; then
        resp="$(curl -sS --max-time 30 -K "${TMP_HEADER_FILE}" \
            -X "${method}" \
            -H "Content-Type: application/json" \
            --data "${body}" \
            "https://api.cloudflare.com/client/v4${endpoint}")"
    else
        resp="$(curl -sS --max-time 30 -K "${TMP_HEADER_FILE}" \
            -X "${method}" \
            -H "Content-Type: application/json" \
            "https://api.cloudflare.com/client/v4${endpoint}")"
    fi

    if ! jq -e '.success == true' >/dev/null 2>&1 <<<"${resp}"; then
        local err_msg
        err_msg="$(jq -r '(.errors // []) | map("\(.code): \(.message)") | join("; ")' <<<"${resp}" 2>/dev/null || echo "${resp}")"
        err "Cloudflare API error on ${method} ${endpoint}: ${err_msg}"
    fi
    printf '%s' "${resp}"
}

cf_api_raw() {
    local method="$1"
    local endpoint="$2"
    curl -sS --max-time 30 -K "${TMP_HEADER_FILE}" \
        -X "${method}" \
        -H "Content-Type: application/json" \
        "https://api.cloudflare.com/client/v4${endpoint}"
}

urlencode() {
    jq -rn --arg v "$1" '$v | @uri'
}

# ------------------------------------------------------------------------------
# 3. Verify credentials & resolve Zone / Hostname / Account ID
# ------------------------------------------------------------------------------
log "Verifying Cloudflare credentials..."
if [[ "${AUTH_MODE}" == "token" ]]; then
    verify_resp="$(cf_api_raw GET "/user/tokens/verify")"
    if jq -e '.success == true' >/dev/null 2>&1 <<<"${verify_resp}"; then
        ok "API Token verified."
    else
        # Account-owned tokens may not match /user/tokens/verify; verify via /zones
        cf_api GET "/zones?per_page=1" >/dev/null
        ok "API Token verified via Zones endpoint."
    fi
else
    user_resp="$(cf_api GET "/user")"
    ok "Global API Key verified for: $(jq -r '.result.email' <<<"${user_resp}")"
fi

zones_resp="$(cf_api GET "/zones?per_page=50&status=active")"
zone_count="$(jq '.result | length' <<<"${zones_resp}")"

if [[ -z "${CF_HOSTNAME}" ]]; then
    if [[ "${NON_INTERACTIVE}" == true ]]; then
        err "CF_HOSTNAME is required in non-interactive mode."
    fi
    if (( zone_count > 0 )); then
        echo
        echo "Active domains in your Cloudflare account:"
        jq -r '.result[] | "  - \(.name)"' <<<"${zones_resp}"
    fi
    echo
    read -r -e -p "Enter full domain/subdomain to connect (e.g. panel.example.com): " CF_HOSTNAME
fi

# Normalize hostname: strip ANSI escapes, invalid UTF-8/control bytes, scheme, path, port
CF_HOSTNAME="$(printf '%s' "${CF_HOSTNAME}" \
    | LC_ALL=C sed -E $'s/\x1b\\[[0-9;?]*[ -/]*[@-~]//g' \
    | LC_ALL=C tr '[:upper:]' '[:lower:]' \
    | LC_ALL=C tr -cd 'a-z0-9.:/-' \
    | sed -E 's#^https?://##; s#/.*$##; s#:[0-9]+$##' \
    | LC_ALL=C tr -cd 'a-z0-9.-' \
    | sed -E 's/^\.+//; s/\.+$//; s/\.+/./g')"
[[ -n "${CF_HOSTNAME}" && "${CF_HOSTNAME}" == *.* && "${CF_HOSTNAME}" =~ ^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$ ]] \
    || err "Invalid hostname: ${CF_HOSTNAME}"

# Resolve Zone ID by walking up hostname labels (works even with >50 zones)
ZONE_ID=""
ZONE_NAME=""
ZONE_ACCOUNT_ID=""
candidate="${CF_HOSTNAME}"
while [[ "${candidate}" == *.* ]]; do
    cand_enc="$(urlencode "${candidate}")"
    z_resp="$(cf_api GET "/zones?name=${cand_enc}&status=active")"
    found_id="$(jq -r '.result[0].id // empty' <<<"${z_resp}")"
    if [[ -n "${found_id}" ]]; then
        ZONE_ID="${found_id}"
        ZONE_NAME="$(jq -r '.result[0].name' <<<"${z_resp}")"
        ZONE_ACCOUNT_ID="$(jq -r '.result[0].account.id // empty' <<<"${z_resp}")"
        break
    fi
    candidate="${candidate#*.}"
done

[[ -n "${ZONE_ID}" ]] || err "No active Cloudflare zone found for hostname '${CF_HOSTNAME}'. Make sure the domain is added and active on Cloudflare."
ok "Matched zone: ${ZONE_NAME} (id: ${ZONE_ID})"

# Resolve Account ID
if [[ -z "${CF_ACCOUNT_ID}" && -n "${ZONE_ACCOUNT_ID}" ]]; then
    CF_ACCOUNT_ID="${ZONE_ACCOUNT_ID}"
fi

if [[ -z "${CF_ACCOUNT_ID}" ]]; then
    acc_resp="$(cf_api_raw GET "/accounts?per_page=50")"
    if jq -e '.success == true' >/dev/null 2>&1 <<<"${acc_resp}"; then
        acc_count="$(jq '.result | length' <<<"${acc_resp}")"
        if (( acc_count == 1 )); then
            CF_ACCOUNT_ID="$(jq -r '.result[0].id' <<<"${acc_resp}")"
        elif (( acc_count > 1 )); then
            if [[ "${NON_INTERACTIVE}" == true ]]; then
                err "Multiple Cloudflare accounts found. Set CF_ACCOUNT_ID."
            fi
            echo
            echo "Multiple accounts found:"
            jq -r '.result | to_entries[] | "  \(.key + 1)) \(.value.name) (\(.value.id))"' <<<"${acc_resp}"
            read -r -p "Select account number: " acc_idx
            CF_ACCOUNT_ID="$(jq -r --argjson i "$((acc_idx - 1))" '.result[$i].id // empty' <<<"${acc_resp}")"
        fi
    fi
fi

if [[ -z "${CF_ACCOUNT_ID}" ]]; then
    if [[ "${NON_INTERACTIVE}" == true ]]; then
        err "Could not auto-detect Account ID. Set CF_ACCOUNT_ID."
    fi
    read -r -p "Enter Cloudflare Account ID: " CF_ACCOUNT_ID
fi
[[ -n "${CF_ACCOUNT_ID}" ]] || err "Account ID cannot be empty."
ok "Using Account ID: ${CF_ACCOUNT_ID}"

# Tunnel name
if [[ -z "${TUNNEL_NAME}" ]]; then
    default_tname="xui-$(printf '%s' "${CF_HOSTNAME}" | tr '.' '-' | tr -cd 'a-z0-9_-')"
    if [[ "${NON_INTERACTIVE}" == true ]]; then
        TUNNEL_NAME="${default_tname}"
    else
        read -r -e -p "Tunnel name (default: ${default_tname}): " input_tname
        TUNNEL_NAME="${input_tname:-${default_tname}}"
    fi
fi
TUNNEL_NAME="$(printf '%s' "${TUNNEL_NAME}" | LC_ALL=C tr '[:upper:]' '[:lower:]' | LC_ALL=C tr -cd 'a-z0-9_-')"
[[ -n "${TUNNEL_NAME}" ]] || err "Invalid tunnel name."

# ------------------------------------------------------------------------------
# 4. Create or reuse remotely-managed Cloudflare Tunnel
# ------------------------------------------------------------------------------
tname_enc="$(urlencode "${TUNNEL_NAME}")"
existing_tunnels="$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel?name=${tname_enc}&is_deleted=false")"
TUNNEL_ID="$(jq -r '.result[0].id // empty' <<<"${existing_tunnels}")"
TUNNEL_TOKEN=""

if [[ -n "${TUNNEL_ID}" ]]; then
    ok "Reusing existing tunnel '${TUNNEL_NAME}' (id: ${TUNNEL_ID})"
else
    log "Creating new tunnel '${TUNNEL_NAME}'..."
    create_payload="$(jq -nc --arg name "${TUNNEL_NAME}" '{name: $name, config_src: "cloudflare"}')"
    create_resp="$(cf_api POST "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel" "${create_payload}")"
    TUNNEL_ID="$(jq -r '.result.id' <<<"${create_resp}")"
    TUNNEL_TOKEN="$(jq -r '.result.token // empty' <<<"${create_resp}")"
    ok "Created tunnel '${TUNNEL_NAME}' (id: ${TUNNEL_ID})"
fi

if [[ -z "${TUNNEL_TOKEN}" ]]; then
    token_resp="$(cf_api GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/token")"
    TUNNEL_TOKEN="$(jq -r '.result' <<<"${token_resp}")"
fi
[[ -n "${TUNNEL_TOKEN}" && "${TUNNEL_TOKEN}" != "null" ]] || err "Failed to retrieve tunnel token."

# ------------------------------------------------------------------------------
# 5. Configure Tunnel ingress -> http://127.0.0.1:${LOCAL_PORT}
# ------------------------------------------------------------------------------
SERVICE_URL="http://127.0.0.1:${LOCAL_PORT}"
log "Configuring tunnel ingress: ${CF_HOSTNAME} -> ${SERVICE_URL}"

current_cfg_raw="$(cf_api_raw GET "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations")"
if jq -e '.success == true' >/dev/null 2>&1 <<<"${current_cfg_raw}"; then
    ingress_payload="$(jq -nc \
        --arg host "${CF_HOSTNAME}" \
        --arg svc "${SERVICE_URL}" \
        --argjson cur "${current_cfg_raw}" '
        {
            config: {
                ingress: (
                    (($cur.result.config.ingress // [])
                        | map(select(
                            .hostname != null
                            and .hostname != $host
                            and (.hostname | test("^[a-z0-9]([a-z0-9.-]*[a-z0-9])$"))
                        )))
                    + [{hostname: $host, service: $svc}, {service: "http_status:404"}]
                )
            }
        }')"
else
    ingress_payload="$(jq -nc \
        --arg host "${CF_HOSTNAME}" \
        --arg svc "${SERVICE_URL}" '
        {
            config: {
                ingress: [
                    {hostname: $host, service: $svc},
                    {service: "http_status:404"}
                ]
            }
        }')"
fi

cf_api PUT "/accounts/${CF_ACCOUNT_ID}/cfd_tunnel/${TUNNEL_ID}/configurations" "${ingress_payload}" >/dev/null
ok "Tunnel ingress configured."

# ------------------------------------------------------------------------------
# 6. Create / update proxied DNS CNAME record
# ------------------------------------------------------------------------------
TARGET_CNAME="${TUNNEL_ID}.cfargotunnel.com"
host_enc="$(urlencode "${CF_HOSTNAME}")"
dns_resp="$(cf_api GET "/zones/${ZONE_ID}/dns_records?name=${host_enc}")"
existing_cname_id="$(jq -r '.result[] | select(.type == "CNAME") | .id' <<<"${dns_resp}" | head -n1)"
existing_a_id="$(jq -r '.result[] | select(.type == "A" or .type == "AAAA") | .id' <<<"${dns_resp}" | head -n1)"

dns_payload="$(jq -nc \
    --arg name "${CF_HOSTNAME}" \
    --arg content "${TARGET_CNAME}" \
    '{type: "CNAME", name: $name, content: $content, ttl: 1, proxied: true}')"

if [[ -n "${existing_cname_id}" ]]; then
    log "Updating existing CNAME record for ${CF_HOSTNAME} -> ${TARGET_CNAME}"
    cf_api PUT "/zones/${ZONE_ID}/dns_records/${existing_cname_id}" "${dns_payload}" >/dev/null
    ok "DNS CNAME updated."
elif [[ -n "${existing_a_id}" ]]; then
    should_replace="${CF_REPLACE_DNS}"
    if [[ "${should_replace}" != "true" && "${NON_INTERACTIVE}" == false ]]; then
        read -r -p "An existing A/AAAA record exists for ${CF_HOSTNAME}. Replace with Tunnel CNAME? [y/N]: " ans
        [[ "${ans}" =~ ^[Yy]$ ]] && should_replace="true"
    fi
    if [[ "${should_replace}" == "true" ]]; then
        jq -r '.result[] | select(.type == "A" or .type == "AAAA") | .id' <<<"${dns_resp}" | while read -r rec_id; do
            [[ -n "${rec_id}" ]] && cf_api DELETE "/zones/${ZONE_ID}/dns_records/${rec_id}" >/dev/null
        done
        cf_api POST "/zones/${ZONE_ID}/dns_records" "${dns_payload}" >/dev/null
        ok "Replaced A/AAAA record(s) with Tunnel CNAME."
    else
        warn "Skipped DNS update because A/AAAA record exists. Delete it manually or re-run with CF_REPLACE_DNS=true."
    fi
else
    log "Creating CNAME record: ${CF_HOSTNAME} -> ${TARGET_CNAME}"
    cf_api POST "/zones/${ZONE_ID}/dns_records" "${dns_payload}" >/dev/null
    ok "DNS CNAME created (proxied)."
fi

# ------------------------------------------------------------------------------
# 7. Check if local port is listening (warning only)
# ------------------------------------------------------------------------------
if curl -sS --max-time 2 -o /dev/null "http://127.0.0.1:${LOCAL_PORT}" 2>/dev/null; then
    ok "Local service is responding on 127.0.0.1:${LOCAL_PORT}"
else
    warn "Nothing responded yet on 127.0.0.1:${LOCAL_PORT}. Make sure nginx/3x-ui is running on port ${LOCAL_PORT}."
fi

# ------------------------------------------------------------------------------
# 8. Save token securely and start cloudflared
# ------------------------------------------------------------------------------
mkdir -p "${CONFIG_DIR}"
chmod 700 "${CONFIG_DIR}"
umask 077
printf '%s' "${TUNNEL_TOKEN}" > "${TOKEN_FILE}"
chmod 600 "${TOKEN_FILE}"

cat > "${META_FILE}" <<EOF
TUNNEL_NAME=${TUNNEL_NAME}
TUNNEL_ID=${TUNNEL_ID}
CF_HOSTNAME=${CF_HOSTNAME}
LOCAL_PORT=${LOCAL_PORT}
CF_PROTOCOL=${CF_PROTOCOL}
EOF
chmod 600 "${META_FILE}"
umask 022

# Note: API Token / API Key is intentionally NOT saved to disk.
CF_BIN="$(command -v cloudflared)"
RUN_ARGS="tunnel --no-autoupdate"
if [[ "${CF_PROTOCOL}" != "auto" ]]; then
    RUN_ARGS="${RUN_ARGS} --protocol ${CF_PROTOCOL}"
fi
RUN_ARGS="${RUN_ARGS} run --token-file ${TOKEN_FILE}"

start_background() {
    if [[ -f "${PID_FILE}" ]]; then
        old_pid="$(cat "${PID_FILE}" 2>/dev/null || true)"
        if [[ -n "${old_pid}" ]] && kill -0 "${old_pid}" 2>/dev/null; then
            log "Stopping previous cloudflared process (PID ${old_pid})..."
            kill "${old_pid}" 2>/dev/null || true
            sleep 1
        fi
    fi

    log "Starting cloudflared in background..."
    # shellcheck disable=SC2086
    nohup "${CF_BIN}" ${RUN_ARGS} >> "${LOG_FILE}" 2>&1 < /dev/null &
    new_pid=$!
    echo "${new_pid}" > "${PID_FILE}"
    sleep 2
    if kill -0 "${new_pid}" 2>/dev/null; then
        ok "cloudflared is running in background (PID ${new_pid}). Logs: ${LOG_FILE}"
    else
        tail -n 30 "${LOG_FILE}" >&2 || true
        err "cloudflared failed to start. Check ${LOG_FILE}."
    fi
}

if [[ "${NO_SERVICE}" == false ]] && command -v systemctl >/dev/null 2>&1 && [[ -d /run/systemd/system ]]; then
    log "Installing systemd service: ${SERVICE_NAME}.service"
    cat > "/etc/systemd/system/${SERVICE_NAME}.service" <<EOF
[Unit]
Description=Cloudflare Tunnel (${TUNNEL_NAME} -> 127.0.0.1:${LOCAL_PORT})
After=network-online.target
Wants=network-online.target

[Service]
Type=simple
ExecStart=${CF_BIN} ${RUN_ARGS}
Restart=always
RestartSec=5
StandardOutput=journal
StandardError=journal

[Install]
WantedBy=multi-user.target
EOF
    systemctl daemon-reload
    systemctl enable "${SERVICE_NAME}.service" >/dev/null
    systemctl restart "${SERVICE_NAME}.service"
    sleep 2
    if systemctl is-active --quiet "${SERVICE_NAME}.service"; then
        ok "Service ${SERVICE_NAME} is active and enabled on boot."
    else
        systemctl status "${SERVICE_NAME}.service" --no-pager >&2 || true
        err "Service ${SERVICE_NAME} failed to start."
    fi
elif [[ "${NO_SERVICE}" == false ]] && command -v rc-service >/dev/null 2>&1 && [[ -e /run/openrc/softlevel ]]; then
    log "Installing OpenRC service: ${SERVICE_NAME}"
    cat > "/etc/init.d/${SERVICE_NAME}" <<EOF
#!/sbin/openrc-run
name="${SERVICE_NAME}"
description="Cloudflare Tunnel (${TUNNEL_NAME})"
command="${CF_BIN}"
command_args="${RUN_ARGS}"
command_background=true
pidfile="${PID_FILE}"
output_log="${LOG_FILE}"
error_log="${LOG_FILE}"

depend() {
    need net
}
EOF
    chmod +x "/etc/init.d/${SERVICE_NAME}"
    rc-update add "${SERVICE_NAME}" default >/dev/null 2>&1 || true
    rc-service "${SERVICE_NAME}" restart
    ok "OpenRC service ${SERVICE_NAME} started."
else
    start_background
fi

echo
echo "============================================================"
echo "  Cloudflare Tunnel Connected!"
echo "============================================================"
echo "  Domain       : https://${CF_HOSTNAME}"
echo "  Local target : http://127.0.0.1:${LOCAL_PORT}"
echo "  Tunnel name  : ${TUNNEL_NAME}"
echo "  Tunnel ID    : ${TUNNEL_ID}"
echo "  Protocol     : ${CF_PROTOCOL}"
echo "  Token file   : ${TOKEN_FILE} (API credentials NOT stored)"
echo "------------------------------------------------------------"
echo "  3x-ui Panel  : https://${CF_HOSTNAME}/managepanel/"
echo "  Sub link     : https://${CF_HOSTNAME}/sub/"
echo "  VLESS/WS     : https://${CF_HOSTNAME}/  (and /in1 .. /in9)"
echo "============================================================"
