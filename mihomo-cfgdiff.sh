#!/usr/bin/env bash
# mihomo-cfgdiff.sh — смысловое сравнение двух конфигов mihomo по разделам.
#
#   mihomo-cfgdiff.sh -o old.yaml -n new.yaml [-S] [-v] [-C]
#
#   -o FILE  старый конфиг
#   -n FILE  новый конфиг
#   -S       показывать секреты (ключи, uuid, пароли, адреса серверов, URL подписок);
#            по умолчанию вместо них печатается ‹скрыто·хеш› — по хешу видно, менялось ли
#   -v       подробно: не обрезать длинные списки, показывать смену порядка в неупорядоченных списках
#   -C       без цвета
#
# Что считается разницей, а что нет:
#   - порядок разделов, порядок групп/нод/провайдеров в файле — НЕ разница
#   - порядок в rules / sub-rules, в proxies: и use: внутри группы — разница (от него зависит поведение)
#   - списки вроде exclude-package, route-exclude-address, fake-ip-filter — сравниваются как множества
#   - переименование группы/ноды/провайдера с тем же содержимым распознаётся и
#     протаскивается по всем ссылкам (rules, группы, dns '#имя'), чтобы не давать каскад ложных отличий
#
# Код выхода: 0 — смысловых отличий нет, 1 — есть, 2 — ошибка.
set -euo pipefail

usage() { sed -n '2,20p' "$0" | sed 's/^# \{0,1\}//'; }

OLD='' NEW='' SHOW_SECRETS=0 VERBOSE=0 COLOR=auto
while getopts ':o:n:SvCh' opt; do
  case $opt in
    o) OLD=$OPTARG ;;
    n) NEW=$OPTARG ;;
    S) SHOW_SECRETS=1 ;;
    v) VERBOSE=1 ;;
    C) COLOR=never ;;
    h) usage; exit 0 ;;
    :) echo "ключ -$OPTARG требует аргумент" >&2; exit 2 ;;
    *) usage >&2; exit 2 ;;
  esac
done
[[ -n $OLD && -n $NEW ]] || { usage >&2; exit 2; }
for f in "$OLD" "$NEW"; do
  [[ -r $f ]] || { echo "не могу прочитать: $f" >&2; exit 2; }
done
command -v python3 >/dev/null || { echo "нужен python3" >&2; exit 2; }
python3 -c 'import yaml' 2>/dev/null || { echo "нужен PyYAML: sudo apt install python3-yaml" >&2; exit 2; }
if [[ $COLOR == auto ]]; then [[ -t 1 ]] && COLOR=always || COLOR=never; fi

exec python3 -I - "$OLD" "$NEW" "$SHOW_SECRETS" "$COLOR" "$VERBOSE" <<'PY'
import sys, json, hashlib, difflib, re, copy
from collections import Counter
import yaml

OLD_PATH, NEW_PATH = sys.argv[1], sys.argv[2]
SHOW_SECRETS = sys.argv[3] == '1'
COLOR = sys.argv[4] == 'always'
VERBOSE = sys.argv[5] == '1'
LIMIT = 10**9 if VERBOSE else 40

def paint(code, s): return f"\033[{code}m{s}\033[0m" if COLOR else s
G, R, Y, C, M, D, B = '32', '31', '33', '36', '35', '2', '1'

BUILTIN = {'DIRECT', 'REJECT', 'REJECT-DROP', 'PASS', 'PASS-RULE', 'COMPATIBLE', 'GLOBAL'}
# так mihomo режет строку правила (rules/common/base.go: ParseRulePayload)
NO_PARAM_TYPES = {'NOT', 'OR', 'AND', 'SUB-RULE', 'DOMAIN-REGEX', 'PROCESS-NAME-REGEX', 'PROCESS-PATH-REGEX'}
SECRET_KEYS = {'private-key', 'public-key', 'pre-shared-key', 'password', 'uuid', 'psk', 'short-id',
               'header-protection-key', 'auth', 'auth-str', 'token', 'secret', 'obfs-password',
               'username', 'age-secret-key'}
# эти поля секретны только внутри описания ноды (адрес сервера, адрес в туннеле и т.п.)
NODE_SECRET_KEYS = {'server', 'servername', 'sni', 'ip', 'ipv6', 'reserved', 'peers'}
SECTION_ORDER = ['dns', 'hosts', 'tun', 'sniffer', 'listeners', 'proxies', 'proxy-providers',
                 'proxy-groups', 'rule-providers', 'rules', 'sub-rules']

