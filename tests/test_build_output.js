'use strict';
const assert = require('assert');
const path = require('path');
const fs = require('fs');
const build = require('../src/build');

async function testDns() {
  const dns = build.buildDns();
  assert.strictEqual(dns.enable, true);
  assert.strictEqual(dns.ipv6, false);
  assert.strictEqual(dns['prefer-ipv4'], undefined, 'prefer-ipv4 must not exist in dns');
  assert.strictEqual(dns['cache-algorithm'], 'arc', 'cache-algorithm must be arc');
  assert.strictEqual(dns['respect-rules'], true, 'respect-rules must be true');

  assert.ok(Array.isArray(dns['proxy-server-nameserver']), 'proxy-server-nameserver must be an array');
  assert.ok(dns['proxy-server-nameserver'].some(s => s.includes('yandex')), 'proxy-server-nameserver must include yandex');
  assert.strictEqual(dns['proxy-server-nameserver'].includes('system'), false, 'proxy-server-nameserver must not fall back to system DNS (broke mihomo-bin CLI)');
  assert.ok(
    dns['proxy-server-nameserver'].filter(s => s !== 'system').every(s => s.includes('disable-ipv6=true')),
    'non-system proxy-server-nameserver entries must have disable-ipv6=true'
  );
  assert.ok(dns['direct-nameserver'].every(s => s.includes('disable-ipv6=true')), 'direct-nameserver must have disable-ipv6=true');

  assert.ok(dns.nameserver.every(ns => ns.includes('#🌍 Зарубежный сервер')), 'nameserver DoH must route to proxy group via # suffix');
  assert.ok(dns.nameserver.some(ns => ns.includes('1.1.1.1')), 'nameserver must include 1.1.1.1');
  assert.ok(dns.nameserver.some(ns => ns.includes('8.8.8.8')), 'nameserver must include 8.8.8.8');

  assert.ok(dns['fake-ip-filter'].includes('*'), 'fake-ip-filter must include * for single-label hostnames');
  assert.ok(dns['fake-ip-filter'].includes('rule-set:geosite-private'), 'fake-ip-filter must include rule-set:geosite-private');
  assert.ok(dns['fake-ip-filter'].includes('+.lan'), 'fake-ip-filter must include +.lan');
  assert.ok(dns['fake-ip-filter'].includes('+.local'), 'fake-ip-filter must include +.local');
  assert.ok(dns['fake-ip-filter'].includes('+.home.arpa'), 'fake-ip-filter must include +.home.arpa');
  assert.ok(dns['fake-ip-filter'].includes('+.msftncsi.com'), 'fake-ip-filter must include msftncsi');
  assert.ok(dns['fake-ip-filter'].includes('+.stun.*'), 'fake-ip-filter must include stun');
  assert.ok(dns['fake-ip-filter'].includes('+.stun.*.*'), 'fake-ip-filter must include expanded stun');
  assert.ok(dns['fake-ip-filter'].includes('+.pool.ntp.org'), 'fake-ip-filter must include pool.ntp.org');
  assert.ok(dns['fake-ip-filter'].includes('time.*.com'), 'fake-ip-filter must include time.*.com');
  assert.strictEqual(dns['fake-ip-filter'].includes('+.telegram.org'), false, 'telegram must NOT be in fake-ip-filter');

  assert.deepStrictEqual(dns['nameserver-policy']['*'], ['system'], 'nameserver-policy must include * -> system');
  assert.deepStrictEqual(dns['nameserver-policy']['rule-set:geosite-private'], ['system'], 'nameserver-policy must include geosite-private -> system');
  assert.ok(dns['nameserver-policy']['rule-set:geosite-ru'], 'nameserver-policy must include rule-set:geosite-ru');
  assert.strictEqual(dns['nameserver-policy']['geosite:category-ru'], undefined, 'geosite:category-ru must be replaced with MRS');
  assert.ok(dns['nameserver-policy']['+.ru'], 'nameserver-policy must include +.ru');
  assert.ok(dns['nameserver-policy']['+.xn--p1ai'], 'nameserver-policy must include +.xn--p1ai');

  console.log('ok - DNS configuration verified');
}

async function testTun() {
  const tun = build.buildTun([]);
  assert.strictEqual(tun.stack, undefined, 'stack must be omitted for backward compatibility');
  assert.deepStrictEqual(tun['inet6-address'], ['fdfe:dcba:9876::1/126'], 'inet6-address sinkhole must be enabled');
  assert.strictEqual(tun['route-exclude-address'].includes('::/127'), false);
  assert.strictEqual(tun['route-exclude-address'].includes('ff00::/8'), false);
  assert.ok(tun['route-exclude-address'].includes('fc00::/7'));

  assert.ok(tun['exclude-package'].includes('com.google.android.projection.gearhead'), 'Android Auto must be in exclude-package');
  const iosTun = build.buildTun(['some.pkg'], { ios: true });
  assert.strictEqual(iosTun['exclude-package'].length, 0, 'iOS must have empty exclude-package');

  console.log('ok - TUN stack omission and IPv6 sinkhole verified');
}

async function testSniffer() {
  const sniffer = build.buildSniffer();
  assert.strictEqual(sniffer.enable, true);
  assert.strictEqual(sniffer.sniff.QUIC, undefined, 'QUIC sniffing must be removed (no REJECT-QUIC rule)');
  assert.ok(sniffer.sniff.TLS, 'TLS sniffing must be present');
  assert.ok(Array.isArray(sniffer['skip-domain']), 'skip-domain must be an array');
  assert.ok(sniffer['skip-domain'].includes('Mijia Cloud'), 'skip-domain must include Mijia Cloud');
  assert.ok(sniffer['skip-domain'].includes('+.push.apple.com'), 'skip-domain must include +.push.apple.com');
  assert.ok(sniffer['skip-domain'].includes('+.apple.com'), 'skip-domain must include +.apple.com');
  assert.ok(sniffer['skip-domain'].includes('+.3gppnetwork.org'), 'skip-domain must include +.3gppnetwork.org');
  assert.ok(sniffer['skip-domain'].includes('+.msftconnecttest.com'), 'skip-domain must include +.msftconnecttest.com');
  console.log('ok - Sniffer verified (no QUIC, skip-domain present)');
}

