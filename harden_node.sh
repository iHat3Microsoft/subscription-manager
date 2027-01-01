#!/usr/bin/env bash
# harden_node.sh — baseline reproducible SSH + OS security hardening for Ubuntu/Debian VPN nodes.
#
# What it configures:
#   1) Sudo admin user (e.g. admin) with optional NOPASSWD sudo (validated via visudo; auto-installs sudo on minimal Debian 13)
#   2) Multi-device SSH public keys: pulls from subscription host (default: nether2) -> merges ./authorized_keys.local -> fallback ~/.ssh/*.pub -> interactive paste
#   3) Anti-lockout verification: tests key-based SSH login BEFORE disabling root & password SSH!
#   4) SSH hardening drop-in (/etc/ssh/sshd_config.d/00-vpn-hardening.conf — first-match wins over cloud-init) + optional custom port (Ubuntu 24.04 ssh.socket aware)
#   5) Fail2Ban (backend=systemd + python3-systemd for Debian 12/13, banaction=ufw) — lightweight (~20 MB RAM)
#   6) Optional CrowdSec + nftables bouncer (opt-in; recommended for >= 2 GB RAM)
#   7) Unattended security updates (free Debian/Ubuntu security repos, no Ubuntu Pro needed, no auto-reboot) + kernel hardening sysctl + CVE-2026-98432 ipopts guard
#
# Usage:
#   ./harden_node.sh                             # interactive
#   ./harden_node.sh [options] <ssh-target>
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SCRIPT_NAME="$(basename "$0")"

# Optional local gitignored overrides (.deploy.conf)
if [[ -f "$SCRIPT_DIR/.deploy.conf" ]]; then
    # shellcheck disable=SC1091
    source "$SCRIPT_DIR/.deploy.conf"
fi

TARGET=""
SSH_PORT=""
IDENTITY=""
USE_SSHPASS=0

ADMIN_USER=""
DEFAULT_ADMIN_USER="${DEFAULT_ADMIN_USER:-${USER:-admin}}"
NEW_SSH_PORT=""
NOPASSWD_SUDO=0
ADMIN_SUDO_PASS=""
KEYS_FILE=""
KEYS_FROM_HOST="${KEYS_FROM_HOST:-${SUB_HOST:-${NETHER_HOST:-nether2}}}"
USE_REMOTE_KEYS=1
TEST_IDENTITY=""
ENABLE_FAIL2BAN=1
ENABLE_CROWDSEC=0
ENABLE_UNATTENDED=1
ENABLE_SYSCTL=1
LOCKDOWN_SSH=1
FORCE_LOCKDOWN=0
ALIAS_NAME=""
AUTO_YES=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage:
  $SCRIPT_NAME [options] <ssh-target>

Examples:
  $SCRIPT_NAME --password root@203.0.113.10
  $SCRIPT_NAME --admin-user admin --new-ssh-port 22 --keys-file ./authorized_keys.local --password root@203.0.113.10

Options:
  --admin-user USER     Sudo user to create/configure (default prompt: current \$USER)
  --new-ssh-port PORT   SSH port after hardening (default: keep current port)
  --sudo-password       Require password for sudo (DEFAULT; prompts for password)
  --nopasswd-sudo       Allow passwordless sudo (opt-in only; less secure)
  --keys-file PATH      File with SSH public keys (one per line; overrides auto-discovery)
  --keys-from-host HOST Pull ~/.ssh/authorized_keys from this SSH alias first (default: ${KEYS_FROM_HOST})
  --no-remote-keys      Skip pulling authorized_keys from ${KEYS_FROM_HOST}
  --test-identity PATH  Private key path to use for anti-lockout SSH key verification
  --no-fail2ban         Skip Fail2Ban installation
  --crowdsec            Install CrowdSec + nftables firewall bouncer (recommended >= 2 GB RAM)
  --no-unattended       Skip unattended-upgrades security auto-updates
  --no-sysctl           Skip kernel network hardening sysctl
  --keep-ssh-auth       Do NOT disable root/password SSH (install keys, fail2ban, sysctl only)
  --force-lockdown      Disable root/password SSH even if local key verification cannot connect
  --alias NAME          Alias name for printed ~/.ssh/config snippet
  -i, --identity PATH   SSH private key for initial connection
  -p, --port PORT       Current SSH port
  --password            Use sshpass with SSHPASS env var (or prompt)
  -y, --yes             Non-interactive confirmation
  --dry-run             Show plan without modifying remote server
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --admin-user)     ADMIN_USER="${2:?missing user}"; shift 2 ;;
        --new-ssh-port)   NEW_SSH_PORT="${2:?missing port}"; shift 2 ;;
        --sudo-password)  NOPASSWD_SUDO=0; shift ;;
        --nopasswd-sudo)  NOPASSWD_SUDO=1; shift ;;
        --keys-file)      KEYS_FILE="${2:?missing keys file}"; shift 2 ;;
        --keys-from-host) KEYS_FROM_HOST="${2:?missing host}"; USE_REMOTE_KEYS=1; shift 2 ;;
        --no-remote-keys) USE_REMOTE_KEYS=0; shift ;;
        --test-identity)  TEST_IDENTITY="${2:?missing test identity}"; shift 2 ;;
        --no-fail2ban)    ENABLE_FAIL2BAN=0; shift ;;
        --crowdsec)       ENABLE_CROWDSEC=1; shift ;;
        --no-unattended)  ENABLE_UNATTENDED=0; shift ;;
        --no-sysctl)      ENABLE_SYSCTL=0; shift ;;
        --keep-ssh-auth)  LOCKDOWN_SSH=0; shift ;;
        --force-lockdown) FORCE_LOCKDOWN=1; shift ;;
        --alias)          ALIAS_NAME="${2:?missing alias}"; shift 2 ;;
        -i|--identity)    IDENTITY="${2:?missing identity}"; shift 2 ;;
        -p|--port)        SSH_PORT="${2:?missing port}"; shift 2 ;;
        --password)       USE_SSHPASS=1; shift ;;
        -y|--yes)         AUTO_YES=1; shift ;;
        --dry-run)        DRY_RUN=1; shift ;;
        -h|--help)        usage; exit 0 ;;
        -*)
            echo "[!] Unknown option: $1" >&2; usage >&2; exit 1 ;;
        *)
            if [[ -z "$TARGET" ]]; then
                TARGET="$1"; shift
            else
                echo "[!] Unexpected argument: $1" >&2; usage >&2; exit 1
            fi ;;
    esac