def die(msg):
    print(msg, file=sys.stderr); sys.exit(2)

def load(path):
    try:
        with open(path, encoding='utf-8-sig') as f:
            data = yaml.safe_load(f)
    except yaml.YAMLError as e:
        die(f"{path}: ошибка YAML:\n{e}")
    if not isinstance(data, dict):
        die(f"{path}: на верхнем уровне должен быть словарь (это точно конфиг mihomo?)")
    return data

# ---------- вывод ----------
stats = Counter()
out_lines = []
def emit(kind, text):
    color = {'+': G, '-': R, '~': Y, '↕': C, '⇄': M, '★': Y, '?': M, '!': R}.get(kind, '0')
    if kind in '+-~↕⇄★':
        stats[{'★': '~', '⇄': '⇄'}.get(kind, kind)] += 1
    out_lines.append('  ' + paint(color, kind) + ' ' + text)

def norm_scalar(v):
    if isinstance(v, bool): return 'true' if v else 'false'
    if v is None: return 'null'
    return str(v)

def secret_key(path, key):
    if SHOW_SECRETS: return False
    if key in SECRET_KEYS: return True
    if key in NODE_SECRET_KEYS and any(p in ('proxies', 'payload') for p in path): return True
    if path and path[0] == 'proxy-providers' and key in ('url', 'header') and 'health-check' not in path: return True
    return False

def is_local(v):
    return isinstance(v, str) and (v.startswith('127.') or v in ('localhost', '::1'))

def mask(v):
    h = hashlib.sha256(json.dumps(v, ensure_ascii=False, sort_keys=True, default=str).encode()).hexdigest()[:8]
    return f"‹скрыто·{h}›"

def scrub(obj, path=()):
    """копия объекта с замаскированными секретами — для печати"""
    if isinstance(obj, dict):
        return {k: (mask(v) if secret_key(path, k) and not is_local(v) else scrub(v, path + (k,))) for k, v in obj.items()}
    if isinstance(obj, list):
        return [scrub(x, path) for x in obj]
    return obj

def short(v, path=(), key=None, width=150):
    if key is not None and secret_key(path, key) and not is_local(v):
        return mask(v)
    v = scrub(v, path)
    s = norm_scalar(v) if not isinstance(v, (dict, list)) else json.dumps(v, ensure_ascii=False, default=str)
    return s if len(s) <= width or VERBOSE else s[:width - 1] + '…'

def q(name): return f"«{name}»"

def pstr(path):
    parts = []
    for p in path:
        p = str(p)
        parts.append(q(p) if re.search(r'[\s.]', p) or not p.isascii() else p)
    return '.'.join(parts)

# ---------- правила ----------
def parse_rule(raw):
    items = [x.strip() for x in str(raw).split(',')]
    tp = items[0].upper()
    payload, target, params = '', '', ()
    if len(items) > 1:
        if tp == 'MATCH':
            target = items[1]
        elif tp in NO_PARAM_TYPES:
            target, payload = items[-1], ','.join(items[1:-1])
        else:
            payload = items[1]
            if len(items) > 2:
                target, params = items[2], tuple(items[3:])
    norm = ','.join([tp] + ([payload] if payload else []) + ([target] if target else []) + list(params))
    return {'raw': str(raw), 'tp': tp, 'payload': payload, 'target': target, 'params': params,
            'norm': norm, 'mkey': (tp, payload, params)}

RULESET_RE = re.compile(r'(RULE-SET,)([^,()]+)')

def split_logic(payload):
    """'((A,x),(B,y))' -> ['A,x', 'B,y'] (по скобкам верхнего уровня)"""
    s = payload.strip()
    if s.startswith('(') and s.endswith(')'): s = s[1:-1]
    items, depth, cur = [], 0, ''
    for ch in s:
        if ch == '(':
            depth += 1
            if depth == 1: cur = ''; continue
        elif ch == ')':
            depth -= 1
            if depth == 0: items.append(cur.strip()); cur = ''; continue
        if depth >= 1: cur += ch
    return items

def rule_refs(r):
    """(политика, [rule-set'ы], sub-rule)"""
    sets = []
    if r['tp'] == 'RULE-SET':
        sets.append(r['payload'])
    elif r['tp'] in NO_PARAM_TYPES:
        sets += [m.group(2).strip() for m in RULESET_RE.finditer(r['payload'])]
    if r['tp'] == 'SUB-RULE':
        return None, sets, r['target']
    return r['target'], sets, None