async function testProxyGroups() {
  const groups = build.buildProxyGroups();
  const lbGroup = groups.find(g => g.name === '⚡ Параллельно');
  assert.ok(lbGroup, 'load-balance group must exist for all users');
  assert.strictEqual(lbGroup.type, 'load-balance');
  assert.strictEqual(lbGroup.strategy, 'sticky-sessions');
  assert.strictEqual(
    lbGroup['exclude-filter'],
    '(?i)((^|[\\s_-])(cdn|бс|whitelist)($|[\\s_-])|^мск->)',
    'load-balance must exclude CDN/whitelist and MSK cascade nodes'
  );

  const autoGroup = groups.find(g => g.name === '♻️ Автовыбор');
  assert.ok(autoGroup, 'Автовыбор group must exist');
  assert.strictEqual(autoGroup['exclude-filter'], undefined, 'Автовыбор must NOT have exclude-filter so failover to БС works');

  const foreignGroup = groups.find(g => g.name === '🌍 Зарубежный сервер');
  assert.deepStrictEqual(foreignGroup.proxies, ['♻️ Автовыбор', '⚡ Параллельно']);

  for (const name of ['♻️ Автовыбор', 'Для Gemini', 'Для YouTube', '♻️ Автовыбор РФ', '♻️ Сначала РФ', '⚡ Параллельно']) {
    const g = groups.find(item => item.name === name);
    assert.ok(g, `${name} group must exist`);
    assert.strictEqual(g.interval, 120, `${name} interval must be 120`);
    assert.strictEqual(g.timeout, 5000, `${name} timeout must be 5000`);
    assert.strictEqual(g['max-failed-times'], 3, `${name} max-failed-times must be 3`);
    assert.strictEqual(g.url, 'http://www.gstatic.com/generate_204', `${name} health-check URL must use HTTP gstatic`);
  }

  const aiGroup = groups.find(g => g.name === '🤖 AI (Нейронки)');
  assert.ok(aiGroup, 'AI group must exist');
  assert.strictEqual(aiGroup.hidden, undefined, 'AI group must be visible');
  assert.deepStrictEqual(aiGroup.proxies, ['Для Gemini', '🌍 Зарубежный сервер', '♻️ Автовыбор']);

  const adGroup = groups.find(g => g.name === 'Реклама');
  assert.ok(adGroup, 'Adblock group must exist');
  assert.deepStrictEqual(adGroup.proxies, ['🚫 Блокировать', 'Без VPN (напрямую)', '🌍 Зарубежный сервер']);
  assert.strictEqual(adGroup.use, undefined, 'Adblock must not list individual servers in use: [...]');

  const geminiGroup = groups.find(g => g.name === 'Для Gemini');
  assert.ok(geminiGroup, 'Для Gemini group must exist');
  const geminiRe = new RegExp(geminiGroup['exclude-filter'].replace(/^\(\?i\)/, ''), 'i');
  assert.ok(geminiRe.test('🇳🇱 Нидерланды [VLESS - tcp]'), 'Для Gemini must exclude 🇳🇱 Нидерланды [VLESS - tcp]');
  assert.ok(geminiRe.test('Нидерланды2awg'), 'Для Gemini must exclude Нидерланды2awg');
  assert.ok(geminiRe.test('10гбит-Hy2'), 'Для Gemini must exclude 10гбит-Hy2');

  const ytFallback = groups.find(g => g.name === 'Для YouTube');
  assert.ok(ytFallback, 'Для YouTube fallback group must exist');
  assert.strictEqual(ytFallback.type, 'fallback');
  assert.strictEqual(ytFallback.hidden, true);
  assert.deepStrictEqual(ytFallback.use, ['youtube_servers']);

  const ytGroup = groups.find(g => g.name === '▶️ YouTube');
  assert.ok(ytGroup, 'YouTube select group must exist');
  assert.deepStrictEqual(ytGroup.proxies, ['Для YouTube', '🌍 Зарубежный сервер', '♻️ Сначала РФ', 'Без VPN (напрямую)']);

  const googleGroup = groups.find(g => g.name === '🔎 Google');
  assert.deepStrictEqual(googleGroup.proxies, ['Без VPN (напрямую)', 'Для Gemini', '♻️ Автовыбор', '🌍 Зарубежный сервер']);

  const musicGroup = groups.find(g => g.name === '🎵 Spotify / SoundCloud');
  assert.ok(musicGroup, 'Spotify / SoundCloud group must exist');
  assert.strictEqual(musicGroup.hidden, undefined, 'Spotify / SoundCloud group must be visible');
  assert.deepStrictEqual(musicGroup.proxies, ['🌍 Зарубежный сервер', 'Без VPN (напрямую)']);

  const abroadGroup = groups.find(g => g.name === '🇷🇺 Российский трафик');
  assert.ok(abroadGroup, 'Российский трафик must exist');
  assert.strictEqual(abroadGroup.hidden, undefined, 'Российский трафик must be visible');
  assert.deepStrictEqual(abroadGroup.proxies, ['Без VPN (напрямую)', '🇷🇺 Российские серверы', '🌍 Зарубежный сервер']);

  console.log('ok - Proxy groups and sticky-sessions load-balance verified');
}

async function testRuleProviders() {
  const defaultProviders = build.buildRuleProviders();
  assert.strictEqual(defaultProviders.quic, undefined, 'inline quic provider must be removed');
  assert.ok(defaultProviders.oisd_small, 'default must use oisd_small');
  assert.strictEqual(defaultProviders.oisd_big, undefined);

  const bigProviders = build.buildRuleProviders({ adblock: 'big' });
  assert.ok(bigProviders.oisd_big, 'adblock: big must use oisd_big');
  assert.strictEqual(bigProviders.oisd_small, undefined);

  assert.strictEqual(defaultProviders['ru-blocked'].behavior, 'domain');
  assert.strictEqual(defaultProviders['ru-blocked'].format, 'text');
  assert.strictEqual(defaultProviders['ru-blocked'].path, './rule-sets/ru-blocked.txt');

  assert.strictEqual(defaultProviders['geosite-private'].format, 'mrs');
  assert.strictEqual(defaultProviders['geosite-private'].path, './rule-sets/geosite-private.mrs');
  assert.strictEqual(defaultProviders['geosite-ru'].format, 'mrs');
  assert.strictEqual(defaultProviders['geosite-ru'].path, './rule-sets/geosite-ru.mrs');
  assert.strictEqual(defaultProviders['geoip-ru'].format, 'mrs');
  assert.strictEqual(defaultProviders['geoip-ru'].path, './rule-sets/geoip-ru.mrs');
  assert.strictEqual(defaultProviders['geosite-tiktok'].format, 'mrs');
  assert.strictEqual(defaultProviders['geosite-tiktok'].path, './rule-sets/tiktok.mrs');
  assert.strictEqual(defaultProviders['geosite-soundcloud'].format, 'mrs');
  assert.strictEqual(defaultProviders['geosite-spotify'].format, 'mrs');
  assert.ok(defaultProviders['google-deepmind'], 'google-deepmind rule provider must exist');
  assert.strictEqual(defaultProviders['google-deepmind'].format, 'mrs');
  assert.strictEqual(defaultProviders['google-deepmind'].behavior, 'domain');
  assert.strictEqual(defaultProviders['google-deepmind'].path, './rule-sets/google-deepmind.mrs');
  assert.strictEqual(
    defaultProviders['google-deepmind'].url,
    'https://github.com/MetaCubeX/meta-rules-dat/raw/meta/geo/geosite/google-deepmind.mrs'
  );
  assert.ok(defaultProviders['geoblock-ru'], 'geoblock-ru rule provider must exist');
  assert.strictEqual(defaultProviders['geoblock-ru'].format, 'mrs');
  assert.strictEqual(defaultProviders['geoblock-ru'].behavior, 'domain');
  assert.strictEqual(defaultProviders['geoblock-ru'].path, './rule-sets/geoblock-ru.mrs');
  assert.strictEqual(
    defaultProviders['geoblock-ru'].url,
    'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite@release/mihomo/category-geoblock-ru.mrs'
  );
  assert.ok(defaultProviders['twitch-ads'], 'twitch-ads rule provider must exist');
  assert.strictEqual(defaultProviders['twitch-ads'].format, 'mrs');
  assert.strictEqual(defaultProviders['twitch-ads'].behavior, 'domain');
  assert.strictEqual(defaultProviders['twitch-ads'].path, './rule-sets/twitch-ads.mrs');
  assert.strictEqual(
    defaultProviders['twitch-ads'].url,
    'https://cdn.jsdelivr.net/gh/hydraponique/roscomvpn-geosite@release/mihomo/twitch-ads.mrs'
  );
  assert.ok(defaultProviders['my-rules-direct'], 'my-rules-direct rule provider must exist');
  assert.strictEqual(
    defaultProviders['my-rules-direct'].url,
    'https://gitlab.com/chm0d755/mihomo-rules/-/raw/main/my-rules-direct.yaml'
  );
  assert.ok(defaultProviders['my-rules'], 'my-rules rule provider must exist');
  assert.strictEqual(
    defaultProviders['my-rules'].url,
    'https://gitlab.com/chm0d755/mihomo-rules/-/raw/main/my-rules.yaml'
  );
  assert.ok(defaultProviders['push-direct'], 'push-direct inline rule provider must exist');
  assert.strictEqual(defaultProviders['push-direct'].type, 'inline');
  assert.strictEqual(defaultProviders['push-direct'].behavior, 'domain');
  assert.ok(defaultProviders['push-direct'].payload.includes('+.mtalk.google.com'));
  assert.ok(defaultProviders['push-direct'].payload.includes('+.connectivitycheck.gstatic.com'));

  console.log('ok - Rule providers verified (default oisd_small, opt-in oisd_big, ru-blocked text format, geosite-tiktok mrs)');
}

