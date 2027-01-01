const fs = require('fs');
const path = require('path');
const crypto = require('crypto');
const yaml = require('js-yaml');
const parsers = require('./parsers');

const DATA_DIR = process.env.SUBMAN_DATA_DIR ? path.resolve(process.env.SUBMAN_DATA_DIR) : path.join(__dirname, '..', 'data');
const PUBLIC_DIR = process.env.SUBMAN_PUBLIC_DIR ? path.resolve(process.env.SUBMAN_PUBLIC_DIR) : path.join(__dirname, '..', 'public');
const PROVIDERS_DIR = path.join(PUBLIC_DIR, 'providers');
const CONFIGS_DIR = path.join(PUBLIC_DIR, 'configs');

// Create output directories
if (!fs.existsSync(PUBLIC_DIR)) fs.mkdirSync(PUBLIC_DIR, { recursive: true });
if (!fs.existsSync(PROVIDERS_DIR)) fs.mkdirSync(PROVIDERS_DIR, { recursive: true });
if (!fs.existsSync(CONFIGS_DIR)) fs.mkdirSync(CONFIGS_DIR, { recursive: true });

// Environment or default base URL for providers
// (trailing slash is normalized away: BASE_URL=https://host/ must not
// produce double slashes in provider/config URLs)
const BASE_URL = (process.env.BASE_URL || 'https://sub.k3k.lol').replace(/\/+$/, '');

// Кэш списка RU-пакетов (legiz) — чтобы не качать при каждом билде
// Список маленький (~20 KB), кладём рядом с data/, но в .gitignore
const RU_APP_LIST_URL = 'https://raw.githubusercontent.com/legiz-ru/mihomo-rule-sets/main/other/ru-app-list.yaml';
const RU_APP_LIST_CACHE = path.join(DATA_DIR, '.ru-app-list.yaml');
const RU_APP_LIST_TTL_MS = 7 * 24 * 60 * 60 * 1000; // 7 days TTL

function parseRuAppList(raw) {
  if (!raw || !raw.trim()) throw new Error('empty cache file');
  const parsed = yaml.load(raw);
  const pkgs = [];
  for (const line of (parsed && parsed.payload) || []) {
    const m = /^PROCESS-NAME,(.+)$/.exec(line);
    if (m) pkgs.push(m[1]);
  }
  return [...new Set(pkgs)].sort();
}

function downloadRuAppList() {
  const { execSync } = require('child_process');
  fs.mkdirSync(path.dirname(RU_APP_LIST_CACHE), { recursive: true });
  execSync(`curl -fsSL "${RU_APP_LIST_URL}" -o "${RU_APP_LIST_CACHE}.tmp"`);
  fs.renameSync(`${RU_APP_LIST_CACHE}.tmp`, RU_APP_LIST_CACHE);
}

function loadRuPackages() {
  const exists = fs.existsSync(RU_APP_LIST_CACHE);
  let isExpired = false;

  if (exists) {
    try {
      const stat = fs.statSync(RU_APP_LIST_CACHE);
      if (Date.now() - stat.mtimeMs > RU_APP_LIST_TTL_MS) {
        isExpired = true;
      } else {
        const pkgs = parseRuAppList(fs.readFileSync(RU_APP_LIST_CACHE, 'utf8'));
        if (pkgs.length > 0) return pkgs;
        console.warn('[warn] ru-app-list cache has 0 packages, re-downloading');
        isExpired = true;
      }
    } catch (e) {
      console.warn(`[warn] ru-app-list cache corrupt (${e.message}), re-downloading`);
      isExpired = true;
    }
  }

  try {
    console.log(isExpired
      ? '[info] ru-app-list cache expired/invalid, re-downloading from legiz ...'
      : '[info] downloading ru-app-list.yaml from legiz ...');
    downloadRuAppList();
    return parseRuAppList(fs.readFileSync(RU_APP_LIST_CACHE, 'utf8'));
  } catch (e) {
    if (exists) {
      console.warn(`[warn] failed to refresh ru-app-list (${e.message}), falling back to existing cache`);
      try {
        return parseRuAppList(fs.readFileSync(RU_APP_LIST_CACHE, 'utf8'));
      } catch {
        throw e;
      }
    }
    throw e;
  }
}

// Helper to parse a single text chunk (file content)
async function parseProxy(content, baseName) {
  content = content.trim();
  if (!content) return null;

  // Try JSON first (AmneziaWG/Xray containers) — same parser as vpn:// links
  try {
    const json = JSON.parse(content);
    if (json.containers) {
      const p = parsers.parseAmneziaVpnJson(json);
      if (p) return p;
    }
  } catch {
    // Not JSON
  }

  // Try HTTP subscription URL -> inline ingest of Marzban-style YAML.
  if (/^https?:\/\//.test(content)) {
    const fetched = await ingestHttpProxyList(content);
    if (fetched && fetched.length > 0) {
      return fetched;
    }
    console.warn(`[warn] failed to ingest proxies from subscription URL in ${baseName}: ${content}`);
    return null;
  }

  // Try parsing as share link or vpn://
  const urlProxy = await parsers.parseProxyUrl(content);
  if (urlProxy) return urlProxy;

  // Raw WG/AWG .conf file (INI format)
  if (content.includes('[Interface]') && content.includes('[Peer]')) {
    return parsers.parseWireGuardConfig(content);
  }

  return null;
}

// In-memory cache of <URL> -> parsed Marzban YAML body.
const _urlCache = new Map();

async function ingestHttpProxyList(url) {
  let body = _urlCache.get(url);
  if (body === undefined) {
    try {
      const { execFileSync } = require('child_process');
      body = execFileSync(
        'curl',
        ['-fsS', '--max-time', '20', '-H', 'User-Agent: clash.meta', url],
        { stdio: ['ignore', 'pipe', 'pipe'], encoding: 'utf8' }
      );
    } catch (e) {
      console.error(`[!] could not fetch ${url}: ${e.message.split('\n')[0]}`);
      body = null;
    }
    _urlCache.set(url, body);
  }
  if (!body) return null;
  let doc;
  try {
    doc = yaml.load(body);
  } catch (e) {
    console.error(`[!] could not parse YAML from ${url}`);
    return null;
  }
  if (!doc || !Array.isArray(doc.proxies) || doc.proxies.length === 0) {
    return null;
  }
  return doc.proxies.map((p, i) => {
    if (!p || typeof p !== 'object') return p;
    if (!p.name) p.name = `proxied-${i + 1}`;
    Object.defineProperty(p, '_keepName', { value: true, enumerable: false });
    return p;
  });
}

function isValidProxy(p) {
  if (!p || typeof p !== 'object') return false;
  if (!p.type || typeof p.type !== 'string') return false;
  const server = String(p.server || '').trim();
  const port = Number(p.port);
  if (!server) return false;
  if (!Number.isInteger(port) || port <= 0 || port > 65535) return false;
  p.port = port;
  p.server = server;
  return true;
}

function asProxyList(result, baseName) {
  if (!result) return [];
  const list = Array.isArray(result) ? result : [result];
  return list
    .filter(p => {
      if (!isValidProxy(p)) {
        if (p && typeof p === 'object') {
          console.warn(`[warn] dropping invalid proxy without server/port in ${baseName}: ${JSON.stringify(p)}`);
        }
        return false;
      }
      return true;
    })
    .map((p, idx, arr) => {
      if (!p._keepName) {
        p.name = arr.length === 1 ? baseName : `${baseName}-${idx + 1}`;
      } else if (!p.name) {
        p.name = arr.length === 1 ? baseName : `${baseName}-${idx + 1}`;
      }
      return p;
    });
}

function buildDns() {
  return {
    enable: true,
    listen: '127.0.0.1:6868',
    ipv6: false,
    'cache-algorithm': 'arc',
    'enhanced-mode': 'fake-ip',
    'fake-ip-range': '198.18.0.0/15',
    'fake-ip-filter': [
      '*',
      'rule-set:geosite-private',
      '*.lan',
      '*.local',
      '+.lan',
      '+.local',
      '+.home.arpa',
      '+.msftconnecttest.com',
      '+.msftncsi.com',
      '+.stun.*',
      '+.stun.*.*',
      '+.stun.*.*.*',
      '+.pool.ntp.org',
      'time.*.com'
    ],
    'respect-rules': true,
    'default-nameserver': [
      '77.88.8.8',
      '94.140.14.140'
    ],
    'proxy-server-nameserver': [
      'https://common.dot.dns.yandex.net/dns-query#disable-ipv6=true',
      'tls://77.88.8.8#disable-ipv6=true'
    ],
    'direct-nameserver': [
      'https://common.dot.dns.yandex.net/dns-query#disable-ipv6=true',
      'tls://77.88.8.8#disable-ipv6=true'
    ],
    nameserver: [
      'https://1.1.1.1/dns-query#🌍 Зарубежный сервер',
      'https://8.8.8.8/dns-query#🌍 Зарубежный сервер'
    ],
    'nameserver-policy': {
      '*': ['system'],
      '+.lan': ['system'],
      '+.local': ['system'],
      '+.home.arpa': ['system'],
      'rule-set:geosite-private': ['system'],
      'rule-set:geosite-ru': [
        'https://common.dot.dns.yandex.net/dns-query#disable-ipv6=true',
        'tls://77.88.8.8#disable-ipv6=true'
      ],
      '+.ru': [
        'https://common.dot.dns.yandex.net/dns-query#disable-ipv6=true',
        'tls://77.88.8.8#disable-ipv6=true'
      ],
      '+.xn--p1ai': [
        'https://common.dot.dns.yandex.net/dns-query#disable-ipv6=true',
        'tls://77.88.8.8#disable-ipv6=true'
      ]
    }
  };
}

const SYSTEM_EXCLUDE_PACKAGES = [
  'com.google.android.projection.gearhead' // Android Auto
];