done

have_tty() { [[ -t 0 ]] || [[ -e /dev/tty ]]; }

read_prompt() {
    local prompt="$1" reply=""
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

if [[ -z "$TARGET" ]]; then
    ask TARGET "SSH-алиас или root@IP / IP для защиты"
fi
if [[ -z "$TARGET" ]]; then
    echo "[!] Target required." >&2
    exit 1
fi
if [[ "$TARGET" =~ ^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$ ]]; then
    TARGET="root@${TARGET}"
fi

if [[ "$USE_SSHPASS" -eq 0 && -z "$IDENTITY" && "$TARGET" == *@* && "$AUTO_YES" -eq 0 ]] && have_tty; then
    if [[ -z "$SSH_PORT" ]]; then
        p_in="$(read_prompt "Текущий SSH-порт [22]: ")"
        [[ -n "$p_in" && "$p_in" != "22" ]] && SSH_PORT="$p_in"
    fi
    auth_in="$(read_prompt "Вход по SSH-паролю? [Y/n]: ")"
    [[ ! "$auth_in" =~ ^[Nn] ]] && USE_SSHPASS=1
fi

if [[ "$USE_SSHPASS" -eq 1 ]]; then
    if ! command -v sshpass >/dev/null 2>&1; then
        echo "[!] sshpass not found locally" >&2
        exit 1
    fi
    if [[ -z "${SSHPASS:-}" ]]; then
        if [[ -t 0 ]]; then
            read -rsp "SSH password for $TARGET: " SSHPASS; echo
        elif [[ -e /dev/tty ]]; then
            read -rsp "SSH password for $TARGET: " SSHPASS </dev/tty; echo >/dev/tty
        else
            echo "[!] Set SSHPASS env var." >&2; exit 1
        fi
        export SSHPASS
    fi
    SSH_BIN=(sshpass -e ssh)
    SCP_BIN=(sshpass -e scp)
else
    SSH_BIN=(ssh)
    SCP_BIN=(scp)
fi

while true; do
    ask ADMIN_USER "ЛОГИН (имя) нового sudo-пользователя (НЕ пароль! Enter = $DEFAULT_ADMIN_USER)" "$DEFAULT_ADMIN_USER"
    if [[ "$ADMIN_USER" =~ ^[a-z_][a-z0-9_-]{0,31}$ ]]; then
        break
    fi
    echo "[!] Некорректный Linux-логин (только латиница, цифры, _ и -). Попробуйте ещё раз." >&2
    ADMIN_USER=""
    if [[ "$AUTO_YES" -eq 1 ]] || ! have_tty; then
        exit 1
    fi
done

if [[ "$NOPASSWD_SUDO" -eq 0 && "$AUTO_YES" -eq 0 ]] && have_tty; then
    echo
    echo "[*] Задайте пароль для sudo-пользователя '$ADMIN_USER' (SSH по паролю будет ОТКЛЮЧЁН — пароль нужен только для sudo):"
    while true; do
        if [[ -t 0 ]]; then
            read -rsp "Пароль для sudo ($ADMIN_USER): " ADMIN_SUDO_PASS; echo
            read -rsp "Повторите пароль ($ADMIN_USER): " ADMIN_SUDO_PASS2; echo
        else
            read -rsp "Пароль для sudo ($ADMIN_USER): " ADMIN_SUDO_PASS </dev/tty; echo >/dev/tty
            read -rsp "Повторите пароль ($ADMIN_USER): " ADMIN_SUDO_PASS2 </dev/tty; echo >/dev/tty
        fi
        if [[ -z "$ADMIN_SUDO_PASS" ]]; then
            echo "[!] Пароль не может быть пустым."
        elif [[ "$ADMIN_SUDO_PASS" != "$ADMIN_SUDO_PASS2" ]]; then
            echo "[!] Пароли не совпадают, попробуйте ещё раз."
        else
            break
        fi
    done
fi

CUR_SSH_PORT="${SSH_PORT:-22}"
if [[ -z "$NEW_SSH_PORT" ]]; then
    if [[ "$AUTO_YES" -eq 0 ]] && have_tty; then
        ask NEW_SSH_PORT "SSH-порт после защиты (Enter = оставить $CUR_SSH_PORT)" "$CUR_SSH_PORT"
    else
        NEW_SSH_PORT="$CUR_SSH_PORT"
    fi
fi

if [[ "$AUTO_YES" -eq 0 ]] && have_tty; then
    echo
    echo "Опции защиты сервера (нажми номер чтобы переключить, Enter — дальше):"
    while true; do
        printf '  [%s] 1. Отключить root и парольный SSH (только после проверки ключа!)\n' "$([[ "$LOCKDOWN_SSH" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 2. Fail2Ban для SSH (лёгкий, ~20 МБ RAM)\n' "$([[ "$ENABLE_FAIL2BAN" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 3. CrowdSec + nftables bouncer (тяжелее, лучше от 2 ГБ RAM)\n' "$([[ "$ENABLE_CROWDSEC" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 4. Unattended security updates (без авто-ребута)\n' "$([[ "$ENABLE_UNATTENDED" -eq 1 ]] && echo x || echo ' ')"
        printf '  [%s] 5. Kernel network hardening (sysctl + CVE-2026-98432 guard)\n' "$([[ "$ENABLE_SYSCTL" -eq 1 ]] && echo x || echo ' ')"
        t="$(read_prompt "Переключить [1-5] или Enter: ")"
        case "$t" in
            1) LOCKDOWN_SSH=$((1 - LOCKDOWN_SSH)) ;;
            2) ENABLE_FAIL2BAN=$((1 - ENABLE_FAIL2BAN)) ;;
            3) ENABLE_CROWDSEC=$((1 - ENABLE_CROWDSEC)) ;;
            4) ENABLE_UNATTENDED=$((1 - ENABLE_UNATTENDED)) ;;
            5) ENABLE_SYSCTL=$((1 - ENABLE_SYSCTL)) ;;
            "") break ;;
            *) echo "[!] Введите 1-5 или Enter." ;;
        esac
    done