async function testRules() {
  const rules = build.buildRules();
  assert.strictEqual(rules[0], 'IP-CIDR6,::/0,REJECT-DROP,no-resolve');
  assert.strictEqual(rules.some(r => r.includes('quic')), false);
  assert.ok(rules.includes('RULE-SET,oisd_small,Реклама'), 'default must use oisd_small');

  const bigRules = build.buildRules({ adblock: 'big' });
  assert.ok(bigRules.includes('RULE-SET,oisd_big,Реклама'), 'adblock: big must use oisd_big');

  // Verify hierarchy
  const myRulesIdx = rules.findIndex(r => r.includes('my-rules'));
  const ruBundleIdx = rules.findIndex(r => r.includes('ru-bundle'));
  const ruBlockedIdx = rules.findIndex(r => r.includes('ru-blocked'));
  const geoblockRuIdx = rules.findIndex(r => r === 'RULE-SET,geoblock-ru,🚫 Заблокированные сайты (RU)');
  const aiIdx = rules.findIndex(r => r.includes('🤖 AI (Нейронки)'));
  const pushDirectIdx = rules.findIndex(r => r === 'RULE-SET,push-direct,🔎 Google');
  const googleIdx = rules.findIndex(r => r === 'RULE-SET,geosite-google,🔎 Google');
  const ruDirectIdx = rules.findIndex(r => r === 'DOMAIN-SUFFIX,ru,🇷🇺 Российский трафик');
  const xnDirectIdx = rules.findIndex(r => r === 'DOMAIN-SUFFIX,xn--p1ai,🇷🇺 Российский трафик');
  const rknAsnIdx = rules.findLastIndex(r => r.includes('rknasnblock'));
  const geoipRuIdx = rules.findIndex(r => r.includes('geoip-ru'));
  const matchIdx = rules.findIndex(r => r.startsWith('MATCH'));

  assert.ok(myRulesIdx < rules.findIndex(r => r.includes('games-direct')), 'my-rules must be above games-direct');
  assert.ok(myRulesIdx < ruBundleIdx, 'my-rules must be higher priority than ru-bundle');
  assert.ok(ruBundleIdx < ruDirectIdx, 'ru-bundle must be checked BEFORE DOMAIN-SUFFIX,ru');
  assert.ok(ruBlockedIdx < ruDirectIdx, 'ru-blocked must be checked BEFORE DOMAIN-SUFFIX,ru');
  assert.ok(pushDirectIdx > 0 && pushDirectIdx < googleIdx, 'push-direct must be checked BEFORE geosite-google');
  assert.ok(geoblockRuIdx > aiIdx, 'geoblock-ru must be below AI group so Для Gemini keeps priority');
  assert.ok(geoblockRuIdx > googleIdx, 'geoblock-ru must be below geosite-google');
  assert.ok(geoblockRuIdx < ruDirectIdx, 'geoblock-ru must be checked BEFORE DOMAIN-SUFFIX,ru');
  assert.ok(xnDirectIdx > 0, 'DOMAIN-SUFFIX,xn--p1ai must exist');
  assert.strictEqual(rules.some(r => r.includes('DOMAIN-SUFFIX,рф')), false, 'Cyrillic .рф must be replaced with punycode');

  const cgnatIdx = rules.indexOf('IP-CIDR,100.64.0.0/10,DIRECT,no-resolve');
  const sshPortIdx = rules.indexOf('AND,((NETWORK,tcp),(DST-PORT,22)),🌐 Остальной трафик');
  const sshProcIdx = rules.indexOf('PROCESS-NAME,ssh,🌐 Остальной трафик');
  assert.ok(cgnatIdx > 0, 'CGNAT LAN rule must exist');
  assert.ok(sshPortIdx > cgnatIdx, 'SSH port 22 rule must follow LAN CIDR DIRECT rules and route via 🌐 Остальной трафик');
  assert.ok(sshProcIdx > cgnatIdx, 'SSH process rule must follow LAN CIDR DIRECT rules and route via 🌐 Остальной трафик');
  assert.ok(rules.includes('RULE-SET,ru_apps,🇷🇺 Российский трафик'), 'ru_apps must route via 🇷🇺 Российский трафик');
  assert.ok(rules.includes('RULE-SET,torrent-clients,DIRECT'), 'torrent-clients must stay DIRECT');
  assert.ok(rules.includes('PROCESS-NAME-REGEX,(?i).*torrent.*,DIRECT'), 'torrent process regex must stay DIRECT');

  // IP rules at the bottom
  assert.ok(rknAsnIdx > ruDirectIdx, 'rknasnblock must be below domain rules');
  assert.ok(rknAsnIdx < geoipRuIdx, 'rknasnblock must be above geoip-ru to prevent CDN blocking issues');
  assert.ok(rules.includes('IP-CIDR,151.101.0.0/16,🚫 Заблокированные сайты (RU)'), 'Fastly CDN rule must be present');
  assert.strictEqual(rules.find(r => r.includes('games-direct') && r.includes('AND')), 'AND,((RULE-SET,games-direct),(RULE-SET,rknasnblock,no-resolve)),🌍 Зарубежный сервер');
  assert.strictEqual(rules.find(r => r.includes('geoip-ru')), 'RULE-SET,geoip-ru,🇷🇺 Российский трафик', 'geoip-ru must route Russian IPs to Russian selector');
  assert.strictEqual(rules.some(r => r.startsWith('GEOIP,RU')), false, 'GEOIP,RU must be replaced with MRS rule-set');
  assert.strictEqual(matchIdx, rules.length - 1, 'MATCH must be the final rule');
  assert.strictEqual(rules.some(r => r.includes('IP-ASN')), false, 'IP-ASN must be removed to avoid downloading GeoASN.dat');

  // Meta & AI rules
  const instaRule = rules.find(r => r.includes('📸 Instagram & Threads') && r.startsWith('OR,'));
  assert.strictEqual(instaRule.includes('geosite-meta'), false, 'geosite-meta must be removed from Instagram');
  const fbRule = rules.find(r => r.includes('👥 Facebook'));
  assert.ok(fbRule.includes('geosite-meta'), 'Facebook must use geosite-meta');

  const aiRule = rules.find(r => r.includes('🤖 AI (Нейронки)'));
  assert.ok(aiRule.includes('(RULE-SET,google-deepmind)'), 'AI rule must include google-deepmind MRS');
  assert.strictEqual(aiRule.includes('DOMAIN-KEYWORD,grok'), false, 'broad grok keyword must be removed');
  assert.strictEqual(aiRule.includes('DOMAIN-KEYWORD,copilot'), false, 'broad copilot keyword must be removed');
  assert.ok(aiRule.includes('DOMAIN-SUFFIX,grok.com'), 'exact grok.com suffix must remain');

  assert.ok(rules.includes('RULE-SET,category-porn,🔞 18+'));
  assert.ok(rules.includes('RULE-SET,twitch-ads,🌍 Зарубежный сервер'), 'twitch-ads must route through foreign proxy');
  const discordRule = rules.find(r => r.startsWith('OR,') && r.includes('💬 Discord'));
  assert.ok(discordRule, 'Discord OR rule must exist');
  for (const proc of ['Discord.exe', 'Discord', 'discord', 'Vesktop.exe', 'vesktop', 'com.discord']) {
    assert.ok(discordRule.includes(`(PROCESS-NAME,${proc})`), `Discord rule must include PROCESS-NAME,${proc}`);
  }
  assert.ok(rules.includes('RULE-SET,geosite-soundcloud,🎵 Spotify / SoundCloud'));
  assert.ok(rules.includes('RULE-SET,geosite-spotify,🎵 Spotify / SoundCloud'));

  console.log('ok - Rules ordering, no-resolve and cleanups verified');
}

