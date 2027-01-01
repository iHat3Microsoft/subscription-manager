#!/usr/bin/env bash
# gen_vless_native.sh — bare-metal Xray-core + Nginx + Let's Encrypt deployer and
# per-user VLESS key generator (Akiyamov/xray-vps-setup topology without Docker/Marzban).
#
# Supports two modern anti-TSPU VLESS variants on a single domain & TCP port 443:
#   1) VLESS + REALITY + XHTTP (Self-Steal -> Nginx 127.0.0.1:4123 PROXY protocol, HTTP/2 xmux, no TLS-in-TLS)
#   2) VLESS + TLS + XHTTP (Nginx TLS -> local Xray 127.0.0.1:4111 on secret path, HTTP/2 xmux, universal Mihomo)
# Also serves the dummy website on 127.0.0.1:4124 (HTTP) for Hysteria 2 masquerade
# and installs a certbot deploy hook copying certs to /etc/hysteria/.
#
# Usage:
#   ./gen_vless_native.sh [options] --domain example.com <ssh-target> <user... | prefix:count>
set -euo pipefail

SCRIPT_NAME=$(basename "$0")

OUT_DIR="./out_keys"
OUT_NAME=""
LABEL=""
SPEED=""
IDENTITY=""
SSH_PORT=""
USE_SSHPASS=0

DOMAIN=""
EMAIL=""
ENABLE_REALITY=1
ENABLE_XHTTP=1
WITH_HY2=0
FORCE=0
SKIP_EXISTING=0
DRY_RUN=0

usage() {
    cat <<EOF
Usage:
  $SCRIPT_NAME [options] --domain DOMAIN <ssh-target> <user... | prefix:count>

Examples:
  $SCRIPT_NAME --domain node.example.com root@203.0.113.10 testuser
  $SCRIPT_NAME --domain node.example.com --label Германия21 --speed 1гбит sweden user1 user2
  $SCRIPT_NAME --domain node.example.com --no-xhttp sweden user:5

Options:
  --domain DOMAIN       Domain with A record pointing to server (required)
  --email EMAIL         Email for Let's Encrypt certbot (optional)
  --label NAME          Node display label (e.g. Германия21), default: --out-name or domain
  --speed TAG           Optional speed suffix (e.g. 1гбит, 10гбит)
  --no-reality          Disable VLESS REALITY + XHTTP inbound (Nginx listens on TCP 443 directly)
  --no-xhttp            Disable VLESS TLS + XHTTP inbound (REALITY + XHTTP + Nginx stub only)
  --with-hy2            Advertise Alt-Svc h3=":443" header for TCP/UDP 443 parity with Hysteria 2
  --out-dir DIR         Local output dir, default: ./out_keys
  --out-name NAME       Subfolder inside --out-dir (default: ssh-target)
  -i, --identity PATH   SSH private key
  -p, --port PORT       SSH port
  --password            Use sshpass with SSHPASS env var (disables pubkey auth)
  --skip-existing       Skip users whose local output already exists
  --force               Regenerate UUIDs and overwrite local files
  --dry-run             Show plan without modifying remote server
  -h, --help            Show this help
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --domain)
            DOMAIN="${2:?missing domain}"; shift 2 ;;
        --email)
            EMAIL="${2:?missing email}"; shift 2 ;;
        --label)
            LABEL="${2:?missing label}"; shift 2 ;;
        --speed)
            SPEED="${2:?missing speed}"; shift 2 ;;
        --no-reality)
            ENABLE_REALITY=0; shift ;;
        --no-xhttp)
            ENABLE_XHTTP=0; shift ;;
        --with-hy2)
            WITH_HY2=1; shift ;;
        --out-dir)
            OUT_DIR="${2:?missing out dir}"; shift 2 ;;
        --out-name)
            OUT_NAME="${2:?missing out name}"; shift 2 ;;
        -i|--identity)
            IDENTITY="${2:?missing identity}"; shift 2 ;;
        -p|--port)
            SSH_PORT="${2:?missing ssh port}"; shift 2 ;;
        --password)
            USE_SSHPASS=1; shift ;;
        --skip-existing)
            SKIP_EXISTING=1; shift ;;
        --force)
            FORCE=1; shift ;;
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
    echo "[!] Missing ssh-target" >&2
    usage >&2
    exit 1
fi
shift

if [[ -z "$DOMAIN" ]]; then
    echo "[!] --domain is required for native VLESS (Self-Steal + TLS XHTTP)" >&2
    usage >&2
    exit 1
fi

