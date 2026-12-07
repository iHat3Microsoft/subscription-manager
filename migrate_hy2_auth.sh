#!/usr/bin/env bash
# migrate_hy2_auth.sh — Zero-downtime Hysteria 2 per-user migration tooling.
#
# Subcommands:
#   phase1 <ssh-target> [options]    Switch auth.type=password -> command (/etc/hysteria/auth.sh)
#                                    accepting both legacy password and per-user keys, enable trafficStats,
#                                    generate client links, upload to subscription-manager, and rebuild.
#   stats <ssh-target> [options]     Query /traffic and /online from local trafficStats API over SSH.
#   phase3 <ssh-target> [options]    Cut over auth.type=command -> native userpass and remove legacy auth.
#   rollback <ssh-target> [options]  Restore latest /etc/hysteria/config.yaml.bak.* and restart service.
set -euo pipefail

SCRIPT_NAME=$(basename "$0")

# ---------------------------------------------------------------------------
# Pure top-level helper functions (extractable by tests/test_shell_helpers.sh)
# Keep closing `}` at column 0 ONLY at the end of each bash function.
# ---------------------------------------------------------------------------

sq() {
    printf "'"
    printf "%s" "$1" | sed "s/'/'\\\\''/g"
    printf "'"
}

hy2_render_auth_script() {
    cat <<'EOF'
#!/bin/sh
set -eu

LEGACY_FILE="${HY2_LEGACY_FILE:-/etc/hysteria/legacy_password}"
USERS_DB="${HY2_USERS_DB:-/etc/hysteria/users.db}"

auth="${2-}"
if [ -z "$auth" ]; then
    exit 1
fi

if [ -f "$LEGACY_FILE" ] && [ -r "$LEGACY_FILE" ]; then
    legacy=$(tr -d '\r\n' < "$LEGACY_FILE")
    if [ -n "$legacy" ] && [ "$auth" = "$legacy" ]; then
        printf '%s\n' "legacy"
        exit 0
    fi
fi

case "$auth" in
    *:*)
        user_raw="${auth%%:*}"
        pass="${auth#*:}"
        ;;
    *)
        exit 1
        ;;
esac

if [ -z "$user_raw" ] || [ -z "$pass" ]; then
    exit 1
fi

case "$user_raw" in
    *[[:upper:]]*) user=$(printf '%s' "$user_raw" | tr '[:upper:]' '[:lower:]') ;;
    *) user="$user_raw" ;;
esac

if [ ! -f "$USERS_DB" ] || [ ! -r "$USERS_DB" ]; then
    exit 1
fi

CR=$(printf '\r')
while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$CR}"
    case "$line" in
        ''|\#*)
            continue
            ;;
        *:*)
            db_user_raw="${line%%:*}"
            db_pass="${line#*:}"
            case "$db_user_raw" in
                *[[:upper:]]*) db_user=$(printf '%s' "$db_user_raw" | tr '[:upper:]' '[:lower:]') ;;
                *) db_user="$db_user_raw" ;;
            esac
            if [ "$db_user" = "$user" ] && [ -n "$db_pass" ] && [ "$db_pass" = "$pass" ]; then
                printf '%s\n' "$db_user"
                exit 0
            fi
            ;;
    esac
done < "$USERS_DB"

exit 1
EOF
}

hy2_patch_config() {
    local mode="${1:?missing mode (command|userpass)}"
    local arg_path="${2:?missing path}"
    local stats_listen="${3:-}"
    local stats_secret="${4:-}"

    python3 -c '
import re
import sys

YAML_SPECIAL_WORDS = {
    "true", "false", "yes", "no", "on", "off", "null", "y", "n", "~"
    }

def yaml_double_quote(s):
    escaped = (
        s.replace("\\", "\\\\")
        .replace("\"", "\\\"")
        .replace("\t", "\\t")
        .replace("\r", "\\r")
        .replace("\n", "\\n")
    )
    return "\"" + escaped + "\""

def yaml_scalar(s):
    if re.match(r"^[A-Za-z0-9_./-]+$", s) and s.lower() not in YAML_SPECIAL_WORDS:
        return s
    return yaml_double_quote(s)

def yaml_listen(s):
    if re.match(r"^[A-Za-z0-9_.][A-Za-z0-9_.:-]*$", s) and s.lower() not in YAML_SPECIAL_WORDS:
        return s
    return yaml_double_quote(s)

def yaml_key(s):
    if re.match(r"^[A-Za-z_][A-Za-z0-9._-]*$", s) and s.lower() not in YAML_SPECIAL_WORDS:
        return s
    return yaml_double_quote(s)

def load_users_db(db_path):
    users = []
    seen = {}
    with open(db_path, "r", encoding="utf-8") as f:
        for raw_line in f:
            line = raw_line.rstrip("\r\n")
            if not line or line.lstrip().startswith("#"):
                continue
            if ":" not in line:
                continue
            u, p = line.split(":", 1)
            if not u or not p:
                continue
            key = u.lower()
            if key in seen:
                users[seen[key]] = (u, p)
            else:
                seen[key] = len(users)
                users.append((u, p))
    if not users:
        raise ValueError(f"No valid user:pass entries found in {db_path}")
    return users

def main():
    mode = sys.argv[1]
    arg_path = sys.argv[2]
    stats_listen = sys.argv[3] if len(sys.argv) > 3 else ""
    stats_secret = sys.argv[4] if len(sys.argv) > 4 else ""

    if mode not in ("command", "userpass"):
        sys.stderr.write(f"[!] Unsupported patch mode: {mode}\n")
        sys.exit(2)

    raw = sys.stdin.read()
    lines = raw.splitlines()

    if mode == "command":
        new_auth = [
            "auth:",
            "  type: command",
            f"  command: {yaml_scalar(arg_path)}",
        ]
    else:
        users = load_users_db(arg_path)
        new_auth = [
            "auth:",
            "  type: userpass",
            "  userpass:",
        ]
        for u, p in users:
            new_auth.append(f"    {yaml_key(u)}: {yaml_double_quote(p)}")

    auth_start = None
    for idx, line in enumerate(lines):
        if re.match(r"^auth\s*:(?:\s*(?:#.*|\{.*\}(?:\s*#.*)?))?$", line):
            auth_start = idx
            break

    if auth_start is not None:
        auth_end = len(lines)
        for idx in range(auth_start + 1, len(lines)):
            line = lines[idx]
            if re.match(r"^[^\s#]", line):
                auth_end = idx
                break
        replace_end = auth_end
        while replace_end > auth_start + 1 and (
            lines[replace_end - 1].strip() == "" or lines[replace_end - 1].startswith("#")
        ):
            replace_end -= 1
        out_lines = lines[:auth_start] + new_auth + lines[replace_end:]
    else:
        out_lines = list(lines)
        if out_lines and out_lines[-1].strip() != "":
            out_lines.append("")
        out_lines.extend(new_auth)

    if mode == "command" and (stats_listen or stats_secret):
        if not (stats_listen and stats_secret):
            sys.stderr.write("[!] Both stats_listen and stats_secret must be non-empty when adding trafficStats\n")
            sys.exit(2)
        has_stats = any(re.match(r"^trafficStats\s*:", line) for line in out_lines)
        if not has_stats:
            if out_lines and out_lines[-1].strip() != "":
                out_lines.append("")
            out_lines.extend([
                "trafficStats:",
                f"  listen: {yaml_listen(stats_listen)}",
                f"  secret: {yaml_double_quote(stats_secret)}",
            ])

    sys.stdout.write("\n".join(out_lines) + "\n")

if __name__ == "__main__":
    main()
' "$mode" "$arg_path" "$stats_listen" "$stats_secret"
}

# ---------------------------------------------------------------------------
# Internal helpers
# ---------------------------------------------------------------------------

usage() {
    cat <<EOF
Usage:
  $SCRIPT_NAME <subcommand> [options]

Subcommands:
  phase1 <ssh-target> [options]    Migrate auth.type=password -> command + trafficStats
  stats <ssh-target> [options]     Show traffic & online stats from trafficStats API
  phase3 <ssh-target> [options]    Cut over auth.type=command -> native userpass
  rollback <ssh-target> [options]  Restore latest /etc/hysteria/config.yaml.bak.*

Run '$SCRIPT_NAME <subcommand> --help' for subcommand-specific options.
EOF
}

