#!/usr/bin/env bash
# deploy_node.sh — unified bare-metal VPN node deployer & manager (no Docker).
# Deploys and manages up to 4 protocols on a single domain & VPS:
#   1) AmneziaWG 3.1 (bare-metal kernel module via bivlked/amneziawg-installer + gen.sh --baremetal)
#   2) VLESS REALITY + XHTTP (TCP 443 Self-Steal -> Nginx, HTTP/2 xmux, via gen_vless_native.sh)
#   3) VLESS TLS + XHTTP (TCP 443 behind Nginx, HTTP/2 xmux, universal Mihomo, via gen_vless_native.sh)
#   4) Hysteria 2 (UDP 443, clean HTTP/3 + local masquerade, NO salamander/port-hopping, via gen_hy2.sh)
#
# Usage:
#   ./deploy_node.sh                      # interactive menu (deploy + toggle protocols)
#   ./deploy_node.sh manage <ssh-target>  # interactive status & per-protocol enable/disable
#   ./deploy_node.sh [options] <ssh-target>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "$0")"

# Optional local gitignored overrides (.deploy.conf)
if [[ -f "$SCRIPT_DIR/.deploy.conf" ]]; then
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/.deploy.conf"
fi

MODE=""
MODE_EXPLICIT=0
if [[ "${1:-}" == "deploy" || "${1:-}" == "manage" || "${1:-}" == "status" || "${1:-}" == "harden" ]]; then
    MODE="$1"
    MODE_EXPLICIT=1
    shift
fi

TARGET=""
SSH_PORT=""
IDENTITY=""
USE_SSHPASS=0

DOMAIN=""
EMAIL=""
LABEL=""
SPEED=""
CATEGORY="foreign"
CATEGORY_SET=0

AWG_PORT=""
ENABLE_AWG=1
ENABLE_REALITY=0
ENABLE_XHTTP=1
ENABLE_HY2=1
ENABLE_HARDEN=0
ENABLE_HARDEN_EXPLICIT=0
PROTOCOLS_EXPLICIT=0

OUT_DIR="./out_keys"
OUT_NAME=""
NETHER_HOST="${NETHER_HOST:-${SUB_HOST:-nether2}}"
DATA_DIR="${DATA_DIR:-/opt/subscription-manager/data}"
BUILD_CMD="${BUILD_CMD:-buildvpn}"

USERS_OVERRIDE=""
NO_UPLOAD=0
NO_UPLOAD_EXPLICIT=0
SKIP_BUILD=0
SKIP_BUILD_EXPLICIT=0
FORCE=0
OVERWRITE_UPLOAD=0
AUTO_YES=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage:
  $SCRIPT_NAME                                   # interactive deploy with toggle menu
  $SCRIPT_NAME manage [options] <ssh-target>     # interactive per-protocol start/stop/toggle
  $SCRIPT_NAME status [options] <ssh-target>     # quick health + RAM + peer summary
  $SCRIPT_NAME harden [options] <ssh-target>     # standalone SSH + Fail2Ban + OS hardening
  $SCRIPT_NAME [options] <ssh-target>            # flag-driven / reproducible deploy

Examples:
  $SCRIPT_NAME --domain node.example.com --label Германия21 --speed 1гбит --users testuser --no-upload --password root@203.0.113.10
  $SCRIPT_NAME --domain de.example.com --label Германия21 --speed 10гбит sweden
  $SCRIPT_NAME manage --password root@203.0.113.10

Options:
  --domain DOMAIN       Domain with A record pointing to server
  --email EMAIL         Let's Encrypt email (optional)
  --label NAME          Unified node name prefix (e.g. Германия21)
  --speed TAG           Optional speed suffix (e.g. 1гбит, 10гбит)
  --ru                  Upload to ru/ instead of foreign/
  --awg-port PORT       UDP port for AmneziaWG 3.1 (default: random 45000-60000)
  --no-awg              Disable AmneziaWG 3.1
  --reality             Enable VLESS REALITY + XHTTP on TCP 443 (opt-in; requires Mihomo v1.19.33+)
  --no-reality          Disable VLESS REALITY + XHTTP
  --no-xhttp            Disable VLESS TLS XHTTP
  --no-hy2              Disable Hysteria 2
  --harden              Run server hardening (harden_node.sh) after deploy
  --no-harden           Skip server hardening after deploy
  --users "u1 u2"       Generate keys ONLY for these users (skips reading nether2)
  --out-dir DIR         Local output directory, default: ./out_keys
  --out-name NAME       Subfolder inside --out-dir (default: label/domain/target)
  --no-upload           Do not upload keys to subscription server (nether2)
  --skip-build          Upload keys, but do not run buildvpn
  --nether HOST         Subscription-manager SSH alias, default: nether2
  --data-dir PATH       Remote subscription data dir, default: /opt/subscription-manager/data
  -i, --identity PATH   SSH private key
  -p, --port PORT       SSH port
  --password            Authenticate via password (reads SSHPASS env or prompts securely)
  --force               Overwrite existing credentials / remote files
  -y, --yes             Skip confirmation prompt
  --dry-run             Print plan without making changes
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --domain)       DOMAIN="${2:?missing domain}"; shift 2 ;;
        --email)        EMAIL="${2:?missing email}"; shift 2 ;;
        --label)        LABEL="${2:?missing label}"; shift 2 ;;
        --speed)        SPEED="${2:?missing speed}"; shift 2 ;;
        --ru)           CATEGORY="ru"; CATEGORY_SET=1; shift ;;
        --awg-port)     AWG_PORT="${2:?missing awg port}"; shift 2 ;;
        --no-awg)       ENABLE_AWG=0; PROTOCOLS_EXPLICIT=1; shift ;;
        --reality)      ENABLE_REALITY=1; PROTOCOLS_EXPLICIT=1; shift ;;
        --no-reality)   ENABLE_REALITY=0; PROTOCOLS_EXPLICIT=1; shift ;;
        --no-xhttp)     ENABLE_XHTTP=0; PROTOCOLS_EXPLICIT=1; shift ;;
        --no-hy2)       ENABLE_HY2=0; PROTOCOLS_EXPLICIT=1; shift ;;
        --harden)       ENABLE_HARDEN=1; ENABLE_HARDEN_EXPLICIT=1; shift ;;
        --no-harden)    ENABLE_HARDEN=0; ENABLE_HARDEN_EXPLICIT=1; shift ;;
        --users)        USERS_OVERRIDE="${2:?missing users}"; shift 2 ;;
        --out-dir)      OUT_DIR="${2:?missing out dir}"; shift 2 ;;
        --out-name)     OUT_NAME="${2:?missing out name}"; shift 2 ;;
        --no-upload)    NO_UPLOAD=1; NO_UPLOAD_EXPLICIT=1; SKIP_BUILD=1; SKIP_BUILD_EXPLICIT=1; shift ;;
        --skip-build)   SKIP_BUILD=1; SKIP_BUILD_EXPLICIT=1; shift ;;
        --nether)       NETHER_HOST="${2:?missing nether host}"; shift 2 ;;
        --data-dir)     DATA_DIR="${2:?missing data dir}"; shift 2 ;;
        -i|--identity)  IDENTITY="${2:?missing identity}"; shift 2 ;;
        -p|--port)      SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
        --password)     USE_SSHPASS=1; shift ;;
        --force)        FORCE=1; OVERWRITE_UPLOAD=1; shift ;;
        -y|--yes)       AUTO_YES=1; shift ;;
        --dry-run)      DRY_RUN=1; shift ;;
        -h|--help)      usage; exit 0 ;;
        -*)
            echo "[!] Unknown option: $1" >&2
            usage >&2
            exit 1 ;;
        *)
            if [[ -z "$TARGET" ]]; then
                TARGET="$1"
                shift
            else
                echo "[!] Unexpected argument: $1" >&2
                usage >&2
                exit 1
            fi ;;
    esac