fi

# ============================================================
# Collect SSH public keys (ONLY public keys — NEVER private!)
# Priority:
#   1) --keys-file (explicit override)
#   2) Pull ~/.ssh/authorized_keys from $KEYS_FROM_HOST (default: nether2)
#   3) Merge ./authorized_keys.local or ./ops/authorized_keys.local (if present)
#   4) Fallback: ~/.ssh/*.pub (public keys only, same as ssh-copy-id)
#   5) Fallback: interactive paste
# ============================================================
TMPDIR="$(mktemp -d)"
trap 'rm -rf "$TMPDIR"' EXIT

PUBKEYS_FILE="$TMPDIR/collected_authorized_keys"
: > "$PUBKEYS_FILE"

# Strict match: only clean standard public keys (skips comments and forced-command entries like deploy-bot)
KEY_REGEX='^(ssh-(ed25519|rsa|dss)|ecdsa-sha2-nistp(256|384|521)|sk-ssh-ed25519@openssh\.com|sk-ecdsa-sha2-nistp256@openssh\.com)[[:space:]]+[A-Za-z0-9+/=]+'

append_valid_keys() {
    local src="$1"
    [[ -f "$src" ]] || return 0
    grep -E "$KEY_REGEX" "$src" >> "$PUBKEYS_FILE" 2>/dev/null || true
}

KEY_SOURCES=()

if [[ -n "$KEYS_FILE" ]]; then
    if [[ ! -f "$KEYS_FILE" ]]; then
        echo "[!] Keys file not found: $KEYS_FILE" >&2
        exit 1
    fi
    append_valid_keys "$KEYS_FILE"
    KEY_SOURCES+=("$KEYS_FILE")
