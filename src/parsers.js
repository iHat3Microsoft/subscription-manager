// ============================================================
// Proxy Parsers (Step 2)
// ============================================================
function parseXHTTPExtra(extra, opts) {
  const xmuxToReuse = (xmux) => {
    if (!xmux || typeof xmux !== 'object' || Array.isArray(xmux)) return null;
    const reuse = {};
    const mapField = (src, dst) => {
      const value = xmux[src];
      if (typeof value === 'string' && value) reuse[dst] = value;
      else if (typeof value === 'number' && Number.isFinite(value)) reuse[dst] = String(Math.trunc(value));
    };
    mapField('maxConnections', 'max-connections');
    mapField('maxConcurrency', 'max-concurrency');
    mapField('cMaxReuseTimes', 'c-max-reuse-times');
    mapField('hMaxRequestTimes', 'h-max-request-times');
    mapField('hMaxReusableSecs', 'h-max-reusable-secs');
    const rawKeepAlive = xmux.hKeepAlivePeriod;
    if (typeof rawKeepAlive === 'number' || (typeof rawKeepAlive === 'string' && rawKeepAlive.trim() !== '')) {
      const keepAlive = Number(rawKeepAlive);
      if (Number.isFinite(keepAlive) && Math.trunc(keepAlive) > 0) {
        reuse['h-keep-alive-period'] = Math.trunc(keepAlive);
      }
    }
    return Object.keys(reuse).length > 0 ? reuse : null;
  };
  const toHeaderMap = (headers) => {
    if (!headers || typeof headers !== 'object' || Array.isArray(headers)) return null;
    const mapped = {};
    for (const [key, value] of Object.entries(headers)) {
      if (!key) continue;
      if (typeof value === 'string' && value) mapped[key] = value;
      else if (typeof value === 'number' || typeof value === 'boolean') mapped[key] = String(value);
    }
    return Object.keys(mapped).length > 0 ? mapped : null;
  };
  const setNonEmptyString = (dst, dstKey, ...candidates) => {
    for (const val of candidates) {
      if (typeof val === 'string' && val) {
        dst[dstKey] = val;
        return;
      }
    }
  };
  const setRangeOrInt = (dst, dstKey, candidates, { min = 1, disallowStringZero = false } = {}) => {
    for (const val of candidates) {
      if (typeof val === 'string' && val) {
        if (disallowStringZero && val === '0') continue;
        dst[dstKey] = val;
        return;
      }
      if (typeof val === 'number' && Number.isFinite(val)) {
        const n = Math.trunc(val);
        if (n >= min) {
          dst[dstKey] = String(n);
          return;
        }
      }
    }
  };
  const applyXhttpFields = (src, dst) => {
    if (!src || typeof src !== 'object' || Array.isArray(src)) return;
    if (src.noGRPCHeader === true) dst['no-grpc-header'] = true;
    if (src.xPaddingObfsMode === true) dst['x-padding-obfs-mode'] = true;
    setNonEmptyString(dst, 'x-padding-bytes', src.xPaddingBytes);
    setNonEmptyString(dst, 'x-padding-key', src.xPaddingKey);
    setNonEmptyString(dst, 'x-padding-header', src.xPaddingHeader);
    setNonEmptyString(dst, 'x-padding-placement', src.xPaddingPlacement);
    setNonEmptyString(dst, 'x-padding-method', src.xPaddingMethod);
    setNonEmptyString(dst, 'uplink-http-method', src.uplinkHTTPMethod);
    setNonEmptyString(dst, 'session-placement', src.sessionPlacement, src.sessionIDPlacement);
    setNonEmptyString(dst, 'session-key', src.sessionKey, src.sessionIDKey);
    setNonEmptyString(dst, 'session-table', src.sessionTable, src.sessionIDTable);
    setRangeOrInt(dst, 'session-length', [src.sessionLength, src.sessionIDLength], { min: 1 });
    setNonEmptyString(dst, 'seq-placement', src.seqPlacement);
    setNonEmptyString(dst, 'seq-key', src.seqKey);
    setNonEmptyString(dst, 'uplink-data-placement', src.uplinkDataPlacement);
    setNonEmptyString(dst, 'uplink-data-key', src.uplinkDataKey);
    setRangeOrInt(dst, 'uplink-chunk-size', [src.uplinkChunkSize], { min: 1, disallowStringZero: true });
    setRangeOrInt(dst, 'sc-max-each-post-bytes', [src.scMaxEachPostBytes], { min: 1 });
    setRangeOrInt(dst, 'sc-min-posts-interval-ms', [src.scMinPostsIntervalMs], { min: 0 });
    const reuse = xmuxToReuse(src.xmux);
    if (reuse) dst['reuse-settings'] = reuse;
    const mappedHeaders = toHeaderMap(src.headers);
    if (mappedHeaders) dst.headers = { ...(dst.headers || {}), ...mappedHeaders };
  };

  applyXhttpFields(extra, opts);
  if (extra.downloadSettings && typeof extra.downloadSettings === 'object') {
    const ds = extra.downloadSettings;
    const dsOpts = {};
    if (typeof ds.address === 'string' && ds.address) dsOpts['server'] = ds.address;
    if (typeof ds.port === 'number') dsOpts['port'] = Math.trunc(ds.port);
    if (typeof ds.security === 'string' && ds.security.toLowerCase() === 'tls') dsOpts['tls'] = true;
    if (ds.tlsSettings && typeof ds.tlsSettings === 'object') {
      const tls = ds.tlsSettings;
      if (typeof tls.serverName === 'string' && tls.serverName) dsOpts['servername'] = tls.serverName;
      if (typeof tls.fingerprint === 'string' && tls.fingerprint) dsOpts['client-fingerprint'] = tls.fingerprint;
      if (tls.allowInsecure === true) dsOpts['skip-cert-verify'] = true;
      if (Array.isArray(tls.alpn) && tls.alpn.length > 0)
        dsOpts['alpn'] = tls.alpn.filter(a => typeof a === 'string');
    }
    if (ds.xhttpSettings && typeof ds.xhttpSettings === 'object') {
      const xh = ds.xhttpSettings;
      setNonEmptyString(dsOpts, 'path', xh.path);
      setNonEmptyString(dsOpts, 'host', xh.host);
      applyXhttpFields(xh, dsOpts);
      if (xh.extra && typeof xh.extra === 'object') {
        applyXhttpFields(xh.extra, dsOpts);
      }
    }
    if (Object.keys(dsOpts).length > 0) opts['download-settings'] = dsOpts;
  }
}

