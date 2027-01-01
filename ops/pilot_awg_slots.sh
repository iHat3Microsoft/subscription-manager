#!/usr/bin/env bash
set -euo pipefail

# One-command pilot rollout for multi-device AWG slots:
#   - Generates 5 AWG peers (Me_s1..Me_s5) on ONE node (default: Germany)
#   - Uploads ONLY to nether2:/opt/subscription-manager/data/Me/slots/s1..s5/foreign/
#   - Installs localhost-only subman-slot-counter.service on nether2
#   - Surgically patches ONLY `sub.*` inside /opt/xray-vps-setup/angie.conf
#     (backs up first, validates with `docker exec angie angie -t`, auto-rolls back on error,
#      NEVER touches `api.*` / Xray block)
#   - Runs `buildvpn test` (rebuilds ONLY test user `Me`)

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
NETHER_HOST="${NETHER_HOST:-nether2}"
DATA_DIR="${DATA_DIR:-/opt/subscription-manager/data}"
SUBMAN_DIR="${SUBMAN_DIR:-/opt/subscription-manager}"
ANGIE_CONF="${ANGIE_CONF:-/opt/xray-vps-setup/angie.conf}"
TEST_USER="${TEST_USER:-Me}"
SLOTS="${SLOTS:-5}"
NODE_ALIAS="${1:-}"
LABEL="${2:-Германия}"

if [[ -z "$NODE_ALIAS" ]]; then
    read -rp "SSH-алиас сервера (например, germany / de): " NODE_ALIAS
    [[ -n "$NODE_ALIAS" ]] || { echo "[!] Пустой SSH-алиас."; exit 1; }
fi
if [[ -z "${2:-}" && -t 0 ]]; then
    read -rp "Имя сервера в подписке [${LABEL}]: " input_label
    [[ -n "$input_label" ]] && LABEL="$input_label"
fi

AWG_FNAME="${LABEL}-AWG.conf"
OUT_NAME="pilot_${NODE_ALIAS}_slots"

echo "========================================="
echo " AWG Multi-Slot Pilot (SAFE: ONLY $TEST_USER)"
echo "   AWG Node:    $NODE_ALIAS"
echo "   Server file: $AWG_FNAME (x${SLOTS} slots)"
echo "   Target:      $NETHER_HOST:$DATA_DIR/$TEST_USER/slots/s1..s${SLOTS}/foreign/"
echo "   Angie conf:  $ANGIE_CONF (only sub.* block)"
echo "   Build:       buildvpn test (ONLY $TEST_USER)"
echo "========================================="
echo

# 1. Generate 5 bare-metal AWG peers on the target node
echo "[1/5] Выпускаю ${SLOTS} AWG-пиров (${TEST_USER}_s1..${TEST_USER}_s${SLOTS}) на ${NODE_ALIAS}..."
bash "$SCRIPT_DIR/gen.sh" --baremetal --skip-existing \
    --out-dir "$SCRIPT_DIR/out_keys" \
    --out-name "$OUT_NAME" \
    "$NODE_ALIAS" "${TEST_USER}_s:${SLOTS}"

# 2. Upload ONLY into data/<TEST_USER>/slots/s1..sN/foreign/<LABEL>-AWG.conf (single SSH stream)
echo
echo "[2/5] Заливаю слоты на ${NETHER_HOST} только для ${TEST_USER}..."
SSH_OPTS=(
    -o StrictHostKeyChecking=accept-new
    -o ConnectTimeout=20
    -o ConnectionAttempts=5
    -o ServerAliveInterval=15
    -o ServerAliveCountMax=6
)

python3 - "$SCRIPT_DIR/out_keys/$OUT_NAME" "$TEST_USER" "$SLOTS" "$AWG_FNAME" <<'PY' \
    | ssh "${SSH_OPTS[@]}" "$NETHER_HOST" \
        "umask 077 && mkdir -p '${DATA_DIR}/${TEST_USER}/slots' && tar -C '${DATA_DIR}/${TEST_USER}/slots' -xf - && chmod -R go-rwx '${DATA_DIR}/${TEST_USER}/slots'"
import io, os, sys, tarfile
out_dir, user, slots, fname = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4]
buf = io.BytesIO()
with tarfile.open(fileobj=buf, mode="w") as tf:
    for i in range(1, slots + 1):
        src = os.path.join(out_dir, f"{user}_s{i}.conf")
        if not os.path.isfile(src):
            raise SystemExit(f"[!] Missing generated file: {src}")
        tf.add(src, arcname=f"s{i}/foreign/{fname}")
sys.stdout.buffer.write(buf.getvalue())
PY
echo "    [OK] Залиты s1..s${SLOTS}/foreign/${AWG_FNAME}"

# 3. Copy ops/slot-counter.js & systemd unit to nether2 (via /tmp, then sudo install)
echo
echo "[3/5] Ставлю локальный счётчик слотов (127.0.0.1:8787) на ${NETHER_HOST}..."
tar -C "$SCRIPT_DIR" -cf - ops/slot-counter.js ops/subman-slot-counter.service \
    | ssh "${SSH_OPTS[@]}" "$NETHER_HOST" "rm -rf /tmp/subman_ops_stage && mkdir -p /tmp/subman_ops_stage && tar -C /tmp/subman_ops_stage -xf -"