else
    # 1) Pull authorized_keys from subscription host (nether2) if enabled & reachable
    if [[ "$USE_REMOTE_KEYS" -eq 1 && -n "$KEYS_FROM_HOST" ]]; then
        REMOTE_AK_TMP="$TMPDIR/remote_authorized_keys"
        echo "[*] Fetching SSH public keys from ${KEYS_FROM_HOST}:~/.ssh/authorized_keys..."
        REMOTE_FETCH_OPTS=(-o ConnectTimeout=6 -o StrictHostKeyChecking=accept-new)
        if [[ "$AUTO_YES" -eq 1 ]] || ! have_tty; then
            REMOTE_FETCH_OPTS+=(-o BatchMode=yes)
        fi
        if ssh "${REMOTE_FETCH_OPTS[@]}" "$KEYS_FROM_HOST" "cat ~/.ssh/authorized_keys 2>/dev/null" > "$REMOTE_AK_TMP" 2>/dev/null; then
            BEFORE_CNT="$(wc -l < "$PUBKEYS_FILE" | tr -d ' ')"
            append_valid_keys "$REMOTE_AK_TMP"
            AFTER_CNT="$(wc -l < "$PUBKEYS_FILE" | tr -d ' ')"
            if [[ "$AFTER_CNT" -gt "$BEFORE_CNT" ]]; then
                KEY_SOURCES+=("${KEYS_FROM_HOST}:~/.ssh/authorized_keys ($((AFTER_CNT - BEFORE_CNT)))")
            else
                echo "[!] ${KEYS_FROM_HOST}:~/.ssh/authorized_keys returned no standard public keys, trying local fallbacks..."
            fi
        else
            echo "[!] Could not reach ${KEYS_FROM_HOST} for authorized_keys, falling back to local keys..."
        fi
    fi

    # 2) Also merge local gitignored authorized_keys.local if present
    for candidate in "$SCRIPT_DIR/authorized_keys.local" "$SCRIPT_DIR/ops/authorized_keys.local"; do
        if [[ -s "$candidate" ]]; then
            append_valid_keys "$candidate"
            KEY_SOURCES+=("$candidate")
        fi
    done

    # 3) Fallback to ~/.ssh/*.pub (public keys only, just like ssh-copy-id)
    if [[ ! -s "$PUBKEYS_FILE" ]]; then
        shopt -s nullglob
        for pubf in "$HOME/.ssh/"*.pub; do
            append_valid_keys "$pubf"
            KEY_SOURCES+=("$pubf")
        done
        shopt -u nullglob
    fi
fi

# Deduplicate keys preserving order
if [[ -s "$PUBKEYS_FILE" ]]; then
    awk '!seen[$0]++' "$PUBKEYS_FILE" > "${PUBKEYS_FILE}.dedup"
    mv "${PUBKEYS_FILE}.dedup" "$PUBKEYS_FILE"
fi

KEY_COUNT="$(wc -l < "$PUBKEYS_FILE" | tr -d ' ')"

if [[ "$KEY_COUNT" -eq 0 && "$AUTO_YES" -eq 0 ]] && have_tty; then
    echo
    echo "[*] Файл ./authorized_keys.local не найден и ~/.ssh/*.pub пуст."
    echo "    Вставьте публичные SSH-ключи (по одному на строку, пустая строка — конец):"
    while true; do
        line="$(read_prompt "> ")"
        [[ -z "$line" ]] && break
        if printf '%s\n' "$line" | grep -qE "$KEY_REGEX"; then
            printf '%s\n' "$line" >> "$PUBKEYS_FILE"
        else
            echo "[!] Строка не похожа на публичный SSH-ключ (нужен ssh-ed25519 / ssh-rsa / ecdsa-...)."
        fi
    done
    KEY_COUNT="$(wc -l < "$PUBKEYS_FILE" | tr -d ' ')"
fi

if [[ "$KEY_COUNT" -eq 0 ]]; then
    echo "[!] Не найдено ни одного валидного публичного SSH-ключа!" >&2
    echo "    Создайте ./authorized_keys.local (см. ops/authorized_keys.example) или передайте --keys-file." >&2
    exit 1
fi

echo
echo "========================================="
echo " Server Hardening Plan"
echo "   Target:         $TARGET"
echo "   Admin user:     $ADMIN_USER (sudo NOPASSWD=$([[ "$NOPASSWD_SUDO" -eq 1 ]] && echo yes || echo no))"
echo "   SSH public keys: $KEY_COUNT key(s) from: ${KEY_SOURCES[*]:-interactive}"
echo "   SSH port:       $CUR_SSH_PORT -> $NEW_SSH_PORT"
echo "   SSH lockdown:   $([[ "$LOCKDOWN_SSH" -eq 1 ]] && echo 'YES (disable root + password after key verify)' || echo 'NO (--keep-ssh-auth)')"
echo "   Fail2Ban:       $([[ "$ENABLE_FAIL2BAN" -eq 1 ]] && echo YES || echo NO)"
echo "   CrowdSec:       $([[ "$ENABLE_CROWDSEC" -eq 1 ]] && echo YES || echo NO)"
echo "   Unattended upd: $([[ "$ENABLE_UNATTENDED" -eq 1 ]] && echo YES || echo NO)"
echo "   Kernel sysctl:  $([[ "$ENABLE_SYSCTL" -eq 1 ]] && echo YES || echo NO)"
echo "========================================="
echo

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Exiting without changes."
    exit 0