function buildTun(excludePackages, options = {}) {
  const isIos = Boolean(options.ios);
  const routeExclude = [
    '0.0.0.0/8', '10.0.0.0/8', '100.64.0.0/10', '127.0.0.0/8',
    '169.254.0.0/16', '172.16.0.0/12', '192.0.0.0/24', '192.0.2.0/24',
    '192.88.99.0/24', '192.168.0.0/16', '198.51.100.0/24', '203.0.113.0/24',
    '224.0.0.0/3', 'fc00::/7', 'fe80::/10'
  ];

  const finalPackages = isIos
    ? []
    : [...new Set([...SYSTEM_EXCLUDE_PACKAGES, ...(excludePackages || [])])].sort();

  const tun = {
    enable: true,
    'auto-route': true,
    'auto-detect-interface': true,
    'dns-hijack': ['any:53', 'tcp://any:53'],
    'strict-route': true,
    'route-exclude-address': routeExclude,
    'exclude-package': finalPackages,
    'inet6-address': ['fdfe:dcba:9876::1/126']
  };

  return tun;
}

function buildSniffer() {
  return {
    enable: true,
    'force-dns-mapping': true,
    'parse-pure-ip': true,
    sniff: {
      HTTP: { ports: [80, '8080-8880'], 'override-destination': true },
      TLS: { ports: [443, 8443] }
    },
    'skip-domain': [
      'Mijia Cloud',
      'dlg.io.mi.com',
      '+.lan',
      '+.local',
      '+.push.apple.com',
      '+.apple.com',
      '+.msftconnecttest.com',
      '+.msftncsi.com',
      '+.3gppnetwork.org'
    ],
    'skip-dst-address': [
      '0.0.0.0/8',
      '10.0.0.0/8',
      '100.64.0.0/10',
      '127.0.0.0/8',
      '169.254.0.0/16',
      '172.16.0.0/12',
      '192.0.0.0/24',
      '192.0.2.0/24',
      '192.88.99.0/24',
      '192.168.0.0/16',
      '198.18.0.0/15',
      '198.51.100.0/24',
      '203.0.113.0/24',
      '224.0.0.0/3',
      '::/127',
      'fc00::/7',
      'fe80::/10',
      'ff00::/8'
    ]
  };
}

function isAwgProxy(p) {
  if (!p || typeof p !== 'object') return false;
  return String(p.type || '').toLowerCase() === 'wireguard';
}

const HEALTH_CHECK_URL = 'http://www.gstatic.com/generate_204';

function httpProxyProvider(url, providerPath) {
  return {
    type: 'http',
    interval: 3600,
    url,
    path: providerPath,
    'health-check': {
      enable: true,
      lazy: true,
      interval: 180,
      url: HEALTH_CHECK_URL
    }
  };
}

const GEMINI_EXCLUDE_PATTERN = '(10гбит-Hy2|Нидерланды2awg|Нидерланды\\s*\\[VLESS\\s*-\\s*tcp\\])';
const GEMINI_EXCLUDE_FILTER = `(?i)${GEMINI_EXCLUDE_PATTERN}`;
const GEMINI_EXCLUDE_REGEX = new RegExp(GEMINI_EXCLUDE_PATTERN, 'i');

function buildProxyProviders(ruProviderUrl, foreignProviderUrl, youtubeProviderUrl) {
  const ytUrl =
    youtubeProviderUrl ||
    (String(foreignProviderUrl || '').endsWith('_foreign.yaml')
      ? String(foreignProviderUrl).replace(/_foreign\.yaml$/, '_youtube.yaml')
      : foreignProviderUrl);
  return {
    ru_servers: httpProxyProvider(ruProviderUrl, './proxy-providers/ru_servers.yaml'),
    foreign_servers: httpProxyProvider(foreignProviderUrl, './proxy-providers/foreign_servers.yaml'),
    youtube_servers: httpProxyProvider(ytUrl, './proxy-providers/youtube_servers.yaml')
  };
}