async function testGenerateConfig() {
  const cfg = build.generateConfig('User1', 'http://ru', 'http://foreign', []);
  assert.strictEqual(cfg.ipv6, true, 'IPv6 sinkhole must be enabled by default');
  assert.strictEqual(cfg.tun.stack, undefined);
  assert.strictEqual(cfg['tcp-concurrent'], false, 'tcp-concurrent must be disabled');
  assert.strictEqual(cfg['keep-alive-idle'], 30, 'keep-alive-idle must be 30');
  assert.strictEqual(cfg['keep-alive-interval'], 15, 'keep-alive-interval must be 15');
  assert.ok(cfg.profile, 'profile section must exist');
  assert.strictEqual(cfg.profile['store-selected'], true, 'profile.store-selected must be true');
  assert.strictEqual(cfg.profile['store-fake-ip'], undefined, 'store-fake-ip must NOT be enabled (causes cache desync)');
  assert.ok(Array.isArray(cfg.proxies), 'proxies must be an array');
  assert.ok(cfg.proxies.some(p => p.name === 'Без VPN (напрямую)' && p.type === 'direct'), 'Без VPN (напрямую) direct proxy must exist');
  assert.ok(cfg.proxies.some(p => p.name === '🚫 Блокировать' && p.type === 'reject'), '🚫 Блокировать reject proxy must exist');

  console.log('ok - generateConfig verified');
}