fi

if [[ "$AUTO_YES" -eq 0 ]] && have_tty; then
    c="$(read_prompt "Применить защиту на $TARGET? [Y/n]: ")"
    [[ "$c" =~ ^[Nn] ]] && { echo "[*] Aborted."; exit 0; }
fi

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
[[ -n "$SSH_PORT" ]] && { SSH_OPTS+=(-p "$SSH_PORT"); SCP_OPTS+=(-P "$SSH_PORT"); }
[[ -n "$IDENTITY" ]] && { SSH_OPTS+=(-i "$IDENTITY"); SCP_OPTS+=(-i "$IDENTITY"); }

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
scp_to_remote() {
    local attempt=1 rc=0
    while true; do
        if "${SCP_BIN[@]}" "${SCP_OPTS[@]}" "$1" "$TARGET:$2"; then
            rc=0
        else
            rc=$?
        fi
        if [[ "$rc" -eq 0 || "$attempt" -ge 4 ]]; then
            return "$rc"
        fi
        echo "[warn] SCP transfer dropped (attempt ${attempt}/4); retrying in 3s..." >&2
        rm -f "$TMPDIR"/ssh_mux_* 2>/dev/null || true
        sleep 3
        attempt=$((attempt + 1))
    done
}

sq() { printf "'"; printf "%s" "$1" | sed "s/'/'\\\\''/g"; printf "'"; }

REMOTE_IS_ROOT=0
SUDO_NOPASSWD=0
SUDO_PASS=""