def rename_rule(raw, pol, rp):
    r = parse_rule(raw)
    tgt = pol.get(r['target'], r['target']) if r['tp'] != 'SUB-RULE' else r['target']
    if r['tp'] == 'RULE-SET':
        payload = rp.get(r['payload'], r['payload'])
    elif r['tp'] in NO_PARAM_TYPES:
        payload = RULESET_RE.sub(lambda m: m.group(1) + rp.get(m.group(2).strip(), m.group(2).strip()), r['payload'])
    else:
        payload = r['payload']
    parts = [r['tp']] + ([payload] if payload else []) + ([tgt] if tgt else []) + list(r['params'])
    return ','.join(parts)

def lcs_ids(a, b):
    n, m = len(a), len(b)
    if n * m > 4_000_000:   # огромные списки — приблизительно через difflib
        sm = difflib.SequenceMatcher(None, a, b, autojunk=False)
        keep = set()
        for blk in sm.get_matching_blocks():
            keep.update(a[blk.a:blk.a + blk.size])
        return keep
    dp = [[0] * (m + 1) for _ in range(n + 1)]
    for i in range(n - 1, -1, -1):
        for j in range(m - 1, -1, -1):
            dp[i][j] = dp[i + 1][j + 1] + 1 if a[i] == b[j] else max(dp[i + 1][j], dp[i][j + 1])
    keep, i, j = set(), 0, 0
    while i < n and j < m:
        if a[i] == b[j]: keep.add(a[i]); i += 1; j += 1
        elif dp[i + 1][j] >= dp[i][j + 1]: i += 1
        else: j += 1
    return keep

def diff_rules(label, old, new):
    O = [parse_rule(x) for x in (old or [])]
    N = [parse_rule(x) for x in (new or [])]
    # раздаём id: сначала точные совпадения, потом пары "то же условие — другая цель"
    def tag(lst, keyf):
        seen, res = Counter(), []
        for r in lst:
            k = keyf(r); seen[k] += 1; res.append((k, seen[k]))
        return res
    o_exact, n_exact = tag(O, lambda r: r['norm']), tag(N, lambda r: r['norm'])
    common = set(o_exact) & set(n_exact)
    o_id = [('E',) + k if k in common else None for k in o_exact]
    n_id = [('E',) + k if k in common else None for k in n_exact]
    o_rest = [i for i, x in enumerate(o_id) if x is None]
    n_rest = [i for i, x in enumerate(n_id) if x is None]
    o_m = tag([O[i] for i in o_rest], lambda r: r['mkey'])
    n_m = tag([N[i] for i in n_rest], lambda r: r['mkey'])
    pair = set(o_m) & set(n_m)
    for idx, k in zip(o_rest, o_m):
        if k in pair: o_id[idx] = ('T',) + k
    for idx, k in zip(n_rest, n_m):
        if k in pair: n_id[idx] = ('T',) + k
    # логические правила с той же целью и похожим набором под-условий — «условие изменено»
    o_left = [i for i, x in enumerate(o_id) if x is None and O[i]['tp'] in ('OR', 'AND')]
    n_left = [j for j, x in enumerate(n_id) if x is None and N[j]['tp'] in ('OR', 'AND')]
    logic_pairs = {}
    for j in n_left:
        sb = set(split_logic(N[j]['payload']))
        best, bi = 0.0, None
        for i in o_left:
            if O[i]['tp'] != N[j]['tp'] or O[i]['target'] != N[j]['target'] or i in logic_pairs.values(): continue
            sa = set(split_logic(O[i]['payload']))
            jac = len(sa & sb) / max(1, len(sa | sb))
            if jac > best: best, bi = jac, i
        if bi is not None and best >= 0.5:
            logic_pairs[j] = bi
            o_id[bi] = n_id[j] = ('L', bi, j)
    seq_o = [x for x in o_id if x is not None]
    seq_n = [x for x in n_id if x is not None]
    stable = lcs_ids(seq_o, seq_n)
    pos_o = {x: i for i, x in enumerate(o_id) if x is not None}
    pos_n = {x: i for i, x in enumerate(n_id) if x is not None}
    events = []
    for i, x in enumerate(o_id):
        if x is None:
            events.append((i, 0, '-', f"[#{i + 1}] {O[i]['raw']}"))
    for j, x in enumerate(n_id):
        if x is None:
            events.append((j, 1, '+', f"[#{j + 1}] {N[j]['raw']}"))
            continue
        i = pos_o[x]
        if x[0] == 'L':
            sa, sb = split_logic(O[i]['payload']), split_logic(N[j]['payload'])
            plus = [f"+({c})" for c in sb if c not in sa]
            minus = [f"-({c})" for c in sa if c not in sb]
            events.append((j, 2, '~', f"[#{i + 1}→#{j + 1}] {N[j]['tp']}→{q(N[j]['target'])}: условие изменено: " + ' '.join(minus + plus)))
        if x[0] == 'T':
            r = N[j]
            cond = ','.join([r['tp']] + ([r['payload']] if r['payload'] else []) + list(r['params']))
            events.append((j, 2, '~', f"[#{i + 1}→#{j + 1}] {cond}: цель {q(O[i]['target'])} → {q(r['target'])}"))
        if x not in stable:
            nxt = next((N[k]['raw'] for k in range(j + 1, len(N))), '(в конце)')
            events.append((j, 3, '↕', f"[#{i + 1}→#{j + 1}] {N[j]['raw']}" + paint(D, f"   ⟵ теперь перед: {nxt}")))
    if events:
        out_lines.append(paint(B, f"[{label}]") + paint(D, f"  было {len(O)}, стало {len(N)} правил; номера — позиции в списке"))
        for _, _, k, t in sorted(events, key=lambda e: (e[0], e[1])):
            emit(k, t)