function buildProxyGroups() {
  const groups = [
    {
      name: '♻️ Автовыбор',
      type: 'fallback',
      hidden: true,
      lazy: true,
      url: HEALTH_CHECK_URL,
      interval: 120,
      timeout: 5000,
      'max-failed-times': 3,
      use: ['foreign_servers']
    },
    {
      name: 'Для Gemini',
      type: 'fallback',
      hidden: true,
      lazy: true,
      url: HEALTH_CHECK_URL,
      interval: 120,
      timeout: 5000,
      'max-failed-times': 3,
      'exclude-filter': GEMINI_EXCLUDE_FILTER,
      use: ['foreign_servers']
    },
    {
      name: 'Для YouTube',
      type: 'fallback',
      hidden: true,
      lazy: true,
      url: HEALTH_CHECK_URL,
      interval: 120,
      timeout: 5000,
      'max-failed-times': 3,
      use: ['youtube_servers']
    },
    {
      name: '♻️ Автовыбор РФ',
      type: 'fallback',
      hidden: true,
      lazy: true,
      url: HEALTH_CHECK_URL,
      interval: 120,
      timeout: 5000,
      'max-failed-times': 3,
      use: ['ru_servers']
    },
    {
      name: '♻️ Сначала РФ',
      type: 'fallback',
      hidden: true,
      lazy: true,
      url: HEALTH_CHECK_URL,
      interval: 120,
      timeout: 5000,
      'max-failed-times': 3,
      proxies: ['♻️ Автовыбор РФ', '♻️ Автовыбор']
    },
    {
      name: '⚡ Параллельно',
      type: 'load-balance',
      strategy: 'sticky-sessions',
      hidden: true,
      lazy: true,
      url: HEALTH_CHECK_URL,
      interval: 120,
      timeout: 5000,
      'max-failed-times': 3,
      'exclude-filter': '(?i)((^|[\\s_-])(cdn|бс|whitelist)($|[\\s_-])|^мск->)',
      use: ['foreign_servers']
    }
  ];

  groups.push(
    {
      name: '🌍 Зарубежный сервер',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Global.png',
      proxies: ['♻️ Автовыбор', '⚡ Параллельно'],
      use: ['foreign_servers']
    },
    {
      name: '🌐 Остальной трафик',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Auto.png',
      proxies: ['Без VPN (напрямую)', '🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: '▶️ YouTube',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/YouTube.png',
      proxies: ['Для YouTube', '🌍 Зарубежный сервер', '♻️ Сначала РФ', 'Без VPN (напрямую)'],
      use: ['ru_servers', 'foreign_servers']
    },
    {
      name: '🔎 Google',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Google_Search.png',
      proxies: ['Без VPN (напрямую)', 'Для Gemini', '♻️ Автовыбор', '🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: 'Реклама',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Advertising.png',
      proxies: ['🚫 Блокировать', 'Без VPN (напрямую)', '🌍 Зарубежный сервер']
    },
    {
      name: '💬 Discord',
      type: 'select',
      icon: 'https://raw.githubusercontent.com/remnawave/templates/refs/heads/main/icons/Discord.png',
      proxies: ['♻️ Сначала РФ', '🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['ru_servers', 'foreign_servers']
    },
    {
      name: '🎵 Spotify / SoundCloud',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Spotify.png',
      proxies: ['🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['foreign_servers']
    },
    {
      name: '🚫 Заблокированные сайты (RU)',
      type: 'select',
      hidden: true,
      icon: 'https://raw.githubusercontent.com/remnawave/templates/refs/heads/main/icons/Blocked.png',
      proxies: ['🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['foreign_servers']
    },
    {
      name: '🔞 18+',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Pornhub.png',
      proxies: ['🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['foreign_servers']
    },
    {
      name: '📞 WhatsApp',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/WhatsApp.png',
      proxies: ['🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['foreign_servers']
    },
    {
      name: '📸 Instagram & Threads',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Instagram.png',
      proxies: ['🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: '➤ Telegram',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Telegram.png',
      proxies: ['🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['foreign_servers']
    },
    {
      name: '🎵 TikTok',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/TikTok.png',
      proxies: ['🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: '🤖 AI (Нейронки)',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Spark.png',
      proxies: ['Для Gemini', '🌍 Зарубежный сервер', '♻️ Автовыбор'],
      use: ['foreign_servers']
    },
    {
      name: '👾 Brawl Stars',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Game.png',
      proxies: ['🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: '👥 Facebook',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Facebook.png',
      proxies: ['🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: '🇷🇺 Российские серверы',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Russia.png',
      proxies: ['♻️ Автовыбор РФ'],
      use: ['ru_servers']
    },
    {
      name: '🇷🇺 Российский трафик',
      type: 'select',
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Russia.png',
      proxies: ['Без VPN (напрямую)', '🇷🇺 Российские серверы', '🌍 Зарубежный сервер']
    },
    {
      name: '🎮 Игры (DIRECT)',
      type: 'select',
      hidden: true,
      icon: 'https://cdn.jsdelivr.net/gh/Koolson/Qure@master/IconSet/Color/Game.png',
      proxies: ['Без VPN (напрямую)', '🌍 Зарубежный сервер'],
      use: ['foreign_servers']
    },
    {
      name: '📋 My Rules',
      type: 'select',
      hidden: true,
      proxies: ['🌍 Зарубежный сервер', 'Без VPN (напрямую)'],
      use: ['foreign_servers']
    }
  );

  return groups;
}

function buildRuleProviders(options = {}) {
  const isBig = options.adblock === 'big';
  const adblockProvider = isBig
    ? {
        oisd_big: {
          type: 'http',
          behavior: 'domain',
          format: 'mrs',
          url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/oisd/big.mrs',
          path: './rule-sets/oisd_big.mrs',
          interval: 86400
        }
      }
    : {
        oisd_small: {
          type: 'http',
          behavior: 'domain',
          format: 'mrs',
          url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/oisd/small.mrs',
          path: './rule-sets/oisd_small.mrs',
          interval: 86400
        }
      };

  return {
    ...adblockProvider,
    'geosite-private': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/private.mrs',
      path: './rule-sets/geosite-private.mrs',
      interval: 86400
    },
    'geosite-ru': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/category-ru.mrs',
      path: './rule-sets/geosite-ru.mrs',
      interval: 86400
    },
    'geoip-ru': {
      type: 'http',
      behavior: 'ipcidr',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/ru.mrs',
      path: './rule-sets/geoip-ru.mrs',
      interval: 86400
    },
    discord_voiceips: {
      behavior: 'ipcidr',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/other/discord-voice-ip-list.mrs',
      path: './rule-sets/discord_voiceips.mrs',
      interval: 86400
    },
    'category-porn': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/category-porn.mrs',
      path: './rule-sets/category-porn.mrs',
      interval: 86400
    },
    'geosite-youtube': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/youtube.mrs',
      path: './rule-sets/youtube.mrs',
      interval: 86400
    },
    'geosite-discord': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/discord.mrs',
      path: './rule-sets/discord.mrs',
      interval: 86400
    },
    'geosite-instagram': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/instagram.mrs',
      path: './rule-sets/instagram.mrs',
      interval: 86400
    },
    'geosite-facebook': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/facebook.mrs',
      path: './rule-sets/facebook.mrs',
      interval: 86400
    },
    'geosite-meta': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/meta.mrs',
      path: './rule-sets/meta.mrs',
      interval: 86400
    },
    'geosite-tiktok': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/tiktok.mrs',
      path: './rule-sets/tiktok.mrs',
      interval: 86400
    },
    'geosite-supercell': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/supercell.mrs',
      path: './rule-sets/supercell.mrs',
      interval: 86400
    },
    'geosite-soundcloud': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/soundcloud.mrs',
      path: './rule-sets/soundcloud.mrs',
      interval: 86400
    },
    'geosite-spotify': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/spotify.mrs',
      path: './rule-sets/spotify.mrs',
      interval: 86400
    },
    'telegram-domains': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/telegram.mrs',
      path: './rule-sets/telegram-domains.mrs',
      interval: 86400
    },
    'telegram-ips': {
      behavior: 'ipcidr',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/telegram.mrs',
      path: './rule-sets/telegram-ips.mrs',
      interval: 86400
    },
    'geosite-google': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/google.mrs',
      path: './rule-sets/google.mrs',
      interval: 86400
    },
    'google-geoip': {
      behavior: 'ipcidr',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/google.mrs',
      path: './rule-sets/google-geoip.mrs',
      interval: 86400
    },
    'geosite-openai': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/openai.mrs',
      path: './rule-sets/openai.mrs',
      interval: 86400
    },
    'google-gemini': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/refs/heads/meta/geo/geosite/google-gemini.mrs',
      path: './rule-sets/google-gemini.mrs',
      interval: 86400
    },
    'google-deepmind': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/google-deepmind.mrs',
      path: './rule-sets/google-deepmind.mrs',
      interval: 86400
    },
    'geosite-anthropic': {
      behavior: 'domain',
      type: 'http',
      format: 'mrs',
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/refs/heads/meta/geo/geosite/anthropic.mrs',
      path: './rule-sets/anthropic.mrs',
      interval: 86400
    },
    'my-rules-direct': {
      type: 'http',
      behavior: 'classical',
      format: 'yaml',
      url: 'https://gitlab.com/chm0d755/mihomo-rules/-/raw/main/my-rules-direct.yaml',
      path: './rule-sets/my-rules-direct.yaml',
      interval: 86400
    },
    'my-rules': {
      type: 'http',
      behavior: 'classical',
      format: 'yaml',
      url: 'https://gitlab.com/chm0d755/mihomo-rules/-/raw/main/my-rules.yaml',
      path: './rule-sets/my-rules.yaml',
      interval: 86400
    },
    'ru-blocked': {
      behavior: 'domain',
      type: 'http',
      format: 'text',
      url: 'https://cdn.jsdelivr.net/gh/shvchk/unblock-net/lists/clash/ru-blocked',
      path: './rule-sets/ru-blocked.txt',
      interval: 86400
    },
    'ru-bundle': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/ru-bundle/rule.mrs',
      path: './rule-sets/ru-bundle.mrs',
      interval: 86400
    },
    'geoblock-ru': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite@release/mihomo/category-geoblock-ru.mrs',
      path: './rule-sets/geoblock-ru.mrs',
      interval: 86400
    },
    'twitch-ads': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite@release/mihomo/twitch-ads.mrs',
      path: './rule-sets/twitch-ads.mrs',
      interval: 86400
    },
    'ip-geo-detect': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://cdn.jsdelivr.net/gh/MetaCubeX/meta-rules-dat@meta/geo/geosite/category-ip-geo-detect.mrs',
      path: './rule-sets/category-ip-geo-detect.mrs',
      interval: 86400
    },
    'rknasnblock': {
      type: 'http',
      behavior: 'ipcidr',
      format: 'mrs',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/ru-bundle/rknasnblock.mrs',
      path: './rule-sets/rknasnblock.mrs',
      interval: 86400
    },
    'ru_apps': {
      type: 'http',
      behavior: 'classical',
      format: 'yaml',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/other/ru-app-list.yaml',
      path: './rule-sets/ru-apps.yaml',
      interval: 86400
    },
    'whatsapp-domains': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      interval: 86400,
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/whatsapp.mrs',
      path: './rule-sets/whatsapp-domains.mrs'
    },
    'facebook-ips': {
      type: 'http',
      behavior: 'ipcidr',
      format: 'mrs',
      interval: 86400,
      url: 'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geoip/facebook.mrs',
      path: './rule-sets/facebook-ips.mrs'
    },
    'torrent-trackers': {
      type: 'http',
      behavior: 'domain',
      format: 'mrs',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/other/torrent-trackers.mrs',
      path: './rule-sets/torrent-trackers.mrs',
      interval: 86400
    },
    'torrent-clients': {
      type: 'http',
      behavior: 'classical',
      format: 'yaml',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/other/torrent-clients.yaml',
      path: './rule-sets/torrent-clients.yaml',
      interval: 86400
    },
    'games-direct': {
      type: 'http',
      behavior: 'classical',
      format: 'yaml',
      url: 'https://github.com/legiz-ru/mihomo-rule-sets/raw/main/other/games-direct.yaml',
      path: './rule-sets/games-direct.yaml',
      interval: 86400
    },
    'push-direct': {
      type: 'inline',
      behavior: 'domain',
      payload: [
        '+.mtalk.google.com',
        '+.mtalk4.google.com',
        '+.alt1-mtalk.google.com',
        '+.alt2-mtalk.google.com',
        '+.alt3-mtalk.google.com',
        '+.alt4-mtalk.google.com',
        '+.alt5-mtalk.google.com',
        '+.alt6-mtalk.google.com',
        '+.alt7-mtalk.google.com',
        '+.alt8-mtalk.google.com',
        '+.android.clients.google.com',
        '+.device-provisioning.googleapis.com',
        '+.fcm.googleapis.com',
        '+.firebaseinstallations.googleapis.com',
        '+.connectivitycheck.gstatic.com',
        '+.connectivitycheck.android.com',
        '+.time.android.com'
      ]
    },
    discord_vc: {
      type: 'inline',
      behavior: 'classical',
      payload: [
        'AND,((IP-CIDR,138.128.136.0/21),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,162.158.0.0/15),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,172.64.0.0/13),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,34.0.0.0/15),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,34.2.0.0/15),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,35.192.0.0/12),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,35.208.0.0/12),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,5.200.14.128/25),(NETWORK,udp),(DST-PORT,50000-50100))',
        'AND,((IP-CIDR,66.22.192.0/18),(NETWORK,udp),(DST-PORT,50000-50100))'
      ]
    }
  };
}