ssh -tt "${SSH_OPTS[@]}" "$NETHER_HOST" "sudo bash -c '
set -euo pipefail
mkdir -p \"${SUBMAN_DIR}/ops\"
cp -f /tmp/subman_ops_stage/ops/slot-counter.js \"${SUBMAN_DIR}/ops/slot-counter.js\"
cp -f /tmp/subman_ops_stage/ops/subman-slot-counter.service \"${SUBMAN_DIR}/ops/subman-slot-counter.service\"
chmod 644 \"${SUBMAN_DIR}/ops/slot-counter.js\" \"${SUBMAN_DIR}/ops/subman-slot-counter.service\"
rm -rf /tmp/subman_ops_stage
NODE_BIN=\"\$(command -v node || true)\"
if [ -z \"\$NODE_BIN\" ]; then
    for p in /usr/bin/node /usr/local/bin/node /root/.nvm/versions/node/*/bin/node /home/*/.nvm/versions/node/*/bin/node; do
        [ -x \"\$p\" ] && NODE_BIN=\"\$p\" && break
    done
fi
[ -n \"\$NODE_BIN\" ] || { echo \"[!] node binary not found on remote\" >&2; exit 1; }
sed \"s|^ExecStart=.*|ExecStart=\${NODE_BIN} ${SUBMAN_DIR}/ops/slot-counter.js|\" \"${SUBMAN_DIR}/ops/subman-slot-counter.service\" > /etc/systemd/system/subman-slot-counter.service
systemctl daemon-reload
systemctl enable subman-slot-counter.service
systemctl restart subman-slot-counter.service
OK=0
for i in \$(seq 1 25); do
    if curl -fsS http://127.0.0.1:8787/health; then
        echo
        OK=1
        break
    fi
    sleep 0.2
done
if [ \"\$OK\" -ne 1 ]; then
    echo \"[!] subman-slot-counter did not answer on 127.0.0.1:8787:\" >&2
    journalctl -u subman-slot-counter.service -n 20 --no-pager >&2 || true
    exit 1
fi
'"

# 4. Surgically patch ONLY sub.* in /opt/xray-vps-setup/angie.conf (backup + angie -t + rollback)
echo
echo "[4/5] Обновляю блок sub.* в ${ANGIE_CONF} (api.* не трогаю, бэкап + проверка angie -t)..."
PATCHER_B64="$(base64 -w0 <<'PYEOF'
import re, sys

conf_path = sys.argv[1]
with open(conf_path, "r", encoding="utf-8") as f:
    src = f.read()

if "$slot_suffix" in src and "location ~ ^/slot/" in src:
    print("[info] angie.conf already patched for multi-slot AWG; skipping.")
    sys.exit(0)

MAPS_BLOCK = """
    # 5. Авто-слот для AWG (приоритет: ?slot=1..9 -> X-HWID -> User-Agent по платформе, без IP)
    split_clients "${http_x_hwid}" $hwid_slot_suffix {
        20% "_s1";
        20% "_s2";
        20% "_s3";
        20% "_s4";
        *   "_s5";
    }

    map $http_user_agent $ua_slot_suffix {
        default "";
        ~*(?i)(clashmetaforandroid|android)                                  "_s1";
        ~*(?i)(clashmi|rabbit-hole|stash|loon|shadowrocket|ios|darwin|macos) "_s3";
        ~*(?i)(clash\\.meta|mihomo|linux)                                     "_s4";
        ~*(?i)(clash-verge|windows)                                          "_s2";
        ~*(?i)flclash                                                        "_s5";
    }

    map $http_x_hwid $auto_slot_suffix {
        ""      $ua_slot_suffix;
        default $hwid_slot_suffix;
    }

    map $arg_slot $slot_suffix {
        default $auto_slot_suffix;
        1 "_s1";
        2 "_s2";
        3 "_s3";
        4 "_s4";
        5 "_s5";
        6 "_s6";
        7 "_s7";
        8 "_s8";
        9 "_s9";
    }
"""

map_match = re.search(r'(map\s+\$uri\s+\$user_sub_info\s*\{[^}]*\})', src)
if not map_match:
    raise SystemExit("[!] Could not find `map $uri $user_sub_info { ... }` in angie.conf")
out = src[:map_match.end()] + "\n" + MAPS_BLOCK + src[map_match.end():]

sub_marker = "root /opt/subscription-manager/public;"
idx = out.find(sub_marker)
if idx == -1:
    raise SystemExit("[!] Could not find subscription server block (`root /opt/subscription-manager/public;`)")

srv_matches = list(re.finditer(r'(?m)^[ \t]*server\s*\{', out[:idx]))
if not srv_matches:
    raise SystemExit("[!] Could not find enclosing `server {` for subscription block")
srv_start = srv_matches[-1].start()
brace_open = out.find("{", srv_start)
depth = 0
srv_end = -1
for pos in range(brace_open, len(out)):
    ch = out[pos]
    if ch == "{":
        depth += 1
    elif ch == "}":
        depth -= 1
        if depth == 0:
            srv_end = pos + 1
            break
if srv_end == -1:
    raise SystemExit("[!] Unbalanced braces in subscription server block")

sub_block = out[srv_start:srv_end]
if "proxy_pass http://127.0.0.1:8000" in sub_block:
    raise SystemExit("[!] Safety abort: matched server block contains Xray/API proxy_pass!")

loc_start = sub_block.find("location ")
if loc_start == -1:
    raise SystemExit("[!] No location blocks found in subscription server block")
cut = sub_block.rfind("\n", 0, loc_start)
# Also trim trailing comment right before the first location if it's `# Провайдеры нод`
header_lines = sub_block[:cut].splitlines()
while header_lines and header_lines[-1].strip().startswith("#"):
    header_lines.pop()
header_part = "\n".join(header_lines) + "\n"

NEW_LOCATIONS = """        # Провайдеры нод (строгий whitelist имён, защита от произвольного чтения)
        location ~ ^/providers/([A-Za-z0-9_-]{8,128})(?:_s[1-9])?_(?:ru|foreign|youtube)\\.yaml$ {
            if ($is_bot) {
                return 444;
            }
            add_header Access-Control-Allow-Origin *;
            add_header Cache-Control "no-cache, no-store, must-revalidate";
            add_header Content-Type "text/yaml; charset=utf-8";
            try_files $uri =404;
        }

        # Веб-страница импорта для браузеров (Zen, Chrome, Safari)
        location = /sub.html {
            add_header Cache-Control "no-cache, no-store, must-revalidate";
            add_header Content-Type "text/html; charset=utf-8";
            try_files /sub.html =404;
        }

        # Невидимый авто-счётчик слотов для sub.html (localhost only)
        location ~ ^/slot/([A-Za-z0-9_-]{8,128})$ {
            if ($is_bot) {
                return 444;
            }
            proxy_pass http://127.0.0.1:8787;
            proxy_set_header Host $host;
            proxy_connect_timeout 1s;
            proxy_read_timeout 2s;
            add_header Cache-Control "no-cache, no-store, must-revalidate";
        }

        # Конфиги подписок (строгий whitelist токена без точек/слэшей + авто-слот)
        location ~ ^/configs/([A-Za-z0-9_-]{8,128})$ {
            set $sub_token $1;

            if ($is_bot) {
                return 444;
            }
            if ($is_vpn_client = 0) {
                rewrite ^ /sub.html last;
            }

            add_header Content-Disposition 'attachment; filename="$sub_filename"';
            add_header Subscription-Userinfo $user_sub_info;
            add_header Profile-Update-Interval "24";
            add_header Access-Control-Allow-Origin *;
            add_header Cache-Control "no-cache, no-store, must-revalidate";
            add_header Content-Type "text/yaml; charset=utf-8";
            try_files /configs/${sub_token}${slot_suffix} /configs/${sub_token} =404;
        }

        location ~ /\\. {
            return 444;
        }

        # Закрываем произвольный доступ к public/ (защита от утечки файлов)
        location / {
            return 444;
        }
    }"""

new_sub_block = header_part + NEW_LOCATIONS
final_conf = out[:srv_start] + new_sub_block + out[srv_end:]
with open(conf_path, "w", encoding="utf-8") as f:
    f.write(final_conf)
print("[ok] Patched subscription block in", conf_path)
PYEOF
)"

ssh -tt "${SSH_OPTS[@]}" "$NETHER_HOST" "sudo bash -c '
set -euo pipefail
CONF=\"${ANGIE_CONF}\"
BAK=\"\${CONF}.bak.\$(date +%Y%m%d-%H%M%S)\"
cp -a \"\$CONF\" \"\$BAK\"
restore() {
    echo \"[!] Error patching/validating angie.conf; restoring \$BAK\" >&2
    cp -a \"\$BAK\" \"\$CONF\"
    docker cp \"\$BAK\" angie:/etc/angie/angie.conf >/dev/null 2>&1 || true
    exit 1
}
trap restore ERR
echo \"${PATCHER_B64}\" | base64 -d | python3 - \"\$CONF\"
docker cp \"\$CONF\" angie:/etc/angie/angie.conf
docker exec angie angie -t
docker restart angie >/dev/null
trap - ERR
echo \"[OK] Angie restarted cleanly (backup: \$BAK)\"
'"

# 5. Rebuild ONLY test user Me
echo
echo "[5/5] Пересобираю конфиг ТОЛЬКО для ${TEST_USER} (buildvpn test)..."
ssh -tt "${SSH_OPTS[@]}" "$NETHER_HOST" "bash -ic 'cd ${SUBMAN_DIR} && buildvpn test'"

echo
echo "[+] Пилот готов! Проверь на телефоне и ПК:"
echo "    1) Обнови подписку на обоих устройствах (или открой ссылку в браузере)."
echo "    2) Проверь, что у Германии-AWG разные ключи и оба устройства работают одновременно."