usage_phase1() {
    cat <<EOF
Usage:
  $SCRIPT_NAME phase1 <ssh-target> [options]

Options:
  --nether HOST         Subscription-manager SSH alias (default: nether2)
  --data-dir PATH       Remote data dir (default: /opt/subscription-manager/data)
  --users u1,u2         Comma-separated user list (default: auto-read from \$NETHER:\$DATA_DIR)
  --name FILENAME       Display filename in subscription (auto-suggested by alias if omitted)
  --category DIR        Category dir: foreign or ru (default: foreign)
  --force               Overwrite existing remote key files during upload
  --stats-port PORT     Local trafficStats listen port (default: 9999)
  --skip-upload         Do not upload generated keys to subscription-manager
  --skip-build          Do not run buildvpn after upload
  --test-build          Run 'buildvpn test' instead of 'buildvpn'
  --dry-run             Inspect remote state and preview actions without making changes
  -i, --identity PATH   SSH private key
  -p, --ssh-port PORT   SSH port
  --password            Use sshpass with SSHPASS env var
  -h, --help            Show help
EOF
}

usage_stats() {
    cat <<EOF
Usage:
  $SCRIPT_NAME stats <ssh-target> [options]

Options:
  --stats-port PORT     Local trafficStats listen port (default: auto-detect or 9999)
  -i, --identity PATH   SSH private key
  -p, --ssh-port PORT   SSH port
  --password            Use sshpass with SSHPASS env var
  -h, --help            Show help
EOF
}

usage_phase3() {
    cat <<EOF
Usage:
  $SCRIPT_NAME phase3 <ssh-target> [options]

Options:
  --stats-port PORT     Local trafficStats listen port (default: auto-detect or 9999)
  --yes                 Skip confirmation prompt even if legacy sessions are active
  --dry-run             Inspect stats and preview changes without modifying remote
  -i, --identity PATH   SSH private key
  -p, --ssh-port PORT   SSH port
  --password            Use sshpass with SSHPASS env var
  -h, --help            Show help
EOF
}

usage_rollback() {
    cat <<EOF
Usage:
  $SCRIPT_NAME rollback <ssh-target> [options]

Options:
  -i, --identity PATH   SSH private key
  -p, --ssh-port PORT   SSH port
  --password            Use sshpass with SSHPASS env var
  -h, --help            Show help
EOF
}

TMPDIR=""
TARGET=""
NETHER_HOST="nether2"
IDENTITY=""
SSH_PORT=""
USE_SSHPASS=0
SSH_BIN=()
SCP_BIN=()
SSH_OPTS=()
SCP_OPTS=()
NETHER_SSH_OPTS=()
SUDO_PASS=""
SUDO_NOPASSWD=0

cleanup_tmp_and_mux() {
    if [[ -n "$TMPDIR" ]]; then
        if [[ -n "$TARGET" ]]; then
            ssh -O exit -o ControlPath="$TMPDIR/ssh_mux_%C" "$TARGET" 2>/dev/null || true
        fi
        if [[ -n "$NETHER_HOST" ]]; then
            ssh -O exit -o ControlPath="$TMPDIR/nether_mux_%C" "$NETHER_HOST" 2>/dev/null || true
        fi
        rm -rf "$TMPDIR"
    fi
}

setup_ssh() {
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
    trap cleanup_tmp_and_mux EXIT

    local common_opts=(
        -o ControlMaster=auto
        -o ControlPersist=5m
        -o ControlPath="$TMPDIR/ssh_mux_%C"
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout=15
    )

    SSH_OPTS=("${common_opts[@]}")
    SCP_OPTS=("${common_opts[@]}")

    if [[ -n "$SSH_PORT" ]]; then
        SSH_OPTS+=(-p "$SSH_PORT")
        SCP_OPTS+=(-P "$SSH_PORT")
    fi

    if [[ -n "$IDENTITY" ]]; then
        SSH_OPTS+=(-i "$IDENTITY")
        SCP_OPTS+=(-i "$IDENTITY")
    fi

    NETHER_SSH_OPTS=(
        -o "ControlMaster=auto"
        -o "ControlPath=$TMPDIR/nether_mux_%C"
        -o "ControlPersist=5m"
        -o "ConnectTimeout=15"
        -o "ServerAliveInterval=15"
        -o "ServerAliveCountMax=3"
        -o "StrictHostKeyChecking=accept-new"
    )
}

ssh_remote() {
    "${SSH_BIN[@]}" "${SSH_OPTS[@]}" "$TARGET" "$@"
}

ssh_nether() {
    ssh "${NETHER_SSH_OPTS[@]}" "$NETHER_HOST" "$@"
}