done

have_tty() { [[ -t 0 ]] || [[ -e /dev/tty ]]; }

read_prompt() {
    local prompt="$1"
    local reply=""
    if [[ -t 0 ]]; then
        read -rp "$prompt" reply
    elif [[ -e /dev/tty ]]; then
        read -rp "$prompt" reply </dev/tty
    fi
    printf '%s' "$reply"
}

ask() {
    local var="$1" prompt="$2" default_val="${3:-}"
    if [[ -n "${!var:-}" ]]; then return 0; fi
    local disp="$prompt"
    [[ -n "$default_val" ]] && disp="$prompt [$default_val]: " || disp="$prompt: "
    local reply
    reply="$(read_prompt "$disp")"
    [[ -z "$reply" ]] && reply="$default_val"
    printf -v "$var" '%s' "$reply"
}

# Interactive main menu when launched with no mode and no target
if [[ -z "$MODE" ]]; then
    if [[ -z "$TARGET" && "$AUTO_YES" -eq 0 ]] && have_tty; then
        echo
        echo "========================================="
        echo " VPN Node Manager (Bare-Metal, No Docker)"
        echo "========================================="
        echo "  1) Развернуть / обновить сервер (Deploy)"
        echo "  2) Управление протоколами (вкл/выкл на сервере)"
        echo "  3) Статус сервера (сервисы / RAM / пиры)"
        echo "  4) Защита сервера (Hardening: sudo-юзер, SSH ключи, Fail2Ban)"
        echo "  q) Выход"
        ACT="$(read_prompt "Выбор [1]: ")"
        case "${ACT:-1}" in
            1) MODE="deploy" ;;
            2) MODE="manage" ;;
            3) MODE="status" ;;
            4) MODE="harden" ;;
            q|Q) exit 0 ;;
            *) echo "[!] Неизвестный пункт: $ACT" >&2; exit 1 ;;
        esac
    else
        MODE="deploy"
    fi
fi

# Interactive target selection (SSH alias OR user@ip / ip + password)
if [[ -z "$TARGET" ]]; then
    ask TARGET "SSH-алиас (напр. sweden) или IP / user@IP"
fi
if [[ -z "$TARGET" ]]; then
    echo "[!] SSH target is required." >&2
    exit 1
fi