function buildRules(options = {}) {
  const isBig = options.adblock === 'big';
  const adblockRule = isBig
    ? 'RULE-SET,oisd_big,Реклама'
    : 'RULE-SET,oisd_small,Реклама';
  const rules = [];

  // 0. Защита от утечек IPv6 (Sinkhole) на самом верху для мгновенного REJECT-DROP
  rules.push('IP-CIDR6,::/0,REJECT-DROP,no-resolve');

  rules.push(
    // 1. Локальные сети и базовые порты/процессы
    'IP-CIDR,127.0.0.0/8,DIRECT,no-resolve',
    'IP-CIDR,192.168.0.0/16,DIRECT,no-resolve',
    'IP-CIDR,10.0.0.0/8,DIRECT,no-resolve',
    'IP-CIDR,172.16.0.0/12,DIRECT,no-resolve',
    'IP-CIDR,100.64.0.0/10,DIRECT,no-resolve',
    'AND,((NETWORK,tcp),(DST-PORT,22)),🌐 Остальной трафик',
    'PROCESS-NAME,ssh,🌐 Остальной трафик',

    // 2. Пользовательские кастомные правила (наивысший приоритет!)
    'RULE-SET,my-rules-direct,DIRECT',
    'RULE-SET,my-rules,📋 My Rules',

    // 3. Торренты, игры и локальные приложения
    'RULE-SET,torrent-clients,DIRECT',
    'PROCESS-NAME-REGEX,(?i).*torrent.*,DIRECT',
    'AND,((RULE-SET,games-direct),(RULE-SET,rknasnblock,no-resolve)),🌍 Зарубежный сервер',
    'RULE-SET,games-direct,🎮 Игры (DIRECT)',
    'RULE-SET,ru_apps,🇷🇺 Российский трафик',

    // 4. Реклама
    adblockRule,

    // 5. Целевые сервисы (домены и процессы)
    'RULE-SET,geosite-youtube,▶️ YouTube',
    'RULE-SET,twitch-ads,🌍 Зарубежный сервер',
    'RULE-SET,discord_vc,💬 Discord',
    'OR,((RULE-SET,geosite-discord),(PROCESS-NAME,Discord.exe),(PROCESS-NAME,Discord),(PROCESS-NAME,discord),(PROCESS-NAME,DiscordPTB.exe),(PROCESS-NAME,DiscordCanary.exe),(PROCESS-NAME,Vesktop.exe),(PROCESS-NAME,vesktop),(PROCESS-NAME,com.discord)),💬 Discord',
    'PROCESS-NAME,com.instagram.android,📸 Instagram & Threads',
    'PROCESS-NAME,com.instagram.barcelona,📸 Instagram & Threads',
    'OR,((RULE-SET,geosite-instagram),(DOMAIN-SUFFIX,cdninstagram.com),(DOMAIN-SUFFIX,fbcdn.net),(DOMAIN-SUFFIX,fbsbx.com),(DOMAIN-SUFFIX,instagram.com),(DOMAIN-SUFFIX,threads.net),(DOMAIN-SUFFIX,graph.instagram.com),(DOMAIN-KEYWORD,instagram)),📸 Instagram & Threads',
    'RULE-SET,whatsapp-domains,📞 WhatsApp',
    'OR,((RULE-SET,geosite-facebook),(RULE-SET,geosite-meta),(DOMAIN-SUFFIX,graph.facebook.com)),👥 Facebook',
    'RULE-SET,telegram-domains,➤ Telegram',
    'PROCESS-NAME-REGEX,(?i).*ayugram.*,➤ Telegram',
    'PROCESS-NAME-REGEX,(?i).*telegram.*,➤ Telegram',
    'PROCESS-NAME,org.telegram.messenger,➤ Telegram',
    'RULE-SET,geosite-tiktok,🎵 TikTok',
    'RULE-SET,geosite-soundcloud,🎵 Spotify / SoundCloud',
    'RULE-SET,geosite-spotify,🎵 Spotify / SoundCloud',
    'OR,((RULE-SET,geosite-openai),(RULE-SET,google-gemini),(RULE-SET,google-deepmind),(RULE-SET,geosite-anthropic),(DOMAIN-SUFFIX,grok.com),(DOMAIN-SUFFIX,x.ai),(DOMAIN-SUFFIX,appcenter.ms),(DOMAIN-SUFFIX,copilot.microsoft.com),(PROCESS-NAME-REGEX,(?i).*(chatgpt|claude|copilot|gemini|cursor|windsurf|cline|antigravity|opencode).*),(PROCESS-NAME,opencode),(PROCESS-NAME,com.openai.chatgpt),(PROCESS-NAME,com.anthropic.claude),(PROCESS-NAME,com.microsoft.copilot),(PROCESS-NAME,ai.perplexity.app.android)),🤖 AI (Нейронки)',
    'RULE-SET,geosite-supercell,👾 Brawl Stars',
    'RULE-SET,category-porn,🔞 18+',
    'RULE-SET,torrent-trackers,🌍 Зарубежный сервер',
    'RULE-SET,push-direct,🔎 Google',
    'RULE-SET,geosite-google,🔎 Google',

    // 5.9. Исключения из RKN-блок-листа и IP-детекторы (до ру-блоклистов и IP/ASN-правил):
    // - AliExpress: не заблокирован, но IP попадает в rknasnblock (шаг 9) по ASN
    // - ip-geo-detect: чекеры IP/гео идут напрямую, не утекая через VPN-ноду и не попадая в rknasnblock / google-geoip
    'DOMAIN-KEYWORD,aliexpress,🇷🇺 Российский трафик',
    'DOMAIN-SUFFIX,alicdn.com,🇷🇺 Российский трафик',
    'RULE-SET,ip-geo-detect,DIRECT',

    // 6. Заблокированные домены РФ и сервисы с геоблоком РФ (должны идти ДО безусловных .ru, но ПОСЛЕ целевых сервисов вроде AI)
    'RULE-SET,ru-bundle,🚫 Заблокированные сайты (RU)',
    'RULE-SET,ru-blocked,🚫 Заблокированные сайты (RU)',
    'RULE-SET,geoblock-ru,🚫 Заблокированные сайты (RU)',

    // 7. Прямой RU-трафик по доменным зонам (по умолчанию 'Без VPN (напрямую)')
    'DOMAIN-SUFFIX,ru,🇷🇺 Российский трафик',
    'DOMAIN-SUFFIX,xn--p1ai,🇷🇺 Российский трафик',
    'DOMAIN-SUFFIX,su,🇷🇺 Российский трафик',

    // 8. IP-правила целевых сервисов (с no-resolve, чтобы не резолвить лишний раз домены)
    'RULE-SET,discord_voiceips,💬 Discord,no-resolve',
    'RULE-SET,telegram-ips,➤ Telegram,no-resolve',
    'RULE-SET,facebook-ips,📞 WhatsApp,no-resolve',
    'RULE-SET,google-geoip,🔎 Google,no-resolve',

    // 9. Фильтрация неклассифицированного трафика по IP:
    // Сначала заблокированные подсети (Fastly, блокировки РКН),
    // затем RU IP-пространство (без no-resolve, чтобы отрезолвить оставшийся домен при необходимости)
    'IP-CIDR,151.101.0.0/16,🚫 Заблокированные сайты (RU)',
    'RULE-SET,rknasnblock,🚫 Заблокированные сайты (RU)',
    'RULE-SET,geoip-ru,🇷🇺 Российский трафик',

    // 10. Финальный фоллбэк
    'MATCH,🌐 Остальной трафик'
  );

  return rules;
}

// Generate the complete Mihomo config template for a user
function generateConfig(userName, ruProviderUrl, foreignProviderUrl, excludePackages = [], options = {}) {
  return {
    mode: 'rule',
    ipv6: true,
    'log-level': 'info',
    'allow-lan': false,
    'unified-delay': true,
    'tcp-concurrent': false,
    'keep-alive-idle': 30,
    'keep-alive-interval': 15,
    'etag-support': true,

    profile: {
      'store-selected': true
    },

    proxies: [
      { name: 'Без VPN (напрямую)', type: 'direct', udp: true },
      { name: '🚫 Блокировать', type: 'reject' }
    ],

    dns: buildDns(),
    tun: buildTun(excludePackages, options),
    sniffer: buildSniffer(),
    'proxy-providers': buildProxyProviders(ruProviderUrl, foreignProviderUrl, options.youtubeProviderUrl),
    'proxy-groups': buildProxyGroups(options),
    'rule-providers': buildRuleProviders(options),
    rules: buildRules(options)
  };
}

// Read every file in a user's ru/ or foreign/ dir and collect proxies:
// share links are parsed line-by-line, multi-line formats (raw WG/AWG
// .conf, Amnezia JSON) are parsed as a whole file.
async function collectProxiesFromDir(dir) {
  const proxies = [];
  if (!fs.existsSync(dir)) return proxies;
  for (const f of fs.readdirSync(dir).sort()) {
    const content = fs.readFileSync(path.join(dir, f), 'utf-8');
    const baseName = f.replace(/\.[^/.]+$/, '');

    for (const line of content.split('\n')) {
      asProxyList(await parseProxy(line, baseName), baseName).forEach(p => proxies.push(p));
    }

    if (content.includes('[Interface]') || content.trim().startsWith('{')) {
      asProxyList(await parseProxy(content, baseName), baseName).forEach(p => proxies.push(p));
    }
  }
  return proxies;
}

const TEST_USER = process.env.TEST_USER || 'Me';

function isTestTarget(user, allUsers) {
  if (user === TEST_USER) return true;
  if (!allUsers.includes(TEST_USER) && (process.env.NODE_ENV === 'test' || process.env.CI) && user === allUsers[0]) {
    return true;
  }
  return false;
}

function isIosUser(userDir) {
  const customPath = path.join(userDir, 'custom.yaml');
  if (fs.existsSync(customPath)) {
    try {
      const cfg = yaml.load(fs.readFileSync(customPath, 'utf8'));
      if (cfg && (cfg.ios === true || cfg.is_ios === true || cfg.adblock === 'small')) {
        return true;
      }
    } catch {
      // ignore
    }
  }
  const markers = ['ios', 'is_ios', 'isIOS', 'isIOS=1', 'ios.txt', '.ios'];
  return markers.some(m => fs.existsSync(path.join(userDir, m)));
}

const DEFAULT_ADBLOCK = process.env.DEFAULT_ADBLOCK || 'small';

function getAdblockPreference(userDir, isIos) {
  if (isIos) return 'small';
  const customPath = path.join(userDir, 'custom.yaml');
  if (fs.existsSync(customPath)) {
    try {
      const cfg = yaml.load(fs.readFileSync(customPath, 'utf8'));
      if (cfg && cfg.adblock) return String(cfg.adblock).toLowerCase();
    } catch {
      // ignore
    }
  }
  const markers = ['big', 'oisd_big'];
  if (markers.some(m => fs.existsSync(path.join(userDir, m)))) return 'big';
  return DEFAULT_ADBLOCK;
}