const MIHOMO_SHARE_LINK_USER_AGENT =
  'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/135.0.0.0 Safari/537.36';

function buildMihomoShareWsHeaders(host = '', includeHost = true) {
  const headers = { 'User-Agent': MIHOMO_SHARE_LINK_USER_AGENT };
  if (includeHost) headers.Host = String(host ?? '');
  return headers;
}

function parseBase64HostUrl(rawUrl) {
  const u = parseUrlOrNull(rawUrl);
  if (!u) return null;
  const decodedHost = decodeBase64Compat(u.host);
  if (!decodedHost) return u;
  try {
    u.host = decodedHost;
  } catch {
    return u;
  }
  return u;
}

function parseMihomoVShareLink(rawUrl, scheme, { decodeBase64Host = false } = {}) {
  const u = decodeBase64Host ? parseBase64HostUrl(rawUrl) : parseUrlOrNull(rawUrl);
  if (!u || u.protocol !== `${scheme}:`) return null;

  const server = u.hostname;
  const port = Number(u.port);
  const uuid = decodeURIComponentSafe(u.username);
  if (!server || !Number.isFinite(port) || !uuid) return null;

  const p = u.searchParams;
  const proxy = {
    name: u.hash ? decodeURIComponentSafe(u.hash.slice(1)) : `${scheme}-${server}`,
    type: scheme,
    server,
    port,
    uuid,
    udp: true
  };

  const security = String(p.get('security') || '').toLowerCase();
  if (security.endsWith('tls') || security === 'reality') {
    proxy.tls = true;
    proxy['client-fingerprint'] = p.get('fp') || 'chrome';
    const alpn = parseCsv(p.get('alpn'));
    if (alpn.length) proxy.alpn = alpn;
    if (p.get('pcs')) proxy.fingerprint = p.get('pcs');
  }
  if (p.get('sni')) proxy.servername = p.get('sni');
  if (p.get('pbk')) {
    proxy['reality-opts'] = {
      'public-key': p.get('pbk'),
      'short-id': p.get('sid') || ''
    };
    if (parseBoolish(p.get('mlkem')) || parseBoolish(p.get('support-x25519mlkem768')) || parseBoolish(p.get('pqv'))) {
      proxy['reality-opts']['support-x25519mlkem768'] = true;
    }
  }

  switch (String(p.get('packetEncoding') || '').toLowerCase()) {
    case 'none':
      break;
    case 'packet':
      proxy['packet-addr'] = true;
      break;
    default:
      proxy.xudp = true;
      break;
  }

  let network = String(p.get('type') || 'tcp').toLowerCase();
  const fakeType = String(p.get('headerType') || '').toLowerCase();
  if (fakeType === 'http') {
    network = 'http';
  } else if (network === 'http') {
    network = 'h2';
  }
  proxy.network = network;

  switch (network) {
    case 'tcp':
      if (fakeType !== 'none' && fakeType !== '') {
        proxy['http-opts'] = { path: [p.get('path') || '/'], headers: {} };
        if (p.get('host')) proxy['http-opts'].headers.Host = [p.get('host')];
        if (p.get('method')) proxy['http-opts'].method = p.get('method');
      }
      break;
    case 'http':
      proxy['h2-opts'] = { path: [p.get('path') || '/'], headers: {} };
      if (p.get('host')) proxy['h2-opts'].host = [p.get('host')];
      break;
    case 'ws':
    case 'httpupgrade': {
      proxy['ws-opts'] = {
        path: p.get('path') || '',
        headers: buildMihomoShareWsHeaders(p.get('host') || '')
      };
      const earlyData = p.get('ed');
      if (earlyData) {
        const size = Number(earlyData);
        if (Number.isFinite(size) && size >= 0) {
          if (network === 'ws') {
            proxy['ws-opts']['max-early-data'] = size;
            proxy['ws-opts']['early-data-header-name'] = 'Sec-WebSocket-Protocol';
          } else {
            proxy['ws-opts']['v2ray-http-upgrade-fast-open'] = true;
          }
        }
      }
      if (p.get('eh')) proxy['ws-opts']['early-data-header-name'] = p.get('eh');
      break;
    }
    case 'grpc':
      proxy['grpc-opts'] = { 'grpc-service-name': p.get('serviceName') || '' };
      break;
    case 'xhttp':
      proxy['xhttp-opts'] = {};
      if (p.get('path')) proxy['xhttp-opts'].path = p.get('path');
      if (p.get('host')) proxy['xhttp-opts'].host = p.get('host');
      if (p.get('mode')) proxy['xhttp-opts'].mode = p.get('mode');
      try {
        const extra = JSON.parse(p.get('extra') || 'null');
        if (extra && typeof extra === 'object' && !Array.isArray(extra)) {
          parseXHTTPExtra(extra, proxy['xhttp-opts']);
        }
      } catch {
        // Ignore malformed xhttp extra payloads.
      }
      if (!proxy['xhttp-opts']['x-padding-bytes'] && p.get('x_padding_bytes')) {
        proxy['xhttp-opts']['x-padding-bytes'] = p.get('x_padding_bytes');
      }
      break;
    default:
      break;
  }

  return proxy;
}
function buildVlessProxy({
  name,
  server,
  port,
  uuid,
  network = 'tcp',
  security = '',
  servername = '',
  flow = '',
  skipCertVerify = false,
  alpn = [],
  fingerprint = '',
  tlsFingerprint = '',
  realityPublicKey = '',
  realityShortId = '',
  wsPath = '/',
  wsHost = '',
  grpcServiceName = '',
  h2Path = '/',
  h2Host = [],
  packetEncoding = '',
  xhttpPath = '',
  xhttpHost = '',
  xhttpMode = '',
  xhttpExtra = null
}) {
  if (!name || !server || !Number.isFinite(+port) || !uuid) return null;

  const proxy = { name, type: 'vless', server, port: +port, uuid, udp: true };
  const rawNet = String(network || 'tcp').toLowerCase();
  const isHttpUpgrade = rawNet === 'httpupgrade' || rawNet === 'http-upgrade';
  const isXhttp = rawNet === 'xhttp' || rawNet === 'splithttp';
  const net = isHttpUpgrade ? 'ws' : isXhttp ? 'xhttp' : rawNet;
  proxy.network = net;

  const sec = security || '';
  if (sec === 'tls' || sec === 'reality') proxy.tls = true;
  if (servername) proxy.servername = servername;
  if (flow) proxy.flow = flow;
  if (skipCertVerify) proxy['skip-cert-verify'] = true;
  const alpnList = (Array.isArray(alpn) ? alpn : [alpn]).map(v => String(v).trim()).filter(Boolean);
  if (alpnList.length) proxy.alpn = alpnList;
  switch (String(packetEncoding || '').toLowerCase()) {
    case 'none':
      break;
    case 'packet':
      proxy['packet-addr'] = true;
      break;
    default:
      proxy.xudp = true;
      break;
  }

  if (fingerprint) {
    proxy['client-fingerprint'] = fingerprint;
  } else if (proxy.tls) {
    proxy['client-fingerprint'] = 'chrome';
  }
  if (tlsFingerprint) proxy.fingerprint = tlsFingerprint;

  if (sec === 'reality') {
    proxy['reality-opts'] = {};
    if (realityPublicKey) proxy['reality-opts']['public-key'] = realityPublicKey;
    if (realityShortId !== undefined && realityShortId !== null && String(realityShortId) !== '') {
      proxy['reality-opts']['short-id'] = String(realityShortId);
    }
  }

  if (net === 'ws') {
    proxy['ws-opts'] = { path: wsPath || '/' };
    if (isHttpUpgrade) proxy['ws-opts']['v2ray-http-upgrade'] = true;
    if (wsHost) proxy['ws-opts'].headers = { Host: wsHost };
  } else if (net === 'grpc') {
    proxy['grpc-opts'] = { 'grpc-service-name': grpcServiceName || '' };
  } else if (net === 'h2' || net === 'http') {
    const host = Array.isArray(h2Host) ? h2Host : [h2Host || server];
    proxy['h2-opts'] = { path: h2Path || '/', host: host.filter(Boolean) };
  } else if (net === 'xhttp') {
    proxy['xhttp-opts'] = {};
    if (xhttpPath) proxy['xhttp-opts'].path = xhttpPath;
    if (xhttpHost) proxy['xhttp-opts'].host = xhttpHost;
    if (xhttpMode) proxy['xhttp-opts'].mode = xhttpMode;
    if (xhttpExtra && typeof xhttpExtra === 'object') {
      parseXHTTPExtra(xhttpExtra, proxy['xhttp-opts']);
    }
    if (proxy['xhttp-opts'].mode === 'stream-one') {
      delete proxy['xhttp-opts']['download-settings'];
    }
  }

  return proxy;
}