sudo_init() {
    if [[ "$(ssh_remote "id -u" 2>/dev/null | tr -d '\r\n')" == "0" ]]; then
        REMOTE_IS_ROOT=1; SUDO_NOPASSWD=1; return 0
    fi
    if ssh_remote "sudo -n true" 2>/dev/null; then
        SUDO_NOPASSWD=1; return 0
    fi
    if [[ -t 0 ]]; then
        read -rsp "[sudo] password for $TARGET: " SUDO_PASS; echo
    elif [[ -e /dev/tty ]]; then
        read -rsp "[sudo] password for $TARGET: " SUDO_PASS </dev/tty; echo >/dev/tty
    else
        echo "[!] sudo requires a password on $TARGET" >&2; exit 1
    fi
    printf '%s\n' "$SUDO_PASS" | ssh_remote "sudo -S true" 2>/dev/null || { echo "[!] sudo auth failed" >&2; exit 1; }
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

ssh_remote "true"
sudo_init

# Resolve bare host/IP for key verification and ~/.ssh/config snippet
HOST_ONLY="${TARGET#*@}"
RESOLVED_HOST="$(ssh -G "$TARGET" 2>/dev/null | awk '/^hostname / {print $2; exit}' | tr -d '\r\n' || true)"
[[ -z "$RESOLVED_HOST" ]] && RESOLVED_HOST="$HOST_ONLY"

# 1. Create sudo admin user + install authorized_keys (append & deduplicate)
echo "[*] 1/5: Creating sudo user '$ADMIN_USER' and installing $KEY_COUNT public key(s)..."
REMOTE_KEYS_TMP="/tmp/vpn_auth_keys_$$"
scp_to_remote "$PUBKEYS_FILE" "$REMOTE_KEYS_TMP"

ssh_sudo "set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
# Minimal Debian 13 images may ship without sudo preinstalled
if ! command -v sudo >/dev/null 2>&1 || ! getent group sudo >/dev/null 2>&1; then
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    apt-get -o DPkg::Lock::Timeout=300 install -y -qq sudo
fi
ADMIN=$(sq "$ADMIN_USER")
if ! id \"\$ADMIN\" >/dev/null 2>&1; then
    if command -v adduser >/dev/null 2>&1; then
        adduser --disabled-password --gecos '' \"\$ADMIN\"
    else
        useradd -m -s /bin/bash \"\$ADMIN\"
        usermod -p '*' \"\$ADMIN\"
    fi
fi
usermod -aG sudo \"\$ADMIN\"
HOME_DIR=\"\$(getent passwd \"\$ADMIN\" | cut -d: -f6)\"
install -d -m 700 -o \"\$ADMIN\" -g \"\$ADMIN\" \"\$HOME_DIR/.ssh\"
touch \"\$HOME_DIR/.ssh/authorized_keys\"
cat $(sq "$REMOTE_KEYS_TMP") >> \"\$HOME_DIR/.ssh/authorized_keys\"
awk '!seen[\$0]++' \"\$HOME_DIR/.ssh/authorized_keys\" > \"\$HOME_DIR/.ssh/authorized_keys.tmp\"
mv \"\$HOME_DIR/.ssh/authorized_keys.tmp\" \"\$HOME_DIR/.ssh/authorized_keys\"
chown \"\$ADMIN:\$ADMIN\" \"\$HOME_DIR/.ssh/authorized_keys\"
chmod 600 \"\$HOME_DIR/.ssh/authorized_keys\"
rm -f $(sq "$REMOTE_KEYS_TMP")

if [ $(sq "$NOPASSWD_SUDO") = '1' ]; then
    echo \"\$ADMIN ALL=(ALL) NOPASSWD:ALL\" > \"/etc/sudoers.d/90-\${ADMIN}\"
    chmod 440 \"/etc/sudoers.d/90-\${ADMIN}\"
    visudo -cf \"/etc/sudoers.d/90-\${ADMIN}\" >/dev/null
else
    rm -f \"/etc/sudoers.d/90-\${ADMIN}\"
fi
"

if [[ "$NOPASSWD_SUDO" -eq 0 && -n "$ADMIN_SUDO_PASS" ]]; then
    echo "[*] Setting sudo password for '$ADMIN_USER'..."
    REMOTE_CPW_TMP="/tmp/.vpn_cpw_$$"
    printf '%s:%s\n' "$ADMIN_USER" "$ADMIN_SUDO_PASS" | ssh_remote "umask 077; cat > $(sq "$REMOTE_CPW_TMP")"
    ssh_sudo "trap 'rm -f $(sq "$REMOTE_CPW_TMP")' EXIT; chpasswd < $(sq "$REMOTE_CPW_TMP")"
fi

# 2. If changing SSH port, open new port in UFW BEFORE touching sshd
if [[ "$NEW_SSH_PORT" != "$CUR_SSH_PORT" ]]; then
    echo "[*] Pre-opening new SSH port $NEW_SSH_PORT/tcp in UFW..."
    ssh_sudo "if command -v ufw >/dev/null 2>&1; then ufw allow $(sq "$NEW_SSH_PORT")/tcp comment 'SSH hardened' >/dev/null || true; fi"
fi

# Detect IdentityFile from $KEYS_FROM_HOST (e.g. nether2) at runtime for verification & ~/.ssh/config snippet
DETECTED_IDENTITY=""
if [[ -n "$TEST_IDENTITY" ]]; then
    DETECTED_IDENTITY="$TEST_IDENTITY"
elif [[ -n "$IDENTITY" ]]; then
    DETECTED_IDENTITY="$IDENTITY"
elif [[ "$USE_REMOTE_KEYS" -eq 1 && -n "$KEYS_FROM_HOST" ]]; then
    CANDIDATE_ID="$(ssh -G "$KEYS_FROM_HOST" 2>/dev/null | awk '/^identityfile / {print $2}' | while read -r p; do
        p_exp="${p/#\~/$HOME}"
        if [[ -f "$p_exp" ]]; then
            printf '%s\n' "$p"
            break
        fi
    done)"
    [[ -n "$CANDIDATE_ID" ]] && DETECTED_IDENTITY="$CANDIDATE_ID"
fi

# 3. Anti-lockout verification: prove key-based login as $ADMIN_USER works BEFORE disabling root/password!
KEY_VERIFIED=0
if [[ "$LOCKDOWN_SSH" -eq 1 ]]; then
    echo "[*] 2/5: Verifying key-based SSH login as ${ADMIN_USER}@${RESOLVED_HOST}:${CUR_SSH_PORT}..."
    VERIFY_OPTS=(
        -o PasswordAuthentication=no
        -o KbdInteractiveAuthentication=no
        -o PubkeyAuthentication=yes
        -o StrictHostKeyChecking=accept-new
        -o ConnectTimeout=15
        -p "$CUR_SSH_PORT"
    )
    if ! have_tty || [[ "$AUTO_YES" -eq 1 ]]; then
        VERIFY_OPTS+=(-o BatchMode=yes)
    fi
    if [[ -n "$DETECTED_IDENTITY" ]]; then
        VERIFY_OPTS+=(-i "${DETECTED_IDENTITY/#\~/$HOME}" -o IdentitiesOnly=yes)
    fi

    if ssh "${VERIFY_OPTS[@]}" "${ADMIN_USER}@${RESOLVED_HOST}" "echo key_ok && sudo -n true 2>/dev/null && echo sudo_ok || echo sudo_pw" | grep -q "key_ok"; then
        KEY_VERIFIED=1
        echo "[+] Key-based SSH login as ${ADMIN_USER} VERIFIED!"
    else
        echo "[!] WARNING: Could not verify key-based login from THIS machine as ${ADMIN_USER}@${RESOLVED_HOST}:${CUR_SSH_PORT}." >&2
        if [[ "$FORCE_LOCKDOWN" -eq 1 ]]; then
            echo "[!] --force-lockdown set: proceeding with SSH lockdown anyway." >&2
            KEY_VERIFIED=1
        else
            echo "[!] Refusing to disable root/password SSH to prevent lockout!" >&2
            if [[ -n "$DETECTED_IDENTITY" ]]; then
                echo "    Test manually: ssh -i ${DETECTED_IDENTITY} -o IdentitiesOnly=yes -p $CUR_SSH_PORT ${ADMIN_USER}@${RESOLVED_HOST}" >&2
            else
                echo "    Test manually: ssh -p $CUR_SSH_PORT ${ADMIN_USER}@${RESOLVED_HOST}" >&2
            fi
            echo "    Once confirmed, re-run with --force-lockdown (or after adding key to ssh-agent)." >&2
        fi
    fi

    if [[ "$KEY_VERIFIED" -eq 1 ]]; then
        echo "[*] Applying SSH hardening drop-in (/etc/ssh/sshd_config.d/00-vpn-hardening.conf)..."
        ssh_sudo "set -euo pipefail