# ---------- обход ----------
def is_named_list(v):
    if not isinstance(v, list) or not v or not all(isinstance(x, dict) and isinstance(x.get('name'), str) for x in v):
        return False
    names = [x['name'] for x in v]
    return len(set(names)) == len(names)

def group_members(g):
    return list(g.get('proxies') or []), list(g.get('use') or [])

def effective_default(g):
    if g.get('default-selected'): return str(g['default-selected'])
    p, u = group_members(g)
    if p: return str(p[0])
    if u: return f"<первая нода из {u[0]}>"
    if g.get('include-all') or g.get('include-all-proxies') or g.get('include-all-providers'):
        return '<первая из include-all>'
    return '<пусто>'

def summarize(section, item, path=()):
    path = tuple(path) or (section,)
    if section == 'proxy-groups' and 'payload' not in path:
        p, u = group_members(item)
        s = f"{item.get('type', '?')}"
        if item.get('hidden'): s += ', скрытая'
        if p: s += f"; proxies: {p}"
        if u: s += f"; use: {u}"
        return s
    if section == 'proxies' or 'payload' in path:
        t = item.get('type', '?')
        if 'server' in item:
            return f"{t} {short(item.get('server'), ('proxies',), 'server')}:{item.get('port', '?')}"
        return t
    return short(item, path)

def compare(a, b, path):
    if isinstance(a, dict) and isinstance(b, dict):
        for k in list(a.keys()) + [k for k in b if k not in a]:
            if k not in b:
                emit('-', f"{pstr(path + [k])}: {short(a[k], tuple(path), k)}")
            elif k not in a:
                emit('+', f"{pstr(path + [k])}: {short(b[k], tuple(path), k)}")
            else:
                compare(a[k], b[k], path + [k])
        return
    if isinstance(a, list) and isinstance(b, list):
        if path and path[-1] in ('rules',) or (len(path) == 2 and path[0] == 'sub-rules'):
            diff_rules(pstr(path), a, b); return
        if len(path) == 3 and path[0] == 'proxy-groups' and path[2] in ('proxies', 'use'):
            ordered_members(a, b, path); return
        if is_named_list(a) or is_named_list(b):
            named_list(a, b, path); return
        if path[-1:] == ['fake-ip-filter'] and FAKEIP_RULE_MODE:
            ordered_members(a, b, path); return
        set_list(a, b, path); return
    sa = a if isinstance(a, (dict, list)) else norm_scalar(a)
    sb = b if isinstance(b, (dict, list)) else norm_scalar(b)
    if sa != sb:
        key = path[-1] if path else None
        emit('~', f"{pstr(path)}: {short(a, tuple(path[:-1]), key)} → {short(b, tuple(path[:-1]), key)}")

def canon(v):
    return json.dumps(v, ensure_ascii=False, sort_keys=True, default=str) if isinstance(v, (dict, list)) else norm_scalar(v)