IS_DIRECT_HOST=0
# If user entered bare IPv4, default to root@IP
if [[ "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    TARGET="root@${TARGET}"
    IS_DIRECT_HOST=1
elif [[ "$TARGET" == *@* ]]; then
    IS_DIRECT_HOST=1
fi

# Interactive SSH port & password prompt for direct IP/user@host targets
if [[ "$IS_DIRECT_HOST" -eq 1 && "$AUTO_YES" -eq 0 ]] && have_tty; then
    if [[ -z "$SSH_PORT" ]]; then
        PORT_IN="$(read_prompt "SSH-порт [22]: ")"
        [[ -n "$PORT_IN" && "$PORT_IN" != "22" ]] && SSH_PORT="$PORT_IN"
    fi
    if [[ "$USE_SSHPASS" -eq 0 && -z "$IDENTITY" ]]; then
        AUTH_CHOICE="$(read_prompt "Вход по SSH-паролю? [Y/n]: ")"
        if [[ ! "$AUTH_CHOICE" =~ ^[Nn] ]]; then
            USE_SSHPASS=1
        fi
    fi
fi

if [[ "$USE_SSHPASS" -eq 1 ]]; then
    if ! command -v sshpass >/dev/null 2>&1; then
        echo "[!] sshpass is required for --password mode (install: sudo pacman -S sshpass / apt install sshpass)" >&2
        exit 1
    fi
    if [[ -z "${SSHPASS:-}" ]]; then
        if [[ -t 0 ]]; then
            read -rsp "SSH password for $TARGET: " SSHPASS
            echo
        elif [[ -e /dev/tty ]]; then
            read -rsp "SSH password for $TARGET: " SSHPASS </dev/tty
            echo >/dev/tty
        else
            echo "[!] Set SSHPASS env var or run interactively." >&2
            exit 1
        fi
        export SSHPASS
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
    local attempt=1 rc=0
    local can_retry=1
    if [[ -p /dev/stdin || -f /dev/stdin ]]; then
        can_retry=0
    fi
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

sq() {
    printf "'"
    printf "%s" "$1" | sed "s/'/'\\\\''/g"
    printf "'"
}

REMOTE_IS_ROOT=0
SUDO_NOPASSWD=0
SUDO_PASS=""

sudo_init() {
    if [[ "$(ssh_remote "id -u" 2>/dev/null | tr -d '\r\n')" == "0" ]]; then
        REMOTE_IS_ROOT=1
        SUDO_NOPASSWD=1
        return 0
    fi
    if ssh_remote "sudo -n true" 2>/dev/null; then
        SUDO_NOPASSWD=1
        return 0
    fi
    if [[ -t 0 ]]; then
        read -rsp "[sudo] password for remote $TARGET: " SUDO_PASS
        echo
    elif [[ -e /dev/tty ]]; then
        read -rsp "[sudo] password for remote $TARGET: " SUDO_PASS </dev/tty
        echo >/dev/tty
    else
        echo "[!] sudo requires a password on $TARGET" >&2
        exit 1
    fi
    if ! printf '%s\n' "$SUDO_PASS" | ssh_remote "sudo -S true" 2>/dev/null; then
        echo "[!] sudo authentication failed on $TARGET" >&2
        exit 1
    fi
}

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

# ============================================================
# Helper: Remote status & interactive protocol manager
# ============================================================
show_node_status() {
    ssh_sudo '
echo "=== Services ==="
for svc in awg-quick@awg0 xray nginx hysteria-server; do
    act="$(systemctl is-active "$svc" 2>/dev/null || echo inactive)"
    ena="$(systemctl is-enabled "$svc" 2>/dev/null || echo disabled)"
    printf "  %-20s active=%-10s enabled=%s\n" "$svc" "$act" "$ena"
done
echo "=== VLESS Inbounds ==="
if [ -f /etc/vpn-node/vless_state.json ]; then
    jq -r "\"  domain=\(.domain) reality=\(.enable_reality) xhttp=\(.enable_xhttp) users=\(.users | length)\"" /etc/vpn-node/vless_state.json 2>/dev/null || true
else
    echo "  (not configured)"
fi
echo "=== AmneziaWG ==="
if command -v awg >/dev/null 2>&1 && awg show awg0 >/dev/null 2>&1; then
    port="$(awg show awg0 listen-port 2>/dev/null || echo ?)"
    peers="$(awg show awg0 peers 2>/dev/null | grep -c . || echo 0)"
    echo "  awg0: UDP port=${port}, peers=${peers}"
else
    echo "  awg0: down / not installed"
fi
echo "=== Listening Ports ==="
ss -tulnp | grep -E ":(80|443|4111|4123|4124)\b|awg|xray|hysteria|nginx" || true
echo "=== RAM ==="
free -h | awk "NR==1 || NR==2 || NR==3"
'
}

run_manage_menu() {
    ssh_remote "true"
    sudo_init
    while true; do
        echo
        echo "========================================="
        echo " Node Manager: $TARGET"
        echo "========================================="
        show_node_status
        echo
        echo "Actions (toggle/manage individual protocols):"
        echo "  1) Toggle AmneziaWG 3.1   (start/stop + enable/disable awg-quick@awg0)"
        echo "  2) Toggle Hysteria 2      (start/stop + enable/disable hysteria-server)"
        echo "  3) Toggle Xray (VLESS)    (start/stop + enable/disable xray)"
        echo "  4) Toggle Nginx (Web/XHTTP) (start/stop + enable/disable nginx)"
        echo "  5) Restart all active VPN services"
        echo "  q) Quit"
        choice="$(read_prompt "Select action: ")"
        case "$choice" in
            1)
                ssh_sudo 'if systemctl is-active --quiet awg-quick@awg0; then systemctl disable --now awg-quick@awg0; echo "[*] awg-quick@awg0 stopped & disabled"; else systemctl enable --now awg-quick@awg0; echo "[*] awg-quick@awg0 started & enabled"; fi'
                ;;
            2)
                ssh_sudo 'if systemctl is-active --quiet hysteria-server; then systemctl disable --now hysteria-server; echo "[*] hysteria-server stopped & disabled"; else systemctl enable --now hysteria-server; echo "[*] hysteria-server started & enabled"; fi'
                ;;
            3)
                ssh_sudo 'if systemctl is-active --quiet xray; then systemctl disable --now xray; echo "[*] xray stopped & disabled"; else systemctl enable --now xray; echo "[*] xray started & enabled"; fi'
                ;;
            4)
                ssh_sudo 'if systemctl is-active --quiet nginx; then systemctl disable --now nginx; echo "[*] nginx stopped & disabled"; else systemctl enable --now nginx; echo "[*] nginx started & enabled"; fi'
                ;;
            5)
                ssh_sudo 'for s in nginx xray hysteria-server awg-quick@awg0; do systemctl is-enabled --quiet "$s" 2>/dev/null && systemctl restart "$s" && echo "[*] restarted $s"; done'
                ;;
            q|Q|"")
                exit 0
                ;;
            *)
                echo "[!] Invalid selection" ;;
        esac
    done
}

if [[ "$MODE" == "status" ]]; then
    ssh_remote "true"
    sudo_init
    show_node_status
    exit 0
fi

if [[ "$MODE" == "manage" ]]; then
    run_manage_menu
    exit 0
fi

if [[ "$MODE" == "harden" ]]; then
    HARDEN_ARGS=(--keys-from-host "$NETHER_HOST")
    [[ "$USE_SSHPASS" -eq 1 ]] && HARDEN_ARGS+=(--password)
    [[ -n "$SSH_PORT" ]] && HARDEN_ARGS+=(-p "$SSH_PORT")
    [[ -n "$IDENTITY" ]] && HARDEN_ARGS+=(-i "$IDENTITY")
    [[ "$AUTO_YES" -eq 1 ]] && HARDEN_ARGS+=(-y)
    [[ "$DRY_RUN" -eq 1 ]] && HARDEN_ARGS+=(--dry-run)
    exec bash "$SCRIPT_DIR/harden_node.sh" "${HARDEN_ARGS[@]}" "$TARGET"
fi

# ============================================================
# Interactive protocol toggle menu (pure Bash, zero deps)
# ============================================================
if [[ "$PROTOCOLS_EXPLICIT" -eq 0 && "$AUTO_YES" -eq 0 ]] && have_tty; then
    # Default hardening ON in interactive deploy for direct root/IP connections
    if [[ "$ENABLE_HARDEN_EXPLICIT" -eq 0 && "$IS_DIRECT_HOST" -eq 1 ]]; then
        ENABLE_HARDEN=1
    fi
    while true; do
        echo
        echo "Выберите компоненты для установки на $TARGET (1-5 переключить, Enter — дальше):"
        printf '  [%s] 1. AmneziaWG 3.1        (bare-metal модуль ядра)\n' "$([[ "$ENABLE_AWG" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 2. VLESS REALITY XHTTP  (TCP 443 Self-Steal + xmux; нужен Mihomo v1.19.33+)\n' "$([[ "$ENABLE_REALITY" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 3. VLESS TLS XHTTP      (TCP 443 Nginx TLS + xmux; работает на всех Mihomo)\n' "$([[ "$ENABLE_XHTTP" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 4. Hysteria 2           (UDP 443, чистый HTTP/3 + masquerade)\n' "$([[ "$ENABLE_HY2" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 5. Защита сервера       (sudo-юзер, SSH ключи, Fail2Ban, sysctl)\n' "$([[ "$ENABLE_HARDEN" -eq 1 ]] && echo x || echo ' ')"
        t="$(read_prompt "Переключить [1-5] или Enter: ")"
        case "$t" in
            1) ENABLE_AWG=$((1 - ENABLE_AWG)) ;;
            2) ENABLE_REALITY=$((1 - ENABLE_REALITY)) ;;
            3) ENABLE_XHTTP=$((1 - ENABLE_XHTTP)) ;;
            4) ENABLE_HY2=$((1 - ENABLE_HY2)) ;;
            5) ENABLE_HARDEN=$((1 - ENABLE_HARDEN)) ;;
            "") break ;;
            *) echo "[!] Введите 1-5 или Enter." ;;
        esac
    done