if [[ "$ENABLE_REALITY" -eq 0 && "$ENABLE_XHTTP" -eq 0 ]]; then
    echo "[!] Both --no-reality and --no-xhttp were passed; nothing to deploy." >&2
    exit 1
fi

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
        echo "[!] Bad username '$u'" >&2
        exit 1
    fi
    if [[ -n "${SEEN[$u]:-}" ]]; then
        echo "[!] Duplicate username: $u" >&2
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
        echo "[!] Set SSHPASS env var when using --password" >&2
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

sq() {
    printf "'"
    printf "%s" "$1" | sed "s/'/'\\\\''/g"
    printf "'"
}

OUT_SUBDIR="${OUT_NAME:-$TARGET}"
NODE_LABEL="${LABEL:-$OUT_SUBDIR}"
SPEED_SUFFIX=""
if [[ -n "$SPEED" ]]; then
    SPEED_SUFFIX="_${SPEED}"
fi

echo "[*] Target:       $TARGET"
echo "[*] Domain:       $DOMAIN"
echo "[*] VLESS Reality: $([[ "$ENABLE_REALITY" -eq 1 ]] && echo 'enabled (TCP 443 Self-Steal)' || echo 'disabled')"
echo "[*] VLESS XHTTP:   $([[ "$ENABLE_XHTTP" -eq 1 ]] && echo "enabled (TLS behind Nginx, Akiyamov 1:1)" || echo 'disabled')"
echo "[*] Users:        ${USERS[*]}"

if [[ "$DRY_RUN" -eq 1 ]]; then
    echo "[DRY-RUN] Would install nginx, certbot, xray-core on $TARGET"
    echo "[DRY-RUN] Would issue Let's Encrypt ECDSA cert for $DOMAIN"
    echo "[DRY-RUN] Would configure Nginx (127.0.0.1:4123 SSL + 127.0.0.1:4124 stub) & Xray"
    echo "[DRY-RUN] Would save keys to $OUT_DIR/$OUT_SUBDIR/"
    exit 0
fi

ssh_remote "true"
sudo_init

# 1. Install Nginx, certbot, curl, jq, openssl
echo "[*] Ensuring nginx, certbot, curl, jq, python3 on $TARGET..."
ssh_sudo "export DEBIAN_FRONTEND=noninteractive
NEED_APT=0
for bin in nginx certbot curl jq openssl python3 unzip; do
    command -v \"\$bin\" >/dev/null 2>&1 || NEED_APT=1