sudo_init() {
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

ssh_sudo() {
    local cmd="$*"
    if [[ "$SUDO_NOPASSWD" -eq 1 ]]; then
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

connect_and_sudo() {
    echo "[*] Connecting to $TARGET..."
    local check_conn
    check_conn=$(ssh_remote "echo ok" 2>&1) || {
        echo "[!] Failed to connect to $TARGET via SSH." >&2
        echo "    SSH output: $check_conn" >&2
        exit 1
    }
    sudo_init
}

# Upload a local secret/config file safely via 077 temp file and install as root:<group>
install_remote_file() {
    local local_file="$1"
    local remote_dst="$2"
    local mode="$3"
    local owner_group="${4:-root:root}"
    local remote_tmp="/tmp/hy2_mig_${$}_$(date +%s%N)"

    ssh_remote "umask 077; cat > $(sq "$remote_tmp")" < "$local_file"
    ssh_sudo "set -e; chmod $(sq "$mode") $(sq "$remote_tmp"); chown $(sq "$owner_group") $(sq "$remote_tmp"); mv -f $(sq "$remote_tmp") $(sq "$remote_dst")"
}

# Pure Python 3 stdlib YAML inspector for /etc/hysteria/config.yaml -> JSON
hy2_inspect_config_json() {
    python3 -c '
import json
import re
import sys

def parse_scalar(val):
    val = val.strip()
    if not val:
        return ""
    sq_ch = "\x27"
    if val.startswith("\""):
        out = []
        i = 1
        while i < len(val):
            ch = val[i]
            if ch == "\\" and i + 1 < len(val):
                nxt = val[i + 1]
                esc = {"n": "\n", "r": "\r", "t": "\t", "\\": "\\", "\"": "\""}.get(nxt, nxt)
                out.append(esc)
                i += 2
            elif ch == "\"":
                return "".join(out)
            else:
                out.append(ch)
                i += 1
        return "".join(out)
    if val.startswith(sq_ch):
        out = []
        i = 1
        while i < len(val):
            ch = val[i]
            if ch == sq_ch and i + 1 < len(val) and val[i + 1] == sq_ch:
                out.append(sq_ch)
                i += 2
            elif ch == sq_ch:
                return "".join(out)
            else:
                out.append(ch)
                i += 1
        return "".join(out)
    m = re.match(r"^(.*?)(?:\s+#.*)?$", val)
    return m.group(1).strip() if m else val

raw = sys.stdin.read()
lines = raw.splitlines()

info = {
    "auth_type": "",
    "auth_password": "",
    "auth_command": "",
    "listen_port": "443",
    "acme_domain": "",
    "has_acme": False,
    "has_tls": False,
    "tls_cert": "",
    "tls_sni_guard": "",
    "has_traffic_stats": False,
    "stats_listen": "",
    "stats_secret": "",
}

top_key = None
auth_child_indent = None
acme_domains_indent = None

for line in lines:
    if not line.strip() or line.lstrip().startswith("#"):
        continue

    indent = len(line) - len(line.lstrip(" "))
    if indent == 0:
        auth_child_indent = None
        acme_domains_indent = None
        m = re.match(r"^([A-Za-z0-9_-]+)\s*:(.*)$", line)
        if not m:
            top_key = None
            continue
        top_key = m.group(1)
        rest = m.group(2)
        if top_key == "listen":
            lv = parse_scalar(rest)
            pm = re.search(r":(\d+)$", lv)
            if pm:
                info["listen_port"] = pm.group(1)
            elif re.match(r"^\d+$", lv):
                info["listen_port"] = lv
        elif top_key == "acme":
            info["has_acme"] = True
        elif top_key == "tls":
            info["has_tls"] = True
        elif top_key == "trafficStats":
            info["has_traffic_stats"] = True
        continue

    if top_key == "auth":
        if auth_child_indent is None:
            auth_child_indent = indent
        if indent == auth_child_indent:
            m = re.match(r"^\s*([A-Za-z0-9_-]+)\s*:(.*)$", line)
            if m:
                k, v = m.group(1), m.group(2)
                if k == "type":
                    info["auth_type"] = parse_scalar(v).lower()
                elif k == "password":
                    info["auth_password"] = parse_scalar(v)
                elif k == "command":
                    info["auth_command"] = parse_scalar(v)

    elif top_key == "acme":
        if acme_domains_indent is not None:
            if indent > acme_domains_indent:
                lm = re.match(r"^\s*-\s+(.+)$", line)
                if lm and not info["acme_domain"]:
                    info["acme_domain"] = parse_scalar(lm.group(1))
                continue
            elif indent == acme_domains_indent and re.match(r"^\s*-\s+", line):
                lm = re.match(r"^\s*-\s+(.+)$", line)
                if lm and not info["acme_domain"]:
                    info["acme_domain"] = parse_scalar(lm.group(1))
                continue
            else:
                acme_domains_indent = None
        m = re.match(r"^\s*([A-Za-z0-9_-]+)\s*:(.*)$", line)
        if m:
            k, v = m.group(1), m.group(2).strip()
            if k == "domains":
                if v.startswith("["):
                    inner = v.strip("[]").strip()
                    if inner:
                        first = inner.split(",", 1)[0]
                        info["acme_domain"] = parse_scalar(first)
                elif not v or v.startswith("#"):
                    acme_domains_indent = indent

    elif top_key == "tls":
        m = re.match(r"^\s*([A-Za-z0-9_-]+)\s*:(.*)$", line)
        if m:
            k, v = m.group(1), m.group(2)
            if k == "cert":
                info["tls_cert"] = parse_scalar(v)
            elif k == "sniGuard":
                info["tls_sni_guard"] = parse_scalar(v).lower()

    elif top_key == "trafficStats":
        m = re.match(r"^\s*([A-Za-z0-9_-]+)\s*:(.*)$", line)
        if m:
            k, v = m.group(1), m.group(2)
            if k == "listen":
                info["stats_listen"] = parse_scalar(v)
            elif k == "secret":
                info["stats_secret"] = parse_scalar(v)

sys.stdout.write(json.dumps(info))
'
}

detect_remote_service_user() {
    local svc_user
    svc_user=$(ssh_remote "
        u=\$(systemctl show -p User --value hysteria-server.service 2>/dev/null | tr -d '\r\n' || true)
        if [ -z \"\$u\" ]; then
            if id -u hysteria >/dev/null 2>&1; then
                u=hysteria
            else
                u=root
            fi
        fi
        printf '%s\n' \"\$u\"
    " | tr -d '\r\n')
    if [[ -z "$svc_user" ]]; then
        svc_user="root"
    fi
    printf '%s\n' "$svc_user"
}

detect_remote_service_group() {
    local svc_user="$1"
    local svc_group
    svc_group=$(ssh_remote "id -gn $(sq "$svc_user") 2>/dev/null || echo $(sq "$svc_user")" | tr -d '\r\n')
    if [[ -z "$svc_group" ]]; then
        svc_group="$svc_user"
    fi
    printf '%s\n' "$svc_group"
}

restart_and_verify_service() {
    local backup_path="${1:-}"
    echo "[*] Restarting hysteria-server.service..."
    ssh_sudo "systemctl daemon-reload && systemctl restart hysteria-server.service"

    local status="inactive"
    local attempt
    for attempt in 1 2 3; do
        status=$(ssh_remote "systemctl is-active hysteria-server.service 2>/dev/null || echo 'inactive'" | tr -d '\r\n')
        if [[ "$status" == "active" ]]; then
            return 0
        fi
        sleep 1
    done

    echo "[!] ERROR: hysteria-server.service status is '$status' after restart!" >&2
    ssh_remote "journalctl -u hysteria-server -n 25 --no-pager 2>/dev/null || true" >&2

    if [[ -n "$backup_path" ]]; then
        echo "[!] Restoring backup $(basename "$backup_path") and restarting hysteria-server.service..." >&2
        ssh_sudo "cp -p $(sq "$backup_path") /etc/hysteria/config.yaml && systemctl restart hysteria-server.service" || true
        local rb_status
        rb_status=$(ssh_remote "systemctl is-active hysteria-server.service 2>/dev/null || echo 'inactive'" | tr -d '\r\n')
        echo "[!] Post-rollback service status: $rb_status" >&2
    fi
    return 1
}

resolve_stats_connection() {
    local requested_port="$1"
    local config_json="$2"

    STATS_SECRET=$(ssh_sudo "if [ -f /etc/hysteria/stats_secret ]; then tr -d '\r\n' < /etc/hysteria/stats_secret; fi" | tr -d '\r\n')
    if [[ -z "$STATS_SECRET" ]]; then
        STATS_SECRET=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("stats_secret",""))' "$config_json")
    fi

    STATS_PORT_RESOLVED="$requested_port"
    if [[ -z "$STATS_PORT_RESOLVED" ]]; then
        local cfg_listen
        cfg_listen=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(d.get("stats_listen",""))' "$config_json")
        if [[ "$cfg_listen" =~ :([0-9]+)$ ]]; then
            STATS_PORT_RESOLVED="${BASH_REMATCH[1]}"
        else
            STATS_PORT_RESOLVED="9999"
        fi
    fi
}

fetch_stats_json() {
    local port="$1"
    local secret="$2"

    local py_code
    py_code=$(cat <<'PY'
import json
import sys
import urllib.error
import urllib.request

port = sys.argv[1]
secret = sys.stdin.read().strip()

def get_json(path):
    req = urllib.request.Request(
        f"http://127.0.0.1:{port}{path}",
        headers={"Authorization": secret}
    )
    with urllib.request.urlopen(req, timeout=5) as resp:
        return json.loads(resp.read().decode("utf-8"))

try:
    traffic = get_json("/traffic") or {}
    online = get_json("/online") or {}
except urllib.error.HTTPError as e:
    sys.stderr.write(f"[!] trafficStats HTTP error on {e.code}: {e.reason}\n")
    sys.exit(1)
except Exception as e:
    sys.stderr.write(f"[!] Failed to query trafficStats on 127.0.0.1:{port}: {e}\n")
    sys.exit(1)

sys.stdout.write(json.dumps({"traffic": traffic, "online": online}))
PY
)

    printf '%s\n' "$secret" | ssh_remote "python3 -c $(sq "$py_code") $(sq "$port")"
}

print_stats_table_and_legacy_status() {
    local stats_json="$1"

    python3 - "$stats_json" <<'PY'
import json
import sys

data = json.loads(sys.argv[1])
traffic = data.get('traffic') or {}
online = data.get('online') or {}

def fmt_bytes(n):
    n = int(n)
    val = float(n)
    for unit in ('B', 'KiB', 'MiB', 'GiB', 'TiB'):
        if val < 1024.0 or unit == 'TiB':
            if unit == 'B':
                return f'{n} B'
            return f'{val:.2f} {unit} ({n} B)'
        val /= 1024.0
    return f'{n} B'

all_users = sorted(
    set(traffic.keys()) | set(online.keys()),
    key=lambda u: (
        -(int((traffic.get(u) or {}).get('tx', 0)) + int((traffic.get(u) or {}).get('rx', 0))),
        -int(online.get(u, 0)),
        u.lower(),
    )
)

rows = []
sum_online = 0
sum_tx = 0
sum_rx = 0

for u in all_users:
    st = traffic.get(u) or {}
    tx = int(st.get('tx', 0))
    rx = int(st.get('rx', 0))
    tot = tx + rx
    on = int(online.get(u, 0))
    sum_online += on
    sum_tx += tx
    sum_rx += rx
    rows.append((u, str(on), fmt_bytes(tx), fmt_bytes(rx), fmt_bytes(tot)))

headers = ('User', 'Online', 'TX', 'RX', 'Total')
widths = [len(h) for h in headers]
for r in rows:
    for i, cell in enumerate(r):
        widths[i] = max(widths[i], len(cell))

if rows:
    tot_row = ('TOTAL', str(sum_online), fmt_bytes(sum_tx), fmt_bytes(sum_rx), fmt_bytes(sum_tx + sum_rx))
    for i, cell in enumerate(tot_row):
        widths[i] = max(widths[i], len(cell))

def fmt_row(r):
    return f'{r[0]:<{widths[0]}} | {r[1]:>{widths[1]}} | {r[2]:>{widths[2]}} | {r[3]:>{widths[3]}} | {r[4]:>{widths[4]}}'

sep = '-+-'.join('-' * w for w in widths)
print(fmt_row(headers))
print(sep)
if rows:
    for r in rows:
        print(fmt_row(r))
    print(sep)
    print(fmt_row(tot_row))
else:
    print('(no traffic or active sessions recorded yet)')

leg_on = int(online.get('legacy', 0))
leg_tr = traffic.get('legacy') or {}
leg_tx = int(leg_tr.get('tx', 0))
leg_rx = int(leg_tr.get('rx', 0))
leg_tot = leg_tx + leg_rx

print()
if leg_on > 0:
    print(f"[!] LEGACY NOTICE: 'legacy' still has {leg_on} active session(s) (TX: {fmt_bytes(leg_tx)}, RX: {fmt_bytes(leg_rx)}).")
elif leg_tot > 0:
    print(f"[*] LEGACY NOTICE: 'legacy' has 0 active sessions right now, but has recorded traffic (Total: {fmt_bytes(leg_tot)}).")
else:
    print("[+] LEGACY NOTICE: 'legacy' has 0 active sessions and 0 recorded traffic.")
PY
}

# ---------------------------------------------------------------------------
# Subcommand: phase1
# ---------------------------------------------------------------------------

cmd_phase1() {
    local data_dir="/opt/subscription-manager/data"
    local users_csv=""
    local remote_filename=""
    local category="foreign"
    local force=0
    local stats_port="9999"
    local skip_upload=0
    local skip_build=0
    local test_build=0
    local dry_run=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --nether)
                NETHER_HOST="${2:?missing nether host}"; shift 2 ;;
            --data-dir)
                data_dir="${2:?missing data dir}"; shift 2 ;;
            --users)
                users_csv="${2:?missing users list}"; shift 2 ;;
            --name)
                remote_filename="${2:?missing filename}"; shift 2 ;;
            --category)
                category="${2:?missing category}"; shift 2 ;;
            --force)
                force=1; shift ;;
            --stats-port)
                stats_port="${2:?missing stats port}"; shift 2 ;;
            --skip-upload)
                skip_upload=1; shift ;;
            --skip-build)
                skip_build=1; shift ;;
            --test-build)
                test_build=1; shift ;;
            --dry-run)
                dry_run=1; shift ;;
            -i|--identity)
                IDENTITY="${2:?missing identity path}"; shift 2 ;;
            -p|--ssh-port)
                SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
            --password)
                USE_SSHPASS=1; shift ;;
            -h|--help)
                usage_phase1; exit 0 ;;
            -*)
                echo "[!] Unknown option for phase1: $1" >&2
                usage_phase1 >&2
                exit 1 ;;
            *)
                if [[ -z "$TARGET" ]]; then
                    TARGET="$1"; shift
                else
                    echo "[!] Unexpected argument: $1" >&2
                    usage_phase1 >&2
                    exit 1
                fi
                ;;
        esac
    done

    if [[ -z "$TARGET" ]]; then
        echo "[!] Missing <ssh-target>." >&2
        usage_phase1 >&2
        exit 1
    fi

    if [[ "$category" != "foreign" && "$category" != "ru" ]]; then
        echo "[!] Invalid --category '$category' (must be 'foreign' or 'ru')." >&2
        exit 1
    fi

    if [[ ! "$stats_port" =~ ^[0-9]+$ ]] || (( stats_port < 1 || stats_port > 65535 )); then
        echo "[!] Invalid --stats-port '$stats_port'." >&2
        exit 1
    fi

    if [[ -z "$remote_filename" ]]; then
        remote_filename="${TARGET}_Hy2.txt"
        case "${TARGET,,}" in
            sweden*) remote_filename="Швеция_Hy2.txt" ;;
            finland*) remote_filename="Финляндия_Hy2.txt" ;;
            nether*) remote_filename="Нидерланды_Hy2.txt" ;;
            moscow*|ru*) remote_filename="Москва_Hy2.txt" ;;
            germany*|de*) remote_filename="Германия_Hy2.txt" ;;
            vds*) remote_filename="VDS_Hy2.txt" ;;
        esac
    fi

    case "$remote_filename" in
        ""|*/*|.|..)
            echo "[!] Invalid --name '$remote_filename'. Must be a plain filename." >&2
            exit 1
            ;;
    esac

    setup_ssh
    connect_and_sudo

    # Step 2: Fetch and inspect /etc/hysteria/config.yaml
    local remote_conf="$TMPDIR/remote_config.yaml"
    ( umask 077; : > "$remote_conf" )
    if ! ssh_sudo "test -f /etc/hysteria/config.yaml"; then
        echo "[!] /etc/hysteria/config.yaml not found on $TARGET." >&2
        exit 1
    fi
    ssh_sudo "cat /etc/hysteria/config.yaml" > "$remote_conf"
    chmod 600 "$remote_conf"

    local config_json
    config_json=$(hy2_inspect_config_json < "$remote_conf")

    local auth_type hy2_port acme_domain has_tls tls_cert tls_sni_guard has_stats existing_stats_listen
    auth_type=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["auth_type"])' "$config_json")
    hy2_port=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["listen_port"])' "$config_json")
    acme_domain=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["acme_domain"])' "$config_json")
    has_tls=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1])["has_tls"] else "0")' "$config_json")
    tls_cert=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["tls_cert"])' "$config_json")
    tls_sni_guard=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["tls_sni_guard"])' "$config_json")
    has_stats=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1])["has_traffic_stats"] else "0")' "$config_json")
    existing_stats_listen=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["stats_listen"])' "$config_json")

    echo "[*] Remote config inspected: auth.type='${auth_type:-missing}', listen_port='${hy2_port}'"

    if [[ "$auth_type" == "userpass" ]]; then
        echo "[+] Migration on $TARGET is already completed (auth.type is already 'userpass'). Nothing to do."
        exit 0
    elif [[ "$auth_type" != "password" && "$auth_type" != "command" ]]; then
        echo "[!] Unsupported auth.type '${auth_type:-missing}' in /etc/hysteria/config.yaml (expected 'password' or 'command')." >&2
        exit 1
    fi

    local legacy_file_local="$TMPDIR/legacy_password"
    ( umask 077; : > "$legacy_file_local" )

    if [[ "$auth_type" == "password" ]]; then
        python3 - "$config_json" "$legacy_file_local" <<'PY'
import json
import sys

pw = json.loads(sys.argv[1]).get('auth_password', '')
if not pw:
    sys.stderr.write('[!] auth.type is password, but auth.password is missing or empty in config.yaml\n')
    sys.exit(1)
with open(sys.argv[2], 'w', encoding='utf-8') as f:
    f.write(pw + '\n')
PY
    else
        echo "[*] auth.type is already 'command'; preserving existing legacy_password and merging users.db (idempotent mode)."
        if ! ssh_sudo "test -s /etc/hysteria/legacy_password"; then
            echo "[!] auth.type is 'command', but /etc/hysteria/legacy_password is missing or empty on $TARGET!" >&2
            exit 1
        fi
        ssh_sudo "cat /etc/hysteria/legacy_password" > "$legacy_file_local"
        chmod 600 "$legacy_file_local"
    fi

    # Resolve target users
    local USERS=()
    if [[ -n "$users_csv" ]]; then
        IFS=',' read -r -a raw_users <<< "$users_csv"
        for u in "${raw_users[@]}"; do
            u="${u#"${u%%[![:space:]]*}"}"
            u="${u%"${u##*[![:space:]]}"}"
            [[ -z "$u" ]] && continue
            USERS+=("$u")
        done
    else
        echo "[*] Reading users from $NETHER_HOST:$data_dir..."
        local user_list_out
        user_list_out=$(ssh_nether "cd $(sq "$data_dir") && find . -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | LC_ALL=C sort" 2>&1) || {
            echo "[!] Failed to read users from $NETHER_HOST:$data_dir" >&2
            echo "    SSH output: $user_list_out" >&2
            exit 1
        }
        mapfile -t USERS < <(printf '%s\n' "$user_list_out" | sed '/^$/d')
    fi

    if [[ "${#USERS[@]}" -eq 0 ]]; then
        echo "[!] No target users found." >&2
        exit 1
    fi

    declare -A SEEN_ARGS=()
    for u in "${USERS[@]}"; do
        if [[ ! "$u" =~ ^[A-Za-z0-9._-]+$ ]]; then
            echo "[!] Invalid username '$u'. Allowed: letters, digits, dot, underscore, dash." >&2
            exit 1
        fi
        local u_lower="${u,,}"
        if [[ -n "${SEEN_ARGS[$u_lower]:-}" ]]; then
            echo "[!] Duplicate username (case-insensitive): $u" >&2
            exit 1
        fi
        SEEN_ARGS[$u_lower]=1
    done

    # Determine endpoint host, SNI, insecure flag
    local endpoint_host="" final_sni="" final_insecure=0
    if [[ -n "$acme_domain" && ! "$acme_domain" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
        endpoint_host="$acme_domain"
        final_sni="$acme_domain"
        final_insecure=0
    else
        endpoint_host="$(ssh -G "$TARGET" 2>/dev/null | awk '/^hostname / {print $2; exit}' | tr -d '\r\n' || true)"
        if [[ -z "$endpoint_host" || "$endpoint_host" == "$TARGET" ]]; then
            endpoint_host="$(ssh_remote "curl -fsS4 --max-time 3 https://api.ipify.org 2>/dev/null || wget -qO- -T 3 https://api.ipify.org 2>/dev/null || true" | tr -d '\r\n')"
        fi
        if [[ -z "$endpoint_host" ]]; then
            endpoint_host="$(ssh_remote "ip -4 route get 1.1.1.1 2>/dev/null | awk '{for(i=1;i<=NF;i++) if(\$i==\"src\") print \$(i+1)}' | head -n1 || true" | tr -d '\r\n')"
        fi
        if [[ -z "$endpoint_host" ]]; then
            echo "[!] Could not determine server endpoint IP/hostname for $TARGET." >&2
            exit 1
        fi

        final_sni="$endpoint_host"
        final_insecure=1

        if [[ "$has_tls" == "1" && -n "$tls_cert" ]]; then
            local cert_meta
            cert_meta=$(ssh_sudo "if [ -f $(sq "$tls_cert") ]; then openssl x509 -in $(sq "$tls_cert") -noout -subject -issuer 2>/dev/null || true; openssl x509 -in $(sq "$tls_cert") -noout -ext subjectAltName 2>/dev/null || true; fi")
            if [[ -n "$cert_meta" ]]; then
                local cert_eval
                cert_eval=$(python3 - "$cert_meta" "$tls_sni_guard" <<'PY'
import json
import re
import sys

meta = sys.argv[1]
sni_guard = sys.argv[2].lower()

subj = ''
iss = ''
sans = []
for line in meta.splitlines():
    s = line.strip()
    if s.startswith('subject='):
        subj = s[len('subject='):].strip()
    elif s.startswith('issuer='):
        iss = s[len('issuer='):].strip()
    elif 'DNS:' in s:
        sans.extend(re.findall(r'DNS:([^,\s]+)', s))

cn_match = re.search(r'CN\s*=\s*([^,/]+)', subj)
cn = cn_match.group(1).strip() if cn_match else ''

def is_domain(val):
    if not val or val.startswith('*'):
        return False
    if re.match(r'^\d+\.\d+\.\d+\.\d+$', val):
        return False
    return '.' in val

domain = ''
for d in sans + ([cn] if cn else []):
    if is_domain(d):
        domain = d
        break

self_signed = (subj == iss) if (subj and iss) else True
insecure = (sni_guard == 'disable') or self_signed or (not domain)
print(json.dumps({'domain': domain, 'insecure': insecure}))
PY
)
                local cert_domain cert_insecure
                cert_domain=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["domain"])' "$cert_eval")
                cert_insecure=$(python3 -c 'import json,sys; print("1" if json.loads(sys.argv[1])["insecure"] else "0")' "$cert_eval")
                if [[ -n "$cert_domain" ]]; then
                    final_sni="$cert_domain"
                fi
                final_insecure="$cert_insecure"
                if [[ "$final_insecure" == "0" && -n "$cert_domain" ]]; then
                    endpoint_host="$cert_domain"
                fi
            fi
        fi
    fi

    local svc_user svc_group
    svc_user=$(detect_remote_service_user)
    svc_group=$(detect_remote_service_group "$svc_user")

    # Read existing users.db from remote if present
    local existing_db_local="$TMPDIR/existing_users.db"
    ( umask 077; : > "$existing_db_local" )
    if ssh_sudo "test -f /etc/hysteria/users.db"; then
        ssh_sudo "cat /etc/hysteria/users.db" > "$existing_db_local"
        chmod 600 "$existing_db_local"
    fi

    local new_db_local="$TMPDIR/new_users.db"
    local user_actions_file="$TMPDIR/user_actions.txt"
    ( umask 077; : > "$new_db_local"; : > "$user_actions_file" )

    python3 - "$existing_db_local" "$new_db_local" "$user_actions_file" "${USERS[@]}" <<'PY'
import secrets
import string
import sys

existing_path = sys.argv[1]
new_path = sys.argv[2]
actions_path = sys.argv[3]
target_users = sys.argv[4:]

alphabet = string.ascii_letters + string.digits
entries = []
by_lower = {}

with open(existing_path, 'r', encoding='utf-8') as f:
    for raw in f:
        line = raw.rstrip('\r\n')
        if not line or line.lstrip().startswith('#') or ':' not in line:
            continue
        u, p = line.split(':', 1)
        if not u or not p:
            continue
        entries.append([u, p])
        by_lower[u.lower()] = len(entries) - 1

actions = []
for u in target_users:
    ul = u.lower()
    if ul in by_lower:
        actions.append(f'{u}: keep existing password')
    else:
        pw = ''.join(secrets.choice(alphabet) for _ in range(24))
        entries.append([u, pw])
        by_lower[ul] = len(entries) - 1
        actions.append(f'{u}: generate new 24-char password')

with open(new_path, 'w', encoding='utf-8') as f:
    for u, p in entries:
        f.write(f'{u}:{p}\n')

with open(actions_path, 'w', encoding='utf-8') as f:
    for a in actions:
        f.write(a + '\n')
PY
    chmod 600 "$new_db_local"

    echo
    echo "========================================="
    echo " Phase 1 Migration Plan:"
    echo "   Target:        $TARGET"
    echo "   Service User:  $svc_user:$svc_group"
    echo "   Current Auth:  $auth_type"
    echo "   Endpoint:      ${endpoint_host}:${hy2_port}"
    echo "   SNI:           $final_sni"
    echo "   Insecure:      $final_insecure"
    echo "   Stats API:     $([[ "$has_stats" == "1" ]] && echo "preserve existing (${existing_stats_listen:-present})" || echo "add 127.0.0.1:${stats_port}")"
    echo "   Upload Target: $([[ "$skip_upload" -eq 1 ]] && echo "[skipped]" || echo "${NETHER_HOST}:${data_dir}/<user>/${category}/${remote_filename} (force=${force})")"
    echo "   Build Cmd:     $([[ "$skip_upload" -eq 1 || "$skip_build" -eq 1 ]] && echo "[skipped]" || ([[ "$test_build" -eq 1 ]] && echo "buildvpn test" || echo "buildvpn"))"
    echo "   Users (${#USERS[@]}):"
    sed 's/^/     /' "$user_actions_file"
    echo "========================================="
    echo

    if [[ "$dry_run" -eq 1 ]]; then
        echo "[DRY-RUN] Would install /etc/hysteria/{users.db,legacy_password,auth.sh}, run self-test as $svc_user,"
        echo "          backup & patch /etc/hysteria/config.yaml -> auth.type=command, restart hysteria-server.service,"
        echo "          write ./out_keys/$TARGET/<user>.txt, and handle upload/build."
        exit 0
    fi

    # Step 3 & 4: Write users.db, legacy_password, auth.sh with proper permissions & ownership
    echo "[*] Installing /etc/hysteria/users.db, legacy_password, and auth.sh..."
    local auth_sh_local="$TMPDIR/auth.sh"
    hy2_render_auth_script > "$auth_sh_local"
    chmod 700 "$auth_sh_local"

    ssh_sudo "set -e; mkdir -p /etc/hysteria; if [ \"\$(stat -c '%U' /etc/hysteria 2>/dev/null || echo root)\" = 'root' ]; then chown root:$(sq "$svc_group") /etc/hysteria; fi; chmod 750 /etc/hysteria"
    install_remote_file "$new_db_local" "/etc/hysteria/users.db" "640" "root:${svc_group}"
    if [[ "$auth_type" == "password" ]]; then
        install_remote_file "$legacy_file_local" "/etc/hysteria/legacy_password" "640" "root:${svc_group}"
    else
        ssh_sudo "chown root:$(sq "$svc_group") /etc/hysteria/legacy_password && chmod 640 /etc/hysteria/legacy_password"
    fi
    install_remote_file "$auth_sh_local" "/etc/hysteria/auth.sh" "750" "root:${svc_group}"

    # Step 5: Pre-restart self-test running as service user BEFORE touching config.yaml
    echo "[*] Running pre-restart self-test of /etc/hysteria/auth.sh as '$svc_user'..."
    local self_test_sh
    self_test_sh=$(cat <<'SH'
set -eu
CR=$(printf '\r')
legacy=$(tr -d '\r\n' < /etc/hysteria/legacy_password)
[ -n "$legacy" ] || { echo "SELF_TEST_ERR: empty legacy_password" >&2; exit 10; }

out=$(/etc/hysteria/auth.sh "127.0.0.1:12345" "$legacy" "0") || {
    echo "SELF_TEST_ERR: (a) legacy auth exited non-zero" >&2
    exit 11
}
[ "$out" = "legacy" ] || {
    echo "SELF_TEST_ERR: (a) legacy auth stdout '$out' != 'legacy'" >&2
    exit 12
}

first_line=""
while IFS= read -r line || [ -n "$line" ]; do
    line="${line%$CR}"
    case "$line" in
        ''|\#*) continue ;;
        *:*) first_line="$line"; break ;;
    esac
done < /etc/hysteria/users.db
[ -n "$first_line" ] || { echo "SELF_TEST_ERR: no user entry in users.db" >&2; exit 13; }

u_raw="${first_line%%:*}"
u_lower=$(printf '%s' "$u_raw" | tr '[:upper:]' '[:lower:]')
out=$(/etc/hysteria/auth.sh "127.0.0.1:12345" "$first_line" "0") || {
    echo "SELF_TEST_ERR: (b) valid user:pass exited non-zero" >&2
    exit 14
}
[ "$out" = "$u_lower" ] || {
    echo "SELF_TEST_ERR: (b) user auth stdout '$out' != '$u_lower'" >&2
    exit 15
}

if /etc/hysteria/auth.sh "127.0.0.1:12345" "${u_raw}:__hy2_wrong_pass__" "0" >/dev/null 2>&1; then
    echo "SELF_TEST_ERR: (c) wrong password was accepted" >&2
    exit 16
fi

bad_legacy="badlegacy"
if [ "$legacy" = "$bad_legacy" ]; then
    bad_legacy="__hy2_bad_legacy_check__"
fi
if /etc/hysteria/auth.sh "127.0.0.1:12345" "$bad_legacy" "0" >/dev/null 2>&1; then
    echo "SELF_TEST_ERR: (d) colon-less wrong string was accepted" >&2
    exit 17
fi
SH
)
    local test_b64
    test_b64=$(printf '%s\n' "$self_test_sh" | base64 | tr -d '\n')
    local remote_test_cmd="printf '%s' $(sq "$test_b64") | base64 -d | /bin/sh"

    if [[ "$svc_user" == "root" ]]; then
        ssh_sudo "$remote_test_cmd" || {
            echo "[!] Pre-restart self-test FAILED! /etc/hysteria/config.yaml was NOT modified." >&2
            exit 1
        }
    else
        ssh_sudo "su -s /bin/sh $(sq "$svc_user") -c $(sq "$remote_test_cmd")" || {
            echo "[!] Pre-restart self-test FAILED as '$svc_user'! /etc/hysteria/config.yaml was NOT modified." >&2
            exit 1
        }
    fi
    echo "[+] Pre-restart self-test passed (all 4 checks OK)."

    # Step 6: Backup & patch /etc/hysteria/config.yaml
    local ts backup_path stats_secret="" patched_conf="$TMPDIR/patched_config.yaml"
    ts=$(date '+%Y%m%d_%H%M%S')
    backup_path="/etc/hysteria/config.yaml.bak.${ts}"
    echo "[*] Backing up /etc/hysteria/config.yaml -> $backup_path..."
    ssh_sudo "cp -p /etc/hysteria/config.yaml $(sq "$backup_path")"

    ( umask 077; : > "$patched_conf" )
    if [[ "$has_stats" == "1" ]]; then
        hy2_patch_config command /etc/hysteria/auth.sh < "$remote_conf" > "$patched_conf"
        local existing_secret
        existing_secret=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1]).get("stats_secret",""))' "$config_json")
        if [[ -n "$existing_secret" ]]; then
            local sec_local="$TMPDIR/stats_secret"
            ( umask 077; printf '%s\n' "$existing_secret" > "$sec_local" )
            if ! ssh_sudo "test -s /etc/hysteria/stats_secret"; then
                install_remote_file "$sec_local" "/etc/hysteria/stats_secret" "600" "root:root"
            fi
        fi
    else
        stats_secret=$(python3 -c 'import secrets,string; a=string.ascii_letters+string.digits; print("".join(secrets.choice(a) for _ in range(32)))')
        local sec_local="$TMPDIR/stats_secret"
        ( umask 077; printf '%s\n' "$stats_secret" > "$sec_local" )
        install_remote_file "$sec_local" "/etc/hysteria/stats_secret" "600" "root:root"
        hy2_patch_config command /etc/hysteria/auth.sh "127.0.0.1:${stats_port}" "$stats_secret" < "$remote_conf" > "$patched_conf"
    fi

    chmod 600 "$patched_conf"
    install_remote_file "$patched_conf" "/etc/hysteria/config.yaml" "640" "root:${svc_group}"

    # Step 7: Restart service & verify active (auto-rollback on failure)
    restart_and_verify_service "$backup_path"
    echo "[+] hysteria-server.service is active in dual-auth command mode!"

    # Step 8: Generate client links into ./out_keys/<ssh-target>/<user>.txt without printing secrets
    local out_dir="./out_keys/$TARGET"
    local label="${remote_filename%.txt}"
    (
        umask 077
        mkdir -p "$out_dir"
        chmod 700 "./out_keys" "$out_dir" 2>/dev/null || true
    )

    python3 - "$new_db_local" "$out_dir" "$endpoint_host" "$hy2_port" "$final_sni" "$final_insecure" "$label" "${USERS[@]}" <<'PY'
import os
import sys
import urllib.parse

db_path, out_dir, host, port, sni, insecure, label = sys.argv[1:8]

creds = {}
with open(db_path, 'r', encoding='utf-8') as f:
    for raw in f:
        line = raw.rstrip('\r\n')
        if ':' not in line:
            continue
        u, p = line.split(':', 1)
        creds[u.lower()] = (u, p)

for req_u in sys.argv[8:]:
    u, p = creds[req_u.lower()]
    u_enc = urllib.parse.quote(u, safe='._-')
    p_enc = urllib.parse.quote(p, safe='')
    sni_enc = urllib.parse.quote(sni, safe='._-')
    lbl_enc = urllib.parse.quote(label, safe='')
    q = f'sni={sni_enc}'
    if insecure == '1':
        q += '&insecure=1'
    host_fmt = f'[{host}]' if ':' in host and not host.startswith('[') else host
    uri = f'hysteria2://{u_enc}:{p_enc}@{host_fmt}:{port}?{q}#{lbl_enc}'
    out_file = os.path.join(out_dir, f'{req_u}.txt')
    old_umask = os.umask(0o077)
    try:
        with open(out_file, 'w', encoding='utf-8') as wf:
            wf.write(uri + '\n')
        os.chmod(out_file, 0o600)
    finally:
        os.umask(old_umask)
PY
    echo "[+] Generated ${#USERS[@]} per-user client link file(s) in $out_dir (mode 0600)."

    if [[ "$skip_upload" -eq 1 ]]; then
        echo "[*] Skipping upload and build (--skip-upload specified)."
        exit 0
    fi

    echo "[*] Uploading client configs to $NETHER_HOST:$data_dir..."
    local uploaded_count=0
    local skipped_count=0
    for u in "${USERS[@]}"; do
        local conf="$out_dir/${u}.txt"
        local remote_dir="$data_dir/$u/$category"
        local remote_dst="$remote_dir/$remote_filename"
        local remote_tmp="$remote_dir/.$remote_filename.tmp.$$"

        if [[ "$force" -eq 1 ]]; then
            echo "    $u -> $remote_dst (overwrite)"
            ssh_nether "set -e; mkdir -p $(sq "$remote_dir")"
            ssh_nether "set -e; umask 077; cat > $(sq "$remote_tmp")" < "$conf"
            ssh_nether "set -e; mv -f $(sq "$remote_tmp") $(sq "$remote_dst")"
            uploaded_count=$((uploaded_count + 1))
        else
            if ssh_nether "test -e $(sq "$remote_dst")"; then
                echo "    [!] Skipping $u: $remote_dst already exists (use --force to overwrite)"
                skipped_count=$((skipped_count + 1))
                continue
            fi
            echo "    $u -> $remote_dst"
            ssh_nether "set -e; mkdir -p $(sq "$remote_dir"); test ! -e $(sq "$remote_dst")"
            ssh_nether "set -e; umask 077; cat > $(sq "$remote_tmp")" < "$conf"
            ssh_nether "set -e; test ! -e $(sq "$remote_dst"); mv $(sq "$remote_tmp") $(sq "$remote_dst")"
            uploaded_count=$((uploaded_count + 1))
        fi
    done

    echo "[+] Upload complete: $uploaded_count uploaded, $skipped_count skipped."
    if [[ "$uploaded_count" -eq 0 ]]; then
        echo "[!] WARNING: 0 files uploaded. Pass --force to overwrite existing remote keys with new per-user keys." >&2
    fi

    if [[ "$skip_build" -eq 1 ]]; then
        echo "[*] Skipping buildvpn (--skip-build specified)."
        exit 0
    fi

    local build_cmd="buildvpn"
    if [[ "$test_build" -eq 1 ]]; then
        build_cmd="buildvpn test"
    fi

    echo "[*] Running '$build_cmd' on $NETHER_HOST..."
    ssh_nether -tt "bash -ic $(sq "cd $(sq "$data_dir") && $build_cmd")"
}

# ---------------------------------------------------------------------------
# Subcommand: stats
# ---------------------------------------------------------------------------

cmd_stats() {
    local stats_port=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --stats-port)
                stats_port="${2:?missing stats port}"; shift 2 ;;
            -i|--identity)
                IDENTITY="${2:?missing identity path}"; shift 2 ;;
            -p|--ssh-port)
                SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
            --password)
                USE_SSHPASS=1; shift ;;
            -h|--help)
                usage_stats; exit 0 ;;
            -*)
                echo "[!] Unknown option for stats: $1" >&2
                usage_stats >&2
                exit 1 ;;
            *)
                if [[ -z "$TARGET" ]]; then
                    TARGET="$1"; shift
                else
                    echo "[!] Unexpected argument: $1" >&2
                    usage_stats >&2
                    exit 1
                fi
                ;;
        esac
    done

    if [[ -z "$TARGET" ]]; then
        echo "[!] Missing <ssh-target>." >&2
        usage_stats >&2
        exit 1
    fi

    if [[ -n "$stats_port" ]] && { [[ ! "$stats_port" =~ ^[0-9]+$ ]] || (( stats_port < 1 || stats_port > 65535 )); }; then
        echo "[!] Invalid --stats-port '$stats_port'." >&2
        exit 1
    fi

    setup_ssh
    connect_and_sudo

    local remote_conf="$TMPDIR/remote_config.yaml"
    ( umask 077; : > "$remote_conf" )
    if ssh_sudo "test -f /etc/hysteria/config.yaml"; then
        ssh_sudo "cat /etc/hysteria/config.yaml" > "$remote_conf"
        chmod 600 "$remote_conf"
    fi

    local config_json
    config_json=$(hy2_inspect_config_json < "$remote_conf")

    local STATS_SECRET="" STATS_PORT_RESOLVED=""
    resolve_stats_connection "$stats_port" "$config_json"

    if [[ -z "$STATS_SECRET" ]]; then
        echo "[!] No trafficStats secret found in /etc/hysteria/stats_secret or /etc/hysteria/config.yaml on $TARGET." >&2
        exit 1
    fi

    local stats_json
    stats_json=$(fetch_stats_json "$STATS_PORT_RESOLVED" "$STATS_SECRET")
    echo
    print_stats_table_and_legacy_status "$stats_json"
}

# ---------------------------------------------------------------------------
# Subcommand: phase3
# ---------------------------------------------------------------------------

cmd_phase3() {
    local stats_port=""
    local yes_confirm=0
    local dry_run=0

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --stats-port)
                stats_port="${2:?missing stats port}"; shift 2 ;;
            --yes)
                yes_confirm=1; shift ;;
            --dry-run)
                dry_run=1; shift ;;
            -i|--identity)
                IDENTITY="${2:?missing identity path}"; shift 2 ;;
            -p|--ssh-port)
                SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
            --password)
                USE_SSHPASS=1; shift ;;
            -h|--help)
                usage_phase3; exit 0 ;;
            -*)
                echo "[!] Unknown option for phase3: $1" >&2
                usage_phase3 >&2
                exit 1 ;;
            *)
                if [[ -z "$TARGET" ]]; then
                    TARGET="$1"; shift
                else
                    echo "[!] Unexpected argument: $1" >&2
                    usage_phase3 >&2
                    exit 1
                fi
                ;;
        esac
    done

    if [[ -z "$TARGET" ]]; then
        echo "[!] Missing <ssh-target>." >&2
        usage_phase3 >&2
        exit 1
    fi

    if [[ -n "$stats_port" ]] && { [[ ! "$stats_port" =~ ^[0-9]+$ ]] || (( stats_port < 1 || stats_port > 65535 )); }; then
        echo "[!] Invalid --stats-port '$stats_port'." >&2
        exit 1
    fi

    setup_ssh
    connect_and_sudo

    local remote_conf="$TMPDIR/remote_config.yaml"
    ( umask 077; : > "$remote_conf" )
    if ! ssh_sudo "test -f /etc/hysteria/config.yaml"; then
        echo "[!] /etc/hysteria/config.yaml not found on $TARGET." >&2
        exit 1
    fi
    ssh_sudo "cat /etc/hysteria/config.yaml" > "$remote_conf"
    chmod 600 "$remote_conf"

    local config_json auth_type
    config_json=$(hy2_inspect_config_json < "$remote_conf")
    auth_type=$(python3 -c 'import json,sys; print(json.loads(sys.argv[1])["auth_type"])' "$config_json")

    if [[ "$auth_type" == "userpass" ]]; then
        echo "[+] $TARGET is already on auth.type=userpass."
        if [[ "$dry_run" -eq 0 ]]; then
            ssh_sudo "rm -f /etc/hysteria/legacy_password /etc/hysteria/auth.sh"
        fi
        exit 0
    elif [[ "$auth_type" == "password" ]]; then
        echo "[!] $TARGET is still on auth.type=password. Run '$SCRIPT_NAME phase1 $TARGET' first." >&2
        exit 1
    elif [[ "$auth_type" != "command" ]]; then
        echo "[!] Unexpected auth.type '${auth_type:-missing}' on $TARGET." >&2
        exit 1
    fi

    if ! ssh_sudo "test -s /etc/hysteria/users.db"; then
        echo "[!] /etc/hysteria/users.db is missing or empty on $TARGET; aborting phase3." >&2
        exit 1
    fi

    local users_db_local="$TMPDIR/users.db"
    ( umask 077; : > "$users_db_local" )
    ssh_sudo "cat /etc/hysteria/users.db" > "$users_db_local"
    chmod 600 "$users_db_local"

    # Check stats before cutover
    local STATS_SECRET="" STATS_PORT_RESOLVED=""
    resolve_stats_connection "$stats_port" "$config_json"

    local legacy_online=0
    local stats_checked=0
    if [[ -n "$STATS_SECRET" ]]; then
        local stats_json
        if stats_json=$(fetch_stats_json "$STATS_PORT_RESOLVED" "$STATS_SECRET"); then
            stats_checked=1
            echo
            print_stats_table_and_legacy_status "$stats_json"
            echo
            legacy_online=$(python3 -c 'import json,sys; d=json.loads(sys.argv[1]); print(int((d.get("online") or {}).get("legacy", 0)))' "$stats_json")
        else
            echo "[!] WARNING: Could not query trafficStats API on 127.0.0.1:$STATS_PORT_RESOLVED." >&2
        fi
    else
        echo "[!] WARNING: No trafficStats secret found; cannot check active legacy sessions." >&2
    fi

    if (( legacy_online > 0 )); then
        echo "[!] WARNING: 'legacy' currently has $legacy_online active session(s)!" >&2
        echo "    Proceeding with phase3 will immediately reject all clients still using the legacy password." >&2
        if [[ "$dry_run" -eq 1 ]]; then
            echo "[DRY-RUN] Without --yes, phase3 would require confirmation due to active legacy sessions."
        elif [[ "$yes_confirm" -eq 0 ]]; then
            local reply=""
            if [[ -t 0 ]]; then
                read -rp "Continue and drop legacy auth now? [y/N]: " reply
            elif [[ -e /dev/tty ]]; then
                read -rp "Continue and drop legacy auth now? [y/N]: " reply </dev/tty
            else
                echo "[!] Active legacy sessions detected and no TTY available. Pass --yes to force." >&2
                exit 1
            fi
            if [[ ! "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]; then
                echo "[*] Aborted by user."
                exit 0
            fi
        fi
    elif [[ "$stats_checked" -eq 0 && "$yes_confirm" -eq 0 && "$dry_run" -eq 0 ]]; then
        local reply=""
        if [[ -t 0 ]]; then
            read -rp "Stats could not be verified. Continue with phase3 cutover anyway? [y/N]: " reply
        elif [[ -e /dev/tty ]]; then
            read -rp "Stats could not be verified. Continue with phase3 cutover anyway? [y/N]: " reply </dev/tty
        else
            echo "[!] Could not verify stats and no TTY available. Pass --yes to force." >&2
            exit 1
        fi
        if [[ ! "$reply" =~ ^[Yy]([Ee][Ss])?$ ]]; then
            echo "[*] Aborted by user."
            exit 0
        fi
    fi

    local patched_conf="$TMPDIR/patched_phase3.yaml"
    ( umask 077; : > "$patched_conf" )
    hy2_patch_config userpass "$users_db_local" < "$remote_conf" > "$patched_conf"
    chmod 600 "$patched_conf"

    local user_count
    user_count=$(grep -c '^[^#[:space:]].*:' "$users_db_local" || true)

    if [[ "$dry_run" -eq 1 ]]; then
        echo "[DRY-RUN] Would backup /etc/hysteria/config.yaml, patch auth -> native userpass ($user_count users),"
        echo "          restart hysteria-server.service, and remove /etc/hysteria/legacy_password & /etc/hysteria/auth.sh."
        exit 0
    fi

    local svc_user svc_group ts backup_path
    svc_user=$(detect_remote_service_user)
    svc_group=$(detect_remote_service_group "$svc_user")
    ts=$(date '+%Y%m%d_%H%M%S')
    backup_path="/etc/hysteria/config.yaml.bak.${ts}"

    echo "[*] Backing up /etc/hysteria/config.yaml -> $backup_path..."
    ssh_sudo "cp -p /etc/hysteria/config.yaml $(sq "$backup_path")"

    echo "[*] Patching /etc/hysteria/config.yaml -> native auth.type: userpass ($user_count users)..."
    install_remote_file "$patched_conf" "/etc/hysteria/config.yaml" "640" "root:${svc_group}"

    restart_and_verify_service "$backup_path"

    echo "[*] Removing legacy auth artifacts (/etc/hysteria/legacy_password, /etc/hysteria/auth.sh)..."
    ssh_sudo "rm -f /etc/hysteria/legacy_password /etc/hysteria/auth.sh"

    echo "[+] Phase 3 complete! $TARGET is now running native auth.type=userpass ($user_count users)."
}

# ---------------------------------------------------------------------------
# Subcommand: rollback
# ---------------------------------------------------------------------------

cmd_rollback() {
    while [[ $# -gt 0 ]]; do
        case "$1" in
            -i|--identity)
                IDENTITY="${2:?missing identity path}"; shift 2 ;;
            -p|--ssh-port)
                SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
            --password)
                USE_SSHPASS=1; shift ;;
            -h|--help)
                usage_rollback; exit 0 ;;
            -*)
                echo "[!] Unknown option for rollback: $1" >&2
                usage_rollback >&2
                exit 1 ;;
            *)
                if [[ -z "$TARGET" ]]; then
                    TARGET="$1"; shift
                else
                    echo "[!] Unexpected argument: $1" >&2
                    usage_rollback >&2
                    exit 1
                fi
                ;;
        esac
    done

    if [[ -z "$TARGET" ]]; then
        echo "[!] Missing <ssh-target>." >&2
        usage_rollback >&2
        exit 1
    fi

    setup_ssh
    connect_and_sudo

    local latest_bak
    latest_bak=$(ssh_sudo "find /etc/hysteria -maxdepth 1 -type f -name 'config.yaml.bak.*' | LC_ALL=C sort | tail -n1" | tr -d '\r\n')

    if [[ -z "$latest_bak" ]]; then
        echo "[!] No /etc/hysteria/config.yaml.bak.* backup found on $TARGET." >&2
        exit 1
    fi

    echo "[*] Restoring $latest_bak -> /etc/hysteria/config.yaml..."
    ssh_sudo "cp -p $(sq "$latest_bak") /etc/hysteria/config.yaml"

    if ssh_sudo "grep -qE '^[[:space:]]+command:[[:space:]]*[\"'\'']?/etc/hysteria/auth\.sh[\"'\'']?[[:space:]]*(#.*)?$' /etc/hysteria/config.yaml && [ ! -x /etc/hysteria/auth.sh ]"; then
        echo "[!] Restored config uses /etc/hysteria/auth.sh, which is missing (likely removed by phase3); re-rendering auth.sh..."
        local auth_sh_local="$TMPDIR/auth.sh"
        hy2_render_auth_script > "$auth_sh_local"
        local svc_user svc_group
        svc_user=$(detect_remote_service_user)
        svc_group=$(detect_remote_service_group "$svc_user")
        install_remote_file "$auth_sh_local" "/etc/hysteria/auth.sh" "750" "root:${svc_group}"
    fi

    restart_and_verify_service ""
    echo "[+] Rollback complete: restored $latest_bak and hysteria-server.service is active."
}

main() {
    if [[ $# -eq 0 ]]; then
        usage >&2
        exit 1
    fi

    local subcmd="$1"
    shift
    case "$subcmd" in
        phase1)   cmd_phase1 "$@" ;;
        stats)    cmd_stats "$@" ;;
        phase3)   cmd_phase3 "$@" ;;
        rollback) cmd_rollback "$@" ;;
        -h|--help|help)
            usage; exit 0 ;;
        *)
            echo "[!] Unknown subcommand: $subcmd" >&2
            usage >&2
            exit 1 ;;
    esac
}

if [[ "${BASH_SOURCE[0]}" == "$0" ]]; then
    main "$@"
fi