fi

if [[ "$ENABLE_AWG" -eq 0 && "$ENABLE_REALITY" -eq 0 && "$ENABLE_XHTTP" -eq 0 && "$ENABLE_HY2" -eq 0 ]]; then
    echo "[!] No protocols selected." >&2
    exit 1
fi

NEED_DOMAIN=0
if [[ "$ENABLE_REALITY" -eq 1 || "$ENABLE_XHTTP" -eq 1 || "$ENABLE_HY2" -eq 1 ]]; then
    NEED_DOMAIN=1
fi

if [[ "$NEED_DOMAIN" -eq 1 ]]; then
    ask DOMAIN "Domain for TLS/Self-Steal (A record -> VPS IP, e.g. node.example.com)" ""
    if [[ -z "$DOMAIN" && ( "$ENABLE_REALITY" -eq 1 || "$ENABLE_XHTTP" -eq 1 ) ]]; then
        echo "[!] Domain is required for VLESS Reality Self-Steal / XHTTP." >&2
        exit 1
    fi
    if [[ -n "$DOMAIN" && "$AUTO_YES" -eq 0 ]]; then
        ask EMAIL "Let's Encrypt email (optional, Enter to skip)" ""
    fi
fi

if [[ -z "$LABEL" ]]; then
    if [[ "$AUTO_YES" -eq 0 ]] && have_tty; then
        while [[ -z "$LABEL" ]]; do
            LABEL="$(read_prompt "Название сервера в подписке (со страной, напр. Финляндия или Германия21): ")"
            [[ -z "$LABEL" ]] && echo "[!] Введите название сервера (чтобы не подставился голый домен/алиас)."
        done
    else
        DEFAULT_LABEL="${DOMAIN:-$TARGET}"
        LABEL="${DEFAULT_LABEL#*@}"
    fi
fi
if [[ "$AUTO_YES" -eq 0 && -z "$SPEED" ]] && have_tty; then
    echo
    echo "Суффикс скорости (влияет на сортировку в подписке):"
    echo "  1) Без суффикса"
    echo "  2) 1гбит"
    echo "  3) 10гбит"
    SPD_CHOICE="$(read_prompt "Выбор [1] или свой текст: ")"
    case "${SPD_CHOICE:-1}" in
        1|"") SPEED="" ;;
        2)    SPEED="1гбит" ;;
        3)    SPEED="10гбит" ;;
        *)    SPEED="$SPD_CHOICE" ;;
    esac
fi

if [[ "$AUTO_YES" -eq 0 && "$NO_UPLOAD_EXPLICIT" -eq 0 && -z "$USERS_OVERRIDE" ]] && have_tty; then
    echo
    echo "Кому выдать ключи и что делать после деплоя:"
    echo "  1) Всем юзерам с $NETHER_HOST + залить новые ключи + buildvpn"
    echo "  2) Всем юзерам с $NETHER_HOST + ПЕРЕЗАПИСАТЬ существующие ключи на $NETHER_HOST + buildvpn"
    echo "  3) Всем юзерам с $NETHER_HOST + залить БЕЗ buildvpn"
    echo "  4) Тестовый режим (только локально, без $NETHER_HOST и buildvpn)"
    PUB_CHOICE="$(read_prompt "Выбор [1]: ")"
    case "${PUB_CHOICE:-1}" in
        1)
            NO_UPLOAD=0
            [[ "$SKIP_BUILD_EXPLICIT" -eq 0 ]] && SKIP_BUILD=0
            ;;
        2)
            NO_UPLOAD=0
            OVERWRITE_UPLOAD=1
            [[ "$SKIP_BUILD_EXPLICIT" -eq 0 ]] && SKIP_BUILD=0
            ;;
        3)
            NO_UPLOAD=0
            SKIP_BUILD=1
            ;;
        4)
            NO_UPLOAD=1
            SKIP_BUILD=1
            ask USERS_OVERRIDE "Тестовые юзеры (через пробел)" "testuser"
            ;;
        *)
            echo "[!] Неизвестный выбор: $PUB_CHOICE" >&2
            exit 1 ;;
    esac
fi

if [[ "$CATEGORY_SET" -eq 0 && "$NO_UPLOAD" -eq 0 && "$AUTO_YES" -eq 0 ]] && have_tty; then
    ask CAT_IN "Категория в подписке [1: foreign (по умолч.), 2: ru]" "1"
    [[ "$CAT_IN" == "2" || "$CAT_IN" == "ru" ]] && CATEGORY="ru" || CATEGORY="foreign"
fi

if [[ -z "$OUT_NAME" ]]; then
    OUT_NAME="$(printf '%s' "${DOMAIN:-$TARGET}" | tr '@:/' '___')"
fi

SPEED_SUFFIX=""
[[ -n "$SPEED" ]] && SPEED_SUFFIX="_${SPEED}"

# Deterministic file naming matching src/build.js sorting rules:
#   <LABEL>-Hy2[_<SPEED>].txt
#   <LABEL>-VLESS[_<SPEED>].txt
#   <LABEL>-XHTTP[_<SPEED>].txt
#   <LABEL>-AWG[_<SPEED>].conf
FNAME_HY2="${LABEL}-Hy2${SPEED_SUFFIX}.txt"
FNAME_VLESS="${LABEL}-VLESS${SPEED_SUFFIX}.txt"
FNAME_XHTTP="${LABEL}-XHTTP${SPEED_SUFFIX}.txt"
FNAME_AWG="${LABEL}-AWG${SPEED_SUFFIX}.conf"