def set_list(a, b, path):
    ca, cb = Counter(map(canon, a)), Counter(map(canon, b))
    added = [x for x in b if cb[canon(x)] > ca.get(canon(x), 0)]
    removed = [x for x in a if ca[canon(x)] > cb.get(canon(x), 0)]
    key = path[-1] if path else None
    for lst, sign in ((removed, '-'), (added, '+')):
        seen = set()
        lst = [x for x in lst if not (canon(x) in seen or seen.add(canon(x)))]
        for x in lst[:LIMIT]:
            emit(sign, f"{pstr(path)} ∋ {short(x, tuple(path[:-1]), key)}")
        if len(lst) > LIMIT:
            emit(sign, paint(D, f"{pstr(path)}: …и ещё {len(lst) - LIMIT} (полностью: -v)"))
    if VERBOSE and not added and not removed and list(map(canon, a)) != list(map(canon, b)):
        out_lines.append('  ' + paint(D, f"ℹ {pstr(path)}: тот же набор, другой порядок (на смысл не влияет)"))

def ordered_members(a, b, path):
    ca, cb = Counter(map(str, a)), Counter(map(str, b))
    for x in a:
        if str(x) not in cb: emit('-', f"{pstr(path)}: {q(x)}")
    for x in b:
        if str(x) not in ca: emit('+', f"{pstr(path)}: {q(x)}")
    ka = [str(x) for x in a if str(x) in cb]
    kb = [str(x) for x in b if str(x) in ca]
    if ka != kb:
        emit('↕', f"{pstr(path)}: порядок {ka} → {kb}")

def named_list(a, b, path):
    a = a or []; b = b or []
    da = {x['name']: x for x in a if isinstance(x, dict) and 'name' in x}
    db = {x['name']: x for x in b if isinstance(x, dict) and 'name' in x}
    sec = path[0] if path else ''
    for n, it in da.items():
        if n not in db: emit('-', f"{pstr(path)} {q(n)}: {summarize(sec, it, path)}")
    for n, it in db.items():
        if n not in da: emit('+', f"{pstr(path)} {q(n)}: {summarize(sec, it, path)}")
    for n in da:
        if n in db:
            ga, gb = da[n], db[n]
            if sec == 'proxy-groups':
                ta, tb = ga.get('type'), gb.get('type')
                if ta == tb == 'select' and effective_default(ga) != effective_default(gb):
                    emit('★', f"{pstr(path)} {q(n)}: по умолчанию выбрано {q(effective_default(ga))} → {q(effective_default(gb))}")
                elif ta == tb and ta in ('fallback', 'url-test', 'load-balance'):
                    pass
            ia = {k: v for k, v in ga.items() if k != 'name'}
            ib = {k: v for k, v in gb.items() if k != 'name'}
            compare(ia, ib, path + [n])

# ---------- переименования ----------
def ns_items(cfg):
    pol = {}
    for sec in ('proxies', 'proxy-groups'):
        for it in cfg.get(sec) or []:
            if isinstance(it, dict) and 'name' in it: pol[it['name']] = (sec, it)
    return pol

def apply_renames(cfg, pol, pp, rp):
    if not (pol or pp or rp): return cfg
    cfg = copy.deepcopy(cfg)
    P = lambda x: pol.get(x, x) if isinstance(x, str) else x
    for sec in ('proxies', 'proxy-groups'):
        for it in cfg.get(sec) or []:
            if not isinstance(it, dict): continue
            if 'name' in it: it['name'] = P(it['name'])
            if 'dialer-proxy' in it: it['dialer-proxy'] = P(it['dialer-proxy'])
            if 'empty-fallback' in it: it['empty-fallback'] = P(it['empty-fallback'])
            if isinstance(it.get('proxies'), list): it['proxies'] = [P(x) for x in it['proxies']]
            if isinstance(it.get('use'), list): it['use'] = [pp.get(x, x) for x in it['use']]
    for sec, mp in (('proxy-providers', pp), ('rule-providers', rp)):
        d = cfg.get(sec)
        if isinstance(d, dict):
            cfg[sec] = {mp.get(k, k): v for k, v in d.items()}
            for v in cfg[sec].values():
                if isinstance(v, dict):
                    if 'proxy' in v: v['proxy'] = P(v['proxy'])
                    ov = v.get('override')
                    if isinstance(ov, dict) and 'dialer-proxy' in ov: ov['dialer-proxy'] = P(ov['dialer-proxy'])
    if isinstance(cfg.get('rules'), list):
        cfg['rules'] = [rename_rule(r, pol, rp) for r in cfg['rules']]
    if isinstance(cfg.get('sub-rules'), dict):
        cfg['sub-rules'] = {k: [rename_rule(r, pol, rp) for r in (v or [])] for k, v in cfg['sub-rules'].items()}
    dns = cfg.get('dns')
    if isinstance(dns, dict):
        def fix(s):
            if not isinstance(s, str) or '#' not in s: return s
            head, frag = s.split('#', 1)
            return head + '#' + '&'.join(P(t) if '=' not in t else t for t in frag.split('&'))
        for k, v in list(dns.items()):
            if isinstance(v, list): dns[k] = [fix(x) for x in v]
            elif isinstance(v, dict) and k.endswith('policy'):
                newd = {}
                for pk, pv in v.items():
                    if isinstance(pk, str) and pk.startswith('rule-set:'):
                        pk = 'rule-set:' + ','.join(rp.get(x.strip(), x.strip()) for x in pk[9:].split(','))
                    newd[pk] = [fix(x) for x in pv] if isinstance(pv, list) else fix(pv)
                dns[k] = newd
    return cfg

