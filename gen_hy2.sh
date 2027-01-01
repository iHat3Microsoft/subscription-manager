#!/usr/bin/env bash
# gen_hy2.sh — installs official Hysteria 2 (if missing), configures it (no port hopping,
# no salamanders, auth: userpass), and issues client keys using `hysteria share -c client.yaml`.
#
# Usage:
#   ./gen_hy2.sh [options] <ssh-target> <user... | prefix:count>
#
# Outputs:
#   ./out_keys/<ssh-target>/<user>.txt
#   ./out_keys/<ssh-target>/<user>.info
set -euo pipefail

SCRIPT_NAME=$(basename "$0")

OUT_DIR="./out_keys"
OUT_NAME=""
OUT_SUFFIX=""
IDENTITY=""
SSH_PORT=""
USE_SSHPASS=0

HY2_PORT=443
DOMAIN=""
EMAIL=""
SNI=""
INSECURE=""
TLS_CERT=""
TLS_KEY=""
MASQUERADE_URL="https://news.ycombinator.com/"
ENDPOINT_OVERRIDE=""
ENDPOINT_HOST_OVERRIDE=""

FORCE=0
SKIP_EXISTING=0
DRY_RUN=0
ALLOW_PASSWORD_OVERWRITE=0

usage() {
    cat <<EOF
Usage:
  $SCRIPT_NAME [options] <ssh-target> <user... | prefix:count>

Examples:
  $SCRIPT_NAME vds user1
  $SCRIPT_NAME vds user1 user2 user3
  $SCRIPT_NAME vds user:10
  $SCRIPT_NAME --domain myhost.com --email me@myhost.com vds user:5
  $SCRIPT_NAME --hy2-port 8443 --insecure vds user1

Options:
  -i, --identity PATH         SSH private key
  -p, --port PORT             SSH port
  --password                  Use sshpass with SSHPASS env var
  --out-dir DIR               Local output dir, default: ./out_keys
  --out-name NAME             Subfolder name inside --out-dir (default: ssh-target)
  --out-suffix SUFFIX         Filename suffix before .txt (e.g. _hy2 -> user_hy2.txt)
  --hy2-port PORT             Hysteria listen UDP port, default: 443
  --domain DOMAIN             Domain name for TLS/ACME
  --email EMAIL               Email address for ACME (Let's Encrypt)
  --tls-cert PATH             Use existing TLS fullchain PEM on remote (skip ACME)
  --tls-key PATH              Use existing TLS private key PEM on remote (skip ACME)
  --masquerade-url URL        Masquerade proxy URL, default: https://news.ycombinator.com/
  --sni SNI                   SNI override in client links
  --insecure                  Force insecure=1 (skip cert verify)
  --endpoint HOST:PORT        Override final client endpoint
  --endpoint-host HOST        Override endpoint host, port from --hy2-port
  --skip-existing             Skip users whose local output already exists
  --force                     Overwrite existing credentials/output files
  --allow-password-overwrite  Allow overwriting auth.type password/command config
  --dry-run                   Preview what would be done without making changes
  -h, --help                  Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        -i|--identity)
            IDENTITY="${2:?missing identity path}"; shift 2 ;;
        -p|--port)
            SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
        --password)
            USE_SSHPASS=1; shift ;;
        --out-dir)
            OUT_DIR="${2:?missing out dir}"; shift 2 ;;
        --out-name)
            OUT_NAME="${2:?missing out name}"; shift 2 ;;
        --out-suffix)
            OUT_SUFFIX="${2:?missing out suffix}"; shift 2 ;;
        --hy2-port)
            HY2_PORT="${2:?missing hy2 port}"; shift 2 ;;
        --domain)
            DOMAIN="${2:?missing domain}"; shift 2 ;;
        --email)
            EMAIL="${2:?missing email}"; shift 2 ;;
        --tls-cert)
            TLS_CERT="${2:?missing tls cert path}"; shift 2 ;;
        --tls-key)
            TLS_KEY="${2:?missing tls key path}"; shift 2 ;;
        --masquerade-url)
            MASQUERADE_URL="${2:?missing masquerade url}"; shift 2 ;;
        --sni)
            SNI="${2:?missing sni}"; shift 2 ;;
        --insecure)
            INSECURE=1; shift ;;
        --endpoint)
            ENDPOINT_OVERRIDE="${2:?missing endpoint}"; shift 2 ;;
        --endpoint-host)
            ENDPOINT_HOST_OVERRIDE="${2:?missing endpoint host}"; shift 2 ;;
        --skip-existing)
            SKIP_EXISTING=1; shift ;;
        --force)
            FORCE=1; shift ;;
        --allow-password-overwrite)
            ALLOW_PASSWORD_OVERWRITE=1; shift ;;
        --dry-run)
            DRY_RUN=1; shift ;;
        -h|--help)
            usage; exit 0 ;;
        --)
            shift; break ;;
        -*)
            echo "[!] Unknown option: $1" >&2
            usage >&2
            exit 1 ;;
        *)
            break ;;
    esac
