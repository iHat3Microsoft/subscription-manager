// Regression tests for src/parsers.js share-link/config parsing.
// Plain assert, no framework, no dependencies. Run: node tests/test_parsers.js
'use strict';
const assert = require('assert');
const parsers = require('../src/parsers');

async function main() {
  // --- vless: reality share link -------------------------------------------
  const vless = await parsers.parseProxyUrl(
    'vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443' +
    '?encryption=none&security=reality&sni=www.example.com&fp=chrome' +
    '&pbk=xR8hP2cQmZ4vB6nM1sK9wE7tY3uJ5aD0fL8gH2iO4qR&sid=ab12ab12' +
    '&type=tcp&flow=xtls-rprx-vision#NL-10gbit'
  );
  assert.strictEqual(vless.type, 'vless');
  assert.strictEqual(vless.name, 'NL-10gbit');
  assert.strictEqual(vless.server, 'example.com');
  assert.strictEqual(vless.port, 443);
  assert.strictEqual(vless.uuid, 'b831381d-6324-4d53-ad4f-8cda48b30811');
  assert.strictEqual(vless.tls, true);
  assert.strictEqual(vless.flow, 'xtls-rprx-vision');
  assert.strictEqual(vless['reality-opts']['public-key'], 'xR8hP2cQmZ4vB6nM1sK9wE7tY3uJ5aD0fL8gH2iO4qR');
  assert.strictEqual(vless['reality-opts']['short-id'], 'ab12ab12');
  assert.strictEqual(vless.servername, 'www.example.com');
  assert.deepStrictEqual(vless, {
    name: 'NL-10gbit',
    type: 'vless',
    server: 'example.com',
    port: 443,
    uuid: 'b831381d-6324-4d53-ad4f-8cda48b30811',
    udp: true,
    tls: true,
    'client-fingerprint': 'chrome',
    servername: 'www.example.com',
    'reality-opts': {
      'public-key': 'xR8hP2cQmZ4vB6nM1sK9wE7tY3uJ5aD0fL8gH2iO4qR',
      'short-id': 'ab12ab12'
    },
    xudp: true,
    network: 'tcp',
    flow: 'xtls-rprx-vision',
    encryption: 'none'
  });

  const vlessMlkem = await parsers.parseProxyUrl(
    'vless://b831381d-6324-4d53-ad4f-8cda48b30811@example.com:443' +
    '?encryption=none&security=reality&sni=example.com&fp=chrome' +
    '&pbk=xR8hP2cQmZ4vB6nM1sK9wE7tY3uJ5aD0fL8gH2iO4qR&sid=ab12ab12' +
    '&type=tcp&flow=xtls-rprx-vision&mlkem=1#NL-MLKEM'
  );
  assert.strictEqual(vlessMlkem['reality-opts']['support-x25519mlkem768'], true);

  // --- vless: WebSocket & gRPC golden regression ----------------------------
  const vlessWs = await parsers.parseProxyUrl(
    'vless://11111111-2222-3333-4444-555555555555@ws.example.com:443' +
    '?encryption=none&security=tls&sni=ws.example.com&fp=firefox&alpn=http%2F1.1' +
    '&type=ws&path=%2Fws%3Fed%3D2048&host=cdn.example.com#VLESS-WS'
  );
  assert.deepStrictEqual(vlessWs, {
    name: 'VLESS-WS',
    type: 'vless',
    server: 'ws.example.com',
    port: 443,
    uuid: '11111111-2222-3333-4444-555555555555',
    udp: true,
    tls: true,
    'client-fingerprint': 'firefox',
    alpn: ['http/1.1'],
    servername: 'ws.example.com',
    xudp: true,
    network: 'ws',
    'ws-opts': {
      path: '/ws?ed=2048',
      headers: {
        'User-Agent': 'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/135.0.0.0 Safari/537.36',
        Host: 'cdn.example.com'
      }
    },
    encryption: 'none'
  });

  const vlessGrpc = await parsers.parseProxyUrl(
    'vless://11111111-2222-3333-4444-555555555555@grpc.example.com:443' +
    '?security=tls&sni=grpc.example.com&fp=chrome&type=grpc&serviceName=mygrpc#VLESS-gRPC'
  );
  assert.deepStrictEqual(vlessGrpc, {
    name: 'VLESS-gRPC',
    type: 'vless',
    server: 'grpc.example.com',
    port: 443,
    uuid: '11111111-2222-3333-4444-555555555555',
    udp: true,
    tls: true,
    'client-fingerprint': 'chrome',
    servername: 'grpc.example.com',
    xudp: true,
    network: 'grpc',
    'grpc-opts': {
      'grpc-service-name': 'mygrpc'
    }
  });

  // --- vless: XHTTP CDN variants (Beget & Selectel / Host-Front) -------------
  const begetExtra = {
    uplinkHTTPMethod: 'GET',
    sessionIDPlacement: 'path',
    sessionIDKey: 'sid',
    sessionIDTable: 'folkkqrq............',
    sessionIDLength: '16-24',
    xPaddingObfsMode: true,
    xPaddingPlacement: 'query',
    xPaddingMethod: 'tokenish',
    xPaddingKey: 'pad',
    xPaddingHeader: 'X-Pad',
    xPaddingBytes: '100-300',
    scMaxEachPostBytes: '500000-1000000',
    scMinPostsIntervalMs: '50-150',
    uplinkDataPlacement: 'body',
    uplinkChunkSize: 0,
    noGRPCHeader: true,
    headers: { 'X-Custom': 'beget' },
    xmux: {
      maxConcurrency: '16-32',
      maxConnections: 4,
      hKeepAlivePeriod: 0
    }
  };
  const begetXhttp = await parsers.parseProxyUrl(
    'vless://22222222-3333-4444-5555-666666666666@cdn.example.ru:443' +
    '?security=tls&sni=cdn.example.ru&fp=chrome&type=xhttp&mode=packet-up' +
    '&path=%2Fxhttp&host=cdn.example.ru&x_padding_bytes=48-256' +
    `&extra=${encodeURIComponent(JSON.stringify(begetExtra))}#Beget_XHTTP`
  );
  assert.deepStrictEqual(begetXhttp, {
    name: 'Beget_XHTTP',
    type: 'vless',
    server: 'cdn.example.ru',
    port: 443,
    uuid: '22222222-3333-4444-5555-666666666666',
    udp: true,
    tls: true,
    'client-fingerprint': 'chrome',
    servername: 'cdn.example.ru',
    xudp: true,
    network: 'xhttp',
    'xhttp-opts': {
      path: '/xhttp',
      host: 'cdn.example.ru',
      mode: 'packet-up',
      'no-grpc-header': true,
      'x-padding-obfs-mode': true,
      'x-padding-bytes': '100-300',
      'x-padding-key': 'pad',
      'x-padding-header': 'X-Pad',
      'x-padding-placement': 'query',
      'x-padding-method': 'tokenish',
      'uplink-http-method': 'GET',
      'session-placement': 'path',
      'session-key': 'sid',
      'session-table': 'folkkqrq............',
      'session-length': '16-24',
      'uplink-data-placement': 'body',
      'sc-max-each-post-bytes': '500000-1000000',
      'sc-min-posts-interval-ms': '50-150',
      'reuse-settings': {
        'max-connections': '4',
        'max-concurrency': '16-32'
      },
      headers: { 'X-Custom': 'beget' }
    }
  });
  assert.strictEqual('uplink-chunk-size' in begetXhttp['xhttp-opts'], false);
  assert.strictEqual('h-keep-alive-period' in begetXhttp['xhttp-opts']['reuse-settings'], false);

  const selectelExtra = {
    uplinkHTTPMethod: 'DELETE',
    sessionPlacement: 'header',
    sessionKey: 'X-Upload-Token',
    sessionLength: 24,
    seqPlacement: 'query',
    seqKey: 'offset',
    uplinkDataPlacement: 'header',
    uplinkDataKey: 'X-Chunk',
    uplinkChunkSize: 65536,
    scMaxEachPostBytes: 1000000,
    scMinPostsIntervalMs: '0',
    xmux: {
      hMaxReusableSecs: '1800-3000',
      hKeepAlivePeriod: 20
    },
    downloadSettings: {
      address: 'dl.example.ru',
      port: 443,
      security: 'tls',
      tlsSettings: { serverName: 'dl.example.ru', fingerprint: 'chrome', alpn: ['h2'] },
      xhttpSettings: {
        path: '/dl',
        host: 'dl.example.ru',
        xPaddingMethod: 'tokenish',
        headers: { 'X-DL': '1' },
        extra: { xmux: { hKeepAlivePeriod: 15, maxConnections: 2 } }
      }
    }
  };
  const selectelXhttp = await parsers.parseProxyUrl(
    'vless://33333333-4444-5555-6666-777777777777@s3.example.ru:443' +
    '?security=tls&sni=s3.example.ru&fp=chrome&type=xhttp&mode=stream-up' +
    '&path=%2Fupload&host=s3.example.ru&x_padding_bytes=48-256' +
    `&extra=${encodeURIComponent(JSON.stringify(selectelExtra))}#Selectel_CDN`
  );
  assert.deepStrictEqual(selectelXhttp['xhttp-opts'], {
    path: '/upload',
    host: 's3.example.ru',
    mode: 'stream-up',
    'uplink-http-method': 'DELETE',
    'session-placement': 'header',
    'session-key': 'X-Upload-Token',
    'session-length': '24',
    'seq-placement': 'query',
    'seq-key': 'offset',
    'uplink-data-placement': 'header',
    'uplink-data-key': 'X-Chunk',
    'uplink-chunk-size': '65536',
    'sc-max-each-post-bytes': '1000000',
    'sc-min-posts-interval-ms': '0',
    'x-padding-bytes': '48-256',
    'reuse-settings': {
      'h-max-reusable-secs': '1800-3000',
      'h-keep-alive-period': 20
    },
    'download-settings': {
      server: 'dl.example.ru',
      port: 443,
      tls: true,
      servername: 'dl.example.ru',
      'client-fingerprint': 'chrome',
      alpn: ['h2'],
      path: '/dl',
      host: 'dl.example.ru',
      'x-padding-method': 'tokenish',
      headers: { 'X-DL': '1' },
      'reuse-settings': {
        'max-connections': '2',
        'h-keep-alive-period': 15
      }
    }
  });
  assert.strictEqual(typeof selectelXhttp['xhttp-opts']['reuse-settings']['h-keep-alive-period'], 'number');
  assert.strictEqual(selectelXhttp['xhttp-opts']['reuse-settings']['h-keep-alive-period'], 20);
  assert.strictEqual(selectelXhttp['xhttp-opts']['sc-min-posts-interval-ms'], '0');

  const xhttpQueryOnly = await parsers.parseProxyUrl(
    'vless://44444444-5555-6666-7777-888888888888@cdn2.example.ru:443' +
    '?security=tls&type=xhttp&x_padding_bytes=48-256' +
    `&extra=${encodeURIComponent(JSON.stringify({ uplinkChunkSize: '0', scMinPostsIntervalMs: 0 }))}#CDN_Query_Pad`
  );
  assert.strictEqual(xhttpQueryOnly['xhttp-opts']['x-padding-bytes'], '48-256');
  assert.strictEqual('uplink-chunk-size' in xhttpQueryOnly['xhttp-opts'], false);
  assert.strictEqual(xhttpQueryOnly['xhttp-opts']['sc-min-posts-interval-ms'], '0');

  // --- vmess: legacy base64 JSON -------------------------------------------
  const vmessB64 = Buffer.from(JSON.stringify({
    v: '2', ps: 'Test-VMESS', add: 'vmess.example.com', port: '443',
    id: '12345678-9abc-4def-8123-456789abcde0', aid: '0',
    net: 'tcp', type: 'none', tls: 'tls', sni: 's.example.com'
  })).toString('base64');
  const vmess = await parsers.parseProxyUrl(`vmess://${vmessB64}`);
  assert.strictEqual(vmess.type, 'vmess');
  assert.strictEqual(vmess.name, 'Test-VMESS');
  assert.strictEqual(vmess.server, 'vmess.example.com');
  assert.strictEqual(vmess.cipher, 'auto');
  assert.strictEqual(vmess.alterId, 0);
  assert.strictEqual(vmess.tls, true);

  // --- trojan ----------------------------------------------------------------
  const trojan = await parsers.parseProxyUrl(
    'trojan://secretpw@tro.example.com:443?sni=t.example.com&type=ws&path=%2Fws#TR'
  );
  assert.strictEqual(trojan.type, 'trojan');
  assert.strictEqual(trojan.password, 'secretpw');
  assert.strictEqual(trojan.sni, 't.example.com');
  assert.strictEqual(trojan.network, 'ws');
  assert.strictEqual(trojan['ws-opts'].path, '/ws');

  // --- hysteria2 --------------------------------------------------------------
  const hy2 = await parsers.parseProxyUrl(
    'hy2://pw@hy.example.com:8443?sni=hy.example.com&insecure=1&obfs=salamander&obfs-password=ob1#HY'
  );
  assert.strictEqual(hy2.type, 'hysteria2');
  assert.strictEqual(hy2.password, 'pw');
  assert.strictEqual(hy2['skip-cert-verify'], true);
  assert.strictEqual(hy2.obfs, 'salamander');
  assert.strictEqual(hy2['obfs-password'], 'ob1');

  const hy2UserPass = await parsers.parseProxyUrl(
    'hysteria2://alice:pass123@hy.example.com:443?sni=hy.example.com&insecure=1#HY2-User'
  );
  assert.strictEqual(hy2UserPass.type, 'hysteria2');
  assert.strictEqual(hy2UserPass.password, 'alice:pass123');
  assert.strictEqual(hy2UserPass['skip-cert-verify'], true);

  // --- tuic -------------------------------------------------------------------
  const tuic = await parsers.parseProxyUrl(
    'tuic://uuid-here:pass@tu.example.com:443?sni=tu.example.com&congestion_control=bbr&udp_relay_mode=native#TU'
  );
  assert.strictEqual(tuic.type, 'tuic');
  assert.strictEqual(tuic.uuid, 'uuid-here');
  assert.strictEqual(tuic.password, 'pass');
  assert.strictEqual(tuic['congestion-controller'], 'bbr');
  assert.strictEqual(tuic['udp-relay-mode'], 'native');

  // --- ss: base64 userinfo ------------------------------------------------------
  const ssUserinfo = Buffer.from('aes-256-gcm:sspass').toString('base64');
  const ss = await parsers.parseProxyUrl(`ss://${ssUserinfo}@ss.example.com:8388#SS`);
  assert.strictEqual(ss.type, 'ss');
  assert.strictEqual(ss.cipher, 'aes-256-gcm');
  assert.strictEqual(ss.password, 'sspass');
  assert.strictEqual(ss.server, 'ss.example.com');
  assert.strictEqual(ss.port, 8388);

  // --- raw WG .conf with Amnezia params -----------------------------------------
  const wgConf = [
    '[Interface]', 'PrivateKey = iK+xGy8bJmQ0zF3vN7sTqLpW2aD5cH8eR1uY6oB4nM0=',
    'Address = 10.0.0.2/32', 'DNS = 77.88.8.8', 'Jc = 4', 'Jmin = 40', 'Jmax = 70', 'S1 = 5',
    '', '[Peer]',
    'PublicKey = aB9cDeFgHiJkLmNoPqRsTuVwXyZ0123456789+AbCdE=',
    'PresharedKey = kJ8hG7fE6dC5bA4zY3xW2vU1tS0rQ9pO8nM7lK6jI5h=',
    'Endpoint = 1.2.3.4:51820', 'PersistentKeepalive = 25', 'AllowedIPs = 0.0.0.0/0', ''
  ].join('\n');
  const wg = parsers.parseWireGuardConfig(wgConf);
  assert.strictEqual(wg.type, 'wireguard');
  assert.strictEqual(wg.server, '1.2.3.4');
  assert.strictEqual(wg.port, 51820);
  assert.strictEqual(wg.ip, '10.0.0.2');
  assert.deepStrictEqual(wg.dns, ['77.88.8.8']);
  assert.strictEqual(wg['persistent-keepalive'], 25);
  assert.strictEqual(wg['amnezia-wg-option'].jc, 4);
  assert.strictEqual(wg['amnezia-wg-option'].s1, 5);

  // --- AWG 3.1 with I2/I3 even when I1 is omitted -------------------------------
  const awg3I2Only = [
    '[Interface]', 'PrivateKey = iK+xGy8bJmQ0zF3vN7sTqLpW2aD5cH8eR1uY6oB4nM0=',
    'Address = 10.9.9.2/32', 'Jc = 3', 'Jmin = 35', 'Jmax = 80',
    'S1 = 24', 'S2 = 42', 'S3 = 18', 'S4 = 20',
    'H1 = 1', 'H2 = 2', 'H3 = 3', 'H4 = 4',
    'I2 = <b 0x000100002112a442><r 12>',
    'HeaderProtectionKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=',
    'ContentPaddingAddition = 32-128',
    '', '[Peer]',
    'PublicKey = aB9cDeFgHiJkLmNoPqRsTuVwXyZ0123456789+AbCdE=',
    'Endpoint = 1.2.3.4:48538', 'AllowedIPs = 0.0.0.0/0', ''
  ].join('\n');
  const parsedAwg3I2 = parsers.parseWireGuardConfig(awg3I2Only);
  assert.strictEqual(parsedAwg3I2['amnezia-wg-option'].version, 3);
  assert.strictEqual(parsedAwg3I2['amnezia-wg-option'].i2, '<b 0x000100002112a442><r 12>');
  assert.strictEqual(parsedAwg3I2['amnezia-wg-option'].i1, undefined);

  // --- Amnezia JSON container (same doc as vpn:// payload) -----------------------
  const last = {
    hostName: '5.6.7.8', port: 34567,
    client_priv_key: 'a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5a2V5',
    server_pub_key: 'cHVia2V5cHVia2V5cHVia2V5cHVia2V5cHVia2V5',
    client_ip: '10.8.0.2/32', Jc: '4', S1: '116'
  };
  const amneziaDoc = {
    defaultContainer: 'amnezia-awg',
    containers: [{ container: 'amnezia-awg', awg: JSON.stringify({ last_config: JSON.stringify(last) }) }]
  };
  const awg = parsers.parseAmneziaVpnJson(amneziaDoc);
  assert.strictEqual(awg.type, 'wireguard');
  assert.strictEqual(awg.server, '5.6.7.8');
  assert.strictEqual(awg.port, 34567);
  assert.strictEqual(awg['amnezia-wg-option'].s1, 116);

  // --- subscription URL fallback entry -------------------------------------------
  const sub = parsers.parseSubscriptionUrl('https://panel.example.com/sub/abc123');
  assert.strictEqual(sub.type, 'http');
  assert.strictEqual(sub.url, 'https://panel.example.com/sub/abc123');

  // --- garbage is rejected, not thrown --------------------------------------------
  assert.strictEqual(await parsers.parseProxyUrl('not a link at all'), null);
  assert.strictEqual(await parsers.parseProxyUrl(''), null);
  assert.strictEqual(parsers.parseWireGuardConfig('random text\nmore text'), null);
  assert.strictEqual(parsers.parseAmneziaVpnJson({ containers: [] }), null);

  console.log('parsers: all assertions passed');
}

main().catch((e) => { console.error(e); process.exit(1); });