def similarity(x, y):
    return difflib.SequenceMatcher(None, canon(x), canon(y), autojunk=False).ratio()

def detect_renames(old, new):
    pol, pp, rp, hints = {}, {}, {}, []
    for _ in range(3):
        cur = apply_renames(old, pol, pp, rp)
        # группы и ноды
        for sec in ('proxy-groups', 'proxies'):
            do = {it['name']: it for it in cur.get(sec) or [] if isinstance(it, dict) and 'name' in it}
            dn = {it['name']: it for it in new.get(sec) or [] if isinstance(it, dict) and 'name' in it}
            gone = [n for n in do if n not in dn]
            born = [n for n in dn if n not in do]
            score = {}
            for g in gone:
                for b in born:
                    ig = {k: v for k, v in do[g].items() if k != 'name'}
                    ib = {k: v for k, v in dn[b].items() if k != 'name'}
                    if ig.get('type') != ib.get('type'): continue
                    s = similarity(ig, ib)
                    sure = ig == ib
                    if sec == 'proxy-groups':
                        if ig.get('icon') and ig.get('icon') == ib.get('icon'): sure = True
                        if group_members(ig) == group_members(ib) and any(group_members(ig)): sure = True
                    else:
                        if ig.get('server') and (ig.get('server'), ig.get('port')) == (ib.get('server'), ib.get('port')): sure = True
                    score[(g, b)] = (sure, s)
            for (g, b), (sure, s) in sorted(score.items(), key=lambda kv: -kv[1][1]):
                if g in pol or b in pol.values(): continue
                best_g = max((v[1] for (gg, bb), v in score.items() if gg == g), default=0)
                best_b = max((v[1] for (gg, bb), v in score.items() if bb == b), default=0)
                if s < best_g or s < best_b: continue
                if sure:
                    pol[g] = b
                elif s >= 0.7 and (g, b) not in [(h[1], h[2]) for h in hints]:
                    hints.append((sec, g, b, s))
        # провайдеры: переименование только при том же url / payload
        for sec, mp in (('proxy-providers', pp), ('rule-providers', rp)):
            do, dn = cur.get(sec) or {}, new.get(sec) or {}
            if not isinstance(do, dict) or not isinstance(dn, dict): continue
            for g in [k for k in do if k not in dn and k not in mp]:
                for b in [k for k in dn if k not in do and k not in mp.values()]:
                    vg, vb = do[g] or {}, dn[b] or {}
                    if (vg.get('url') and vg.get('url') == vb.get('url')) or \
                       (vg.get('payload') is not None and vg.get('payload') == vb.get('payload')):
                        mp[g] = b; break
    hints = [h for h in hints if h[1] not in pol and h[2] not in pol.values()]
    return pol, pp, rp, hints

