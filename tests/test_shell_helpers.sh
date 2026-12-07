#!/usr/bin/env bash
# Unit tests for pure helper functions extracted from the shell scripts.
# No SSH/network needed: functions are pulled out by name with awk.
# Run: bash tests/test_shell_helpers.sh
set -uo pipefail
cd "$(dirname "$0")/.."

FAILS=0

# extract_fn <file> <funcname> — print a top-level function definition
extract_fn() {
    awk -v fn="$2()" '
        index($0, fn) == 1 { print; inbody = 1; next }
        inbody && /^}/ { print; exit }
        inbody { print }
    ' "$1"
}

assert_eq() { # assert_eq <desc> <expected> <actual>
    if [[ "$2" == "$3" ]]; then
        echo "ok   - $1"
    else
        echo "FAIL - $1: expected [$2], got [$3]"
        FAILS=$((FAILS + 1))
    fi
}

# --- sub_vless.sh: mk_safe -------------------------------------------------
eval "$(extract_fn sub_vless.sh mk_safe)"

assert_eq "mk_safe lowercases"                    "vasya"                    "$(mk_safe 'Vasya')"
assert_eq "mk_safe keeps allowed chars"           "artem_mirea"              "$(mk_safe 'artem_mirea')"
assert_eq "mk_safe replaces bad chars"            "me_vasya"                 "$(mk_safe 'Me Vasya')"
assert_eq "mk_safe pads names shorter than 3"     "a_x"                      "$(mk_safe 'a')"
assert_eq "mk_safe pads empty name"               "_x_x"                     "$(mk_safe '')"
# regression: 36-char name without trailing underscore used to hang forever
LONG_OUT="$(mk_safe 'friend_alexey_from_school_classmates')"
assert_eq "mk_safe long name is trimmed, no hang" \
    "$(printf '%s' 'friend_alexey_from_school_classmates' | cut -c1-30)" \
    "$LONG_OUT"
assert_eq "mk_safe result length capped at 30"    "30"                       "${#LONG_OUT}"
assert_eq "mk_safe stays under Marzban 32 limit"  "yes" \
    "$([[ ${#LONG_OUT} -le 32 ]] && echo yes || echo no)"

# --- sq() shell-quoting (same helper in every script) -----------------------
eval "$(extract_fn sub.sh sq)"

assert_eq "sq plain word"        "'hello'"      "$(sq 'hello')"
assert_eq "sq with spaces"       "'a b c'"      "$(sq 'a b c')"
assert_eq "sq escapes quote"     "'it'\\''s'"   "$(sq "it's")"
assert_eq "sq empty string"      "''"           "$(sq '')"

# round-trip through eval proves the quoting is safe to embed
V="it's a 'quoted' value"
eval "RT=$(sq "$V")"
assert_eq "sq round-trips through eval" "$V" "$RT"

# --- sub_hy2.sh & gen_hy2.sh & deploy_hy2.sh: sq() --------------------------
eval "$(extract_fn sub_hy2.sh sq)"
assert_eq "sub_hy2.sh sq escapes quote" "'it'\\''s'" "$(sq "it's")"
eval "$(extract_fn gen_hy2.sh sq)"
assert_eq "gen_hy2.sh sq escapes quote" "'it'\\''s'" "$(sq "it's")"
eval "$(extract_fn deploy_hy2.sh sq)"
assert_eq "deploy_hy2.sh sq escapes quote" "'it'\\''s'" "$(sq "it's")"

# --- bash -n syntax checks ---------------------------------------------------
for script in migrate_hy2_auth.sh deploy_hy2.sh gen_hy2.sh sub_hy2.sh; do
    if bash -n "$script"; then
        echo "ok   - bash -n $script"
    else
        echo "FAIL - bash -n $script"
        FAILS=$((FAILS + 1))
    fi
done

# --- migrate_hy2_auth.sh: sq() -----------------------------------------------
eval "$(extract_fn migrate_hy2_auth.sh sq)"
assert_eq "migrate_hy2_auth.sh sq escapes quote" "'it'\\''s'" "$(sq "it's")"

# --- migrate_hy2_auth.sh: hy2_render_auth_script() ---------------------------
TEST_TMP="$(mktemp -d)"
trap 'rm -rf "$TEST_TMP"' EXIT

eval "$(extract_fn migrate_hy2_auth.sh hy2_render_auth_script)"
AUTH_SCRIPT="$TEST_TMP/auth.sh"
hy2_render_auth_script > "$AUTH_SCRIPT"
chmod 700 "$AUTH_SCRIPT"