function parseUserTimer(userDir) {
  const timerFile = path.join(userDir, 'timer.txt');
  const customFile = path.join(userDir, 'custom.yaml');
  let rawTimer = null;
  let rawTraffic = null;

  if (fs.existsSync(timerFile)) {
    rawTimer = fs.readFileSync(timerFile, 'utf8').trim();
  } else if (fs.existsSync(customFile)) {
    try {
      const cfg = yaml.load(fs.readFileSync(customFile, 'utf8'));
      if (cfg && (cfg.timer || cfg.expire || cfg.plan)) {
        rawTimer = String(cfg.timer || cfg.expire || cfg.plan).trim();
      }
      if (cfg && (cfg.traffic || cfg.total)) {
        rawTraffic = String(cfg.traffic || cfg.total).trim();
      }
    } catch {
      // ignore
    }
  }

  if (!rawTimer && !rawTraffic) {
    return null;
  }

  let totalBytes = 1099511627776; // default 1 TB
  if (rawTraffic) {
    const m = String(rawTraffic).match(/^(\d+(?:\.\d+)?)\s*(tb|t|gb|g|mb|m)?$/i);
    if (m) {
      const val = parseFloat(m[1]);
      const unit = (m[2] || 'gb').toLowerCase();
      if (unit.startsWith('t')) totalBytes = Math.round(val * 1024 * 1024 * 1024 * 1024);
      else if (unit.startsWith('g')) totalBytes = Math.round(val * 1024 * 1024 * 1024);
      else if (unit.startsWith('m')) totalBytes = Math.round(val * 1024 * 1024);
    }
  }

  let expireSeconds = 1893456000; // default 2030-01-01 (unlimited)
  if (rawTimer) {
    const parts = rawTimer.split(/\s+/);
    for (const part of parts) {
      const trfMatch = part.match(/^(\d+(?:\.\d+)?)(tb|t|gb|g|mb|m)$/i);
      if (trfMatch && !rawTraffic) {
        const val = parseFloat(trfMatch[1]);
        const unit = trfMatch[2].toLowerCase();
        if (unit.startsWith('t')) totalBytes = Math.round(val * 1024 * 1024 * 1024 * 1024);
        else if (unit.startsWith('g')) totalBytes = Math.round(val * 1024 * 1024 * 1024);
        else if (unit.startsWith('m')) totalBytes = Math.round(val * 1024 * 1024);
        continue;
      }

      const durMatch = part.match(/^(\d+)([dhmy])$/i);
      if (durMatch) {
        const count = parseInt(durMatch[1], 10);
        const unit = durMatch[2].toLowerCase();
        let seconds = 0;
        if (unit === 'h') seconds = count * 3600;
        else if (unit === 'd') seconds = count * 86400;
        else if (unit === 'm') seconds = count * 30 * 86400;
        else if (unit === 'y') seconds = count * 365 * 86400;

        const startedFile = path.join(userDir, '.started_at');
        let startedAt;
        if (fs.existsSync(startedFile)) {
          startedAt = parseInt(fs.readFileSync(startedFile, 'utf8').trim(), 10);
          if (isNaN(startedAt)) startedAt = Math.floor(Date.now() / 1000);
        } else {
          startedAt = Math.floor(Date.now() / 1000);
          fs.writeFileSync(startedFile, String(startedAt), { mode: 0o600 });
        }
        expireSeconds = startedAt + seconds;
        continue;
      }

      if (/^\d{4}-\d{2}-\d{2}/.test(part)) {
        const d = new Date(part);
        if (!isNaN(d.getTime())) {
          expireSeconds = Math.floor(d.getTime() / 1000);
        }
      }
    }
  }

  return `upload=0; download=0; total=${totalBytes}; expire=${expireSeconds}`;
}

function applyCustomConfig(baseConfig, userDir, user) {
  const masterConfig = JSON.parse(JSON.stringify(baseConfig));
  const customPath = path.join(userDir, 'custom.yaml');
  if (!fs.existsSync(customPath)) return masterConfig;

  try {
    const customConfig = yaml.load(fs.readFileSync(customPath, 'utf8'));
    if (customConfig && typeof customConfig === 'object') {
      for (const key of Object.keys(customConfig)) {
        if (key === 'proxy-groups' && Array.isArray(customConfig[key])) {
          // Сливаем группы прокси по имени
          for (const cg of customConfig[key]) {
            const existingGroup = masterConfig['proxy-groups'].find(g => g.name === cg.name);
            if (existingGroup) {
              Object.assign(existingGroup, cg);
            } else {
              masterConfig['proxy-groups'].push(cg);
            }
          }
        } else if (key === 'rules' && Array.isArray(customConfig[key])) {
          // Добавляем кастомные правила в САМОЕ НАЧАЛО
          masterConfig.rules = [...customConfig[key], ...masterConfig.rules];
        } else if (key === 'tun-exclude-packages' && Array.isArray(customConfig[key])) {
          // Override списка исключённых Android-пакетов (tun.exclude-package)
          if (!masterConfig.tun) masterConfig.tun = {};
          masterConfig.tun['exclude-package'] = customConfig[key];
        } else if (key === 'rule-providers' && customConfig[key] && typeof customConfig[key] === 'object' && !Array.isArray(customConfig[key])) {
          // Сливаем rule-providers по имени
          if (!masterConfig['rule-providers'] || typeof masterConfig['rule-providers'] !== 'object') {
            masterConfig['rule-providers'] = {};
          }
          for (const rpName of Object.keys(customConfig['rule-providers'])) {
            const existing = masterConfig['rule-providers'][rpName];
            if (existing && typeof existing === 'object') {
              Object.assign(existing, customConfig['rule-providers'][rpName]);
            } else {
              masterConfig['rule-providers'][rpName] = customConfig['rule-providers'][rpName];
            }
          }
        } else {
          // Перезаписываем или добавляем другие ключи (external-ui, secret и т.д.)
          masterConfig[key] = customConfig[key];
        }
      }
      console.log(`[Info] Merged custom.yaml for user ${user}`);
    }
  } catch (e) {
    console.error(`[Error] Failed to parse custom.yaml for user ${user}:`, e.message);
  }
  return masterConfig;
}

function getProtocolRank(p) {
  const type = String((p && p.type) || '').toLowerCase();
  if (type === 'hysteria2' || type === 'hysteria') return 30;
  if (type === 'vless') return 20;
  if (type === 'wireguard') return 10;
  return 0;
}

function isCdnProxy(p) {
  if (!p || typeof p !== 'object') return false;
  return /(?:^|[\s_-])(cdn|бс|whitelist|beget)(?:$|[\s_-])/i.test(String(p.name || ''));
}

const CASCADE_PREFIX = 'МСК->';
const CASCADE_DIALER_GROUP = '♻️ Автовыбор РФ';

function isCascadeProxy(p) {
  if (!p || typeof p !== 'object') return false;
  return Boolean(p['dialer-proxy']) || String(p.name || '').startsWith(CASCADE_PREFIX);
}

function getCascadeProtocolScore(p) {
  const type = String((p && p.type) || '').toLowerCase();
  // Prefer VLESS (TCP/XHTTP/Reality: works cleanly over any RU hop — UDP Hy2/AWG or TCP fallback,
  // no double-QUIC jitter); fall back to Hysteria 2 when a server has no VLESS.
  // Never cascade WireGuard/AWG (same PrivateKey via 2 endpoints causes self-roaming collisions).
  if (type === 'vless') return String(p.network || '').toLowerCase() === 'xhttp' ? 30 : 25;
  if (type === 'hysteria2' || type === 'hysteria') return 15;
  return 0;
}

function buildCascadeProxies(foreignProxies, ruProxies) {
  if (!Array.isArray(ruProxies) || ruProxies.length === 0) return [];
  if (!Array.isArray(foreignProxies) || foreignProxies.length === 0) return [];

  const bestByServer = new Map();
  for (const p of foreignProxies) {
    if (!p || isCascadeProxy(p) || isCdnProxy(p)) continue;
    const score = getCascadeProtocolScore(p);
    if (score <= 0) continue;
    const hostKey = String(p.server || '').trim().toLowerCase();
    if (!hostKey) continue;
    const prev = bestByServer.get(hostKey);
    if (!prev || score > prev.score) {
      bestByServer.set(hostKey, { proxy: p, score });
    }
  }

  const cascades = [];
  for (const { proxy } of bestByServer.values()) {
    const clone = JSON.parse(JSON.stringify(proxy));
    clone.name = `${CASCADE_PREFIX}${clone.name}`;
    clone['dialer-proxy'] = CASCADE_DIALER_GROUP;
    cascades.push(clone);
  }
  return cascades.sort(sortProxies);
}

function sortProxies(a, b) {
  const aName = String((a && a.name) || '');
  const bName = String((b && b.name) || '');
  const aPin = aName.startsWith('0_');
  const bPin = bName.startsWith('0_');
  if (aPin && !bPin) return -1;
  if (!aPin && bPin) return 1;

  // Cascade proxies (МСК->...) ALWAYS sit at the very bottom as last-resort fallback
  const aCascade = isCascadeProxy(a);
  const bCascade = isCascadeProxy(b);
  if (!aCascade && bCascade) return -1;
  if (aCascade && !bCascade) return 1;

  const aCdn = isCdnProxy(a);
  const bCdn = isCdnProxy(b);
  if (!aCdn && bCdn) return -1;
  if (aCdn && !bCdn) return 1;

  const a10g = aName.includes('10гбит') || aName.includes('10G') || aName.includes('10gbit');
  const b10g = bName.includes('10гбит') || bName.includes('10G') || bName.includes('10gbit');
  if (a10g && !b10g) return -1;
  if (!a10g && b10g) return 1;

  const aRank = getProtocolRank(a);
  const bRank = getProtocolRank(b);
  if (aRank !== bRank) return bRank - aRank;
  return aName.localeCompare(bName);
}

function getProxyDedupKey(p) {
  const dialer = p && p['dialer-proxy'] ? `:via=${p['dialer-proxy']}` : '';
  const base = `${p.type}:${p.server}:${p.port}${dialer}`;
  if (p.type === 'vless' || p.type === 'vmess' || p.type === 'trojan') {
    const sec = p['reality-opts'] ? 'reality' : (p.tls ? 'tls' : 'none');
    const netPath =
      (p['xhttp-opts'] && p['xhttp-opts'].path) ||
      (p['ws-opts'] && p['ws-opts'].path) ||
      (p['grpc-opts'] && p['grpc-opts']['grpc-service-name']) ||
      '';
    return `${base}:${p.network || 'tcp'}:${sec}:${p.flow || ''}:${p.servername || p.sni || ''}:${netPath}`;
  }
  return base;
}

function deduplicateProxies(list) {
  const seen = new Set();
  const unique = [];
  for (const p of list) {
    const key = getProxyDedupKey(p);
    if (seen.has(key)) continue;
    seen.add(key);
    unique.push(p);
  }
  const nameCounts = new Map();
  for (const p of unique) {
    const base = p.name || 'proxy';
    const count = (nameCounts.get(base) || 0) + 1;
    nameCounts.set(base, count);
    if (count > 1) {
      p.name = `${base}-${count}`;
    }
  }
  return unique.sort(sortProxies);
}