# ---------- проверка ссылок ----------
def lint(cfg, label):
    issues = []
    pol = ns_items(cfg)
    names = set(pol) | BUILTIN
    for it in cfg.get('proxies') or []:
        if isinstance(it, dict) and it.get('name') in BUILTIN:
            issues.append(('!', f"нода {q(it['name'])} совпадает со встроенным именем"))
    seen = Counter(n for sec in ('proxies', 'proxy-groups') for n in
                   (it.get('name') for it in cfg.get(sec) or [] if isinstance(it, dict)))
    for n, c in seen.items():
        if c > 1: issues.append(('!', f"имя {q(n)} встречается {c} раза среди нод и групп (mihomo не загрузит)"))
    pp = set((cfg.get('proxy-providers') or {}).keys())
    rp = set((cfg.get('rule-providers') or {}).keys())
    sr = set((cfg.get('sub-rules') or {}).keys())
    used_pol, used_pp, used_rp = Counter(), Counter(), Counter()
    groups = [it for it in cfg.get('proxy-groups') or [] if isinstance(it, dict)]
    for g in groups:
        p, u = group_members(g)
        for x in p:
            used_pol[x] += 1
            if x not in names: issues.append(('!', f"группа {q(g.get('name'))}: proxies → {q(x)} — такого нет"))
        for x in u:
            used_pp[x] += 1
            if x not in pp: issues.append(('!', f"группа {q(g.get('name'))}: use → {q(x)} — нет такого proxy-provider"))
        if g.get('include-all') or g.get('include-all-providers'):
            for x in pp: used_pp[x] += 1
        ef = g.get('empty-fallback')
        if ef:
            used_pol[ef] += 1
            if ef not in names: issues.append(('!', f"группа {q(g.get('name'))}: empty-fallback → {q(ef)} — такого нет"))
            elif ef in pol and pol[ef][0] == 'proxy-groups':
                issues.append(('!', f"группа {q(g.get('name'))}: empty-fallback не может быть группой"))
        if not p and not u and not (g.get('include-all') or g.get('include-all-proxies') or g.get('include-all-providers')):
            issues.append(('?', f"группа {q(g.get('name'))} пустая — уйдёт в COMPATIBLE (= DIRECT)"))
    for sec in ('proxies', 'proxy-groups'):
        for it in cfg.get(sec) or []:
            if isinstance(it, dict) and it.get('dialer-proxy'):
                used_pol[it['dialer-proxy']] += 1
                if it['dialer-proxy'] not in names:
                    issues.append(('!', f"{q(it.get('name'))}: dialer-proxy → {q(it['dialer-proxy'])} — такого нет"))
    all_rules = [('rules', r) for r in cfg.get('rules') or []]
    for k, lst in (cfg.get('sub-rules') or {}).items():
        all_rules += [(f"sub-rules.{k}", r) for r in lst or []]
    for where, raw in all_rules:
        r = parse_rule(raw)
        tgt, sets, sub = rule_refs(r)
        if tgt:
            used_pol[tgt] += 1
            if tgt not in names: issues.append(('!', f"{where}: «{r['raw']}» → цель {q(tgt)} не найдена"))
        if sub and sub not in sr: issues.append(('!', f"{where}: «{r['raw']}» → sub-rule {q(sub)} не найден"))
        for s in sets:
            used_rp[s] += 1
            if s not in rp: issues.append(('!', f"{where}: «{r['raw']}» → rule-provider {q(s)} не найден"))
    dns = cfg.get('dns') or {}
    if isinstance(dns, dict):
        for k, v in dns.items():
            vals = []
            if isinstance(v, list): vals = v
            elif isinstance(v, dict) and k.endswith('policy'):
                for pk, pv in v.items():
                    if isinstance(pk, str) and pk.startswith('rule-set:'):
                        for x in pk[9:].split(','):
                            used_rp[x.strip()] += 1
                            if x.strip() not in rp: issues.append(('!', f"dns.{k}: rule-set {q(x.strip())} не найден"))
                    vals += pv if isinstance(pv, list) else [pv]
            for s in vals:
                if isinstance(s, str) and '#' in s:
                    for t in s.split('#', 1)[1].split('&'):
                        if t and '=' not in t and t != 'RULES':
                            used_pol[t] += 1
                            if t not in names:
                                issues.append(('?', f"dns.{k}: «{s}» — {q(t)} не нода и не группа (mihomo примет за имя интерфейса)"))
    if (cfg.get('mode') or 'rule') == 'rule':
        for n, (sec, it) in pol.items():
            if sec == 'proxy-groups' and n != 'GLOBAL' and not used_pol[n]:
                issues.append(('?', f"группа {q(n)} ни откуда не используется"))
    for x in rp:
        if not used_rp[x]: issues.append(('?', f"rule-provider {q(x)} объявлен, но не используется"))
    for x in pp:
        if not used_pp[x]: issues.append(('?', f"proxy-provider {q(x)} объявлен, но ни одна группа его не берёт"))
    if issues:
        out_lines.append(paint(B, f"[проверка ссылок: {label}]"))
        for k, t in issues:
            out_lines.append('  ' + paint(R if k == '!' else M, k) + ' ' + t)
    return issues