mkdir -p /etc/ssh/sshd_config.d
rm -f /etc/ssh/sshd_config.d/99-vpn-hardening.conf
# 00- prefix ensures first-match precedence over cloud-init (50-cloud-init.conf) on Ubuntu & Debian
cat > /etc/ssh/sshd_config.d/00-vpn-hardening.conf <<'SSHD'
# Managed by subscription-manager (harden_node.sh)
Port ${NEW_SSH_PORT}
PermitRootLogin no
PasswordAuthentication no
KbdInteractiveAuthentication no
PubkeyAuthentication yes
PermitEmptyPasswords no
MaxAuthTries 3
X11Forwarding no
AllowUsers ${ADMIN_USER}
SSHD
chmod 600 /etc/ssh/sshd_config.d/00-vpn-hardening.conf

# Ubuntu 24.04 uses ssh.socket by default (hardcoded ListenStream=22); switch cleanly if port != 22
if [ $(sq "$NEW_SSH_PORT") != '22' ] && systemctl list-unit-files ssh.socket >/dev/null 2>&1; then
    mkdir -p /etc/systemd/system/ssh.socket.d
    cat > /etc/systemd/system/ssh.socket.d/override.conf <<SOCK
[Socket]
ListenStream=
ListenStream=${NEW_SSH_PORT}
SOCK
    systemctl daemon-reload
fi

sshd -t
if systemctl is-active --quiet ssh.socket 2>/dev/null && [ $(sq "$NEW_SSH_PORT") != '22' ]; then
    systemctl restart ssh.socket ssh.service
else
    systemctl reload ssh 2>/dev/null || systemctl reload sshd 2>/dev/null || systemctl restart ssh
fi
"
        echo "[+] SSH hardened: root & password auth DISABLED (port $NEW_SSH_PORT, user $ADMIN_USER)."
    fi
else
    echo "[*] 2/5: Skipping SSH lockdown (--keep-ssh-auth)."
fi

# 4. Fail2Ban & optional CrowdSec
if [[ "$ENABLE_FAIL2BAN" -eq 1 ]]; then
    echo "[*] 3/5: Installing and configuring Fail2Ban (backend=systemd, ufw)..."
    ssh_sudo "set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=300 update -qq
# python3-systemd is required on Debian 12/13 where /var/log/auth.log does not exist (journald-only)
apt-get -o DPkg::Lock::Timeout=300 install -y -qq fail2ban python3-systemd
mkdir -p /etc/fail2ban/jail.d
BANACTION=nftables-multiport
command -v ufw >/dev/null 2>&1 && ufw status 2>/dev/null | grep -q 'Status: active' && BANACTION=ufw
cat > /etc/fail2ban/jail.d/99-vpn-sshd.local <<F2B
[sshd]
enabled = true
backend = systemd
port = ${NEW_SSH_PORT}
banaction = \${BANACTION}
maxretry = 5
findtime = 10m
bantime = 1h
F2B
systemctl enable fail2ban
systemctl restart fail2ban
sleep 1
fail2ban-client status sshd || true
"
else
    echo "[*] 3/5: Fail2Ban skipped."
fi

if [[ "$ENABLE_CROWDSEC" -eq 1 ]]; then
    echo "[*] Installing CrowdSec + nftables firewall bouncer..."
    ssh_sudo "set -euo pipefail