printf 'legacy_secret_pass\r\n' > "$TEST_TMP/legacy_password"
cat > "$TEST_TMP/users.db" <<'EOF'
# comment line
alice:secret123
Bob:sec:ret#1
EOF

assert_auth_ok() { # assert_auth_ok <desc> <auth_str> <expected_user>
    local out rc=0
    out="$(HY2_LEGACY_FILE="$TEST_TMP/legacy_password" HY2_USERS_DB="$TEST_TMP/users.db" /bin/sh "$AUTH_SCRIPT" "1.2.3.4:5555" "$2" "0")" || rc=$?
    assert_eq "$1 (exit 0)" "0" "$rc"
    assert_eq "$1 (stdout)" "$3" "$out"
}

assert_auth_fail() { # assert_auth_fail <desc> <auth_str>
    local rc=0
    HY2_LEGACY_FILE="$TEST_TMP/legacy_password" HY2_USERS_DB="$TEST_TMP/users.db" /bin/sh "$AUTH_SCRIPT" "1.2.3.4:5555" "$2" "0" >/dev/null 2>&1 || rc=$?
    if [[ "$rc" -ne 0 ]]; then
        echo "ok   - $1 (rejected, rc=$rc)"
    else
        echo "FAIL - $1: expected non-zero exit, got 0"
        FAILS=$((FAILS + 1))
    fi
}

assert_auth_ok   "auth.sh accepts legacy password (CRLF trimmed)" "legacy_secret_pass" "legacy"
assert_auth_ok   "auth.sh accepts valid alice:secret123"           "alice:secret123"    "alice"
assert_auth_ok   "auth.sh accepts mixed-case ALICE:secret123"      "ALICE:secret123"    "alice"
assert_auth_ok   "auth.sh accepts colon in pass & lowers user"     "bob:sec:ret#1"      "bob"
assert_auth_fail "auth.sh rejects wrong password"                  "alice:wrong"
assert_auth_fail "auth.sh rejects colon-less bogus string"         "badlegacy"
assert_auth_fail "auth.sh rejects empty auth"                      ""

rm -f "$TEST_TMP/legacy_password"
assert_auth_fail "auth.sh rejects legacy after legacy file removed" "legacy_secret_pass"
assert_auth_ok   "auth.sh still accepts user:pass without legacy file" "alice:secret123" "alice"

# --- migrate_hy2_auth.sh: hy2_patch_config() ---------------------------------
eval "$(extract_fn migrate_hy2_auth.sh hy2_patch_config)"

cat > "$TEST_TMP/hy2_fixture.yaml" <<'EOF'
acme:
  domains:
    - mirror.domain.lol
  email: gmail

auth:
  type: password
  password: tuta_password

masquerade:
  type: proxy
  proxy:
    url: https://domain.lol
    rewriteHost: true
EOF

hy2_patch_config command /etc/hysteria/auth.sh 127.0.0.1:9999 my_stats_secret < "$TEST_TMP/hy2_fixture.yaml" > "$TEST_TMP/hy2_phase1.yaml"

assert_eq "patch command replaces auth.type" "1" "$(grep -c '^  type: command$' "$TEST_TMP/hy2_phase1.yaml")"
assert_eq "patch command sets command path" "1" "$(grep -c '^  command: /etc/hysteria/auth.sh$' "$TEST_TMP/hy2_phase1.yaml")"
assert_eq "patch command removes legacy password" "0" "$(grep -c 'tuta_password' "$TEST_TMP/hy2_phase1.yaml")"
assert_eq "patch command preserves acme domain" "1" "$(grep -c 'mirror.domain.lol' "$TEST_TMP/hy2_phase1.yaml")"
assert_eq "patch command preserves masquerade url" "1" "$(grep -c 'https://domain.lol' "$TEST_TMP/hy2_phase1.yaml")"
assert_eq "patch command adds trafficStats" "1" "$(grep -c '^trafficStats:$' "$TEST_TMP/hy2_phase1.yaml")"

if node -e "
const fs = require('fs');
const yaml = require('js-yaml');
const assert = require('assert');
const cfg = yaml.load(fs.readFileSync(process.argv[1], 'utf8'));
assert.deepStrictEqual(cfg.acme, { domains: ['mirror.domain.lol'], email: 'gmail' });
assert.deepStrictEqual(cfg.auth, { type: 'command', command: '/etc/hysteria/auth.sh' });
assert.deepStrictEqual(cfg.masquerade, { type: 'proxy', proxy: { url: 'https://domain.lol', rewriteHost: true } });
assert.deepStrictEqual(cfg.trafficStats, { listen: '127.0.0.1:9999', secret: 'my_stats_secret' });
" "$TEST_TMP/hy2_phase1.yaml"; then
    echo "ok   - hy2_patch_config command output parses cleanly with js-yaml"