done

TARGET="${1:-}"
if [[ -z "$TARGET" ]]; then
    usage
    exit 1
fi
shift

if [[ $# -lt 1 ]]; then
    echo "[!] Need at least one username or prefix:count" >&2
    usage >&2
    exit 1
fi

USERS=()
while [[ $# -gt 0 ]]; do
    ARG="$1"
    shift
    if [[ "$ARG" =~ ^([A-Za-z0-9._-]+):([0-9]+)$ ]]; then
        PREFIX="${BASH_REMATCH[1]}"
        COUNT="${BASH_REMATCH[2]}"
        if [[ "$COUNT" -lt 1 ]]; then
            echo "[!] Bad count: $ARG" >&2
            exit 1
        fi
        for i in $(seq 1 "$COUNT"); do
            USERS+=("${PREFIX}${i}")
        done
    else
        USERS+=("$ARG")
    fi
done

declare -A SEEN=()
for u in "${USERS[@]}"; do
    if [[ ! "$u" =~ ^[A-Za-z0-9._-]+$ ]]; then
        echo "[!] Bad username '$u'. Use only letters, digits, dot, underscore, dash." >&2
        exit 1
    fi
    if [[ -n "${SEEN[$u]:-}" ]]; then
        echo "[!] Duplicate username in arguments: $u" >&2
        exit 1
    fi
    SEEN[$u]=1
done

if [[ "$USE_SSHPASS" -eq 1 ]]; then
    if ! command -v sshpass >/dev/null 2>&1; then
        echo "[!] sshpass not found locally" >&2
        exit 1
    fi
    if [[ -z "${SSHPASS:-}" ]]; then
        echo "[!] Set SSHPASS env var" >&2
        exit 1
    fi
    SSH_BIN=(sshpass -e ssh)
    SCP_BIN=(sshpass -e scp)
else
    SSH_BIN=(ssh)
    SCP_BIN=(scp)
fi

TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

COMMON_OPTS=(
    -o ControlMaster=auto
    -o ControlPersist=5m
    -o ControlPath="$TMPDIR/ssh_mux_%C"
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=20
    -o ConnectionAttempts=5
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=6
    -o TCPKeepAlive=yes
)

SSH_OPTS=("${COMMON_OPTS[@]}")
SCP_OPTS=("${COMMON_OPTS[@]}")

if [[ "$USE_SSHPASS" -eq 1 ]]; then
    SSH_OPTS+=(-o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive)
    SCP_OPTS+=(-o PubkeyAuthentication=no -o PreferredAuthentications=password,keyboard-interactive)
fi

if [[ -n "$SSH_PORT" ]]; then
    SSH_OPTS+=(-p "$SSH_PORT")
    SCP_OPTS+=(-P "$SSH_PORT")
fi

if [[ -n "$IDENTITY" ]]; then
    SSH_OPTS+=(-i "$IDENTITY")
    SCP_OPTS+=(-i "$IDENTITY")
fi

ssh_remote() {
    local attempt=1 rc=0 can_retry=1
    [[ -p /dev/stdin || -f /dev/stdin ]] && can_retry=0
    while true; do
        if "${SSH_BIN[@]}" "${SSH_OPTS[@]}" "$TARGET" "$@"; then
            rc=0
        else
            rc=$?
        fi
        if [[ "$rc" -ne 255 || "$can_retry" -eq 0 || "$attempt" -ge 4 ]]; then
            return "$rc"
        fi
        echo "[warn] SSH connection dropped (attempt ${attempt}/4); retrying in 3s..." >&2
        rm -f "$TMPDIR"/ssh_mux_* 2>/dev/null || true
        sleep 3
        attempt=$((attempt + 1))
    done
}

# sudo support: ask password once, pipe to sudo -S for all privileged commands
SUDO_PASS=""
SUDO_NOPASSWD=0
REMOTE_IS_ROOT=0

sudo_init() {
    if [[ "$(ssh_remote "id -u" 2>/dev/null | tr -d '\r\n')" == "0" ]]; then
        REMOTE_IS_ROOT=1
        SUDO_NOPASSWD=1
        echo "[*] remote user is root on $TARGET"
        return 0
    fi
    if ssh_remote "sudo -n true" 2>/dev/null; then
        SUDO_NOPASSWD=1
        echo "[*] sudo: NOPASSWD available on $TARGET"
        return 0
    fi
    if [[ -t 0 ]]; then
        read -rsp "[sudo] password for remote $TARGET: " SUDO_PASS
        echo
    elif [[ -e /dev/tty ]]; then
        read -rsp "[sudo] password for remote $TARGET: " SUDO_PASS </dev/tty
        echo >/dev/tty
    else
        echo "[!] sudo requires a password but no TTY available." >&2
        echo "    Configure NOPASSWD sudoers on $TARGET or run interactively." >&2
        exit 1
    fi
    if ! printf '%s\n' "$SUDO_PASS" | ssh_remote "sudo -S true" 2>/dev/null; then
        echo "[!] sudo authentication failed on $TARGET" >&2
        exit 1
    fi
    echo "[*] sudo: authenticated on $TARGET"
}

# Run a shell snippet with sudo. The snippet should NOT include 'sudo' itself.
ssh_sudo() {
    local cmd="export PATH=\"/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin:\$PATH\"; $*"
    if [[ "$REMOTE_IS_ROOT" -eq 1 ]]; then
        ssh_remote "bash -c $(printf '%q' "$cmd")"
    elif [[ "$SUDO_NOPASSWD" -eq 1 ]]; then
        ssh_remote "sudo bash -c $(printf '%q' "$cmd")"
    else
        printf '%s\n' "$SUDO_PASS" | ssh_remote "sudo -S -p '' bash -c $(printf '%q' "$cmd")"
    fi
}

scp_to_remote() {
    local src="$1"
    local dst="$2"
    "${SCP_BIN[@]}" "${SCP_OPTS[@]}" "$src" "$TARGET:$dst"
}

sq() {
    printf "'"
    printf "%s" "$1" | sed "s/'/'\\\\''/g"
    printf "'"
}

hy2_detect_auth_type() {
    python3 -c '
import re
import sys

def strip_scalar(val):
    val = val.strip()
    if not val:
        return ""
    sq_ch = "\x27"
    if val[0] in ("\"", sq_ch):
        q = val[0]
        out = []
        i = 1
        while i < len(val):
            ch = val[i]
            if q == "\"" and ch == "\\" and i + 1 < len(val):
                out.append(val[i + 1])
                i += 2
            elif q == sq_ch and ch == sq_ch and i + 1 < len(val) and val[i + 1] == sq_ch:
                out.append(sq_ch)
                i += 2
            elif ch == q:
                return "".join(out)
            else:
                out.append(ch)
                i += 1
        return "".join(out)
    m = re.match(r"^(.*?)(?:\s+#.*)?$", val)
    return m.group(1).strip() if m else val

in_auth = False
child_indent = None
for line in sys.stdin:
    if not line.strip() or line.lstrip().startswith("#"):
        continue
    indent = len(line) - len(line.lstrip(" "))
    if indent == 0:
        if in_auth:
            break
        if re.match(r"^auth\s*:", line):
            in_auth = True
        continue
    if in_auth:
        if child_indent is None:
            child_indent = indent
        if indent == child_indent:
            m = re.match(r"^\s*type\s*:(.*)$", line)
            if m:
                print(strip_scalar(m.group(1)).lower() or "unknown")
                sys.exit(0)
print("none")
'
}

echo "[*] Target: $TARGET"
echo "[*] Users: ${USERS[*]}"

# Warm up the SSH multiplexer before any work
ssh_remote "true"

# If using an external TLS cert without explicit --domain, extract the domain straight from the cert
# so we NEVER accidentally write a raw IP into endpoint/SNI against a domain certificate.
if [[ -n "$TLS_CERT" && -z "$DOMAIN" ]]; then
    sudo_init
    CERT_DOMAIN="$(ssh_sudo "openssl x509 -in $(sq "$TLS_CERT") -noout -ext subjectAltName 2>/dev/null | grep -oE 'DNS:[^,[:space:]]+' | head -n1 | sed 's/^DNS://'; true" | tr -d '\r\n')"
    if [[ -z "$CERT_DOMAIN" ]]; then
        CERT_DOMAIN="$(ssh_sudo "openssl x509 -in $(sq "$TLS_CERT") -noout -subject 2>/dev/null | sed -n 's/.*CN *= *\\([^,/ ]*\\).*/\\1/p' | head -n1" | tr -d '\r\n')"
    fi
    if [[ -n "$CERT_DOMAIN" && ! "$CERT_DOMAIN" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        DOMAIN="$CERT_DOMAIN"
        echo "[*] Auto-detected domain from $TLS_CERT: $DOMAIN"
    fi
fi

# Resolve endpoint host
ENDPOINT_HOST="$ENDPOINT_HOST_OVERRIDE"
if [[ -z "$ENDPOINT_HOST" && -n "$DOMAIN" ]]; then
    ENDPOINT_HOST="$DOMAIN"
fi

if [[ -z "$ENDPOINT_HOST" ]]; then
    ENDPOINT_HOST="$(
        ssh -G "$TARGET" 2>/dev/null \
        | awk '/^hostname / {print $2; exit}' \
        | tr -d '\r\n'
    )"
fi

if [[ -z "$ENDPOINT_HOST" || "$ENDPOINT_HOST" == "$TARGET" ]]; then
    ENDPOINT_HOST="$(
        ssh_remote "curl -fsS4 --max-time 3 https://api.ipify.org 2>/dev/null || wget -qO- -T 3 https://api.ipify.org 2>/dev/null || true" \
        | tr -d '\r\n'
    )"
fi

if [[ -z "$ENDPOINT_HOST" ]]; then
    ENDPOINT_HOST="$(
        ssh_remote "ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if(\$i==\"src\") print \$(i+1)}' | head -n1 || true" \
        | tr -d '\r\n'
    )"
fi

if [[ -z "$ENDPOINT_HOST" ]]; then
    echo "[!] Could not determine endpoint host. Use --endpoint-host or --domain." >&2
    exit 1
fi

if [[ -n "$ENDPOINT_OVERRIDE" ]]; then
    FINAL_ENDPOINT="$ENDPOINT_OVERRIDE"
else
    FINAL_ENDPOINT="${ENDPOINT_HOST}:${HY2_PORT}"
fi

# Determine SNI & TLS mode
FINAL_SNI="$SNI"
if [[ -z "$FINAL_SNI" ]]; then
    FINAL_SNI="$ENDPOINT_HOST"
fi

# If domain is not provided and --insecure not explicitly passed,
# check if endpoint is an IP address; if so, default to self-signed with insecure
IS_IP=0
if [[ "$ENDPOINT_HOST" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    IS_IP=1
fi

if [[ -n "$TLS_CERT" || -n "$TLS_KEY" ]]; then
    if [[ -z "$TLS_CERT" || -z "$TLS_KEY" ]]; then
        echo "[!] Both --tls-cert and --tls-key must be specified together." >&2
        exit 1
    fi
    if [[ "$FINAL_SNI" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        echo "[!] Refusing to use raw IP '$FINAL_SNI' as SNI with external TLS cert ($TLS_CERT). Pass --domain." >&2
        exit 1
    fi
    USE_EXTERNAL_TLS=1
    USE_SELF_SIGNED=0
    FINAL_INSECURE="$([[ "$INSECURE" == "1" ]] && echo 1 || echo 0)"
elif [[ -z "$DOMAIN" && "$IS_IP" -eq 1 ]]; then
    USE_EXTERNAL_TLS=0
    USE_SELF_SIGNED=1
    FINAL_INSECURE=1
elif [[ "$INSECURE" == "1" ]]; then
    USE_EXTERNAL_TLS=0
    USE_SELF_SIGNED=1
    FINAL_INSECURE=1
else
    USE_EXTERNAL_TLS=0
    USE_SELF_SIGNED=0
    FINAL_INSECURE=0
fi

OUT_SUBDIR="${OUT_NAME:-$TARGET}"

echo "[*] Endpoint: $FINAL_ENDPOINT"
if [[ "$USE_EXTERNAL_TLS" -eq 1 ]]; then
    echo "[*] TLS mode: External cert ($TLS_CERT)"
elif [[ "$USE_SELF_SIGNED" -eq 1 ]]; then
    echo "[*] TLS mode: Self-signed (insecure)"
else
    echo "[*] TLS mode: ACME / domain ($DOMAIN)"
fi

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Target host: $TARGET"
    echo "[DRY-RUN] Would verify/install Hysteria 2 on remote"
    echo "[DRY-RUN] Would update /etc/hysteria/config.yaml for users: ${USERS[*]}"
    echo "[DRY-RUN] Would run 'hysteria share -c client.yaml' for each user"
    exit 0
fi

# Authenticate sudo upfront if not already initialized during cert auto-detect
if [[ "$REMOTE_IS_ROOT" -eq 0 && "$SUDO_NOPASSWD" -eq 0 && -z "$SUDO_PASS" ]]; then
    sudo_init
fi

# Overwrite safety guard: never wipe password/command auth without --allow-password-overwrite
EXISTING_CONFIG_TMP="$TMPDIR/remote_existing_config.yaml"
if ssh_sudo "test -f /etc/hysteria/config.yaml"; then
    ssh_sudo "cat /etc/hysteria/config.yaml" > "$EXISTING_CONFIG_TMP"
    EXISTING_AUTH_TYPE="$(hy2_detect_auth_type < "$EXISTING_CONFIG_TMP" | tr -d '\r\n')"
    if [[ "$EXISTING_AUTH_TYPE" == "password" || "$EXISTING_AUTH_TYPE" == "command" ]]; then
        if [[ "$ALLOW_PASSWORD_OVERWRITE" -ne 1 ]]; then
            echo "[!] Refusing to overwrite /etc/hysteria/config.yaml on $TARGET: existing auth.type is '$EXISTING_AUTH_TYPE'." >&2
            echo "    Overwriting this config would break existing clients or interrupt an active zero-downtime migration." >&2
            echo "    Run ./migrate_hy2_auth.sh phase1 $TARGET to migrate safely," >&2
            echo "    or pass --allow-password-overwrite intentionally to replace it." >&2
            exit 1
        fi
        echo "[!] Warning: --allow-password-overwrite set; replacing existing auth.type='$EXISTING_AUTH_TYPE' config."
    fi
fi

# Step 1: Check if hysteria is installed on remote
echo "[*] Checking Hysteria 2 installation on remote..."
HY2_INSTALLED="$(
    ssh_remote "command -v hysteria >/dev/null 2>&1 && echo 'yes' || (test -x /usr/local/bin/hysteria && echo 'yes' || echo 'no')" \
    | tr -d '\r\n'
)"

if [[ "$HY2_INSTALLED" != "yes" ]]; then
    echo "[*] Hysteria 2 is not installed on $TARGET. Installing official version via get.hy2.sh..."
    ssh_sudo "curl -fsSL https://get.hy2.sh/ | bash"
    echo "[+] Hysteria 2 installed successfully"
else
    echo "[*] Hysteria 2 is already installed"
fi

# Step 2: Ensure directories and certificates
echo "[*] Configuring Hysteria 2 environment on remote..."
ssh_sudo "mkdir -p /etc/hysteria && chmod 750 /etc/hysteria"

if [[ "$USE_SELF_SIGNED" -eq 1 ]]; then
    echo "[*] Ensuring self-signed certificate in /etc/hysteria..."
    ssh_sudo "if [ ! -f /etc/hysteria/server.crt ] || [ ! -f /etc/hysteria/server.key ]; then
        openssl req -x509 -nodes -newkey ec -pkeyopt ec_paramgen_curve:prime256v1 \
            -keyout /etc/hysteria/server.key -out /etc/hysteria/server.crt \
            -days 3650 -subj '/CN=$FINAL_SNI'
        chmod 640 /etc/hysteria/server.key /etc/hysteria/server.crt
    fi"
fi

# Step 3: Read existing userpass from downloaded /etc/hysteria/config.yaml (parsed locally — avoids shell quoting traps)
EXISTING_USERS_FILE="$TMPDIR/existing_users.tsv"
if [[ -s "$EXISTING_CONFIG_TMP" ]]; then
    python3 - "$EXISTING_CONFIG_TMP" <<'PY' > "$EXISTING_USERS_FILE"
import re, sys

in_userpass = False
with open(sys.argv[1], "r", encoding="utf-8", errors="ignore") as f:
    for line in f:
        if re.match(r"^\s*userpass:\s*$", line):
            in_userpass = True
            continue
        if in_userpass:
            m = re.match(r"""^\s{4,}([A-Za-z0-9._-]+)\s*:\s*["']?([^"'\s]+)["']?""", line)
            if m:
                print(f"{m.group(1)}\t{m.group(2)}")
            elif re.match(r"^\S", line) or (re.match(r"^\s{1,2}\S", line) and not line.strip().startswith("#")):
                in_userpass = False
PY
fi

declare -A USER_PASSWORDS=()
if [[ -f "$EXISTING_USERS_FILE" ]]; then
    while IFS=$'\t' read -r u p; do
        [[ -z "$u" || -z "$p" ]] && continue
        USER_PASSWORDS["$u"]="$p"
    done < "$EXISTING_USERS_FILE"
fi

echo "[*] Found ${#USER_PASSWORDS[@]} existing user(s) in server config"

# Step 4: Generate passwords for target users (keep existing unless --force)
GEN_TS="$(date '+%F %T')"
mkdir -p "$OUT_DIR/$OUT_SUBDIR"
chmod 700 "$OUT_DIR" "$OUT_DIR/$OUT_SUBDIR" 2>/dev/null || true

for u in "${USERS[@]}"; do
    if [[ "$FORCE" -eq 0 && -n "${USER_PASSWORDS[$u]:-}" ]]; then
        echo "    $u -> using existing password"
    else
        # Generate clean alphanumeric password
        NEW_PASS="$(LC_ALL=C tr -dc 'A-Za-z0-9' < /dev/urandom | head -c 24 || true)"
        USER_PASSWORDS["$u"]="$NEW_PASS"
        echo "    $u -> generated new credentials"
    fi
done

# Step 5: Build updated /etc/hysteria/config.yaml
LOCAL_SERVER_CONF="$TMPDIR/config.yaml"
{
    echo "# Hysteria 2 server configuration (managed by subscription-manager)"
    echo "listen: :${HY2_PORT}"
    echo ""
    if [[ "$USE_EXTERNAL_TLS" -eq 1 ]]; then
        echo "tls:"
        echo "  cert: ${TLS_CERT}"
        echo "  key: ${TLS_KEY}"
    elif [[ "$USE_SELF_SIGNED" -eq 1 ]]; then
        echo "tls:"
        echo "  cert: /etc/hysteria/server.crt"
        echo "  key: /etc/hysteria/server.key"
        echo "  sniGuard: disable"
    else
        echo "acme:"
        echo "  domains:"
        echo "    - ${DOMAIN}"
        if [[ -n "$EMAIL" ]]; then
            echo "  email: ${EMAIL}"
        fi
    fi
    echo ""
    echo "auth:"
    echo "  type: userpass"
    echo "  userpass:"
    for u in "${!USER_PASSWORDS[@]}"; do
        echo "    ${u}: \"${USER_PASSWORDS[$u]}\""
    done
    echo ""
    echo "acl:"
    echo "  inline:"
    echo "    - reject(127.0.0.0/8)"
    echo "    - reject(::1/128)"
    echo "    - reject(10.0.0.0/8)"
    echo "    - reject(172.16.0.0/12)"
    echo "    - reject(192.168.0.0/16)"
    echo "    - reject(169.254.0.0/16)"
    echo "    - reject(fc00::/7)"
    echo "    - reject(fe80::/10)"
    echo ""
    echo "masquerade:"
    echo "  type: proxy"
    echo "  proxy:"
    echo "    url: ${MASQUERADE_URL}"
    if [[ "$MASQUERADE_URL" =~ ^https?://(127\.0\.0\.1|localhost|\[::1\])(:|/|$) ]]; then
        echo "    rewriteHost: false"
    else
        echo "    rewriteHost: true"
    fi
} > "$LOCAL_SERVER_CONF"

# Upload and apply config on server without creating a world-readable /tmp file (with retry on flaky network)
for _hy2_try in 1 2 3 4; do
    if ssh_sudo "umask 077; cat > /etc/hysteria/config.yaml" < "$LOCAL_SERVER_CONF"; then
        break
    elif [[ "$_hy2_try" -lt 4 ]]; then
        echo "[warn] Hysteria config upload dropped (attempt ${_hy2_try}/4); retrying in 3s..." >&2
        rm -f "$TMPDIR"/ssh_mux_* 2>/dev/null || true
        sleep 3
    else
        echo "[!] Failed to upload /etc/hysteria/config.yaml after 4 attempts." >&2
        exit 1
    fi
done
ssh_sudo "chown -R hysteria:hysteria /etc/hysteria 2>/dev/null || true; chmod 640 /etc/hysteria/config.yaml"

# Restart hysteria service
echo "[*] Restarting hysteria-server.service..."
ssh_sudo "systemctl daemon-reload && systemctl enable hysteria-server.service && systemctl restart hysteria-server.service"

# Verify service is running
SERVICE_ACTIVE="$(ssh_remote "systemctl is-active hysteria-server.service 2>/dev/null || systemctl is-active hysteria.service 2>/dev/null || echo 'failed'" | tr -d '\r\n')"
if [[ "$SERVICE_ACTIVE" != "active" ]]; then
    echo "[!] Warning: Hysteria service status is '$SERVICE_ACTIVE'" >&2
    echo "    Logs:" >&2
    ssh_remote "journalctl -u hysteria-server -n 20 --no-pager 2>/dev/null || true" >&2
fi

# Step 6: Generate keys for target users using `hysteria share` or canonical URI fallback
echo
echo "[*] Generating client credentials..."

for u in "${USERS[@]}"; do
    PASS="${USER_PASSWORDS[$u]}"
    OUT_FILE="$OUT_DIR/$OUT_SUBDIR/${u}${OUT_SUFFIX}.txt"
    INFO_FILE="$OUT_DIR/$OUT_SUBDIR/${u}${OUT_SUFFIX}.info"

    if [[ -e "$OUT_FILE" && "$FORCE" -eq 0 && "$SKIP_EXISTING" -eq 1 ]] && grep -Fq ":${PASS}@" "$OUT_FILE" 2>/dev/null; then
        echo "    Skipping existing local output for $u"
        continue
    fi

    # Build temporary client.yaml on remote with 0600 permissions from creation
    REMOTE_CLIENT_TMP="/tmp/hy2_client_${u}_$$.yaml"
    ssh_remote "umask 077; cat > $(sq "$REMOTE_CLIENT_TMP") <<'EOF'
server: ${FINAL_ENDPOINT}
auth: ${u}:${PASS}
tls:
  sni: ${FINAL_SNI}
  insecure: $([[ "$FINAL_INSECURE" -eq 1 ]] && echo 'true' || echo 'false')
EOF"

    # Try `hysteria share -c ...`
    SHARE_URI="$(ssh_sudo "hysteria share -c $(sq "$REMOTE_CLIENT_TMP") 2>/dev/null || /usr/local/bin/hysteria share -c $(sq "$REMOTE_CLIENT_TMP") 2>/dev/null || true" \
        | grep -oE '(hysteria2|hy2)://[^[:space:]]+' \
        | head -n1 || true)"

    # Clean up remote temporary client.yaml
    ssh_remote "rm -f $(sq "$REMOTE_CLIENT_TMP")"

    # If hysteria share produced a URI, use it. Otherwise, format the standard canonical URI:
    if [[ -z "$SHARE_URI" ]]; then
        INSECURE_PARAM=""
        if [[ "$FINAL_INSECURE" -eq 1 ]]; then
            INSECURE_PARAM="&insecure=1"
        fi
        SHARE_URI="hysteria2://${u}:${PASS}@${ENDPOINT_HOST}:${HY2_PORT}/?sni=${FINAL_SNI}${INSECURE_PARAM}#${OUT_SUBDIR}"
    fi

    {
        printf '# Hysteria 2 connection link for %s\n' "$u"
        printf '%s\n' "$SHARE_URI"
    } > "$OUT_FILE"
    chmod 600 "$OUT_FILE"

    {
        echo "username=$u"
        echo "server=$FINAL_ENDPOINT"
        echo "auth=${u}:${PASS}"
        echo "sni=$FINAL_SNI"
        echo "insecure=$FINAL_INSECURE"
        echo "uri=$SHARE_URI"
        echo "created_at=$GEN_TS"
    } > "$INFO_FILE"
    chmod 600 "$INFO_FILE"

    echo "    [OK] $u -> $OUT_FILE"
done

echo
echo "[+] Done. Configs saved in $OUT_DIR/$OUT_SUBDIR"
ls -lah "$OUT_DIR/$OUT_SUBDIR"