RAM_MB=\$(awk '/MemTotal/ {printf \"%d\", \$2/1024}' /proc/meminfo)
if [ \"\$RAM_MB\" -lt 1536 ]; then
    echo \"[remote][warn] RAM=\${RAM_MB}MB (< 1.5 GB): CrowdSec may add ~150-250 MB memory overhead.\"
fi
export DEBIAN_FRONTEND=noninteractive
curl -fsSL https://install.crowdsec.net | sh
apt-get -o DPkg::Lock::Timeout=300 update -qq
apt-get -o DPkg::Lock::Timeout=300 install -y -qq crowdsec crowdsec-firewall-bouncer-nftables
systemctl enable --now crowdsec crowdsec-firewall-bouncer
"
fi

# 5. Unattended security updates + Kernel network hardening sysctl + CVE-2026-98432 guard
echo "[*] 4/5: Applying unattended security updates & kernel network hardening..."
if [[ "$ENABLE_UNATTENDED" -eq 1 ]]; then
    ssh_sudo "set -euo pipefail
export DEBIAN_FRONTEND=noninteractive
apt-get -o DPkg::Lock::Timeout=300 update -qq
apt-get -o DPkg::Lock::Timeout=300 install -y -qq unattended-upgrades
cat > /etc/apt/apt.conf.d/20auto-upgrades <<'AUTOUP'
APT::Periodic::Update-Package-Lists \"1\";
APT::Periodic::Unattended-Upgrade \"1\";
AUTOUP
cat > /etc/apt/apt.conf.d/51-vpn-unattended-no-reboot <<'UUP'
Unattended-Upgrade::Automatic-Reboot \"false\";
Unattended-Upgrade::Remove-Unused-Dependencies \"true\";
UUP
dpkg-reconfigure -f noninteractive unattended-upgrades 2>/dev/null || true
"
fi

if [[ "$ENABLE_SYSCTL" -eq 1 ]]; then
    ssh_sudo "set -euo pipefail
cat > /etc/sysctl.d/99-vpn-hardening.conf <<'SYSCTL'
net.ipv4.tcp_syncookies = 1
net.ipv4.conf.all.rp_filter = 2
net.ipv4.conf.default.rp_filter = 2
net.ipv4.conf.all.accept_redirects = 0
net.ipv4.conf.default.accept_redirects = 0
net.ipv4.conf.all.send_redirects = 0
net.ipv4.conf.default.send_redirects = 0
net.ipv4.conf.all.accept_source_route = 0
net.ipv4.conf.default.accept_source_route = 0
net.ipv4.icmp_echo_ignore_broadcasts = 1
net.ipv4.icmp_ignore_bogus_error_responses = 1
net.ipv4.conf.all.log_martians = 1
SYSCTL
sysctl -p /etc/sysctl.d/99-vpn-hardening.conf >/dev/null 2>&1 || true

# Apply bivlked CVE-2026-98432 IP-options guard if AWG installer is present
if [ -x /opt/vpn-installers/install_amneziawg.sh ]; then
    bash /opt/vpn-installers/install_amneziawg.sh --ipopts-guard || true
fi
"
fi

# 6. Print ~/.ssh/config snippet and optionally append it safely
SNIPPET_ALIAS="${ALIAS_NAME:-$RESOLVED_HOST}"
SNIPPET_BLOCK="Host ${SNIPPET_ALIAS}
    HostName ${RESOLVED_HOST}
    User ${ADMIN_USER}
    Port ${NEW_SSH_PORT}"
if [[ -n "$DETECTED_IDENTITY" ]]; then
    SNIPPET_BLOCK="${SNIPPET_BLOCK}
    IdentityFile ${DETECTED_IDENTITY}
    IdentitiesOnly yes"
fi

echo
echo "========================================="
echo " [+] Hardening complete!"
echo "========================================="
echo "Готовый блок для ~/.ssh/config:"
echo
printf '%s\n\n' "$SNIPPET_BLOCK"

if [[ "$AUTO_YES" -eq 0 ]] && have_tty; then
    add_alias="$(read_prompt "Добавить этот блок в ~/.ssh/config? [Y/n]: ")"
    if [[ ! "$add_alias" =~ ^[Nn] ]]; then
        mkdir -p "$HOME/.ssh"
        chmod 700 "$HOME/.ssh"
        touch "$HOME/.ssh/config"
        chmod 600 "$HOME/.ssh/config"
        if grep -qE "^[[:space:]]*Host[[:space:]]+${SNIPPET_ALIAS}([[:space:]]|\$)" "$HOME/.ssh/config" 2>/dev/null; then
            echo "[!] Алиас '${SNIPPET_ALIAS}' уже есть в ~/.ssh/config — не дублирую."
        else
            printf '\n%s\n' "$SNIPPET_BLOCK" >> "$HOME/.ssh/config"
            echo "[+] Алиас '${SNIPPET_ALIAS}' добавлен в ~/.ssh/config (проверка: ssh ${SNIPPET_ALIAS})"
        fi
    fi
fi