function parseUrlOrNull(raw) {
  try {
    return new URL(raw);
  } catch {
    return null;
  }
}

function decodeURIComponentSafe(value) {
  const s = String(value ?? '');
  try {
    return decodeURIComponent(s);
  } catch {
    return s;
  }
}

function decodeBase64Compat(value) {
  let b64 = String(value ?? '').trim();
  if (!b64) return null;
  b64 = b64.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
  b64 += '='.repeat((4 - (b64.length % 4)) % 4);
  try {
    return atob(b64);
  } catch {
    return null;
  }
}

function parseBoolish(value) {
  const v = String(value ?? '').trim().toLowerCase();
  if (!v) return false;
  return ['1', 'true', 't', 'yes', 'y', 'on'].includes(v);
}

function parseCsv(value) {
  return String(value ?? '').split(',').map(v => v.trim()).filter(Boolean);
}

function parseRelativePathQuery(pathValue) {
  const raw = String(pathValue ?? '');
  const qm = raw.indexOf('?');
  if (qm < 0) return { path: raw, query: new URLSearchParams() };
  return {
    path: raw.slice(0, qm) || '/',
    query: new URLSearchParams(raw.slice(qm + 1))
  };
}

function parseVless(rawUrl) {
  const proxy = parseMihomoVShareLink(rawUrl, 'vless', { decodeBase64Host: true });
  if (!proxy) return null;
  const u = parseBase64HostUrl(rawUrl);
  const p = u?.searchParams;
  if (!p) return proxy;
  if (parseBoolish(p.get('allowInsecure')) || parseBoolish(p.get('insecure'))) proxy['skip-cert-verify'] = true;
  const flow = p.get('flow');
  if (flow) proxy.flow = flow.toLowerCase();
  const encryption = p.get('encryption');
  if (encryption) proxy.encryption = encryption;
  return proxy;
}

function parseVmessLegacyFromJson(json) {
  const server = String(json.add || '').trim();
  const port = Number(json.port);
  const uuid = String(json.id || '').trim();
  if (!server || !Number.isFinite(port) || !uuid) return null;

  const name = String(json.ps || '').trim() || `vmess-${server}`;
  const proxy = {
    name,
    type: 'vmess',
    server,
    port,
    uuid,
    alterId: Number(json.aid || 0),
    cipher: json.scy || 'auto',
    udp: true,
    xudp: true
  };

  const tls = String(json.tls || '').toLowerCase();
  if (tls.endsWith('tls')) {
    proxy.tls = true;
    if (json.alpn) proxy.alpn = parseCsv(json.alpn);
  }
  if (json.sni) proxy.servername = String(json.sni);
  if (json.fp) proxy['client-fingerprint'] = String(json.fp);
  if (parseBoolish(json.allowInsecure) || parseBoolish(json.insecure)) proxy['skip-cert-verify'] = true;

  let network = String(json.net || 'tcp').toLowerCase();
  if (String(json.type || '').toLowerCase() === 'http') {
    network = 'http';
  } else if (network === 'http') {
    network = 'h2';
  }
  proxy.network = network;

  if (network === 'http') {
    const hostList = parseCsv(json.host);
    proxy['http-opts'] = { path: [json.path || '/'], headers: {} };
    if (hostList.length) proxy['http-opts'].headers = { Host: hostList };
  } else if (network === 'h2') {
    proxy['h2-opts'] = { path: json.path || '', headers: {} };
    const hostList = parseCsv(json.host);
    if (hostList.length) proxy['h2-opts'].headers = { Host: hostList };
  } else if (network === 'ws' || network === 'httpupgrade') {
    proxy['ws-opts'] = {
      path: '/',
      headers: {}
    };
    if (json.host) proxy['ws-opts'].headers.Host = String(json.host);
    if (json.path) {
      let path = String(json.path);
      const parsedPath = parseRelativePathQuery(path);
      const earlyData = parsedPath.query.get('ed');
      if (earlyData) {
        const size = Number(earlyData);
        if (Number.isFinite(size)) {
          if (network === 'ws') {
            proxy['ws-opts']['max-early-data'] = size;
            proxy['ws-opts']['early-data-header-name'] = 'Sec-WebSocket-Protocol';
          } else {
            proxy['ws-opts']['v2ray-http-upgrade-fast-open'] = true;
          }
          parsedPath.query.delete('ed');
          path = parsedPath.path + (parsedPath.query.toString() ? `?${parsedPath.query.toString()}` : '');
        }
      }
      const earlyHeader = parsedPath.query.get('eh');
      if (earlyHeader) proxy['ws-opts']['early-data-header-name'] = earlyHeader;
      proxy['ws-opts'].path = path;
    }
  } else if (network === 'grpc') {
    proxy['grpc-opts'] = { 'grpc-service-name': json.path || '' };
  }

  return proxy;
}