else
    echo "FAIL - hy2_patch_config command js-yaml validation failed"
    FAILS=$((FAILS + 1))
fi

# Idempotency check: re-patching command output must not duplicate trafficStats
hy2_patch_config command /etc/hysteria/auth.sh 127.0.0.1:9999 ignored_secret < "$TEST_TMP/hy2_phase1.yaml" > "$TEST_TMP/hy2_phase1_idem.yaml"
assert_eq "patch command does not duplicate trafficStats" "1" "$(grep -c '^trafficStats:$' "$TEST_TMP/hy2_phase1_idem.yaml")"
assert_eq "patch command preserves existing stats secret" "1" "$(grep -c 'my_stats_secret' "$TEST_TMP/hy2_phase1_idem.yaml")"

cat > "$TEST_TMP/phase3_users.db" <<'EOF'
alice:secret123
Bob:123456
carol:true
EOF

hy2_patch_config userpass "$TEST_TMP/phase3_users.db" < "$TEST_TMP/hy2_phase1.yaml" > "$TEST_TMP/hy2_phase3.yaml"

assert_eq "patch userpass preserves acme domain" "1" "$(grep -c 'mirror.domain.lol' "$TEST_TMP/hy2_phase3.yaml")"
assert_eq "patch userpass preserves masquerade url" "1" "$(grep -c 'https://domain.lol' "$TEST_TMP/hy2_phase3.yaml")"
assert_eq "patch userpass preserves trafficStats" "1" "$(grep -c '^trafficStats:$' "$TEST_TMP/hy2_phase3.yaml")"

if node -e "
const fs = require('fs');
const yaml = require('js-yaml');
const assert = require('assert');
const cfg = yaml.load(fs.readFileSync(process.argv[1], 'utf8'));
assert.deepStrictEqual(cfg.acme, { domains: ['mirror.domain.lol'], email: 'gmail' });
assert.deepStrictEqual(cfg.auth, {
  type: 'userpass',
  userpass: { alice: 'secret123', Bob: '123456', carol: 'true' }
});
assert.deepStrictEqual(cfg.masquerade, { type: 'proxy', proxy: { url: 'https://domain.lol', rewriteHost: true } });
assert.deepStrictEqual(cfg.trafficStats, { listen: '127.0.0.1:9999', secret: 'my_stats_secret' });
" "$TEST_TMP/hy2_phase3.yaml"; then
    echo "ok   - hy2_patch_config userpass output parses cleanly with js-yaml"
else
    echo "FAIL - hy2_patch_config userpass js-yaml validation failed"
    FAILS=$((FAILS + 1))
fi

# --- deploy_hy2.sh & gen_hy2.sh: --allow-password-overwrite & guard helper --
assert_eq "deploy_hy2.sh --help mentions --allow-password-overwrite" "1" \
    "$(bash deploy_hy2.sh --help | grep -c -- '--allow-password-overwrite')"
assert_eq "gen_hy2.sh --help mentions --allow-password-overwrite" "1" \
    "$(bash gen_hy2.sh --help | grep -c -- '--allow-password-overwrite')"

eval "$(extract_fn deploy_hy2.sh hy2_detect_auth_type)"
assert_eq "deploy_hy2.sh detects password" "password" \
    "$(printf 'auth:\n  type: password\n  password: x\n' | hy2_detect_auth_type)"
assert_eq "deploy_hy2.sh detects quoted command" "command" \
    "$(printf 'auth:\n  type: \"command\"\n  command: /etc/hysteria/auth.sh\n' | hy2_detect_auth_type)"

eval "$(extract_fn gen_hy2.sh hy2_detect_auth_type)"
assert_eq "gen_hy2.sh detects userpass" "userpass" \
    "$(printf "auth:\n  type: 'userpass'\n  userpass:\n    alice: secret\n" | hy2_detect_auth_type)"
assert_eq "gen_hy2.sh detects none when auth absent" "none" \
    "$(printf 'listen: :443\n' | hy2_detect_auth_type)"

if [[ "$FAILS" -eq 0 ]]; then
    echo "shell helpers: all tests passed"
    exit 0
fi
echo "shell helpers: $FAILS test(s) failed"
exit 1