echo
echo "========================================="
echo " Unified Bare-Metal Deploy Plan"
echo "   Target:      $TARGET"
echo "   Domain:      ${DOMAIN:-[none]}"
echo "   Label:       ${LABEL}${SPEED_SUFFIX}"
echo "   Local out:   $OUT_DIR/$OUT_NAME"
echo "   Protocols:"
[[ "$ENABLE_AWG" -eq 1 ]]     && echo "     - AmneziaWG 3.1        -> $FNAME_AWG"
[[ "$ENABLE_REALITY" -eq 1 ]] && echo "     - VLESS REALITY XHTTP  -> $FNAME_VLESS"
[[ "$ENABLE_XHTTP" -eq 1 ]]   && echo "     - VLESS TLS XHTTP      -> $FNAME_XHTTP"
[[ "$ENABLE_HY2" -eq 1 ]]     && echo "     - Hysteria 2 (clean)   -> $FNAME_HY2"
[[ "$ENABLE_HARDEN" -eq 1 ]]  && echo "     - Server Hardening     -> sudo user + SSH keys + Fail2Ban + sysctl"
if [[ "$NO_UPLOAD" -eq 1 ]]; then
    echo "   Upload:      DISABLED (--no-upload)"
else
    echo "   Upload:      $NETHER_HOST:$DATA_DIR/<user>/$CATEGORY/"
    echo "   Build:       $([[ "$SKIP_BUILD" -eq 1 ]] && echo 'DISABLED' || echo "$BUILD_CMD")"
fi
echo "========================================="
echo

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Exiting without changes."
    exit 0
fi

if [[ "$AUTO_YES" -eq 0 ]] && have_tty; then
    confirm="$(read_prompt "Proceed? [Y/n]: ")"
    if [[ "$confirm" =~ ^[Nn] ]]; then
        echo "[*] Aborted."
        exit 0
    fi
fi

# Resolve target users list
USERS=()
if [[ -n "$USERS_OVERRIDE" ]]; then
    read -ra USERS <<< "$USERS_OVERRIDE"
elif [[ "$NO_UPLOAD" -eq 1 ]]; then
    USERS=("testuser")
else
    echo "[*] Reading users from $NETHER_HOST:$DATA_DIR..."
    mapfile -t USERS < <(
        ssh -o ConnectTimeout=20 -o ConnectionAttempts=5 -o ServerAliveInterval=15 -o ServerAliveCountMax=6 \
            "$NETHER_HOST" "cd $(sq "$DATA_DIR") && find . -mindepth 1 -maxdepth 1 -type d ! -name '.*' -printf '%f\n' | LC_ALL=C sort"
    )
fi

if [[ "${#USERS[@]}" -eq 0 ]]; then
    echo "[!] No users to provision." >&2
    exit 1
fi
echo "[*] Users (${#USERS[@]}): ${USERS[*]}"

# Connect & initialize sudo
echo "[*] Connecting to $TARGET..."
ssh_remote "true"
sudo_init

# ============================================================
# Step 1: OS Preflight, Swap (for 1 GB RAM DKMS), BBR + Sysctl
# ============================================================
echo "[*] Step 1/5: OS preflight, swap check, and BBR/sysctl tuning..."
ssh_sudo 'set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
VIRT="$(systemd-detect-virt 2>/dev/null || echo none)"
echo "[remote] OS: $(. /etc/os-release && echo "$PRETTY_NAME") | Kernel: $(uname -r) | Virt: $VIRT"

# Ensure baseline packages exist on minimal Debian 13 / Ubuntu 24.04 images
NEED_BASE=0
for b in curl gpg sudo iptables; do command -v "$b" >/dev/null 2>&1 || NEED_BASE=1; done
if [ "$NEED_BASE" -eq 1 ]; then
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    apt-get -o DPkg::Lock::Timeout=300 install -y -qq curl ca-certificates gnupg sudo iptables
fi

# Ensure >= 1 GB swap on low-RAM VPS so DKMS compilation never hits OOM
RAM_MB="$(awk "/MemTotal/ {printf \"%d\", \$2/1024}" /proc/meminfo)"
SWAP_MB="$(awk "/SwapTotal/ {printf \"%d\", \$2/1024}" /proc/meminfo)"
if [ "$RAM_MB" -le 1536 ] && [ "$SWAP_MB" -lt 900 ] && [ ! -f /swapfile_vpn ]; then
    echo "[remote] RAM=${RAM_MB}MB, Swap=${SWAP_MB}MB -> creating 1G swapfile /swapfile_vpn..."
    fallocate -l 1G /swapfile_vpn 2>/dev/null || dd if=/dev/zero of=/swapfile_vpn bs=1M count=1024 status=none
    chmod 600 /swapfile_vpn
    mkswap /swapfile_vpn >/dev/null
    swapon /swapfile_vpn
    grep -q "/swapfile_vpn" /etc/fstab || echo "/swapfile_vpn none swap sw 0 0" >> /etc/fstab
fi

cat > /etc/sysctl.d/98-vpn-node.conf <<SYSCTL
net.ipv4.ip_forward = 1
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
net.core.rmem_max = 16777216
net.core.wmem_max = 16777216
net.ipv4.udp_rmem_min = 16384
net.ipv4.udp_wmem_min = 16384
SYSCTL
sysctl --system >/dev/null 2>&1 || sysctl -p /etc/sysctl.d/98-vpn-node.conf >/dev/null
'

# Build shared SSH flags to forward to sub-scripts
HARDEN_SSH_ARGS=()
[[ "$USE_SSHPASS" -eq 1 ]] && HARDEN_SSH_ARGS+=(--password)
[[ -n "$SSH_PORT" ]] && HARDEN_SSH_ARGS+=(-p "$SSH_PORT")
[[ -n "$IDENTITY" ]] && HARDEN_SSH_ARGS+=(-i "$IDENTITY")

SUB_SSH_ARGS=("${HARDEN_SSH_ARGS[@]}")
[[ "$FORCE" -eq 1 ]] && SUB_SSH_ARGS+=(--force)