# ---------- main ----------
old, new = load(OLD_PATH), load(NEW_PATH)
FAKEIP_RULE_MODE = any(isinstance(c.get('dns'), dict) and c['dns'].get('fake-ip-filter-mode') == 'rule' for c in (old, new))

pol_r, pp_r, rp_r, hints = detect_renames(old, new)
old_r = apply_renames(old, pol_r, pp_r, rp_r)

header = f"mihomo-cfgdiff: {OLD_PATH} → {NEW_PATH}"
print(paint(B, header))
if not SHOW_SECRETS:
    print(paint(D, "секреты скрыты (‹скрыто·хеш›: одинаковый хеш = значение не менялось), показать: -S"))

if pol_r or pp_r or rp_r or hints:
    out_lines.append(paint(B, "[переименования]") + paint(D, "  дальше старый конфиг сравнивается уже с новыми именами"))
    for mp, what in ((pol_r, 'группа/нода'), (pp_r, 'proxy-provider'), (rp_r, 'rule-provider')):
        for a, b in mp.items():
            emit('⇄', f"{what}: {q(a)} → {q(b)}")
    for sec, a, b, s in hints:
        out_lines.append('  ' + paint(M, '?') + f" возможно, {q(a)} → {q(b)} ({sec}, похожи на {s:.0%}) — "
                         "не уверен, поэтому показываю как удаление + добавление")

# общие скаляры
gen_keys = [k for k in list(old_r) + [k for k in new if k not in old_r]
            if not isinstance(old_r.get(k), (dict, list)) and not isinstance(new.get(k), (dict, list))]
out_lines.append(paint(B, "[общие настройки]"))
mark = len(out_lines)
for k in gen_keys:
    if k not in new: emit('-', f"{k}: {short(old_r[k], (), k)}")
    elif k not in old_r: emit('+', f"{k}: {short(new[k], (), k)}")
    else: compare(old_r[k], new[k], [k])
if len(out_lines) == mark: out_lines.pop()

sections = [k for k in list(old_r) + [k for k in new if k not in old_r] if k not in gen_keys]
sections = sorted(dict.fromkeys(sections), key=lambda k: (SECTION_ORDER.index(k) if k in SECTION_ORDER else 99, str(k)))
for sec in sections:
    if sec == 'rules':
        diff_rules('rules', old_r.get('rules'), new.get('rules')); continue
    out_lines.append(paint(B, f"[{sec}]"))
    mark = len(out_lines)
    a, b = old_r.get(sec), new.get(sec)
    if a is None: emit('+', f"раздел появился: {short(b, (sec,))}")
    elif b is None: emit('-', f"раздел удалён: {short(a, (sec,))}")
    elif sec == 'sub-rules' and isinstance(a, dict) and isinstance(b, dict):
        out_lines.pop(); mark = len(out_lines)
        for k in list(a) + [k for k in b if k not in a]:
            if k not in b: out_lines.append(paint(B, f"[sub-rules.{k}]")); emit('-', 'удалён целиком')
            elif k not in a: out_lines.append(paint(B, f"[sub-rules.{k}]")); emit('+', 'добавлен')
            else: diff_rules(f"sub-rules.{k}", a[k], b[k])
        continue
    else:
        compare(a, b, [sec])
    if len(out_lines) == mark: out_lines.pop()

lint_old = lint(old, 'старый')
lint_new = lint(new, 'новый')

for l in out_lines: print(l)
semantic = sum(stats[k] for k in '+-~↕⇄')
if semantic == 0:
    print(paint(G, "смысловых отличий нет"))
else:
    print(paint(B, "итого: ") + f"{paint(G, '+' + str(stats['+']))} {paint(R, '-' + str(stats['-']))} "
          f"{paint(Y, '~' + str(stats['~']))} {paint(C, '↕' + str(stats['↕']))} {paint(M, '⇄' + str(stats['⇄']))}"
          + paint(D, "   (+ добавлено, - удалено, ~ изменено, ↕ сменился порядок, ⇄ переименовано)"))
sys.exit(1 if semantic else 0)
PY