const AWG_V3_CLIENT_TIMER_DEFAULTS = {
  'rekey-after-time': '100-115',
  'rekey-timeout': '4-6',
  'reject-after-time': '170-180',
  'keepalive-timeout': '8-12',
  'max-handshake-attempts': '15-20'
};

// ============================================================
// Deterministic MSK-tested AWG 3.1 client-side obfuscation
// (verified against amneziawg-linux-kernel-module & Mihomo v1.19.34):
// - ONLY touches unidirectional TX fields: i1..i5, jc/jmin/jmax,
//   content-padding-addition, and v3 client timers.
// - NEVER touches server-matched fields: s1..s4, h1..h4,
//   header-protection-key, random-trailers, disable-cookies.
// - Strictly uses CPS tags <b>, <r>, <rc>, <rd>, <t> (NO <c>,
//   which crashes metacubex/amneziawg-go).
// - Enforces Moscow mobile TSPU limits: jc=3, jmin 30..48, jmax <= 110.
// ============================================================
const AWG3_MSK_PRESET_NAMES = [
  'dns-reply-bivlked',
  'dtls12-mistgate',
  'webrtc-stun-dtls',
  'stun-bare-mistgate',
  'dns-query-triplet-mistgate'
];

// RFC 6347 DTLS 1.2 ClientHello (147 B exact: 13B record + 12B hs + 122B body)
const AWG3_DTLS12_CLIENT_HELLO =
  '<b 0x16feff000000000000000000860100007a000000000000007afefd><t><r 28>' +
  '<b 0x00000014c02bc02fcca9cca8c00ac009c013c014002f00350100003c000e000700040001000700000a00080006001d00170018000b00020100000d001200100403080404010503080505010806060100170000ff01000100>';

// RFC 5389 bare STUN Binding Request (20 B exact, magic cookie 0x2112a442)
const AWG3_STUN_BARE = '<b 0x000100002112a442><r 12>';

// Neutral global CDN/vendor domains for DNS query mimicry (avoid .ru to foreign VPS)
const AWG3_NEUTRAL_DNS_DOMAINS = [
  'fonts.gstatic.com',
  'download.windowsupdate.com',
  'cdnjs.cloudflare.com',
  'cdn.jsdelivr.net',
  'ajax.googleapis.com',
  'update.googleapis.com',
  's3.amazonaws.com',
  'msedge.api.cdp.microsoft.com'
];

const AWG3_DNS_TTLS_HEX = ['0000003c', '0000012c', '00000384', '00000e10'];
const AWG3_DNS_ANSWER_PREFIXES = [
  [17, 253],
  [198, 51],
  [203, 0],
  [104, 18],
  [151, 101]
];

function encodeDnsQnameHex(domain) {
  let hex = '';
  for (const label of String(domain).toLowerCase().split('.')) {
    if (!label) continue;
    const buf = Buffer.from(label, 'ascii');
    hex += buf.length.toString(16).padStart(2, '0') + buf.toString('hex');
  }
  return hex + '00';
}

function toHexByte(n) {
  return (n & 0xff).toString(16).padStart(2, '0');
}

function buildAwg3MskObfuscation(seedInput, forcedPresetIndex = null) {
  const hash = crypto.createHash('sha256').update(String(seedInput)).digest();
  const u8 = idx => hash[idx % hash.length];
  const presetIndex =
    Number.isInteger(forcedPresetIndex) && forcedPresetIndex >= 0
      ? forcedPresetIndex % AWG3_MSK_PRESET_NAMES.length
      : u8(0) % AWG3_MSK_PRESET_NAMES.length;
  const presetName = AWG3_MSK_PRESET_NAMES[presetIndex];

  const cps = {};
  if (presetName === 'dns-reply-bivlked') {
    const anCount = (u8(1) % 2) + 1; // 1 or 2 A records
    const labelLen = 20 + (u8(2) % 43); // 20..62
    const ttlHex = AWG3_DNS_TTLS_HEX[u8(3) % AWG3_DNS_TTLS_HEX.length];
    const [p1, p2] = AWG3_DNS_ANSWER_PREFIXES[u8(4) % AWG3_DNS_ANSWER_PREFIXES.length];
    let answersHex = '';
    for (let i = 0; i < anCount; i++) {
      const o3 = 1 + ((u8(5 + i * 2) % 250));
      const o4 = 1 + ((u8(6 + i * 2) % 250));
      answersHex += `c00c00010001${ttlHex}0004${toHexByte(p1)}${toHexByte(p2)}${toHexByte(o3)}${toHexByte(o4)}`;
    }
    cps.i1 =
      `<r 2><b 0x85800001000${anCount}00000000${toHexByte(labelLen)}>` +
      `<rc ${labelLen}>` +
      `<b 0x0463646e730669636c6f756403636f6d0000010001${answersHex}>`;
  } else if (presetName === 'dtls12-mistgate') {
    cps.i1 = AWG3_DTLS12_CLIENT_HELLO;
  } else if (presetName === 'webrtc-stun-dtls') {
    cps.i1 = AWG3_STUN_BARE;
    cps.i2 = AWG3_DTLS12_CLIENT_HELLO;
  } else if (presetName === 'stun-bare-mistgate') {
    cps.i1 = AWG3_STUN_BARE;
  } else {
    // dns-query-triplet-mistgate (RFC 1035 + EDNS0: A, AAAA, HTTPS type 65, shuffled)
    const domain = AWG3_NEUTRAL_DNS_DOMAINS[u8(1) % AWG3_NEUTRAL_DNS_DOMAINS.length];
    const qnameHex = encodeDnsQnameHex(domain);
    const ednsUdpSize = (u8(2) & 1) === 0 ? '04d0' : '1000'; // 1232 or 4096
    const qtypes = ['0001', '001c', '0041'];
    // Deterministic Fisher-Yates shuffle of the 3 query types
    for (let i = qtypes.length - 1; i > 0; i--) {
      const j = u8(3 + i) % (i + 1);
      [qtypes[i], qtypes[j]] = [qtypes[j], qtypes[i]];
    }
    qtypes.forEach((qt, idx) => {
      cps[`i${idx + 1}`] = `<r 2><b 0x01000001000000000001${qnameHex}${qt}0001000029${ednsUdpSize}000000000000>`;
    });
  }

  // Mobile-safe Moscow TSPU junk bounds (Tele2: Jc=3 >95%; Yota: Jmax <= 110)
  const jc = 3;
  const jmin = 30 + (u8(10) % 19); // 30..48
  const jmaxSpread = 30 + (u8(11) % 33); // 30..62
  const jmax = Math.min(jmin + jmaxSpread, 110);

  // Unidirectional TX transport padding (server trims to inner IP length)
  const cpaLo = 16 + (u8(12) % 17); // 16..32
  const cpaHi = 72 + (u8(13) % 49); // 72..120

  // Gentle client timer jitter within safe kernel bounds (reject-after-time <= 180!)
  const rekeyLo = 98 + (u8(14) % 8); // 98..105
  const rekeyHi = rekeyLo + 10 + (u8(15) % 6); // 108..120 (clamped <= 118)
  const clampedRekeyHi = Math.min(rekeyHi, 118);

  return {
    presetName,
    jc,
    jmin,
    jmax,
    cps,
    'content-padding-addition': `${cpaLo}-${cpaHi}`,
    'rekey-after-time': `${rekeyLo}-${clampedRekeyHi}`,
    'rekey-timeout': '4-6',
    'reject-after-time': '170-180',
    'keepalive-timeout': '8-12',
    'max-handshake-attempts': '15-20'
  };
}

function applyAwg3Obfuscation(p, seedInput, forcedPresetIndex = null) {
  if (!p || p.type !== 'wireguard') return p;
  const awg = p['amnezia-wg-option'];
  if (!awg || typeof awg !== 'object' || Number(awg.version) !== 3) return p;

  const obfs = buildAwg3MskObfuscation(seedInput, forcedPresetIndex);
  const nextAwg = { ...awg };

  // Clear previous client-side CPS packets before applying the new preset
  for (const k of ['i1', 'i2', 'i3', 'i4', 'i5']) {
    delete nextAwg[k];
  }
  for (const [k, v] of Object.entries(obfs.cps)) {
    nextAwg[k] = v;
  }

  nextAwg.jc = obfs.jc;
  nextAwg.jmin = obfs.jmin;
  nextAwg.jmax = obfs.jmax;
  nextAwg['content-padding-addition'] = obfs['content-padding-addition'];
  nextAwg['rekey-after-time'] = obfs['rekey-after-time'];
  nextAwg['rekey-timeout'] = obfs['rekey-timeout'];
  nextAwg['reject-after-time'] = obfs['reject-after-time'];
  nextAwg['keepalive-timeout'] = obfs['keepalive-timeout'];
  nextAwg['max-handshake-attempts'] = obfs['max-handshake-attempts'];

  // Never enable random-trailers or disable-cookies client-side
  delete nextAwg['random-trailers'];
  delete nextAwg['disable-cookies'];

  return { ...p, 'amnezia-wg-option': nextAwg };
}

function discoverUserSlots(userDir) {
  const slotsDir = path.join(userDir, 'slots');
  if (!fs.existsSync(slotsDir)) return [];
  return fs.readdirSync(slotsDir)
    .filter(name => /^s([1-9]\d*)$/.test(name) && fs.statSync(path.join(slotsDir, name)).isDirectory())
    .sort((a, b) => parseInt(a.slice(1), 10) - parseInt(b.slice(1), 10));
}

function mergeSlotProxies(baseProxies, slotProxies) {
  const overrideKeys = new Set((slotProxies || []).map(getProxyDedupKey));
  const keptBase = (baseProxies || [])
    .filter(p => !overrideKeys.has(getProxyDedupKey(p)))
    .map(p => JSON.parse(JSON.stringify(p)));
  const overrides = (slotProxies || []).map(p => JSON.parse(JSON.stringify(p)));
  return deduplicateProxies([...keptBase, ...overrides]);
}