# ============================================================
# Step 2: Native VLESS (Akiyamov 1:1 Nginx TLS XHTTP + optional REALITY XHTTP)
# ============================================================
if [[ "$ENABLE_REALITY" -eq 1 || "$ENABLE_XHTTP" -eq 1 ]]; then
    echo
    echo "[*] Step 2/5: Deploying bare-metal Xray + Nginx + Let's Encrypt..."
    # If an existing Hysteria 2 instance uses built-in ACME on TCP 80/443, pause it before Nginx/certbot binds 80/443
    HY2_HOLDS_HTTP="$(ssh_sudo "ss -tlnp 2>/dev/null | grep -E ':(80|443)\b' | grep -qi hysteria && echo yes || echo no" | tr -d '\r\n')"
    if [[ "$HY2_HOLDS_HTTP" == "yes" ]]; then
        if [[ "$ENABLE_HY2" -eq 1 ]]; then
            echo "[*] Existing hysteria-server holds TCP 80/443 (ACME) -> pausing briefly; Step 3 will switch it to shared Let's Encrypt cert."
            ssh_sudo "systemctl stop hysteria-server 2>/dev/null || true"
        else
            echo "[!] Existing hysteria-server is holding TCP 80/443 (built-in ACME), which conflicts with Nginx/VLESS!" >&2
            echo "    Re-run with Hysteria 2 ENABLED so deploy_node.sh migrates it to shared Let's Encrypt cert (preserving existing passwords)." >&2
            exit 1
        fi
    fi
    VLESS_ARGS=("${SUB_SSH_ARGS[@]}" --domain "$DOMAIN" --label "$LABEL" --out-dir "$OUT_DIR" --out-name "$OUT_NAME")
    [[ -n "$EMAIL" ]] && VLESS_ARGS+=(--email "$EMAIL")
    [[ -n "$SPEED" ]] && VLESS_ARGS+=(--speed "$SPEED")
    [[ "$ENABLE_REALITY" -eq 0 ]] && VLESS_ARGS+=(--no-reality)
    [[ "$ENABLE_XHTTP" -eq 0 ]] && VLESS_ARGS+=(--no-xhttp)
    [[ "$ENABLE_HY2" -eq 1 ]] && VLESS_ARGS+=(--with-hy2)
    [[ "$FORCE" -eq 0 ]] && VLESS_ARGS+=(--skip-existing)
    bash "$SCRIPT_DIR/gen_vless_native.sh" "${VLESS_ARGS[@]}" "$TARGET" "${USERS[@]}"
else
    echo "[*] Step 2/5: VLESS disabled, skipping."
fi

# ============================================================
# Step 3: Hysteria 2 (clean UDP 443 via existing gen_hy2.sh)
# ============================================================
if [[ "$ENABLE_HY2" -eq 1 ]]; then
    echo
    echo "[*] Step 3/5: Deploying Hysteria 2 (clean HTTP/3, via gen_hy2.sh)..."
    HY2_ARGS=("${SUB_SSH_ARGS[@]}" --hy2-port 443 --out-dir "$OUT_DIR" --out-name "$OUT_NAME" --out-suffix "_hy2")
    [[ -n "$DOMAIN" ]] && HY2_ARGS+=(--domain "$DOMAIN")
    [[ -n "$EMAIL" ]] && HY2_ARGS+=(--email "$EMAIL")
    [[ "$FORCE" -eq 0 ]] && HY2_ARGS+=(--skip-existing)
    # Reuse the certbot cert & local decoy site if Nginx/VLESS was deployed (now or earlier)
    HY2_REUSE_CERT=0
    if [[ "$ENABLE_REALITY" -eq 1 || "$ENABLE_XHTTP" -eq 1 ]]; then
        HY2_REUSE_CERT=1
    elif [[ "$(ssh_sudo "test -s /etc/hysteria/fullchain.pem && test -s /etc/hysteria/privkey.pem && echo yes || echo no" | tr -d '\r\n')" == "yes" ]]; then
        HY2_REUSE_CERT=1
    fi
    if [[ "$HY2_REUSE_CERT" -eq 1 ]]; then
        HY2_ARGS+=(--tls-cert /etc/hysteria/fullchain.pem --tls-key /etc/hysteria/privkey.pem --masquerade-url "http://127.0.0.1:4124")
    fi
    bash "$SCRIPT_DIR/gen_hy2.sh" "${HY2_ARGS[@]}" "$TARGET" "${USERS[@]}"
    # Re-apply cert ownership/permissions after hysteria user exists & restart cleanly
    if [[ "$HY2_REUSE_CERT" -eq 1 ]]; then
        ssh_sudo "test -x /etc/letsencrypt/renewal-hooks/deploy/vpn-node-reload.sh && /etc/letsencrypt/renewal-hooks/deploy/vpn-node-reload.sh || true"
    fi
else
    echo "[*] Step 3/5: Hysteria 2 disabled, skipping."
fi

# ============================================================
# Step 4: AmneziaWG 3.1 (bare-metal via bivlked/amneziawg-installer + gen.sh --baremetal)
# ============================================================
if [[ "$ENABLE_AWG" -eq 1 ]]; then
    echo
    echo "[*] Step 4/5: Deploying bare-metal AmneziaWG 3.1..."
    AWG_ALREADY="$(ssh_sudo "test -f /etc/amnezia/amneziawg/awg0.conf && echo yes || echo no" | tr -d '\r\n')"
    if [[ "$AWG_ALREADY" != "yes" ]]; then
        if [[ -z "$AWG_PORT" ]]; then
            SAVED_PORT="$(ssh_sudo "grep -E '^AWG_PORT=' /opt/awg/awgsetup_cfg.init 2>/dev/null | head -n1 | cut -d= -f2 | tr -d \"'\\\" \\r\\n\" || true")"
            if [[ -n "$SAVED_PORT" ]]; then
                AWG_PORT="$SAVED_PORT"
            else
                while true; do
                    AWG_PORT="$((10000 + RANDOM % 50000))"
                    case "$AWG_PORT" in
                        51820|51821|55424|39743|8443) continue ;;
                        *) break ;;
                    esac
                done
            fi
        fi
        echo "[*] Installing AmneziaWG 3.1 kernel module on UDP port $AWG_PORT (bivlked/amneziawg-installer)..."
        INSTALL_CMD="set -euo pipefail
mkdir -p /opt/vpn-installers
if [ ! -x /opt/vpn-installers/install_amneziawg.sh ]; then
    curl -fsSL -o /opt/vpn-installers/install_amneziawg.sh https://github.com/bivlked/amneziawg-installer/releases/latest/download/install_amneziawg.sh
    chmod +x /opt/vpn-installers/install_amneziawg.sh