function parseVmessUrl(rawUrl) {
  const proxy = parseMihomoVShareLink(rawUrl, 'vmess');
  if (!proxy) return null;
  const u = parseUrlOrNull(rawUrl);
  const p = u?.searchParams;
  if (p && (parseBoolish(p.get('allowInsecure')) || parseBoolish(p.get('insecure')))) {
    proxy['skip-cert-verify'] = true;
  }
  proxy.alterId = 0;
  proxy.cipher = p?.get('encryption') || 'auto';
  return proxy;
}

function parseVmess(rawUrl) {
  const b64 = rawUrl.replace(/^vmess:\/\//i, '');
  const decoded = decodeBase64Compat(b64);
  if (decoded) {
    try {
      const json = JSON.parse(decoded);
      const legacy = parseVmessLegacyFromJson(json);
      if (legacy) return legacy;
    } catch {
      // vmess may be URL-style, fallback below.
    }
  }
  return parseVmessUrl(rawUrl);
}

function parseSS(rawUrl) {
  let u = parseUrlOrNull(rawUrl);
  if (!u || u.protocol !== 'ss:') return null;

  if (!u.port) {
    const decoded = decodeBase64Compat(u.host);
    if (!decoded) return null;
    const rebuilt = parseUrlOrNull(`ss://${decoded}${u.search}${u.hash}`);
    if (!rebuilt) return null;
    u = rebuilt;
  }

  const server = u.hostname;
  const port = Number(u.port);
  if (!server || !Number.isFinite(port)) return null;

  let cipher = decodeURIComponentSafe(u.username);
  let password = decodeURIComponentSafe(u.password);
  if (!password) {
    const decoded = decodeBase64Compat(cipher);
    if (!decoded) return null;
    const idx = decoded.indexOf(':');
    if (idx < 0) return null;
    cipher = decoded.slice(0, idx);
    password = decoded.slice(idx + 1);
  }
  if (!cipher) return null;

  const name = u.hash ? decodeURIComponentSafe(u.hash.slice(1)) : `ss-${server}`;
  const proxy = { name, type: 'ss', server, port, cipher, password, udp: true };
  const q = u.searchParams;
  if (parseBoolish(q.get('udp-over-tcp')) || q.get('uot') === '1') proxy['udp-over-tcp'] = true;

  const plugin = q.get('plugin') || '';
  if (plugin.includes(';')) {
    const pluginInfo = new URLSearchParams(`pluginName=${plugin.replace(/;/g, '&')}`);
    const pluginName = (pluginInfo.get('pluginName') || '').toLowerCase();
    if (pluginName.includes('obfs')) {
      proxy.plugin = 'obfs';
      proxy['plugin-opts'] = {
        mode: pluginInfo.get('obfs') || '',
        host: pluginInfo.get('obfs-host') || ''
      };
    } else if (pluginName.includes('v2ray-plugin')) {
      proxy.plugin = 'v2ray-plugin';
      proxy['plugin-opts'] = {
        mode: pluginInfo.get('mode') || '',
        host: pluginInfo.get('host') || '',
        path: pluginInfo.get('path') || '',
        tls: /(?:^|;)tls(?:;|$)/.test(plugin)
      };
    }
  }
  return proxy;
}

function parseTrojan(rawUrl) {
  const u = parseUrlOrNull(rawUrl);
  if (!u || u.protocol !== 'trojan:') return null;
  const server = u.hostname;
  const port = Number(u.port);
  const password = decodeURIComponentSafe(u.username);
  if (!server || !Number.isFinite(port) || !password) return null;

  const p = u.searchParams;
  const proxy = {
    name: u.hash ? decodeURIComponentSafe(u.hash.slice(1)) : `trojan-${server}`,
    type: 'trojan',
    server,
    port,
    password,
    udp: true
  };
  if (p.get('sni')) proxy.sni = p.get('sni');
  if (parseBoolish(p.get('allowInsecure')) || parseBoolish(p.get('insecure'))) proxy['skip-cert-verify'] = true;
  const alpn = parseCsv(p.get('alpn'));
  if (alpn.length) proxy.alpn = alpn;
  proxy['client-fingerprint'] = p.get('fp') || 'chrome';
  if (p.get('pcs')) proxy.fingerprint = p.get('pcs');

  const network = String(p.get('type') || '').toLowerCase();
  if (network) {
    proxy.network = network;
    if (network === 'ws') {
      proxy['ws-opts'] = {
        path: p.get('path') || '',
        headers: buildMihomoShareWsHeaders('', false)
      };
    } else if (network === 'grpc') {
      proxy['grpc-opts'] = { 'grpc-service-name': p.get('serviceName') || '' };
    }
  }
  return proxy;
}

function parseHysteria2(rawUrl) {
  const u = parseUrlOrNull(rawUrl);
  if (!u || (u.protocol !== 'hysteria2:' && u.protocol !== 'hy2:')) return null;
  const server = u.hostname;
  const port = Number(u.port || 443);
  if (!server || !Number.isFinite(port)) return null;

  const p = u.searchParams;
  const proxy = {
    name: u.hash ? decodeURIComponentSafe(u.hash.slice(1)) : `hy2-${server}`,
    type: 'hysteria2',
    server,
    port
  };
  const user = decodeURIComponentSafe(u.username);
  const pass = decodeURIComponentSafe(u.password);
  const password = pass ? `${user}:${pass}` : user;
  if (password) proxy.password = password;
  if (p.get('sni')) proxy.sni = p.get('sni');
  if (parseBoolish(p.get('insecure')) || parseBoolish(p.get('allowInsecure'))) proxy['skip-cert-verify'] = true;
  const obfs = p.get('obfs') || p.get('obfs-type') || p.get('obfs_type');
  if (obfs && obfs !== 'none') {
    proxy.obfs = obfs;
    const obfsPass = p.get('obfs-password') || p.get('obfs_password');
    if (obfsPass) proxy['obfs-password'] = obfsPass;
  }
  const ports = p.get('ports') || p.get('mport');
  if (ports) proxy.ports = ports;
  const alpn = parseCsv(p.get('alpn'));
  if (alpn.length) proxy.alpn = alpn;
  if (p.get('pinSHA256')) proxy.fingerprint = p.get('pinSHA256');
  if (p.get('up')) proxy.up = p.get('up');
  if (p.get('down')) proxy.down = p.get('down');
  return proxy;
}

function parseTuic(rawUrl) {
  const u = parseUrlOrNull(rawUrl);
  if (!u || u.protocol !== 'tuic:') return null;
  const server = u.hostname;
  const port = Number(u.port);
  if (!server || !Number.isFinite(port)) return null;

  const p = u.searchParams;
  const proxy = {
    name: u.hash ? decodeURIComponentSafe(u.hash.slice(1)) : `tuic-${server}`,
    type: 'tuic',
    server,
    port,
    udp: true
  };

  const username = decodeURIComponentSafe(u.username);
  const password = decodeURIComponentSafe(u.password);
  if (password) {
    proxy.uuid = username;
    proxy.password = password;
  } else if (username) {
    proxy.token = username;
  } else {
    return null;
  }

  if (p.get('sni')) proxy.sni = p.get('sni');
  const alpn = parseCsv(p.get('alpn'));
  if (alpn.length) proxy.alpn = alpn;
  if (p.get('congestion_control')) proxy['congestion-controller'] = p.get('congestion_control');
  if (p.get('udp_relay_mode')) proxy['udp-relay-mode'] = p.get('udp_relay_mode');
  if (parseBoolish(p.get('disable_sni'))) proxy['disable-sni'] = true;
  return proxy;
}

function parseJsonObject(text) {
  if (typeof text !== 'string') return null;
  try {
    const obj = JSON.parse(text);
    if (!obj || Array.isArray(obj) || typeof obj !== 'object') return null;
    return obj;
  } catch {
    return null;
  }
}

function parseJsonObjectMaybe(value) {
  if (value && typeof value === 'object' && !Array.isArray(value)) return value;
  return parseJsonObject(String(value ?? ''));
}

function decodeBase64UrlToBytes(input) {
  let b64 = String(input ?? '').trim();
  if (!b64) return null;
  b64 = b64.replace(/\s+/g, '').replace(/-/g, '+').replace(/_/g, '/');
  b64 += '='.repeat((4 - (b64.length % 4)) % 4);
  let bin;
  try {
    bin = atob(b64);
  } catch {
    return null;
  }
  const out = new Uint8Array(bin.length);
  for (let i = 0; i < bin.length; i++) out[i] = bin.charCodeAt(i);
  return out;
}

function decodeUtf8(bytes) {
  try {
    return new TextDecoder().decode(bytes);
  } catch {
    return '';
  }
}

function withTimeoutOrNull(promise, timeoutMs) {
  return new Promise(resolve => {
    const timer = setTimeout(() => resolve(null), timeoutMs);
    Promise.resolve(promise)
      .then(value => {
        clearTimeout(timer);
        resolve(value);
      })
      .catch(() => {
        clearTimeout(timer);
        resolve(null);
      });
  });
}

async function inflateZlib(bytes) {
  if (!bytes || !bytes.length) return null;
  if (typeof DecompressionStream === 'undefined') return null;
  return withTimeoutOrNull((async () => {
    const stream = new Blob([bytes]).stream().pipeThrough(new DecompressionStream('deflate'));
    const inflated = await new Response(stream).arrayBuffer();
    return new Uint8Array(inflated);
  })(), 5000);
}

function normalizeAwgValue(v) {
  v = String(v ?? '').trim();
  if (v === '""' || v === "''") return '';
  return v;
}

/**
 * Build a case-insensitive key lookup over a WireGuard/AmneziaWG section.
 * The index is built once per section instead of rescanning the keys on every
 * lookup, and exact matches still win over case-folded ones — this handles
 * variants like PresharedKey / PreSharedKey / PRESHAREDKEY.
 */
function awgLookup(obj) {
  const byLower = new Map();
  for (const [key, value] of Object.entries(obj || {})) {
    const lower = key.toLowerCase();
    if (!byLower.has(lower)) byLower.set(lower, value);
  }
  return key => (obj && key in obj) ? obj[key] : byLower.get(key.toLowerCase());
}

function getAwgKey(obj, k) {
  return awgLookup(obj)(k);
}

function hasAwgKey(obj, k) {
  return getAwgKey(obj, k) !== undefined;
}

function toIntMaybe(v) {
  v = normalizeAwgValue(v);
  if (!v || !/^\d+$/.test(v)) return null;
  return +v;
}

function toIntOrRangeMaybe(v) {
  v = normalizeAwgValue(v);
  if (!v) return null;
  if (/^\d+$/.test(v)) return +v;
  const m = v.match(/^(\d+)\s*-\s*(\d+)$/);
  if (!m) return null;
  return `${m[1]}-${m[2]}`;
}

/**
 * Resolve the AmneziaWG generation. An explicit version from the source wins;
 * otherwise it is inferred from which knobs are present. A source that declares
 * plain "3" still reports 3.1 when it carries a 3.1-only knob, because the two
 * releases share one wire protocol and differ only by these extra options.
 */
function normalizeAwgVersion(rawVersion, flags) {
  const v = String(rawVersion ?? '').trim().toLowerCase();
  if (v === '3.1') return '3.1';
  if (v === '3' || v === '3.0') return flags.hasV31 ? '3.1' : '3.0';
  if (v === '2' || v === '2.0') return '2.0';
  if (v === '1.5') return '1.5';
  if (v === '1' || v === '1.0') return '1.0';
  if (flags.hasV31) return '3.1';
  if (flags.hasV3) return '3.0';
  return flags.hasV20 ? '2.0' : (flags.hasV15 ? '1.5' : '1.0');
}

const asAwgInt = v => toIntMaybe(v) ?? 0;
const asAwgIntOrRange = v => toIntOrRangeMaybe(v) ?? 0;
const asAwgBool = v => /^(1|true|yes|on)$/i.test(normalizeAwgValue(v));

/**
 * AmneziaWG obfuscation knobs, in the order mihomo expects them.
 * `v15` marks fields that only exist from protocol 1.5 onward. This list is the
 * single definition of which keys count as AmneziaWG — see hasAnyAwgKey().
 *
 * `legacyOnly` and `v3` mark the knobs each protocol generation owns
 * exclusively: v3 dropped the controlled-junk/itime handshake knobs and added
 * header protection plus the handshake timers. `v31` marks the two options
 * AmneziaWG 3.1 added on top of 3.0.
 */
const AWG_FIELD_SPECS = [
  { key: 'Jc',    out: 'jc',    parse: asAwgInt },
  { key: 'Jmin',  out: 'jmin',  parse: asAwgInt },
  { key: 'Jmax',  out: 'jmax',  parse: asAwgInt },
  { key: 'S1',    out: 's1',    parse: asAwgInt },
  { key: 'S2',    out: 's2',    parse: asAwgInt },
  { key: 'S3',    out: 's3',    parse: asAwgInt },
  { key: 'S4',    out: 's4',    parse: asAwgInt },
  { key: 'H1',    out: 'h1',    parse: asAwgIntOrRange },
  { key: 'H2',    out: 'h2',    parse: asAwgIntOrRange },
  { key: 'H3',    out: 'h3',    parse: asAwgIntOrRange },
  { key: 'H4',    out: 'h4',    parse: asAwgIntOrRange },
  { key: 'I1',    out: 'i1',    parse: normalizeAwgValue, v15: true },
  { key: 'I2',    out: 'i2',    parse: normalizeAwgValue, v15: true },
  { key: 'I3',    out: 'i3',    parse: normalizeAwgValue, v15: true },
  { key: 'I4',    out: 'i4',    parse: normalizeAwgValue, v15: true },
  { key: 'I5',    out: 'i5',    parse: normalizeAwgValue, v15: true },
  { key: 'J1',    out: 'j1',    parse: normalizeAwgValue, v15: true, legacyOnly: true },
  { key: 'J2',    out: 'j2',    parse: normalizeAwgValue, v15: true, legacyOnly: true },
  { key: 'J3',    out: 'j3',    parse: normalizeAwgValue, v15: true, legacyOnly: true },
  { key: 'Itime', out: 'itime', parse: asAwgInt,          v15: true, legacyOnly: true },

  { key: 'HeaderProtectionKey',    out: 'header-protection-key',    parse: normalizeAwgValue, v3: true },
  { key: 'ContentPaddingAddition', out: 'content-padding-addition', parse: asAwgIntOrRange,   v3: true },
  { key: 'RekeyAfterTime',         out: 'rekey-after-time',         parse: asAwgIntOrRange,   v3: true },
  { key: 'RekeyTimeout',           out: 'rekey-timeout',            parse: asAwgIntOrRange,   v3: true },
  { key: 'RejectAfterTime',        out: 'reject-after-time',        parse: asAwgIntOrRange,   v3: true },
  { key: 'KeepaliveTimeout',       out: 'keepalive-timeout',        parse: asAwgIntOrRange,   v3: true },
  { key: 'MaxHandshakeAttempts',   out: 'max-handshake-attempts',   parse: asAwgIntOrRange,   v3: true },
  { key: 'RandomTrailers',         out: 'random-trailers',          parse: asAwgBool, v3: true, v31: true },
  { key: 'DisableCookies',         out: 'disable-cookies',          parse: asAwgBool, v3: true, v31: true }
];

function hasAnyAwgKey(getOrObj) {
  const get = typeof getOrObj === 'function' ? getOrObj : awgLookup(getOrObj);
  return AWG_FIELD_SPECS.some(spec => get(spec.key) !== undefined);
}

/**
 * Keep only the knobs the resolved generation accepts, and pin `version` for
 * v3. mihomo hands `version: 3` to the AmneziaWG v3 device and every other
 * value to the legacy one; each rejects the other's exclusive keys outright, so
 * an unfiltered knob — or a missing `version` — is a startup failure rather
 * than a harmless no-op.
 */
function buildAwgOption(parsed, version) {
  const v3 = version.startsWith('3');
  const awg = v3 ? { version: 3 } : {};
  for (const spec of AWG_FIELD_SPECS) {
    if (!(spec.out in parsed)) continue;
    if (v3 ? spec.legacyOnly : spec.v3) continue;
    awg[spec.out] = parsed[spec.out];
  }
  return awg;
}

function collectAwgOptions(getOrObj, rawVersion = '') {
  const get = typeof getOrObj === 'function' ? getOrObj : awgLookup(getOrObj);
  const hasV15 = ['I1', 'I2', 'I3', 'I4', 'I5'].some(k => get(k) !== undefined);

  const parsed = {};
  for (const spec of AWG_FIELD_SPECS) {
    if (spec.v15 && !hasV15) continue;
    const raw = get(spec.key);
    if (raw !== undefined) parsed[spec.out] = spec.parse(raw);
  }

  // Protocol 2.0 is implied by the S3/S4 knobs or by a header given as a range.
  const hasV20 =
    's3' in parsed || 's4' in parsed ||
    ['h1', 'h2', 'h3', 'h4'].some(k => typeof parsed[k] === 'string');
  const hasV3 = AWG_FIELD_SPECS.some(spec => spec.v3 && spec.out in parsed);
  const hasV31 = AWG_FIELD_SPECS.some(spec => spec.v31 && spec.out in parsed);

  const version = normalizeAwgVersion(rawVersion, { hasV31, hasV3, hasV20, hasV15 });
  return { awg: buildAwgOption(parsed, version), version };
}

function setWireGuardDns(proxy, dns) {
  if (!dns) return;
  const dnsList = String(dns).split(',').map(d => d.trim()).filter(Boolean);
  const validDns = dnsList.filter(d => !/^172\.(1[6-9]|2[0-9]|3[0-1])\./.test(d));
  if (validDns.length > 0) {
    proxy.dns = validDns;
  }
}

function parseIniSection(text, sectionName) {
  if (!text || typeof text !== 'string') return {};
  const lines = text.split(/\r?\n/);
  const result = {};
  let inSection = false;
  for (let line of lines) {
    line = line.trim();
    if (!line || line.startsWith('#')) continue;
    if (line.startsWith('[') && line.endsWith(']')) {
      inSection = (line.slice(1, -1).trim().toLowerCase() === sectionName.toLowerCase());
      continue;
    }
    if (inSection) {
      const kv = line.match(/^(\w+)\s*=\s*(.+)$/);
      if (kv) result[kv[1].trim()] = kv[2].trim();
    }
  }
  return result;
}

function parseAmneziaWireGuardBaseProxy(serverConfig, protocolConfig, clientConfig, namePrefix) {
  const cfgText = String(clientConfig.config || (typeof protocolConfig?.last_config === 'string' ? protocolConfig.last_config : ''));
  const ifaceIni = parseIniSection(cfgText, 'Interface');
  const peerIni = parseIniSection(cfgText, 'Peer');

  let endpointHost = '';
  let endpointPort = null;
  if (peerIni.Endpoint) {
    const ep = peerIni.Endpoint.match(/^([^:]+):(\d+)$/);
    if (ep) {
      endpointHost = ep[1].trim();
      endpointPort = +ep[2];
    }
  }

  const server = String(clientConfig.hostName || serverConfig.hostName || endpointHost || '').trim();
  const port = Number(clientConfig.port ?? protocolConfig.port ?? endpointPort);
  const privateKey = String(clientConfig.client_priv_key || ifaceIni.PrivateKey || '').trim();
  const publicKey = String(clientConfig.server_pub_key || peerIni.PublicKey || '').trim();
  if (!server || !Number.isFinite(port) || !privateKey || !publicKey) return null;

  const ipRaw = String(clientConfig.client_ip || ifaceIni.Address || '').trim();
  const ip = (ipRaw ? ipRaw.split(',')[0] : '10.0.0.2').split('/')[0].trim() || '10.0.0.2';
  const name = String(serverConfig.description || '').trim() || `${namePrefix}-${server}`;

  const proxy = {
    name,
    type: 'wireguard',
    server,
    port,
    ip,
    'private-key': privateKey,
    'public-key': publicKey,
    udp: true
  };

  const psk = String(clientConfig.psk_key || peerIni.PresharedKey || '').trim();
  if (psk) proxy['pre-shared-key'] = psk;
  const mtu = toIntMaybe(clientConfig.mtu || ifaceIni.MTU);
  if (mtu !== null) proxy.mtu = mtu;

  let pka = toIntMaybe(clientConfig.persistent_keepalive || peerIni.PersistentKeepalive);
  if (pka !== null && pka > 0) proxy['persistent-keepalive'] = pka;

  const dns1 = String(serverConfig.dns1 || '').trim();
  if (dns1) {
    setWireGuardDns(proxy, dns1);
  } else if (ifaceIni.DNS) {
    setWireGuardDns(proxy, ifaceIni.DNS);
  }

  return proxy;
}

function parseAmneziaWireGuardProxy(serverConfig, container) {
  const protocolConfig = parseJsonObjectMaybe(container?.wireguard);
  if (!protocolConfig) return null;
  const clientConfig = parseJsonObjectMaybe(protocolConfig?.last_config);
  if (!clientConfig) return null;
  return parseAmneziaWireGuardBaseProxy(serverConfig, protocolConfig, clientConfig, 'wg');
}

function parseAmneziaAwgProxy(serverConfig, container) {
  const protocolConfig = parseJsonObjectMaybe(
    container?.awg || container?.awg2 || container?.awg3 || container?.['amnezia-awg'] || container?.['amnezia-awg2']
  );
  if (!protocolConfig) return null;

  // If last_config is an INI config with [Interface] and [Peer], parse it directly
  if (typeof protocolConfig?.last_config === 'string' && protocolConfig.last_config.includes('[Interface]')) {
    const p = parseWireGuardConfig(protocolConfig.last_config);
    if (p) {
      if (serverConfig.description) p.name = serverConfig.description;
      return p;
    }
  }

  const clientConfig = parseJsonObjectMaybe(protocolConfig?.last_config);
  if (!clientConfig) return null;

  const proxy = parseAmneziaWireGuardBaseProxy(serverConfig, protocolConfig, clientConfig, 'awg');
  if (!proxy) return null;

  const ifaceIni = clientConfig.config ? parseIniSection(clientConfig.config, 'Interface') : {};
  const combined = { ...ifaceIni, ...clientConfig };

  const { awg, version } = collectAwgOptions(awgLookup(combined), protocolConfig.protocol_version);
  proxy.awgVersion = version;
  proxy['amnezia-wg-option'] = awg;

  return proxy;
}

function parseAmneziaVlessProxy(serverConfig, container) {
  const protocolConfig = parseJsonObjectMaybe(container?.xray);
  if (!protocolConfig) return null;
  const lastConfig = parseJsonObjectMaybe(protocolConfig?.last_config);
  if (!lastConfig) return null;

  const outbounds = Array.isArray(lastConfig.outbounds) ? lastConfig.outbounds : [];
  const outbound = outbounds.find(o => o && o.protocol === 'vless') || outbounds[0];
  if (!outbound || outbound.protocol !== 'vless') return null;

  const vnext = outbound.settings?.vnext?.[0];
  const user = vnext?.users?.[0];
  const server = String(vnext?.address || serverConfig.hostName || '').trim();
  const port = Number(vnext?.port);
  const uuid = String(user?.id || '').trim();
  if (!server || !Number.isFinite(port) || !uuid) return null;

  const stream = outbound.streamSettings || {};
  const reality = stream.realitySettings || {};
  const tls = stream.tlsSettings || {};
  const ws = stream.wsSettings || {};
  const grpc = stream.grpcSettings || {};
  const http = stream.httpSettings || {};

  return buildVlessProxy({
    name: String(serverConfig.description || '').trim() || `vless-${server}`,
    server,
    port,
    uuid,
    network: stream.network || 'tcp',
    security: stream.security || '',
    servername: reality.serverName || tls.serverName || '',
    flow: user?.flow || '',
    skipCertVerify: !!tls.allowInsecure || !!reality.allowInsecure,
    alpn: Array.isArray(tls.alpn) ? tls.alpn : (tls.alpn ? [tls.alpn] : []),
    fingerprint: reality.fingerprint || tls.fingerprint || '',
    realityPublicKey: reality.publicKey || '',
    realityShortId: reality.shortId,
    wsPath: ws.path || '/',
    wsHost: ws.headers?.Host || ws.headers?.host || '',
    grpcServiceName: grpc.serviceName || '',
    h2Path: http.path || '/',
    h2Host: Array.isArray(http.host) ? http.host : [http.host || server]
  });
}

function parseAmneziaVpnJson(serverConfig) {
  if (!serverConfig || typeof serverConfig !== 'object') return null;
  const containers = Array.isArray(serverConfig.containers) ? serverConfig.containers : [];
  if (!containers.length) return null;

  const orderedContainers = [];
  const defaultContainer = String(serverConfig.defaultContainer || '').toLowerCase();
  if (defaultContainer) {
    const preferred = containers.find(c => String(c?.container || '').toLowerCase() === defaultContainer);
    if (preferred) orderedContainers.push(preferred);
  }
  for (const container of containers) {
    if (!orderedContainers.includes(container)) orderedContainers.push(container);
  }

  for (const container of orderedContainers) {
    const containerName = String(container?.container || '').toLowerCase();
    if (containerName.startsWith('amnezia-awg') || containerName === 'awg' || container?.awg || container?.awg2 || container?.awg3) {
      const awgProxy = parseAmneziaAwgProxy(serverConfig, container);
      if (awgProxy) return awgProxy;
      continue;
    }
    if (containerName.startsWith('amnezia-wireguard') || containerName === 'wireguard' || container?.wireguard) {
      const wireGuardProxy = parseAmneziaWireGuardProxy(serverConfig, container);
      if (wireGuardProxy) return wireGuardProxy;
      continue;
    }
    if (containerName.startsWith('amnezia-xray') || containerName === 'xray' || container?.xray) {
      const vlessProxy = parseAmneziaVlessProxy(serverConfig, container);
      if (vlessProxy) return vlessProxy;
    }
  }
  return null;
}

async function parseAmneziaVpnLink(line) {
  const encoded = line.replace(/^vpn:\/\//i, '').trim();
  if (!encoded) return null;

  const raw = decodeBase64UrlToBytes(encoded);
  if (!raw) return null;

  let serverConfig = parseJsonObject(decodeUtf8(raw));

  if (!serverConfig) {
    let inflated = null;
    if (raw.length > 4) {
      inflated = await inflateZlib(raw.slice(4));
    }
    if (!inflated) {
      inflated = await inflateZlib(raw);
    }
    if (!inflated) return null;
    serverConfig = parseJsonObject(decodeUtf8(inflated));
  }

  if (!serverConfig) return null;
  return parseAmneziaVpnJson(serverConfig);
}

function parseWireGuardConfig(text) {
  const lines = text.split(/\r?\n/);
  const iface = {}, peer = {};
  let section = null;
  for (let line of lines) {
    line = line.trim();
    if (!line || line.startsWith('#')) continue;
    if (/^\[Interface\]/i.test(line)) { section = 'i'; continue; }
    if (/^\[Peer\]/i.test(line)) { section = 'p'; continue; }
    const kv = line.match(/^(\w+)\s*=\s*(.+)$/);
    if (!kv) continue;
    (section === 'i' ? iface : peer)[kv[1].trim()] = kv[2].trim();
  }
  const ifaceGet = awgLookup(iface);
  const peerGet = awgLookup(peer);

  const privateKey = ifaceGet('PrivateKey');
  const publicKey = peerGet('PublicKey');
  const endpoint = peerGet('Endpoint');
  if (!privateKey || !publicKey || !endpoint) return null;
  const ep = endpoint.match(/^([^:]+):(\d+)$/);
  if (!ep) return null;
  const server = ep[1], port = +ep[2];
  const address = ifaceGet('Address');
  let ip = '10.0.0.2';
  let ipv6 = null;
  if (address) {
    const addrs = address.split(',').map(a => a.trim().split('/')[0].trim());
    const v4 = addrs.find(a => /^\d{1,3}(\.\d{1,3}){3}$/.test(a));
    const v6 = addrs.find(a => a.includes(':'));
    if (v4) ip = v4;
    if (v6) ipv6 = v6;
  }
  const isAmnezia = hasAnyAwgKey(ifaceGet);

  const proxy = {
    name: (isAmnezia ? 'awg-' : 'wg-') + server,
    type: 'wireguard', server, port, ip,
    'private-key': privateKey,
    'public-key': publicKey,
    udp: true
  };
  if (ipv6) proxy.ipv6 = ipv6;
  const mtu = toIntMaybe(ifaceGet('MTU'));
  if (mtu !== null) proxy.mtu = mtu;
  const psk = peerGet('PresharedKey');
  if (psk) proxy['pre-shared-key'] = psk;
  const pka = toIntMaybe(peerGet('PersistentKeepalive'));
  if (pka !== null && pka > 0) proxy['persistent-keepalive'] = pka;
  const dns = ifaceGet('DNS');
  if (dns) setWireGuardDns(proxy, dns);
  if (isAmnezia) {
    const { awg, version } = collectAwgOptions(ifaceGet, '');
    proxy.awgVersion = version;
    proxy['amnezia-wg-option'] = awg;
  }
  return proxy;
}

async function parseProxyUrl(line) {
  line = line.trim();
  if (!line) return null;
  const lower = line.toLowerCase();
  if (lower.startsWith('vpn://')) return await withTimeoutOrNull(parseAmneziaVpnLink(line), 10000);
  if (lower.startsWith('vless://')) return parseVless(line);
  if (lower.startsWith('vmess://')) return parseVmess(line);
  if (lower.startsWith('ss://')) return parseSS(line);
  if (lower.startsWith('trojan://')) return parseTrojan(line);
  if (lower.startsWith('hysteria2://') || lower.startsWith('hy2://')) return parseHysteria2(line);
  if (lower.startsWith('tuic://')) return parseTuic(line);
  return null;
}

function parseSubscriptionUrl(line) {
  line = line.trim();
  if (!/^https?:\/\//i.test(line)) return null;
  let url;
  try {
    url = new URL(line);
  } catch {
    return null;
  }
  const base = (url.hostname || 'subscription').replace(/[^\w.-]/g, '-');
  return {
    name: 'sub-' + base,
    type: 'http',
    url: line,
    interval: 3600,
    filter: '',
    'exclude-filter': ''
  };
}

module.exports = { parseVless, parseVmess, parseSS, parseTrojan, parseHysteria2, parseTuic, parseAmneziaWireGuardProxy, parseAmneziaAwgProxy, parseAmneziaVlessProxy, parseWireGuardConfig, parseProxyUrl, parseSubscriptionUrl, parseAmneziaVpnJson };