function cleanupStaleSlotFiles(token, activeSlotNames) {
  const active = new Set(activeSlotNames || []);
  const cfgRe = new RegExp(`^${token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}_(s[1-9]\\d*)$`);
  for (const fname of fs.readdirSync(CONFIGS_DIR)) {
    const m = cfgRe.exec(fname);
    if (m && !active.has(m[1])) {
      try { fs.unlinkSync(path.join(CONFIGS_DIR, fname)); } catch {}
    }
  }
  const provRe = new RegExp(`^${token.replace(/[.*+?^${}()|[\]\\]/g, '\\$&')}_(s[1-9]\\d*)_(?:ru|foreign|youtube)\\.yaml$`);
  for (const fname of fs.readdirSync(PROVIDERS_DIR)) {
    const m = provRe.exec(fname);
    if (m && !active.has(m[1])) {
      try { fs.unlinkSync(path.join(PROVIDERS_DIR, fname)); } catch {}
    }
  }
}

// Отключаем remote-dns-resolve, persistent-keepalive (чтобы не слать фикс. 20с UDP-маяки и не сажать батарею
// на резервных AWG-нодах), убираем 172.x Docker-DNS и применяем клиентские оптимизации Mihomo (>= v1.19.33).
function sanitizeWireGuard(p) {
  if (p && p.type === 'wireguard') {
    delete p['remote-dns-resolve'];
    delete p['persistent-keepalive'];
    delete p.awgVersion;
    if (p.dns && Array.isArray(p.dns)) {
      p.dns = p.dns.filter(d => !/^172\.(1[6-9]|2[0-9]|3[0-1])\./.test(d));
      if (p.dns.length === 0) delete p.dns;
    }

    if (!p.mtu) p.mtu = 1280;
    p['ip-stack'] = {
      mode: 'mips',
      ...(p['ip-stack'] && typeof p['ip-stack'] === 'object' ? p['ip-stack'] : {}),
      'congestion-controller': 'bbr3'
    };

    const awg = p['amnezia-wg-option'];
    if (awg && typeof awg === 'object' && Number(awg.version) === 3) {
      for (const [k, v] of Object.entries(AWG_V3_CLIENT_TIMER_DEFAULTS)) {
        if (awg[k] === undefined) awg[k] = v;
      }
    }
  }
  return p;
}

const HAS_FLAG_EMOJI_RE = /[\u{1F1E6}-\u{1F1FF}]{2}/u;

const COUNTRY_FLAG_RULES = [
  { flag: '🇳🇱', re: /(нидерланд|голланд|nether|holland|amsterdam|10гбит-hy2)/i, iso: 'NL' },
  { flag: '🇩🇪', re: /(герман|франкфурт|берлин|мюнхен|germany|frankfurt|berlin|munich)/i, iso: 'DE' },
  { flag: '🇸🇪', re: /(швец|стокгольм|sweden|stockholm)/i, iso: 'SE' },
  { flag: '🇫🇮', re: /(финлянд|хельсинк|finland|helsinki)/i, iso: 'FI' },
  { flag: '🇵🇱', re: /(польш|варшав|poland|warsaw)/i, iso: 'PL' },
  { flag: '🇷🇺', re: /(росси|москв|мск|питер|спб|казан|новосиб|екатеринбург|бегет|russia|moscow|beget)/i, iso: 'RU' },
  { flag: '🇺🇸', re: /(сша|америк|нью-йорк|usa|america|newyork|dallas|miami|ashburn|seattle)/i, iso: 'US' },
  { flag: '🇬🇧', re: /(великобрит|англи|лондон|britain|england|london)/i, iso: 'UK|GB' },
  { flag: '🇫🇷', re: /(франц|париж|france|paris)/i, iso: 'FR' },
  { flag: '🇨🇭', re: /(швейцар|цюрих|switzerland|zurich)/i, iso: 'CH' },
  { flag: '🇦🇹', re: /(австри|вена|austria|vienna)/i, iso: 'AT' },
  { flag: '🇨🇿', re: /(чехи|праг|czech|prague)/i, iso: 'CZ' },
  { flag: '🇪🇪', re: /(эстон|таллин|estonia|tallinn)/i, iso: 'EE' },
  { flag: '🇱🇻', re: /(латв|рига|latvia|riga)/i, iso: 'LV' },
  { flag: '🇱🇹', re: /(литв|вильнюс|lithuania|vilnius)/i, iso: 'LT' },
  { flag: '🇳🇴', re: /(норвег|осло|norway|oslo)/i, iso: 'NO' },
  { flag: '🇹🇷', re: /(турц|стамбул|turkey|istanbul)/i, iso: 'TR' },
  { flag: '🇰🇿', re: /(казахстан|алмат|астан|kazakhstan|almaty|astana)/i, iso: 'KZ' },
  { flag: '🇸🇬', re: /(сингапур|singapore)/i, iso: 'SG' },
  { flag: '🇯🇵', re: /(япон|токио|japan|tokyo)/i, iso: 'JP' },
  { flag: '🇭🇰', re: /(гонконг|hongkong|hong[\s_-]?kong)/i, iso: 'HK' },
  { flag: '🇰🇷', re: /(коре|сеул|korea|seoul)/i, iso: 'KR' },
  { flag: '🇨🇦', re: /(канад|торонто|canada|toronto)/i, iso: 'CA' },
  { flag: '🇮🇹', re: /(итал|милан|italy|milan)/i, iso: 'IT' },
  { flag: '🇪🇸', re: /(испан|мадрид|spain|madrid)/i, iso: 'ES' },
  { flag: '🇮🇪', re: /(ирланд|дублин|ireland|dublin)/i, iso: 'IE' },
  { flag: '🇧🇪', re: /(бельг|брюссел|belgium|brussels)/i, iso: 'BE' },
  { flag: '🇧🇬', re: /(болгар|софи|bulgaria|sofia)/i, iso: 'BG' },
  { flag: '🇷🇴', re: /(румын|бухарест|romania|bucharest)/i, iso: 'RO' },
  { flag: '🇺🇦', re: /(украин|киев|ukraine|kyiv)/i, iso: 'UA' },
  { flag: '🇲🇩', re: /(молдов|кишин|moldova|chisinau)/i, iso: 'MD' },
  { flag: '🇬🇪', re: /(груз|тбилис|georgia|tbilisi)/i, iso: 'GE' },
  { flag: '🇦🇲', re: /(армен|ереван|armenia|yerevan)/i, iso: 'AM' },
  { flag: '🇦🇪', re: /(оаэ|дуба|dubai|uae)/i, iso: 'AE' }
].map(r => ({
  flag: r.flag,
  re: r.re,
  isoRe: new RegExp(`(?<![A-Za-zА-Яа-яЁё])(?:${r.iso})(?![A-Za-zА-Яа-яЁё])`)
}));

function detectCountryFlag(name, defaultFlag = '') {
  const s = String(name || '').trim();
  if (!s || HAS_FLAG_EMOJI_RE.test(s)) return '';
  for (const rule of COUNTRY_FLAG_RULES) {
    if (rule.re.test(s) || rule.isoRe.test(s)) return rule.flag;
  }
  return defaultFlag;
}

function addCountryFlag(p, defaultFlag = '') {
  if (!p || typeof p !== 'object' || !p.name) return p;
  const flag = detectCountryFlag(p.name, defaultFlag);
  if (!flag) return p;
  return { ...p, name: `${flag} ${p.name}` };
}

function sortYoutubeProxies(foreignProxies) {
  const directExcluded = [];
  const directRest = [];
  const cascadeExcluded = [];
  const cascadeRest = [];
  for (const p of foreignProxies || []) {
    const name = String((p && p.name) || '');
    const isGeminiExcluded = GEMINI_EXCLUDE_REGEX.test(name);
    if (isCascadeProxy(p)) {
      if (isGeminiExcluded) cascadeExcluded.push(p);
      else cascadeRest.push(p);
    } else if (isGeminiExcluded) {
      directExcluded.push(p);
    } else {
      directRest.push(p);
    }
  }
  return [...directExcluded, ...directRest, ...cascadeExcluded, ...cascadeRest];
}