fi
bash /opt/vpn-installers/install_amneziawg.sh \
    --yes \
    --no-tweaks \
    --no-reboot \
    --protocol=3.1 \
    --subnet=10.9.0.0/22 \
    --port=${AWG_PORT} \
    --route-all \
    --clients-subdir \
    --conf-dir=/opt/awg"

        # Handle bivlked exit code 75 (reboot required — may happen up to 2 times for kernel + DKMS)
        REBOOT_COUNT=0
        MAX_REBOOTS=3
        while true; do
            if ssh_sudo "$INSTALL_CMD"; then
                RC=0
            else
                RC=$?
            fi
            if [[ "$RC" -eq 0 ]]; then
                break
            elif [[ "$RC" -eq 75 ]]; then
                REBOOT_COUNT=$((REBOOT_COUNT + 1))
                if [[ "$REBOOT_COUNT" -gt "$MAX_REBOOTS" ]]; then
                    echo "[!] Too many reboots ($MAX_REBOOTS) requested by AmneziaWG installer." >&2
                    exit 1
                fi
                echo "[*] Installer requested reboot #${REBOOT_COUNT} (code 75). Rebooting $TARGET and waiting for SSH..."
                ssh_sudo "nohup bash -c 'sleep 2 && reboot' >/dev/null 2>&1 &" || true
                "${SSH_BIN[@]}" "${SSH_OPTS[@]}" -O exit "$TARGET" 2>/dev/null || true
                sleep 12
                for i in $(seq 1 40); do
                    if ssh_remote "echo up" >/dev/null 2>&1; then
                        echo "[*] $TARGET is back online."
                        break
                    fi
                    sleep 5
                    if [[ "$i" -eq 40 ]]; then
                        echo "[!] Timed out waiting for $TARGET after reboot." >&2
                        exit 1
                    fi
                done
                sudo_init
                echo "[*] Resuming AmneziaWG 3.1 installer after reboot #${REBOOT_COUNT}..."
            else
                echo "[!] AmneziaWG 3.1 installer exited with code $RC" >&2
                exit "$RC"
            fi
        done
        # Read actual configured port (in case installer resumed with saved port)
        AWG_PORT="$(ssh_sudo "awg show awg0 listen-port 2>/dev/null || grep -E '^[[:space:]]*ListenPort' /etc/amnezia/amneziawg/awg0.conf | head -n1 | awk -F= '{print \$2}' | tr -d ' \r\n'")"
    else
        AWG_PORT="$(ssh_sudo "awg show awg0 listen-port 2>/dev/null || grep -E '^[[:space:]]*ListenPort' /etc/amnezia/amneziawg/awg0.conf | head -n1 | awk -F= '{print \$2}' | tr -d ' \r\n'")"
        echo "[*] Bare-metal AmneziaWG already installed (UDP port: ${AWG_PORT:-unknown})"
    fi

    echo "[*] Issuing bare-metal AWG 3.1 client configs via gen.sh --baremetal..."
    AWG_GEN_ARGS=("${SUB_SSH_ARGS[@]}" --baremetal --out-dir "$OUT_DIR" --out-name "$OUT_NAME" --out-suffix "_awg")
    [[ "$FORCE" -eq 0 ]] && AWG_GEN_ARGS+=(--skip-existing)
    bash "$SCRIPT_DIR/gen.sh" "${AWG_GEN_ARGS[@]}" "$TARGET" "${USERS[@]}"
else
    echo "[*] Step 4/5: AmneziaWG 3.1 disabled, skipping."
fi

# ============================================================
# Step 5: Firewall (UFW) + AWG Route Allow + Health Check
# ============================================================
echo
echo "[*] Step 5/5: Configuring UFW firewall and running health check..."
SSH_ALLOW_PORT="${SSH_PORT:-}"
ssh_sudo "set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
if ! command -v ufw >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=300 update -qq || true
    apt-get -o DPkg::Lock::Timeout=300 install -y -qq ufw || true
fi
if ! command -v ufw >/dev/null 2>&1; then
    echo '[remote][warn] ufw package is unavailable on this OS image; skipping UFW setup and continuing.'
    exit 0
fi
MAIN_NIC=\"\$(ip -4 route get 1.1.1.1 | awk '{for(i=1;i<=NF;i++) if(\$i==\"dev\") print \$(i+1); exit}')\"

ufw default deny incoming >/dev/null
ufw default allow outgoing >/dev/null