async function testIosDetection() {
  const tmpDir = path.join(__dirname, 'tmp_ios_test');
  fs.mkdirSync(tmpDir, { recursive: true });
  try {
    assert.strictEqual(build.isIosUser(tmpDir), false);

    fs.writeFileSync(path.join(tmpDir, 'ios'), '');
    assert.strictEqual(build.isIosUser(tmpDir), true);
    fs.unlinkSync(path.join(tmpDir, 'ios'));

    fs.writeFileSync(path.join(tmpDir, 'is_ios'), '');
    assert.strictEqual(build.isIosUser(tmpDir), true);
    fs.unlinkSync(path.join(tmpDir, 'is_ios'));

    fs.writeFileSync(path.join(tmpDir, 'isIOS'), '');
    assert.strictEqual(build.isIosUser(tmpDir), true);
    fs.unlinkSync(path.join(tmpDir, 'isIOS'));

    fs.writeFileSync(path.join(tmpDir, 'custom.yaml'), 'ios: true\n');
    assert.strictEqual(build.isIosUser(tmpDir), true);
    assert.strictEqual(build.getAdblockPreference(tmpDir, true), 'small');
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
  console.log('ok - iOS user detection verified');
}

async function testUserTimer() {
  const tmpDir = path.join(__dirname, 'tmp-timer-test');
  fs.mkdirSync(tmpDir, { recursive: true });

  try {
    // 1. None
    assert.strictEqual(build.parseUserTimer(tmpDir), null);

    // 2. 7 days relative
    fs.writeFileSync(path.join(tmpDir, 'timer.txt'), '7d\n');
    const res7d = build.parseUserTimer(tmpDir);
    assert.ok(res7d.includes('total=1099511627776; expire='));
    const exp7d = parseInt(res7d.match(/expire=(\d+)/)[1], 10);
    const now = Math.floor(Date.now() / 1000);
    assert.ok(exp7d >= now + 6 * 86400 && exp7d <= now + 8 * 86400);

    // 3. 30d with 50GB
    fs.writeFileSync(path.join(tmpDir, 'timer.txt'), '30d 50GB\n');
    const res30d = build.parseUserTimer(tmpDir);
    assert.ok(res30d.includes('total=53687091200; expire='));

    // 4. Exact date
    fs.writeFileSync(path.join(tmpDir, 'timer.txt'), '2026-11-20\n');
    const resDate = build.parseUserTimer(tmpDir);
    const expDate = parseInt(resDate.match(/expire=(\d+)/)[1], 10);
    assert.strictEqual(expDate, Math.floor(new Date('2026-11-20').getTime() / 1000));

    // 5. custom.yaml
    fs.unlinkSync(path.join(tmpDir, 'timer.txt'));
    fs.writeFileSync(path.join(tmpDir, 'custom.yaml'), 'plan: 14d\ntraffic: 100GB\n');
    const resCustom = build.parseUserTimer(tmpDir);
    assert.ok(resCustom.includes('total=107374182400; expire='));
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
  console.log('ok - User timer & traffic limits verified');
}

async function testAwgSorting() {
  const pAwg = { type: 'wireguard', server: '1.2.3.4', port: 51820, name: 'AWG-node' };
  const pVless = { type: 'vless', server: '1.2.3.5', port: 443, name: 'VLESS-node' };

  assert.strictEqual(build.isAwgProxy(pAwg), true);
  assert.strictEqual(build.isAwgProxy(pVless), false);
  console.log('ok - AWG proxy identification verified');
}

async function testSortProxies() {
  assert.strictEqual(build.isCdnProxy({ name: 'Beget_XHTTP', type: 'vless', network: 'xhttp' }), true);
  assert.strictEqual(build.isCdnProxy({ name: 'DE-XHTTP_10гбит', type: 'vless', network: 'xhttp' }), false, 'bare-metal XHTTP must NOT be demoted as CDN');
  assert.strictEqual(build.isCdnProxy({ name: 'NL_CDN', type: 'vless', network: 'tcp' }), true);
  assert.strictEqual(build.isCdnProxy({ name: 'Beget_БС', type: 'vless', network: 'tcp' }), true);
  assert.strictEqual(build.isCdnProxy({ name: 'RU-whitelist', type: 'vless', network: 'tcp' }), true);
  assert.strictEqual(build.isCdnProxy({ name: 'NL_Hy2', type: 'hysteria2' }), false);
  assert.strictEqual(build.isCdnProxy({ name: 'Finland_VLESS', type: 'vless', network: 'tcp' }), false);
  assert.strictEqual(build.isCdnProxy({ name: 'abcdn1', type: 'vless', network: 'tcp' }), false);
  assert.strictEqual(build.isCdnProxy(null), false);

  const nodes = [
    { name: 'Beget_XHTTP', type: 'vless', network: 'xhttp' },
    { name: 'SE_AWG', type: 'wireguard' },
    { name: 'NL_10G_CDN', type: 'vless', network: 'tcp' },
    { name: 'DE_VLESS', type: 'vless', network: 'tcp' },
    { name: 'FI_Hy2', type: 'hysteria2' },
    { name: '0_pinned', type: 'vless', network: 'tcp' },
    { name: 'NL_10G_Hy2', type: 'hysteria2' }
  ];

  const sortedNames = nodes.slice().sort(build.sortProxies).map(p => p.name);
  assert.deepStrictEqual(sortedNames, [
    '0_pinned',
    'NL_10G_Hy2',
    'FI_Hy2',
    'DE_VLESS',
    'SE_AWG',
    'NL_10G_CDN',
    'Beget_XHTTP'
  ]);

  const pinnedCdnTest = [
    { name: 'NL_10G_Hy2', type: 'hysteria2' },
    { name: '0_pinned_CDN', type: 'vless', network: 'xhttp' }
  ].sort(build.sortProxies).map(p => p.name);
  assert.deepStrictEqual(pinnedCdnTest, ['0_pinned_CDN', 'NL_10G_Hy2']);

  console.log('ok - CDN detection and proxy ranking verified');
}

async function testDeduplicateSamePortVless() {
  const reality = {
    name: 'DE-VLESS_10гбит',
    type: 'vless',
    server: 'de.example.com',
    port: 443,
    network: 'tcp',
    tls: true,
    servername: 'de.example.com',
    flow: 'xtls-rprx-vision',
    'reality-opts': { 'public-key': 'abc', 'short-id': '1234' }
  };
  const xhttp = {
    name: 'DE-XHTTP_10гбит',
    type: 'vless',
    server: 'de.example.com',
    port: 443,
    network: 'xhttp',
    tls: true,
    servername: 'de.example.com',
    'xhttp-opts': { path: '/secretpath', host: 'de.example.com', mode: 'auto' }
  };
  const realityDup = { ...reality, name: 'DE-VLESS_dup' };
  const result = build.deduplicateProxies([reality, xhttp, realityDup]);
  assert.strictEqual(result.length, 2, 'Reality Vision and TLS XHTTP on same domain:443 must both survive deduplication');
  assert.deepStrictEqual(result.map(p => p.name), ['DE-VLESS_10гбит', 'DE-XHTTP_10гбит']);
  console.log('ok - Same-port VLESS Reality + XHTTP deduplication verified');
}

async function testSanitizeWireGuard() {
  const awg3 = build.sanitizeWireGuard({
    name: 'DE-AWG31',
    type: 'wireguard',
    server: '1.2.3.4',
    port: 48538,
    'remote-dns-resolve': true,
    'persistent-keepalive': 25,
    awgVersion: '3.0',
    dns: ['172.29.172.254', '1.1.1.1'],
    'amnezia-wg-option': {
      version: 3,
      jc: 4,
      'header-protection-key': 'abc'
    }
  });
  assert.strictEqual(awg3['remote-dns-resolve'], undefined);
  assert.strictEqual(awg3['persistent-keepalive'], undefined, 'persistent-keepalive must stay stripped (DPI beacon + battery)');
  assert.strictEqual(awg3.awgVersion, undefined, 'non-standard awgVersion metadata must be stripped');
  assert.deepStrictEqual(awg3.dns, ['1.1.1.1']);
  assert.strictEqual(awg3.mtu, 1280);
  assert.deepStrictEqual(awg3['ip-stack'], { mode: 'mips', 'congestion-controller': 'bbr3' });
  assert.strictEqual(awg3['amnezia-wg-option']['rekey-after-time'], '100-115');
  assert.strictEqual(awg3['amnezia-wg-option']['rekey-timeout'], '4-6');
  assert.strictEqual(awg3['amnezia-wg-option']['reject-after-time'], '170-180');
  assert.strictEqual(awg3['amnezia-wg-option']['keepalive-timeout'], '8-12');
  assert.strictEqual(awg3['amnezia-wg-option']['max-handshake-attempts'], '15-20');

  const awgLegacy = build.sanitizeWireGuard({
    name: 'SE-AWG2',
    type: 'wireguard',
    server: '1.2.3.5',
    port: 51820,
    mtu: 1380,
    'amnezia-wg-option': { jc: 4, s1: 32, s2: 45 }
  });
  assert.strictEqual(awgLegacy['persistent-keepalive'], undefined);
  assert.strictEqual(awgLegacy.mtu, 1380, 'explicit mtu must be preserved');
  assert.deepStrictEqual(awgLegacy['ip-stack'], { mode: 'mips', 'congestion-controller': 'bbr3' });
  assert.strictEqual(awgLegacy['amnezia-wg-option']['rekey-after-time'], undefined, 'v3 timers must NOT be added to legacy AWG');

  console.log('ok - WireGuard/AWG client optimizations verified');
}

async function testCountryFlagsAndYoutubeOrder() {
  assert.strictEqual(build.addCountryFlag({ name: 'Германия21-XHTTP_10гбит' }).name, '🇩🇪 Германия21-XHTTP_10гбит');
  assert.strictEqual(build.addCountryFlag({ name: 'Нидерланды2awg' }).name, '🇳🇱 Нидерланды2awg');
  assert.strictEqual(build.addCountryFlag({ name: '🇳🇱 Нидерланды [VLESS - tcp]' }).name, '🇳🇱 Нидерланды [VLESS - tcp]', 'must not double-prepend flag');
  assert.strictEqual(build.addCountryFlag({ name: 'Швеция-Hy2_10гбит' }).name, '🇸🇪 Швеция-Hy2_10гбит');
  assert.strictEqual(build.addCountryFlag({ name: 'Финляндия-AWG' }).name, '🇫🇮 Финляндия-AWG');
  assert.strictEqual(build.addCountryFlag({ name: 'Польша-AWG' }).name, '🇵🇱 Польша-AWG');
  assert.strictEqual(build.addCountryFlag({ name: 'DE_VLESS' }).name, '🇩🇪 DE_VLESS');
  assert.strictEqual(build.addCountryFlag({ name: 'Beget_XHTTP' }).name, '🇷🇺 Beget_XHTTP');
  assert.strictEqual(build.addCountryFlag({ name: 'vds' }, '🇷🇺').name, '🇷🇺 vds');
  assert.strictEqual(build.addCountryFlag({ name: '10гбит-Hy2' }).name, '🇳🇱 10гбит-Hy2');
  assert.strictEqual(build.addCountryFlag({ name: 'Москва' }).name, '🇷🇺 Москва');
  assert.strictEqual(build.addCountryFlag({ name: 'МоскваHy2' }).name, '🇷🇺 МоскваHy2');
  assert.strictEqual(build.addCountryFlag({ name: 'generic-node' }).name, 'generic-node', 'generic name without country must stay clean');
  assert.strictEqual(build.addCountryFlag({ name: 'test-node-vless' }).name, 'test-node-vless', 'must not false-match lowercase ISO codes');

  const foreign = [
    { name: '🇸🇪 Швеция-Hy2_10гбит' },
    { name: '🇩🇪 Германия21-XHTTP_10гбит' },
    { name: '🇳🇱 10гбит-Hy2' },
    { name: '🇳🇱 Нидерланды [VLESS - tcp]' },
    { name: '🇫🇮 Финляндия-AWG' },
    { name: '🇳🇱 Нидерланды2awg' }
  ];
  const ytOrdered = build.sortYoutubeProxies(foreign).map(p => p.name);
  assert.deepStrictEqual(ytOrdered, [
    '🇳🇱 10гбит-Hy2',
    '🇳🇱 Нидерланды [VLESS - tcp]',
    '🇳🇱 Нидерланды2awg',
    '🇸🇪 Швеция-Hy2_10гбит',
    '🇩🇪 Германия21-XHTTP_10гбит',
    '🇫🇮 Финляндия-AWG'
  ]);

  const providers = build.buildProxyProviders('https://sub.k3k.lol/providers/abc_ru.yaml', 'https://sub.k3k.lol/providers/abc_foreign.yaml');
  assert.strictEqual(providers.youtube_servers.url, 'https://sub.k3k.lol/providers/abc_youtube.yaml');
  assert.strictEqual(providers.youtube_servers.path, './proxy-providers/youtube_servers.yaml');

  console.log('ok - Country flags and YouTube priority ordering verified');
}

function assertValidMihomoCps(cpsStr, label) {
  assert.strictEqual(typeof cpsStr, 'string', `${label}: must be string`);
  assert.ok(cpsStr.length > 0 && cpsStr.length <= 3500, `${label}: invalid CPS length ${cpsStr.length}`);
  assert.strictEqual(/<c\b/i.test(cpsStr), false, `${label}: must NOT contain <c> tag (crashes Mihomo v1.19.34)`);
  assert.strictEqual(cpsStr.includes('#'), false, `${label}: must NOT contain #`);
  const tokenRe = /<(?:b 0x(?:[0-9a-f]{2})+|r \d+|rc \d+|rd \d+|t)>/gi;
  const stripped = cpsStr.replace(tokenRe, '');
  assert.strictEqual(stripped, '', `${label}: invalid CPS grammar remainder: ${stripped}`);
}

async function testAwg3MskObfuscation() {
  const baseServerAwg3 = {
    name: '🇩🇪 Германия-AWG',
    type: 'wireguard',
    server: '198.51.100.10',
    port: 48538,
    ip: '10.9.9.2',
    'private-key': 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
    'public-key': 'BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=',
    mtu: 1280,
    udp: true,
    'amnezia-wg-option': {
      version: 3,
      jc: 6,
      jmin: 89,
      jmax: 339,
      s1: 44,
      s2: 121,
      s3: 29,
      s4: 22,
      h1: 1,
      h2: 2,
      h3: 3,
      h4: 4,
      i1: '<r 128>',
      i2: '<r 64>',
      'header-protection-key': 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=',
      'content-padding-addition': '32-128',
      'random-trailers': true,
      'disable-cookies': true
    }
  };

  const seenPresets = new Set();
  const seenI1 = new Set();
  for (let i = 0; i < build.AWG3_MSK_PRESET_NAMES.length; i++) {
    const obfs = build.buildAwg3MskObfuscation(`token123:s${i + 1}:198.51.100.10:48538`, i);
    seenPresets.add(obfs.presetName);
    const out = build.applyAwg3Obfuscation(baseServerAwg3, `token123:s${i + 1}:198.51.100.10:48538`, i);
    const opt = out['amnezia-wg-option'];

    // Server-matched fields MUST stay identical
    assert.strictEqual(opt.version, 3);
    assert.strictEqual(opt.s1, 44);
    assert.strictEqual(opt.s2, 121);
    assert.strictEqual(opt.s3, 29);
    assert.strictEqual(opt.s4, 22);
    assert.strictEqual(opt.h1, 1);
    assert.strictEqual(opt.h2, 2);
    assert.strictEqual(opt.h3, 3);
    assert.strictEqual(opt.h4, 4);
    assert.strictEqual(opt['header-protection-key'], 'CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=');

    // Unsafe v3.1 flags MUST be stripped
    assert.strictEqual(opt['random-trailers'], undefined, 'random-trailers must stay OFF (85-133x throughput drop + handshake mismatch)');
    assert.strictEqual(opt['disable-cookies'], undefined);

    // Mobile-safe Moscow TSPU limits
    assert.strictEqual(opt.jc, 3, 'jc must be 3 for Moscow mobile TSPU compatibility');
    assert.ok(opt.jmin >= 30 && opt.jmin <= 48, `jmin out of range: ${opt.jmin}`);
    assert.ok(opt.jmax > opt.jmin && opt.jmax <= 110, `jmax out of range: ${opt.jmax}`);
    assert.strictEqual(opt['reject-after-time'], '170-180');

    // CPS validation
    assert.ok(opt.i1, `preset ${obfs.presetName} must emit i1`);
    seenI1.add(opt.i1);
    for (const k of ['i1', 'i2', 'i3', 'i4', 'i5']) {
      if (opt[k] !== undefined) assertValidMihomoCps(opt[k], `${obfs.presetName}.${k}`);
    }
    if (obfs.presetName === 'dns-reply-bivlked' || obfs.presetName === 'dtls12-mistgate' || obfs.presetName === 'stun-bare-mistgate') {
      assert.strictEqual(opt.i2, undefined, `${obfs.presetName} must clear stale i2`);
    }
    if (obfs.presetName === 'webrtc-stun-dtls') {
      assert.ok(opt.i1 && opt.i2 && !opt.i3, 'webrtc-stun-dtls must have i1 + i2 only');
    }
    if (obfs.presetName === 'dns-query-triplet-mistgate') {
      assert.ok(opt.i1 && opt.i2 && opt.i3 && !opt.i4, 'dns-query-triplet must have i1..i3');
    }

    // Determinism check
    const out2 = build.applyAwg3Obfuscation(baseServerAwg3, `token123:s${i + 1}:198.51.100.10:48538`, i);
    assert.deepStrictEqual(out, out2, 'AWG 3.1 obfuscation must be deterministic for same seed');
  }

  assert.strictEqual(seenPresets.size, 5, 'all 5 MSK presets must be exercised');
  assert.ok(seenI1.size >= 3, 'presets must produce diverse I1 signatures');

  // Legacy AWG v2 must NOT be mutated by applyAwg3Obfuscation
  const legacyAwg = {
    name: 'Legacy-AWG',
    type: 'wireguard',
    server: '198.51.100.11',
    port: 51820,
    'amnezia-wg-option': { jc: 4, jmin: 40, jmax: 70, s1: 30, s2: 40 }
  };
  assert.deepStrictEqual(build.applyAwg3Obfuscation(legacyAwg, 'seed', 0), legacyAwg);

  console.log('ok - AWG 3.1 MSK obfuscation presets verified (all 5 presets, CPS grammar, mobile bounds, determinism)');
}

async function testMergeSlotProxiesAndCounter() {
  const base = [
    { name: '🇳🇱 10гбит-Hy2', type: 'hysteria2', server: 'nl.example.com', port: 443 },
    { name: '🇩🇪 Германия-AWG', type: 'wireguard', server: '198.51.100.10', port: 48538, 'private-key': 'KEY_BASE', ip: '10.9.9.2' },
    { name: '🇫🇮 Финляндия-AWG', type: 'wireguard', server: '198.51.100.20', port: 49000, 'private-key': 'KEY_FI', ip: '10.9.9.2' }
  ];
  const slotOverride = [
    { name: '🇩🇪 Германия-AWG', type: 'wireguard', server: '198.51.100.10', port: 48538, 'private-key': 'KEY_SLOT_2', ip: '10.9.9.102' }
  ];
  const merged = build.mergeSlotProxies(base, slotOverride);
  assert.strictEqual(merged.length, 3, 'slot override must replace matching server:port without duplicates');
  const de = merged.find(p => p.server === '198.51.100.10');
  const fi = merged.find(p => p.server === '198.51.100.20');
  assert.strictEqual(de['private-key'], 'KEY_SLOT_2');
  assert.strictEqual(de.ip, '10.9.9.102');
  assert.strictEqual(fi['private-key'], 'KEY_FI', 'non-overridden AWG node must stay untouched');

  // Test ops/slot-counter.js HTTP behavior & path-traversal rejection
  const http = require('http');
  const { createSlotCounterServer } = require('../ops/slot-counter');
  const tmpRoot = path.join(__dirname, 'tmp_slot_counter_test');
  const cfgDir = path.join(tmpRoot, 'configs');
  const stateFile = path.join(tmpRoot, 'state.json');
  fs.mkdirSync(cfgDir, { recursive: true });
  const tok = '0123456789abcdef0123456789abcdef';
  for (let i = 1; i <= 5; i++) {
    fs.writeFileSync(path.join(cfgDir, `${tok}_s${i}`), 'mode: rule\n');
  }
  const srv = createSlotCounterServer({ configsDir: cfgDir, stateFile });
  await new Promise(resolve => srv.listen(0, '127.0.0.1', resolve));
  const { port } = srv.address();
  const reqJson = (urlPath) => new Promise((resolve, reject) => {
    http.get({ host: '127.0.0.1', port, path: urlPath }, res => {
      let body = '';
      res.on('data', chunk => { body += chunk; });
      res.on('end', () => resolve({ status: res.statusCode, body: JSON.parse(body) }));
    }).on('error', reject);
  });

  try {
    // Sequence starts at 2 -> 3 -> 4 -> 5 -> 1 -> 2 (avoids bare Android s1 collision)
    const seq = [];
    for (let i = 0; i < 6; i++) {
      const r = await reqJson(`/slot/${tok}`);
      assert.strictEqual(r.status, 200);
      assert.strictEqual(r.body.total, 5);
      seq.push(r.body.slot);
    }
    assert.deepStrictEqual(seq, [2, 3, 4, 5, 1, 2]);

    // Non-slot token returns slot: 0
    const noSlots = await reqJson('/slot/fedcba9876543210fedcba9876543210');
    assert.strictEqual(noSlots.status, 200);
    assert.strictEqual(noSlots.body.slot, 0);

    // Path traversal / invalid paths MUST be rejected with 404
    for (const badPath of ['/slot/../etc/passwd', '/slot/foo.bar.baz', '/slot/short', '/configs/abc']) {
      const bad = await reqJson(badPath);
      assert.strictEqual(bad.status, 404, `must reject ${badPath} with 404`);
    }
  } finally {
    await new Promise(resolve => srv.close(resolve));
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }

  console.log('ok - Slot merge and slot-counter HTTP security verified');
}

async function testEndToEndMultiSlotBuild() {
  const os = require('os');
  const yaml = require('js-yaml');
  const { execFileSync } = require('child_process');
  const tmpRoot = fs.mkdtempSync(path.join(os.tmpdir(), 'subman-slots-e2e-'));
  const dataDir = path.join(tmpRoot, 'data');
  const publicDir = path.join(tmpRoot, 'public');

  const mkAwg = (privKey, ip) => [
    '[Interface]',
    `PrivateKey = ${privKey}`,
    `Address = ${ip}/32`,
    'Jc = 6', 'Jmin = 89', 'Jmax = 339',
    'S1 = 44', 'S2 = 121', 'S3 = 29', 'S4 = 22',
    'H1 = 1', 'H2 = 2', 'H3 = 3', 'H4 = 4',
    'I1 = <r 128>',
    'HeaderProtectionKey = CCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCCC=',
    'ContentPaddingAddition = 32-128',
    '',
    '[Peer]',
    'PublicKey = aB9cDeFgHiJkLmNoPqRsTuVwXyZ0123456789+AbCdE=',
    'Endpoint = 198.51.100.10:48538',
    'AllowedIPs = 0.0.0.0/0'
  ].join('\n');

  try {
    // Seed cached ru-app-list so test works completely offline
    fs.mkdirSync(dataDir, { recursive: true });
    fs.writeFileSync(path.join(dataDir, '.ru-app-list.yaml'), 'payload:\n  - PROCESS-NAME,ru.sberbankmobile\n');

    // User 1: Me (has 5 slots on Germany AWG + 1 non-slot Hy2 node)
    const meDir = path.join(dataDir, 'Me');
    fs.mkdirSync(path.join(meDir, 'foreign'), { recursive: true });
    const meToken = '11111111111111111111111111111111';
    fs.writeFileSync(path.join(meDir, 'token.txt'), meToken);
    fs.writeFileSync(path.join(meDir, 'foreign', 'Германия-Hy2.txt'), 'hysteria2://testpw@de.example.com:443/?sni=de.example.com#DE-Hy2\n');
    fs.writeFileSync(path.join(meDir, 'foreign', 'Германия-AWG.conf'), mkAwg('cF9hV1h2WjN5N2s4TjlxMk01YjZyOEgxdVozd1I5Y0E=', '10.9.9.2'));

    const slotKeys = [
      ['cF9hV1h2WjN5N2s4TjlxMk01YjZyOEgxdVozd1I5Y1E=', '10.9.9.11'],
      ['cF9hV1h2WjN5N2s4TjlxMk01YjZyOEgxdVozd1I5Y2E=', '10.9.9.12'],
      ['cF9hV1h2WjN5N2s4TjlxMk01YjZyOEgxdVozd1I5Y3E=', '10.9.9.13'],
      ['cF9hV1h2WjN5N2s4TjlxMk01YjZyOEgxdVozd1I5Y4E=', '10.9.9.14'],
      ['cF9hV1h2WjN5N2s4TjlxMk01YjZyOEgxdVozd1I5Y5E=', '10.9.9.15']
    ];
    for (let i = 0; i < 5; i++) {
      const sDir = path.join(meDir, 'slots', `s${i + 1}`, 'foreign');
      fs.mkdirSync(sDir, { recursive: true });
      fs.writeFileSync(path.join(sDir, 'Германия-AWG.conf'), mkAwg(slotKeys[i][0], slotKeys[i][1]));
    }

    // User 2: PlainUser (NO slots — must remain 100% untouched by test mode)
    const plainDir = path.join(dataDir, 'PlainUser');
    fs.mkdirSync(path.join(plainDir, 'foreign'), { recursive: true });
    const plainToken = '22222222222222222222222222222222';
    fs.writeFileSync(path.join(plainDir, 'token.txt'), plainToken);
    fs.writeFileSync(path.join(plainDir, 'foreign', 'Германия-Hy2.txt'), 'hysteria2://otherpw@de.example.com:443/?sni=de.example.com#DE-Hy2\n');

    execFileSync(process.execPath, [path.join(__dirname, '..', 'src', 'build.js'), 'test'], {
      env: {
        ...process.env,
        BASE_URL: 'https://sub.example.test',
        TEST_USER: 'Me',
        SUBMAN_DATA_DIR: dataDir,
        SUBMAN_PUBLIC_DIR: publicDir
      },
      stdio: 'pipe'
    });

    // PlainUser must NOT be touched in test mode
    assert.strictEqual(fs.existsSync(path.join(publicDir, 'configs', plainToken)), false, 'buildvpn test must not touch other users');

    // Base config for Me must still exist
    assert.ok(fs.existsSync(path.join(publicDir, 'configs', meToken)), 'base config must exist');

    // All 5 slot configs + providers must exist with unique keys, unique IPs, and diverse obfuscation
    const seenPrivKeys = new Set();
    const seenIps = new Set();
    const seenCpsFingerprints = new Set();
    for (let i = 1; i <= 5; i++) {
      const cfgPath = path.join(publicDir, 'configs', `${meToken}_s${i}`);
      const provPath = path.join(publicDir, 'providers', `${meToken}_s${i}_foreign.yaml`);
      const ytPath = path.join(publicDir, 'providers', `${meToken}_s${i}_youtube.yaml`);
      assert.ok(fs.existsSync(cfgPath), `missing ${cfgPath}`);
      assert.ok(fs.existsSync(provPath), `missing ${provPath}`);
      assert.ok(fs.existsSync(ytPath), `missing ${ytPath}`);

      const master = yaml.load(fs.readFileSync(cfgPath, 'utf8'));
      assert.strictEqual(master['proxy-providers'].foreign_servers.url, `https://sub.example.test/providers/${meToken}_s${i}_foreign.yaml`);
      assert.strictEqual(master['proxy-providers'].youtube_servers.url, `https://sub.example.test/providers/${meToken}_s${i}_youtube.yaml`);
      assert.strictEqual(master['proxy-providers'].ru_servers.url, `https://sub.example.test/providers/${meToken}_ru.yaml`);

      const prov = yaml.load(fs.readFileSync(provPath, 'utf8'));
      assert.strictEqual(prov.proxies.length, 2, `slot s${i} must have Hy2 + overridden Germany AWG (no duplicate)`);
      const awg = prov.proxies.find(p => p.type === 'wireguard');
      assert.ok(awg, `slot s${i} must include Germany AWG`);
      assert.strictEqual(awg['private-key'], slotKeys[i - 1][0]);
      assert.strictEqual(awg.ip, slotKeys[i - 1][1]);
      assert.strictEqual(awg['amnezia-wg-option'].jc, 3);
      assert.strictEqual(awg['amnezia-wg-option']['random-trailers'], undefined);
      seenPrivKeys.add(awg['private-key']);
      seenIps.add(awg.ip);
      const opt = awg['amnezia-wg-option'];
      seenCpsFingerprints.add([opt.i1 || '', opt.i2 || '', opt.i3 || ''].join('|'));
    }

    assert.strictEqual(seenPrivKeys.size, 5, 'all 5 slots must have distinct private keys');
    assert.strictEqual(seenIps.size, 5, 'all 5 slots must have distinct tunnel IPs');
    assert.strictEqual(seenCpsFingerprints.size, 5, 'all 5 slots must receive 5 distinct MSK obfuscation profiles');
  } finally {
    fs.rmSync(tmpRoot, { recursive: true, force: true });
  }
  console.log('ok - End-to-end multi-slot buildvpn test verified');
}

async function main() {
  await testDns();
  await testTun();
  await testSniffer();
  await testProxyGroups();
  await testRuleProviders();
  await testRules();
  await testGenerateConfig();
  await testIosDetection();
  await testUserTimer();
  await testAwgSorting();
  await testSortProxies();
  await testDeduplicateSamePortVless();
  await testSanitizeWireGuard();
  await testCountryFlagsAndYoutubeOrder();
  await testAwg3MskObfuscation();
  await testMergeSlotProxiesAndCounter();
  await testEndToEndMultiSlotBuild();
  console.log('build: all assertions passed');
}

main().catch((e) => {
  console.error(e);
  process.exit(1);
});