// Process all users in the data directory
async function buildAll(overrideArg) {
  if (!fs.existsSync(DATA_DIR)) {
    console.log(`Directory ${DATA_DIR} does not exist. Created it.`);
    fs.mkdirSync(DATA_DIR, { recursive: true });
    return;
  }

  const rawArg = (overrideArg !== undefined ? overrideArg : (process.argv[2] || '')).toLowerCase().trim();
  const isTestRun = rawArg === 'test';

  if (isTestRun) {
    console.log(`[mode] Test build: rebuilding ONLY test user (${TEST_USER})`);
  } else {
    console.log('[mode] Full build: rebuilding all users');
  }

  // Загружаем список RU-пакетов (legiz) один раз для всех юзеров
  let ruPackages = [];
  try {
    ruPackages = loadRuPackages();
    console.log(`[info] loaded ${ruPackages.length} RU package(s) for tun.exclude-package`);
  } catch (e) {
    console.error(`[warn] failed to load RU packages: ${e.message}`);
    console.error(`[warn] continuing without tun.exclude-package`);
  }

  const users = fs.readdirSync(DATA_DIR).filter(f => fs.statSync(path.join(DATA_DIR, f)).isDirectory());

  let usersToProcess = users;
  if (isTestRun) {
    const targets = users.filter(u => isTestTarget(u, users));
    if (targets.length > 0) {
      usersToProcess = targets;
      console.log(`[info] Test mode: rebuilding ONLY test user(s): ${usersToProcess.join(', ')}`);
    } else {
      console.warn(`[warn] test target '${TEST_USER}' not found in data/. Available: ${users.join(', ')}`);
    }
  }

  const subInfoMap = {};

  for (const user of usersToProcess) {
    const userDir = path.join(DATA_DIR, user);
    const ruDir = path.join(userDir, 'ru');
    const foreignDir = path.join(userDir, 'foreign');
    const tokenFile = path.join(userDir, 'token.txt');

    // Безопасность: Генерируем или читаем токен подписки (anti-bruteforce)
    let token = '';
    if (fs.existsSync(tokenFile)) {
      token = fs.readFileSync(tokenFile, 'utf-8').trim();
    } else {
      token = crypto.randomBytes(16).toString('hex');
      fs.writeFileSync(tokenFile, token, { mode: 0o600 });
      console.log(`[Info] Generated new secure token for user: ${user}`);
    }

    let ruProxies = await collectProxiesFromDir(ruDir);
    let foreignProxies = await collectProxiesFromDir(foreignDir);

    ruProxies = ruProxies.map(sanitizeWireGuard).filter(isValidProxy);
    foreignProxies = foreignProxies.map(sanitizeWireGuard).filter(isValidProxy);

    ruProxies = deduplicateProxies(ruProxies).map(p => addCountryFlag(p, '🇷🇺'));
    const directForeignProxies = deduplicateProxies(foreignProxies).map(p => addCountryFlag(p));
    foreignProxies = deduplicateProxies([
      ...directForeignProxies,
      ...buildCascadeProxies(directForeignProxies, ruProxies)
    ]);
    const youtubeProxies = sortYoutubeProxies(foreignProxies);

    if (ruProxies.length === 0 && foreignProxies.length === 0) {
      console.log(`[Warning] No proxies found for user ${user}. Skipping.`);
      continue;
    }

    const ruPath = path.join(PROVIDERS_DIR, `${token}_ru.yaml`);
    const foreignPath = path.join(PROVIDERS_DIR, `${token}_foreign.yaml`);
    const youtubePath = path.join(PROVIDERS_DIR, `${token}_youtube.yaml`);
    const ruAwgPath = path.join(PROVIDERS_DIR, `${token}_ru_awg.yaml`);
    const foreignAwgPath = path.join(PROVIDERS_DIR, `${token}_foreign_awg.yaml`);
    const configPath = path.join(CONFIGS_DIR, `${token}`);

    if (fs.existsSync(ruAwgPath)) { try { fs.unlinkSync(ruAwgPath); } catch {} }
    if (fs.existsSync(foreignAwgPath)) { try { fs.unlinkSync(foreignAwgPath); } catch {} }

    // Write Providers
    fs.writeFileSync(ruPath, yaml.dump({ proxies: ruProxies }, { indent: 2, lineWidth: -1 }));
    fs.writeFileSync(foreignPath, yaml.dump({ proxies: foreignProxies }, { indent: 2, lineWidth: -1 }));
    fs.writeFileSync(youtubePath, yaml.dump({ proxies: youtubeProxies }, { indent: 2, lineWidth: -1 }));

    const isIos = isIosUser(userDir);
    const userPackages = isIos ? [] : ruPackages;
    const adblockMode = getAdblockPreference(userDir, isIos);
    const userOptions = {
      ios: isIos,
      adblock: adblockMode,
      youtubeProviderUrl: `${BASE_URL}/providers/${token}_youtube.yaml`
    };

    // Write Master Config
    const rawMaster = generateConfig(
      user,
      `${BASE_URL}/providers/${token}_ru.yaml`,
      `${BASE_URL}/providers/${token}_foreign.yaml`,
      userPackages,
      userOptions
    );
    rawMaster['profile-name'] = process.env.PROFILE_NAME || 'Subscription Manager';
    const masterConfig = applyCustomConfig(rawMaster, userDir, user);
    fs.writeFileSync(configPath, yaml.dump(masterConfig, { indent: 2, lineWidth: -1 }));

    // Optional multi-device AWG slots: data/<user>/slots/s1..sN/{foreign,ru}/
    const slotNames = discoverUserSlots(userDir);
    cleanupStaleSlotFiles(token, slotNames);
    if (slotNames.length > 0) {
      const userSeedOffset = crypto.createHash('sha256').update(token).digest()[0];
      for (let slotIdx = 0; slotIdx < slotNames.length; slotIdx++) {
        const slotName = slotNames[slotIdx];
        const slotDir = path.join(userDir, 'slots', slotName);
        const slotRuRaw = (await collectProxiesFromDir(path.join(slotDir, 'ru')))
          .map(sanitizeWireGuard)
          .filter(isValidProxy)
          .map(p => applyAwg3Obfuscation(p, `${token}:${slotName}:ru:${p.server}:${p.port}`, userSeedOffset + slotIdx))
          .map(p => addCountryFlag(p, '🇷🇺'));
        const slotForeignRaw = (await collectProxiesFromDir(path.join(slotDir, 'foreign')))
          .map(sanitizeWireGuard)
          .filter(isValidProxy)
          .map(p => applyAwg3Obfuscation(p, `${token}:${slotName}:foreign:${p.server}:${p.port}`, userSeedOffset + slotIdx))
          .map(p => addCountryFlag(p));

        const slotForeignDirect = slotForeignRaw.length > 0
          ? mergeSlotProxies(directForeignProxies, slotForeignRaw)
          : directForeignProxies;
        const slotRuEffective = slotRuRaw.length > 0
          ? mergeSlotProxies(ruProxies, slotRuRaw)
          : ruProxies;
        const slotForeignProxies = deduplicateProxies([
          ...slotForeignDirect,
          ...buildCascadeProxies(slotForeignDirect, slotRuEffective)
        ]);
        const slotYoutubeProxies = sortYoutubeProxies(slotForeignProxies);

        let slotRuUrl = `${BASE_URL}/providers/${token}_ru.yaml`;
        if (slotRuRaw.length > 0) {
          fs.writeFileSync(
            path.join(PROVIDERS_DIR, `${token}_${slotName}_ru.yaml`),
            yaml.dump({ proxies: slotRuEffective }, { indent: 2, lineWidth: -1 })
          );
          slotRuUrl = `${BASE_URL}/providers/${token}_${slotName}_ru.yaml`;
        } else {
          const staleSlotRu = path.join(PROVIDERS_DIR, `${token}_${slotName}_ru.yaml`);
          if (fs.existsSync(staleSlotRu)) { try { fs.unlinkSync(staleSlotRu); } catch {} }
        }

        const slotForeignUrl = `${BASE_URL}/providers/${token}_${slotName}_foreign.yaml`;
        const slotYoutubeUrl = `${BASE_URL}/providers/${token}_${slotName}_youtube.yaml`;
        fs.writeFileSync(
          path.join(PROVIDERS_DIR, `${token}_${slotName}_foreign.yaml`),
          yaml.dump({ proxies: slotForeignProxies }, { indent: 2, lineWidth: -1 })
        );
        fs.writeFileSync(
          path.join(PROVIDERS_DIR, `${token}_${slotName}_youtube.yaml`),
          yaml.dump({ proxies: slotYoutubeProxies }, { indent: 2, lineWidth: -1 })
        );

        const rawSlotMaster = generateConfig(
          user,
          slotRuUrl,
          slotForeignUrl,
          userPackages,
          { ...userOptions, youtubeProviderUrl: slotYoutubeUrl }
        );
        rawSlotMaster['profile-name'] = process.env.PROFILE_NAME || 'Subscription Manager';
        const slotMasterConfig = applyCustomConfig(rawSlotMaster, userDir, user);
        fs.writeFileSync(
          path.join(CONFIGS_DIR, `${token}_${slotName}`),
          yaml.dump(slotMasterConfig, { indent: 2, lineWidth: -1 })
        );
      }
      console.log(`[Info] Generated ${slotNames.length} device slot(s) for user ${user}: ${slotNames.join(', ')}`);
    }

    const subInfo = parseUserTimer(userDir);
    if (subInfo) {
      subInfoMap[`~*/configs/${token}$`] = subInfo;
    }

    console.log(`[Success] Generated configs for user: ${user}${isIos ? ' [iOS]' : ''} [adblock: ${adblockMode}]`);
    console.log(`  -> Subscription Link: ${BASE_URL}/configs/${token}`);
  }

  const subInfoMapPath = path.join(DATA_DIR, '.sub_info.map');
  const legacyMapPath = path.join(PUBLIC_DIR, '.sub_info.map');
  if (fs.existsSync(legacyMapPath)) {
    try { fs.unlinkSync(legacyMapPath); } catch {}
  }
  let finalSubInfo = {};
  if (isTestRun && fs.existsSync(subInfoMapPath)) {
    for (const line of fs.readFileSync(subInfoMapPath, 'utf8').split('\n')) {
      const m = line.trim().match(/^(\S+)\s+"([^"]+)";/);
      if (m) finalSubInfo[m[1]] = m[2];
    }
  }
  Object.assign(finalSubInfo, subInfoMap);
  const mapLines = Object.entries(finalSubInfo).map(([k, v]) => `${k} "${v}";`);
  fs.writeFileSync(subInfoMapPath, mapLines.length > 0 ? mapLines.join('\n') + '\n' : '# subscription map\n', 'utf8');

  const templateHtml = path.join(__dirname, '..', 'templates', 'sub.html');
  const targetHtml = path.join(PUBLIC_DIR, 'sub.html');
  if (fs.existsSync(templateHtml)) {
    fs.copyFileSync(templateHtml, targetHtml);
  }
}

module.exports = {
  isAwgProxy,
  isCdnProxy,
  isCascadeProxy,
  buildCascadeProxies,
  sortProxies,
  getProxyDedupKey,
  deduplicateProxies,
  sanitizeWireGuard,
  AWG3_MSK_PRESET_NAMES,
  buildAwg3MskObfuscation,
  applyAwg3Obfuscation,
  discoverUserSlots,
  mergeSlotProxies,
  detectCountryFlag,
  addCountryFlag,
  sortYoutubeProxies,
  buildDns,
  buildTun,
  buildSniffer,
  buildProxyProviders,
  buildProxyGroups,
  buildRuleProviders,
  buildRules,
  generateConfig,
  isIosUser,
  getAdblockPreference,
  parseUserTimer,
  buildAll
};

if (require.main === module) {
  buildAll().catch(console.error);
}