# Detect ALL active SSH ports (explicit -p, sshd -T, and current SSH session) to prevent lockout
SSH_PORTS=\"$(printf '%s' "$SSH_ALLOW_PORT") \$(sshd -T 2>/dev/null | awk '/^port / {print \$2}') \$(awk '{print \$4}' <<< \"\${SSH_CONNECTION:-}\")\"
OPENED_SSH=0
for sp in \$SSH_PORTS; do
    if [[ \"\$sp\" =~ ^[0-9]+$ ]] && [ \"\$sp\" -ge 1 ] && [ \"\$sp\" -le 65535 ]; then
        ufw allow \"\${sp}/tcp\" comment 'SSH' >/dev/null
        OPENED_SSH=1
    fi
done
if [ \"\$OPENED_SSH\" -eq 0 ]; then
    ufw allow 22/tcp comment 'SSH' >/dev/null
fi

if [ "$ENABLE_REALITY" -eq 1 ] || [ "$ENABLE_XHTTP" -eq 1 ]; then
    ufw allow 80/tcp comment 'ACME HTTP' >/dev/null
    ufw allow 443/tcp comment 'VLESS HTTPS' >/dev/null
fi
if [ "$ENABLE_HY2" -eq 1 ]; then
    ufw allow 443/udp comment 'Hysteria 2' >/dev/null
fi

# Preserve any existing custom Hysteria 2 UDP port on already-provisioned servers
for hp in \$(ss -ulnp 2>/dev/null | awk '/hysteria/ {sub(/.*:/, \"\", \$5); print \$5}' | sort -u); do
    if [[ \"\$hp\" =~ ^[0-9]+$ ]]; then
        ufw allow \"\${hp}/udp\" comment 'Hysteria 2 (existing)' >/dev/null
    fi
done

if [ -n $(sq "$AWG_PORT") ]; then
    ufw allow $(sq "$AWG_PORT")/udp comment 'AmneziaWG 3.1' >/dev/null
    ufw route allow in on awg0 out on \"\$MAIN_NIC\" comment 'AWG forward out' >/dev/null || true
    ufw route allow in on \"\$MAIN_NIC\" out on awg0 comment 'AWG forward in' >/dev/null || true
fi
ufw --force enable >/dev/null
"

echo
show_node_status

# ============================================================
# Optional Step 5.5: Server Hardening (run LAST after VPN deploy, before exit)
# ============================================================
if [[ "$ENABLE_HARDEN" -eq 1 ]]; then
    echo
    echo "[*] Running server hardening (harden_node.sh)..."
    HARDEN_ARGS=("${HARDEN_SSH_ARGS[@]}" --alias "$OUT_NAME" --keys-from-host "$NETHER_HOST")
    [[ "$AUTO_YES" -eq 1 ]] && HARDEN_ARGS+=(-y)
    bash "$SCRIPT_DIR/harden_node.sh" "${HARDEN_ARGS[@]}" "$TARGET"
fi

# ============================================================
# Optional Step 6: Upload to subscription-manager (nether2) + buildvpn
# ============================================================
if [[ "$NO_UPLOAD" -eq 1 ]]; then
    echo
    echo "[+] Deploy finished (--no-upload: skipped subscription-manager & buildvpn)."
    echo "[+] Local keys directory: $OUT_DIR/$OUT_NAME"
    ls -lah "$OUT_DIR/$OUT_NAME"
    exit 0
fi

echo
echo "[*] Uploading generated keys to $NETHER_HOST:$DATA_DIR/<user>/$CATEGORY/ (single-stream tar)..."
NETHER_TMP_SSH="$(mktemp -d)"
NETHER_SSH_OPTS=(
    -o ControlMaster=auto
    -o ControlPath="$NETHER_TMP_SSH/mux.sock"
    -o ControlPersist=5m
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=20
    -o ConnectionAttempts=5
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=6
    -o TCPKeepAlive=yes
)

# Stage all files locally so we send all users in ONE resilient SSH connection instead of 100+ round-trips
UPLOAD_STAGE="$NETHER_TMP_SSH/stage"
UPLOAD_TAR="$NETHER_TMP_SSH/upload.tar"
mkdir -p "$UPLOAD_STAGE"
STAGED_COUNT=0

stage_one() {
    local local_file="$1" user="$2" remote_fname="$3"
    [[ -s "$local_file" ]] || return 0
    mkdir -p "$UPLOAD_STAGE/$user/$CATEGORY"
    cp "$local_file" "$UPLOAD_STAGE/$user/$CATEGORY/$remote_fname"
    chmod 600 "$UPLOAD_STAGE/$user/$CATEGORY/$remote_fname"
    STAGED_COUNT=$((STAGED_COUNT + 1))
}

for u in "${USERS[@]}"; do
    [[ "$ENABLE_HY2" -eq 1 ]]     && stage_one "$OUT_DIR/$OUT_NAME/${u}_hy2.txt"   "$u" "$FNAME_HY2"
    [[ "$ENABLE_REALITY" -eq 1 ]] && stage_one "$OUT_DIR/$OUT_NAME/${u}_vless.txt" "$u" "$FNAME_VLESS"
    [[ "$ENABLE_XHTTP" -eq 1 ]]   && stage_one "$OUT_DIR/$OUT_NAME/${u}_xhttp.txt" "$u" "$FNAME_XHTTP"
    [[ "$ENABLE_AWG" -eq 1 ]]     && stage_one "$OUT_DIR/$OUT_NAME/${u}_awg.conf"  "$u" "$FNAME_AWG"
done

if [[ "$STAGED_COUNT" -gt 0 ]]; then
    tar -C "$UPLOAD_STAGE" -cf "$UPLOAD_TAR" .
    REMOTE_UNPACK_CMD="set -euo pipefail
umask 077
STG=\"\$(mktemp -d)\"
trap 'rm -rf \"\$STG\"' EXIT
tar -C \"\$STG\" -xf -
DATA_ROOT=$(sq "$DATA_DIR")
FORCE_FLAG=$(sq "$OVERWRITE_UPLOAD")
cd \"\$STG\"
find . -type f | LC_ALL=C sort | while IFS= read -r rel; do
    rel=\"\${rel#./}\"
    dst=\"\$DATA_ROOT/\$rel\"
    mkdir -p \"\$(dirname \"\$dst\")\"
    if [ \"\$FORCE_FLAG\" != '1' ] && [ -e \"\$dst\" ]; then
        echo \"    [SKIP] \$rel (exists)\"
    else
        mv -f \"\$STG/\$rel\" \"\$dst\"
        chmod 600 \"\$dst\"
        echo \"    [OK] \$rel\"
    fi
done"

    UPLOAD_ATTEMPT=1
    while true; do
        if ssh "${NETHER_SSH_OPTS[@]}" "$NETHER_HOST" "bash -c $(printf '%q' "$REMOTE_UNPACK_CMD")" < "$UPLOAD_TAR"; then
            URC=0
        else
            URC=$?
        fi
        if [[ "$URC" -eq 0 ]]; then
            break
        elif [[ "$URC" -eq 255 && "$UPLOAD_ATTEMPT" -lt 4 ]]; then
            echo "[warn] Upload to $NETHER_HOST dropped (attempt ${UPLOAD_ATTEMPT}/4); retrying in 3s..." >&2
            rm -f "$NETHER_TMP_SSH/mux.sock" 2>/dev/null || true
            sleep 3
            UPLOAD_ATTEMPT=$((UPLOAD_ATTEMPT + 1))
        else
            rm -rf "$NETHER_TMP_SSH"
            exit "$URC"
        fi
    done
else
    echo "[!] No generated key files found to upload."
fi

if [[ "$SKIP_BUILD" -eq 1 ]]; then
    ssh "${NETHER_SSH_OPTS[@]}" -O exit "$NETHER_HOST" 2>/dev/null || true
    rm -rf "$NETHER_TMP_SSH"
    echo "[+] Upload done (--skip-build)."
    exit 0
fi

echo
echo "[*] Running $BUILD_CMD on $NETHER_HOST..."
BUILD_ATTEMPT=1
while true; do
    if ssh "${NETHER_SSH_OPTS[@]}" -tt "$NETHER_HOST" "bash -ic $(sq "cd $(sq "$DATA_DIR") && $BUILD_CMD")"; then
        BRC=0
    else
        BRC=$?
    fi
    if [[ "$BRC" -eq 0 ]]; then
        break
    elif [[ "$BRC" -eq 255 && "$BUILD_ATTEMPT" -lt 4 ]]; then
        echo "[warn] SSH to $NETHER_HOST dropped during $BUILD_CMD (attempt ${BUILD_ATTEMPT}/4); retrying in 3s..." >&2
        rm -f "$NETHER_TMP_SSH/mux.sock" 2>/dev/null || true
        sleep 3
        BUILD_ATTEMPT=$((BUILD_ATTEMPT + 1))
    else
        ssh "${NETHER_SSH_OPTS[@]}" -O exit "$NETHER_HOST" 2>/dev/null || true
        rm -rf "$NETHER_TMP_SSH"
        exit "$BRC"
    fi
done
ssh "${NETHER_SSH_OPTS[@]}" -O exit "$NETHER_HOST" 2>/dev/null || true
rm -rf "$NETHER_TMP_SSH"