done
if [ \"\$NEED_APT\" -eq 1 ]; then
    apt-get -o DPkg::Lock::Timeout=300 update -qq
    apt-get -o DPkg::Lock::Timeout=300 install -y -qq nginx certbot curl jq openssl python3 ca-certificates unzip
fi"

# 2. Install official Xray-core if missing
echo "[*] Checking Xray-core installation..."
XRAY_INSTALLED="$(ssh_sudo "command -v xray >/dev/null 2>&1 && echo yes || (test -x /usr/local/bin/xray && echo yes || echo no)" | tr -d '\r\n')"
if [[ "$XRAY_INSTALLED" != "yes" ]]; then
    echo "[*] Installing official Xray-core via XTLS/Xray-install..."
    ssh_sudo "bash -c \"\$(curl -fsSL https://github.com/XTLS/Xray-install/raw/main/install-release.sh)\" @ install"
fi
XRAY_VER="$(ssh_sudo "/usr/local/bin/xray version 2>/dev/null | head -n1 || xray version 2>/dev/null | head -n1 || echo unknown")"
echo "[*] Xray: $XRAY_VER"

# 3. Prepare directories and ACME webroot on port 80 (decoy site is generated deterministically in Step 5)
echo "[*] Preparing webroot and ACME config..."
ssh_sudo "mkdir -p /var/www/acme /var/www/stub/assets /etc/vpn-node /etc/letsencrypt/renewal-hooks/deploy
chmod 700 /etc/vpn-node"

# Write minimal HTTP-only Nginx ACME config (silent 444 on raw IP probes to avoid leaking DOMAIN)
CERT_FULLCHAIN="/etc/letsencrypt/live/${DOMAIN}/fullchain.pem"
CERT_PRIVKEY="/etc/letsencrypt/live/${DOMAIN}/privkey.pem"

echo "[*] Ensuring Let's Encrypt ECDSA certificate for ${DOMAIN}..."
CERT_EXISTS="$(ssh_sudo "test -s $(sq "$CERT_FULLCHAIN") && test -s $(sq "$CERT_PRIVKEY") && echo yes || echo no" | tr -d '\r\n')"

ssh_sudo "rm -f /etc/nginx/sites-enabled/default /etc/nginx/conf.d/default.conf
cat > /etc/nginx/conf.d/00-acme.conf <<'NGINX'
server {
    listen 80 default_server;
    listen [::]:80 default_server;
    server_name _;
    return 444;
}

server {
    listen 80;
    listen [::]:80;
    server_name ${DOMAIN};
    location ^~ /.well-known/acme-challenge/ {
        root /var/www/acme;
    }
    location / {
        return 301 https://\$host\$request_uri;
    }
}
NGINX"

# 4. Issue Let's Encrypt ECDSA certificate if not present
if [[ "$CERT_EXISTS" != "yes" ]]; then
    ssh_sudo "rm -f /etc/nginx/conf.d/10-vpn-node.conf && nginx -t && systemctl enable nginx && systemctl restart nginx"
    EMAIL_ARGS="--register-unsafely-without-email"
    if [[ -n "$EMAIL" ]]; then
        EMAIL_ARGS="--email $(sq "$EMAIL")"
    fi
    ssh_sudo "certbot certonly --webroot -w /var/www/acme -d $(sq "$DOMAIN") \
        --key-type ecdsa --elliptic-curve secp256r1 \
        --agree-tos --non-interactive --keep-until-expiring ${EMAIL_ARGS}"
fi

# Install renewal deploy hook so both nginx and hysteria-server always get fresh certs
ssh_sudo "cat > /etc/letsencrypt/renewal-hooks/deploy/vpn-node-reload.sh <<'HOOK'
#!/usr/bin/env bash
set -euo pipefail
DOMAIN=$(sq "$DOMAIN")
SRC_CERT=\"/etc/letsencrypt/live/\${DOMAIN}/fullchain.pem\"
SRC_KEY=\"/etc/letsencrypt/live/\${DOMAIN}/privkey.pem\"
if [ -s \"\$SRC_CERT\" ] && [ -s \"\$SRC_KEY\" ]; then
    mkdir -p /etc/hysteria
    cp -L \"\$SRC_CERT\" /etc/hysteria/fullchain.pem
    cp -L \"\$SRC_KEY\" /etc/hysteria/privkey.pem
    chown hysteria:hysteria /etc/hysteria/fullchain.pem /etc/hysteria/privkey.pem 2>/dev/null || true
    chmod 640 /etc/hysteria/fullchain.pem /etc/hysteria/privkey.pem
fi
systemctl reload nginx 2>/dev/null || true
systemctl is-active --quiet hysteria-server.service && systemctl restart hysteria-server.service || true
HOOK
chmod 755 /etc/letsencrypt/renewal-hooks/deploy/vpn-node-reload.sh
/etc/letsencrypt/renewal-hooks/deploy/vpn-node-reload.sh"

# 5. Load/initialize persistent node state (/etc/vpn-node/vless_state.json) and add users
USERS_JSON="$(printf '%s\n' "${USERS[@]}" | jq -R . | jq -s .)"

REMOTE_APPLY_PY="$TMPDIR/apply_vless.py"
cat > "$REMOTE_APPLY_PY" <<'PY'
import hashlib, html, json, os, random, re, secrets, subprocess, sys, uuid

domain = sys.argv[1]
enable_reality = sys.argv[2] == "1"
enable_xhttp = sys.argv[3] == "1"
force = sys.argv[4] == "1"
users = json.loads(sys.argv[5])
with_hy2 = sys.argv[6] == "1"

state_path = "/etc/vpn-node/vless_state.json"
xray_conf_path = "/usr/local/etc/xray/config.json"

def generate_decoy_site(dom, stub_dir="/var/www/stub"):
    """Deterministic per-domain multi-file static site (zero backend, unique hash per node)."""
    seed = int.from_bytes(hashlib.sha256(f"decoy-v2:{dom}".encode()).digest()[:8], "big")
    rng = random.Random(seed)
    first = ["North", "Alder", "Cedar", "Stone", "Harbor", "Meadow", "Slate", "Timber", "Linden", "Birch", "Creek", "Ridge"]
    second = ["Press", "Studio", "Journal", "Archive", "Works", "Notes", "Craft", "Atelier", "Collective", "House", "Bench", "Lab"]
    themes = [
        ("architectural acoustics", ["Room Resonance Basics", "Timber Absorption Tests", "Small Hall Reflections"], "Independent acoustic measurement notes and reference drawings."),
        ("urban cartography", ["Transit Isochrone Maps", "Pedestrian Grid Notes", "Public Data Projections"], "Open civic cartography essays and map styling experiments."),
        ("industrial typography", ["Wayfinding Legibility", "Optical Sizing in Print", "Monospace Grid Systems"], "Editorial notes on signage, print grids, and type specimens."),
        ("botanical fieldwork", ["Coastal Flora Survey", "Seasonal Soil Moisture", "Herbarium Indexing"], "Regional field logs and botanical cataloging standards."),
        ("ceramic glazes", ["Wood-Ash Glaze Ratios", "Kiln Cooling Curves", "Stoneware Clay Shrinkage"], "Small-batch studio recipes and firing reference sheets."),
        ("bookbinding craft", ["Smyth-Sewn Signatures", "Linen Spine Repair", "Archival Paper Grain"], "Workshop notes on hand binding and paper conservation."),
    ]
    palettes = [
        ("#ffffff", "#f8fafc", "#0f172a", "#475569", "#2563eb", "#e2e8f0"),
        ("#fafaf9", "#f5f5f4", "#1c1917", "#57534e", "#b45309", "#e7e5e4"),
        ("#f8fafc", "#ffffff", "#1e293b", "#64748b", "#0d9488", "#cbd5e1"),
        ("#0f172a", "#1e293b", "#f1f5f9", "#94a3b8", "#38bdf8", "#334155"),
    ]
    fonts = [
        "system-ui, -apple-system, BlinkMacSystemFont, sans-serif",
        "Georgia, 'Times New Roman', serif",
        "'Segoe UI', Roboto, Helvetica, Arial, sans-serif",
    ]
    brand = f"{rng.choice(first)} {rng.choice(second)}"
    topic, articles, tagline = rng.choice(themes)
    bg, card, fg, muted, accent, border = rng.choice(palettes)
    font = rng.choice(fonts)
    max_w = rng.randint(680, 820)
    cls_wrap = f"w{rng.randint(100, 999)}"
    cls_item = f"i{rng.randint(100, 999)}"
    year = rng.randint(2024, 2026)

    os.makedirs(os.path.join(stub_dir, "assets"), exist_ok=True)

    css = f"""* {{ box-sizing: border-box; }}
body {{ margin: 0; background: {bg}; color: {fg}; font-family: {font}; line-height: 1.65; }}
.{cls_wrap} {{ max-width: {max_w}px; margin: {rng.randint(36, 64)}px auto; padding: 0 20px; }}
header {{ display: flex; justify-content: space-between; align-items: baseline; padding-bottom: 18px; border-bottom: 1px solid {border}; }}
header a {{ color: {fg}; text-decoration: none; font-weight: 600; }}
nav a {{ margin-left: 16px; color: {muted}; font-weight: 400; font-size: 0.95rem; }}
nav a:hover {{ color: {accent}; }}
.lead {{ color: {muted}; margin: 22px 0 32px; font-size: 1.02rem; }}
.{cls_item} {{ background: {card}; border: 1px solid {border}; border-radius: 8px; padding: 18px 20px; margin-bottom: 16px; }}
.{cls_item} h2 {{ margin: 0 0 6px; font-size: 1.12rem; color: {accent}; }}
.{cls_item} p {{ margin: 0; color: {muted}; font-size: 0.95rem; }}
footer {{ margin-top: 40px; padding-top: 16px; border-top: 1px solid {border}; color: {muted}; font-size: 0.85rem; }}
"""
    js = "document.addEventListener('DOMContentLoaded',function(){var el=document.getElementById('yr');if(el){el.textContent=new Date().getFullYear();}});\n"
    svg_icon = f'<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32"><rect width="32" height="32" rx="6" fill="{accent}"/><text x="16" y="22" font-size="16" text-anchor="middle" fill="#ffffff" font-family="sans-serif">{html.escape(brand[0])}</text></svg>\n'

    cards = "\n".join(
        f'    <article class="{cls_item}"><h2>{html.escape(title)}</h2>'
        f'<p>Published reference notes covering {html.escape(topic)} methods, measurements, and archival updates.</p></article>'
        for title in articles
    )
    index_html = f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>{html.escape(brand)}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/assets/style.css">
</head>
<body>
  <div class="{cls_wrap}">
    <header><a href="/">{html.escape(brand)}</a><nav><a href="/">Notes</a><a href="/about.html">About</a></nav></header>
    <p class="lead">{html.escape(tagline)}</p>
{cards}
    <footer>&copy; <span id="yr">{year}</span> {html.escape(brand)}</footer>
  </div>
  <script src="/assets/app.js" defer></script>
</body>
</html>
"""
    about_html = f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>About — {html.escape(brand)}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/assets/style.css">
</head>
<body>
  <div class="{cls_wrap}">
    <header><a href="/">{html.escape(brand)}</a><nav><a href="/">Notes</a><a href="/about.html">About</a></nav></header>
    <p class="lead">{html.escape(brand)} maintains static technical notes on {html.escape(topic)}.</p>
    <article class="{cls_item}"><h2>Editorial Policy</h2><p>All documents are published as plain static pages with no tracking scripts or external feeds.</p></article>
    <footer>&copy; <span id="yr">{year}</span> {html.escape(brand)}</footer>
  </div>
  <script src="/assets/app.js" defer></script>
</body>
</html>
"""
    not_found_html = f"""<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <meta name="viewport" content="width=device-width, initial-scale=1">
  <title>Not Found — {html.escape(brand)}</title>
  <link rel="icon" type="image/svg+xml" href="/favicon.svg">
  <link rel="stylesheet" href="/assets/style.css">
</head>
<body>
  <div class="{cls_wrap}">
    <header><a href="/">{html.escape(brand)}</a><nav><a href="/">Notes</a><a href="/about.html">About</a></nav></header>
    <p class="lead">404 — The requested page could not be found.</p>
    <footer>&copy; <span id="yr">{year}</span> {html.escape(brand)}</footer>
  </div>
</body>
</html>
"""
    files = {
        "index.html": index_html,
        "about.html": about_html,
        "404.html": not_found_html,
        "favicon.svg": svg_icon,
        "robots.txt": "User-agent: *\nDisallow:\n",
        "assets/style.css": css,
        "assets/app.js": js,
    }
    for rel, content in files.items():
        with open(os.path.join(stub_dir, rel), "w", encoding="utf-8") as f:
            f.write(content)

generate_decoy_site(domain)

state = {}
if os.path.exists(state_path):
    with open(state_path, "r", encoding="utf-8") as f:
        state = json.load(f)

def run_x25519():
    out = subprocess.check_output(["/usr/local/bin/xray", "x25519"], text=True, stderr=subprocess.STDOUT)
    priv = pub = ""
    for line in out.splitlines():
        m_priv = re.match(r"^\s*Private\s*key\s*:\s*(\S+)", line, re.I)
        if m_priv:
            priv = m_priv.group(1).strip()
        m_pub = re.match(r"^\s*(?:Public\s*key|Password(?:\s*\([^)]*\))?)\s*:\s*(\S+)", line, re.I)
        if m_pub:
            pub = m_pub.group(1).strip()
    if not priv or not pub:
        raise RuntimeError(f"Could not parse xray x25519 output:\n{out}")
    return priv, pub

if not state.get("reality_private_key") or not state.get("reality_public_key"):
    priv, pub = run_x25519()
    state["reality_private_key"] = priv
    state["reality_public_key"] = pub

if not state.get("reality_short_id"):
    state["reality_short_id"] = secrets.token_hex(8)

if not state.get("xhttp_path"):
    state["xhttp_path"] = "/" + secrets.token_hex(12)

state["domain"] = domain
state["enable_reality"] = enable_reality
state["enable_xhttp"] = enable_xhttp

user_map = state.get("users") or {}
for u in users:
    if force or u not in user_map:
        user_map[u] = str(uuid.uuid4())
state["users"] = user_map

os.makedirs(os.path.dirname(state_path), exist_ok=True)
with open(state_path, "w", encoding="utf-8") as f:
    json.dump(state, f, indent=2, ensure_ascii=False)
os.chmod(state_path, 0o600)

has_ipv6 = os.path.exists("/proc/net/if_inet6")

inbounds = []
if enable_reality:
    reality_clients = [
        {"id": uid, "email": uname}
        for uname, uid in sorted(user_map.items())
    ]
    inbounds.append({
        "tag": "vless-reality",
        "listen": "::" if has_ipv6 else "0.0.0.0",
        "port": 443,
        "protocol": "vless",
        "settings": {
            "clients": reality_clients,
            "decryption": "none"
        },
        "sniffing": {
            "enabled": True,
            "routeOnly": True,
            "destOverride": ["http", "tls", "quic"]
        },
        "streamSettings": {
            "network": "xhttp",
            "security": "reality",
            "realitySettings": {
                "show": False,
                "target": "127.0.0.1:4123",
                "xver": 1,
                "serverNames": [domain],
                "privateKey": state["reality_private_key"],
                "shortIds": [state["reality_short_id"]],
                "minClientVer": "1.0.0"
            },
            "xhttpSettings": {
                "path": state["xhttp_path"]
            }
        }
    })

if enable_xhttp:
    xhttp_clients = [
        {"id": uid, "email": uname}
        for uname, uid in sorted(user_map.items())
    ]
    inbounds.append({
        "tag": "vless-xhttp",
        "listen": "127.0.0.1",
        "port": 4111,
        "protocol": "vless",
        "settings": {
            "clients": xhttp_clients,
            "decryption": "none"
        },
        "sniffing": {
            "enabled": True,
            "routeOnly": True,
            "destOverride": ["http", "tls", "quic"]
        },
        "streamSettings": {
            "network": "xhttp",
            "xhttpSettings": {
                "path": state["xhttp_path"]
            }
        }
    })

xray_cfg = {
    "log": {"loglevel": "warning"},
    "inbounds": inbounds,
    "outbounds": [
        {"tag": "DIRECT", "protocol": "freedom"},
        {"tag": "BLOCK", "protocol": "blackhole"}
    ],
    "routing": {
        "domainStrategy": "IPIfNonMatch",
        "rules": [
            {"type": "field", "protocol": ["bittorrent"], "outboundTag": "BLOCK"},
            {"type": "field", "user": ["Me"], "ip": ["geoip:private"], "outboundTag": "DIRECT"},
            {"type": "field", "ip": ["geoip:private"], "outboundTag": "BLOCK"}
        ]
    }
}

os.makedirs(os.path.dirname(xray_conf_path), exist_ok=True)
with open(xray_conf_path, "w", encoding="utf-8") as f:
    json.dump(xray_cfg, f, indent=2, ensure_ascii=False)
os.chmod(xray_conf_path, 0o644)

# Detect nginx version for http2 directive compatibility (1.25.1+ prefers `http2 on;`)
ver_out = subprocess.check_output(["nginx", "-V"], stderr=subprocess.STDOUT, text=True)
m_ver = re.search(r"nginx/(\d+)\.(\d+)\.(\d+)", ver_out)
use_http2_directive = False
if m_ver:
    vt = tuple(map(int, m_ver.groups()))
    use_http2_directive = vt >= (1, 25, 1)

# Match PQ ML-KEM curve on OpenSSL 3.5+ when REALITY is enabled (avoids ServerHello size mismatch)
ecdh_curve = "X25519:P-256:P-384"
if enable_reality:
    m_ossl = re.search(r"OpenSSL\s+(\d+)\.(\d+)", ver_out)
    if m_ossl and tuple(map(int, m_ossl.groups())) >= (3, 5):
        ecdh_curve = "X25519MLKEM768:X25519:P-256:P-384"

cert_full = f"/etc/letsencrypt/live/{domain}/fullchain.pem"
cert_key = f"/etc/letsencrypt/live/{domain}/privkey.pem"

if enable_reality:
    listen_line = "listen 127.0.0.1:4123 ssl proxy_protocol;" if use_http2_directive else "listen 127.0.0.1:4123 ssl http2 proxy_protocol;"
    default_listen = "listen 127.0.0.1:4123 ssl default_server proxy_protocol;"
    real_ip_block = "    set_real_ip_from 127.0.0.1;\n    real_ip_header proxy_protocol;"
else:
    listen_line = "listen 443 ssl;\n    listen [::]:443 ssl;" if use_http2_directive else "listen 443 ssl http2;\n    listen [::]:443 ssl http2;"
    default_listen = "listen 443 ssl default_server;\n    listen [::]:443 ssl default_server;"
    real_ip_block = ""

http2_line = "    http2 on;" if use_http2_directive else ""
alt_svc_line = "    add_header Alt-Svc 'h3=\":443\"; ma=86400' always;" if with_hy2 else ""
sec_headers = f"""    add_header Strict-Transport-Security "max-age=31536000; includeSubDomains" always;
    add_header X-Content-Type-Options "nosniff" always;
    add_header Referrer-Policy "strict-origin-when-cross-origin" always;
{alt_svc_line}"""

xhttp_location = ""
if enable_xhttp:
    xhttp_location = f"""
    # VLESS XHTTP upstream (Akiyamov/xray-vps-setup topology + upload/logging fixes)
    location {state["xhttp_path"]} {{
        access_log               off;
        client_max_body_size     0;
        client_body_timeout      300s;

        proxy_pass               http://127.0.0.1:4111;
        proxy_http_version       1.1;

        proxy_set_header         Host              $host;
        proxy_set_header         X-Real-IP         $remote_addr;
        proxy_set_header         Connection        "";

        proxy_buffering          off;
        proxy_request_buffering  off;
        proxy_cache              off;
        proxy_socket_keepalive   on;

        proxy_read_timeout       300s;
        proxy_send_timeout       300s;
    }}
"""

nginx_conf = f"""# Managed by subscription-manager (gen_vless_native.sh)
server {{
    {default_listen}
    ssl_reject_handshake on;
    ssl_protocols TLSv1.2 TLSv1.3;
}}

server {{
    {listen_line}
{http2_line}
    server_name {domain};

{real_ip_block}
    server_tokens off;
    error_log /var/log/nginx/error.log error;

    ssl_certificate     {cert_full};
    ssl_certificate_key {cert_key};

    ssl_protocols TLSv1.2 TLSv1.3;
    ssl_ecdh_curve {ecdh_curve};
    ssl_ciphers ECDHE-ECDSA-AES128-GCM-SHA256:ECDHE-ECDSA-AES256-GCM-SHA384:ECDHE-ECDSA-CHACHA20-POLY1305:ECDHE-RSA-AES128-GCM-SHA256:ECDHE-RSA-AES256-GCM-SHA384:ECDHE-RSA-CHACHA20-POLY1305;
    ssl_prefer_server_ciphers off;
    ssl_session_timeout 1h;
    ssl_session_cache shared:VPNSSL:10m;
{sec_headers}
    error_page 404 /404.html;
{xhttp_location}
    location / {{
        root /var/www/stub;
        index index.html;
        try_files $uri $uri/ =404;
    }}
}}

# Local HTTP mirror of the decoy site for Hysteria 2 masquerade (identical headers & 404 parity)
server {{
    listen 127.0.0.1:4124;
    server_name {domain} _;
    server_tokens off;
    access_log off;
{sec_headers}
    error_page 404 /404.html;
    location / {{
        root /var/www/stub;
        index index.html;
        try_files $uri $uri/ =404;
    }}
}}
"""

with open("/etc/nginx/conf.d/10-vpn-node.conf", "w", encoding="utf-8") as f:
    f.write(nginx_conf)

# Validate both configs before restarting (send tool chatter to stderr so stdout stays pure JSON)
subprocess.check_call(["nginx", "-t"], stdout=sys.stderr)
subprocess.check_call(["/usr/local/bin/xray", "run", "-test", "-config", xray_conf_path], stdout=sys.stderr)

# Emit public state (no private key) to stdout for client link generation
print(json.dumps({
    "domain": state["domain"],
    "reality_public_key": state["reality_public_key"],
    "reality_short_id": state["reality_short_id"],
    "xhttp_path": state["xhttp_path"],
    "enable_reality": enable_reality,
    "enable_xhttp": enable_xhttp,
    "users": {u: user_map[u] for u in users}
}))
PY

REMOTE_PY_DST="/tmp/apply_vless_$$.py"
scp_to_remote "$REMOTE_APPLY_PY" "$REMOTE_PY_DST"

echo "[*] Applying Xray + Nginx configuration on $TARGET..."
STATE_JSON="$(ssh_sudo "python3 $(sq "$REMOTE_PY_DST") $(sq "$DOMAIN") $(sq "$ENABLE_REALITY") $(sq "$ENABLE_XHTTP") $(sq "$FORCE") $(sq "$USERS_JSON") $(sq "$WITH_HY2") && rm -f $(sq "$REMOTE_PY_DST")" | tail -n1)"

# Stop xray briefly before nginx restart so port 443 transitions never race
ssh_sudo "systemctl daemon-reload
systemctl enable nginx xray
systemctl stop xray 2>/dev/null || true
systemctl restart nginx
systemctl restart xray"

NGINX_STATE="$(ssh_sudo "systemctl is-active nginx" | tr -d '\r\n')"
XRAY_STATE="$(ssh_sudo "systemctl is-active xray" | tr -d '\r\n')"
echo "[*] Service status: nginx=${NGINX_STATE}, xray=${XRAY_STATE}"
if [[ "$NGINX_STATE" != "active" || "$XRAY_STATE" != "active" ]]; then
    echo "[!] Service failed to start!" >&2
    ssh_sudo "journalctl -u nginx -u xray -n 30 --no-pager" >&2 || true
    exit 1
fi

# 6. Write client links locally
mkdir -p "$OUT_DIR/$OUT_SUBDIR"
chmod 700 "$OUT_DIR" "$OUT_DIR/$OUT_SUBDIR" 2>/dev/null || true

PBK="$(printf '%s' "$STATE_JSON" | jq -r '.reality_public_key')"
SID="$(printf '%s' "$STATE_JSON" | jq -r '.reality_short_id')"
XHTTP_PATH="$(printf '%s' "$STATE_JSON" | jq -r '.xhttp_path')"
XHTTP_PATH_ENC="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$XHTTP_PATH")"
GEN_TS="$(date -u '+%F %T')"

echo
echo "[*] Writing client VLESS links to $OUT_DIR/$OUT_SUBDIR/..."

for u in "${USERS[@]}"; do
    UID_VAL="$(printf '%s' "$STATE_JSON" | jq -r --arg u "$u" '.users[$u]')"
    REALITY_TAG="${NODE_LABEL}-VLESS${SPEED_SUFFIX}"
    XHTTP_TAG="${NODE_LABEL}-XHTTP${SPEED_SUFFIX}"
    REALITY_TAG_ENC="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$REALITY_TAG")"
    XHTTP_TAG_ENC="$(python3 -c 'import sys, urllib.parse; print(urllib.parse.quote(sys.argv[1], safe=""))' "$XHTTP_TAG")"

    # Exact Akiyamov/xray-vps-setup client extra (only maxConnections: 4, no xPaddingBytes/maxConcurrency that wedge Clash Meta Android)
    AKIYAMOV_EXTRA_ENC='%7B%22xmux%22%3A%7B%22maxConnections%22%3A4%7D%7D'

    if [[ "$ENABLE_REALITY" -eq 1 ]]; then
        R_FILE="$OUT_DIR/$OUT_SUBDIR/${u}_vless.txt"
        if [[ -e "$R_FILE" && "$FORCE" -eq 0 && "$SKIP_EXISTING" -eq 1 ]]; then
            echo "    [SKIP] $R_FILE"
        else
            R_URI="vless://${UID_VAL}@${DOMAIN}:443?encryption=none&security=reality&sni=${DOMAIN}&fp=chrome&pbk=${PBK}&sid=${SID}&type=xhttp&path=${XHTTP_PATH_ENC}&mlkem=1&extra=${AKIYAMOV_EXTRA_ENC}#${REALITY_TAG_ENC}"
            {
                printf '# VLESS REALITY + XHTTP for %s (%s)\n' "$u" "$GEN_TS"
                printf '%s\n' "$R_URI"
            } > "$R_FILE"
            chmod 600 "$R_FILE"
            echo "    [OK] $u (REALITY XHTTP)  -> $R_FILE"
        fi
    fi

    if [[ "$ENABLE_XHTTP" -eq 1 ]]; then
        X_FILE="$OUT_DIR/$OUT_SUBDIR/${u}_xhttp.txt"
        if [[ -e "$X_FILE" && "$FORCE" -eq 0 && "$SKIP_EXISTING" -eq 1 ]]; then
            echo "    [SKIP] $X_FILE"
        else
            # 1-to-1 Akiyamov/xray-vps-setup URI (vps-setup.sh) + explicit sni & chrome uTLS fingerprint
            X_URI="vless://${UID_VAL}@${DOMAIN}:443?type=xhttp&security=tls&sni=${DOMAIN}&fp=chrome&path=${XHTTP_PATH_ENC}&extra=${AKIYAMOV_EXTRA_ENC}#${XHTTP_TAG_ENC}"
            {
                printf '# VLESS TLS + XHTTP (Akiyamov 1:1) for %s (%s)\n' "$u" "$GEN_TS"
                printf '%s\n' "$X_URI"
            } > "$X_FILE"
            chmod 600 "$X_FILE"
            echo "    [OK] $u (TLS XHTTP)      -> $X_FILE"
        fi
    fi

    INFO_FILE="$OUT_DIR/$OUT_SUBDIR/${u}_vless.info"
    {
        echo "username=$u"
        echo "domain=$DOMAIN"
        echo "uuid=$UID_VAL"
        echo "reality=$ENABLE_REALITY"
        echo "xhttp=$ENABLE_XHTTP"
        echo "pbk=$PBK"
        echo "sid=$SID"
        echo "xhttp_path=$XHTTP_PATH"
        echo "created_at=$GEN_TS"
    } > "$INFO_FILE"
    chmod 600 "$INFO_FILE"
done

echo
echo "[+] Native VLESS deployment complete!"
