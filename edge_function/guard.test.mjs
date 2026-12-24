// The edge guard's rules, run in Node against the rendered function (render.mjs builds it as main.tf does).
// Run: node --test terraform/modules/edge_function/guard.test.mjs
// Node is not CloudFront's runtime: infra-shared's self-test runs the deployed function there.
import { test } from 'node:test';
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { edgeRulesPatterns, render, load } from './render.mjs';

const NOW = Math.floor(Date.now() / 1000);
const BLOCK_ALL = { ban: 'block', probe: 'block', ua_quote: 'block', ch_mismatch: 'log' };

// A fake store: get(key) resolves the value, or rejects as CloudFront does for a missing key.
function store(keys = {}, { down = false } = {}) {
  return {
    get: (key) => (down || !(key in keys) ? Promise.reject(new Error('Key not found')) : Promise.resolve(keys[key])),
  };
}

function cfg(m = BLOCK_ALL, extra = {}) {
  return JSON.stringify({ v: 1, m, trust: [], ...extra });
}

function event({ uri = '/', method = 'GET', ip = '203.0.113.50', headers = {} } = {}) {
  const h = { host: { value: 'example.org' } };
  for (const [k, v] of Object.entries(headers)) h[k] = { value: v };
  return { version: '1.0', context: {}, viewer: { ip }, request: { method, uri, querystring: {}, headers: h, cookies: {} } };
}

async function run({ keys = {}, down = false, options = {}, ev = {}, rawEvent = null } = {}) {
  const lines = [];
  const handler = load(render(options).code, { kvs: store(keys, { down }), console: { log: (s) => lines.push(JSON.parse(s)) } });
  const input = rawEvent || event(ev), before = JSON.stringify(input.request.headers);
  const result = await handler(input);
  if (result && result.uri !== undefined) assertHeadersAllowed(JSON.parse(before), result.headers);
  return { result, lines };
}

// Headers a viewer-request function may not add (RESERVED), nor add, change or delete (READ_ONLY). CloudFront
// answers 502 to the request; Node and CloudFront's own TestFunction accept it (prod, 2026-12-23: the labels'
// first name was x-edge-signals). AWS: "Restrictions on edge functions", HTTP headers. run() checks every result.
const RESERVED = /^(connection|expect|keep-alive|proxy-(authenticate|authorization|connection)|trailer|upgrade|x-accel-(buffering|charset|limit-rate|redirect)|x-amz-cf-.*|x-amzn-(auth|cf-billing|cf-id|cf-xff|errortype|fle-profile|header-count|header-order|lambda-integration-tag|requestid)|x-cache|x-edge-.*|x-forwarded-proto|x-real-ip|cloudfront-viewer-cert-pem|client-cert(-chain)?)$/;
const READ_ONLY = ['cdn-loop', 'content-length', 'host', 'transfer-encoding', 'via'];
function assertHeadersAllowed(before, after) {
  for (const name of Object.keys(after)) assert.ok(before[name] || !RESERVED.test(name), `CloudFront reserves the header ${name}`);
  for (const name of READ_ONLY) assert.deepEqual(after[name], before[name], `CloudFront lets no function change ${name}`);
}

const refused = (result, code = 403) => Boolean(result) && result.statusCode === code && result.headers['cache-control'].value === 'no-store';

test('T1: probe paths are refused after two decodes, lowercasing and normalising', async () => {
  for (const uri of ['/wp-admin/install.php', '/.env', '/a/%252e%252e/.git/config', '/INDEX.PHP', '//x/./.git/HEAD', '/cgi-bin/luci']) {
    const { result, lines } = await run({ keys: { cfg: cfg() }, ev: { uri } });
    assert.ok(refused(result), uri);
    assert.deepEqual([lines[0].g, lines[0].r], ['block', 'probe'], uri);
  }
});

test('T1: ordinary paths pass', async () => {
  for (const uri of ['/about', '/blog/php-tips', '/_next/static/app.js', '/environment', '/en/wordpress-alternatives']) {
    const { result, lines } = await run({ keys: { cfg: cfg() }, ev: { uri } });
    assert.equal(result.uri, uri);
    assert.equal(lines.length, 0, uri);
  }
});

test('T2, T19: a ban refuses until it ends', async () => {
  const ip = '203.0.113.9';
  let { result, lines } = await run({ keys: { cfg: cfg(), [`ban:${ip}`]: String(NOW + 3600) }, ev: { ip, uri: '/about' } });
  assert.ok(refused(result));
  assert.equal(lines[0].r, 'ban');
  ({ result } = await run({ keys: { cfg: cfg(), [`ban:${ip}`]: String(NOW - 1) }, ev: { ip, uri: '/about' } }));
  assert.equal(result.uri, '/about');
});

test('T3: a user agent that starts with a quotation mark is refused', async () => {
  const { result, lines } = await run({ keys: { cfg: cfg() }, ev: { headers: { 'user-agent': '"Mozilla/5.0 (Windows NT 10.0)' } } });
  assert.ok(refused(result));
  assert.equal(lines[0].r, 'ua_quote');
});

test('T4: a trusted address passes every check, private sites included', async () => {
  for (const [ip, entry] of [['198.51.100.7', '198.51.100.7/32'], ['2001:db8::7', '2001:db8::7/128']]) {
    const keys = { cfg: cfg(BLOCK_ALL, { trust: ['192.0.2.1/32', entry] }), 'allow:previews': '[]', [`ban:${ip}`]: String(NOW + 60) };
    const { result } = await run({ keys, options: { guard: 'private', privateAllowlist: 'previews' }, ev: { ip, uri: '/.env' } });
    assert.equal(result.uri, '/.env', ip);
  }
});

// Ranges cost every public site code that only private sites need. infra-shared refuses a range on the trusted
// list at plan time; if one got there, it would trust nobody rather than too many.
test('T4: the trusted list takes single addresses, and a range on it trusts nobody', async () => {
  for (const [ip, entry] of [['198.51.100.7', '198.51.100.0/24'], ['198.51.100.7', '198.51.100.70/32'], ['98.51.100.7', '198.51.100.7/32']]) {
    assert.ok(refused((await run({ keys: { cfg: cfg(BLOCK_ALL, { trust: [entry] }) }, ev: { ip, uri: '/.env' } })).result), `${ip} ${entry}`);
  }
});

test('T5, T13: a private site lets in only its list, and refuses when the list cannot be read', async () => {
  const options = { guard: 'private', privateAllowlist: 'previews' };
  const keys = { cfg: cfg(), 'allow:previews': '["192.0.2.0/24"]' };
  assert.equal((await run({ keys, options, ev: { ip: '192.0.2.5' } })).result.uri, '/');
  const outsider = await run({ keys, options, ev: { ip: '203.0.113.1' } });
  assert.ok(refused(outsider.result));
  assert.equal(outsider.lines[0].r, 'private');
  for (const ip of ['192.0.2.5', '203.0.113.1']) {
    assert.ok(refused((await run({ keys: { cfg: cfg() }, options, ev: { ip } })).result), ip);
    assert.ok(refused((await run({ keys, down: true, options, ev: { ip } })).result), `${ip}, store down`);
  }
});

test('T6, T16, T24: mismatched Chrome headers, AI agents and scripts are labelled, never refused', async () => {
  const keys = { cfg: cfg({ ...BLOCK_ALL, ch_mismatch: 'block' }), names: '{"ai":["claude-user","gptbot"],"script":["curl","python-requests"]}' };
  let { result } = await run({ keys, ev: { method: 'POST', headers: { 'user-agent': 'Mozilla/5.0 Chrome/140.0.0.0 Safari/537.36', 'sec-ch-ua': '"Chromium";v="139", "Not;A=Brand";v="24"' } } });
  assert.equal(result.headers['x-guard-signals'].value, 'ch_mismatch');
  ({ result } = await run({ keys, ev: { method: 'POST', headers: { 'user-agent': 'Mozilla/5.0 (compatible; Claude-User/1.0; +Claude-User@anthropic.com)' } } }));
  assert.equal(result.headers['x-guard-signals'].value, 'ai:claude-user');
  ({ result } = await run({ keys, ev: { method: 'POST', headers: { 'user-agent': 'python-requests/2.31' } } }));
  assert.equal(result.headers['x-guard-signals'].value, 'script:python-requests');
  ({ result } = await run({ keys, ev: { method: 'GET', headers: { 'user-agent': 'curl/8.4' } } }));
  assert.equal(result.headers['x-guard-signals'], undefined, 'names are read on form posts only');
  ({ result } = await run({ keys, ev: { method: 'POST', headers: { 'user-agent': 'Mozilla/5.0 Chrome/140.0.0.0' } } }));
  assert.equal(result.headers['x-guard-signals'], undefined, 'no sec-ch-ua, no label');
  ({ result } = await run({ keys, ev: { method: 'POST' } }));
  assert.equal(result.headers['x-guard-signals'], undefined, 'no user agent, no label');
});

test('T7, T23: the site logic runs as before, and its redirect comes back unchanged', async () => {
  const rewrite = 'function siteHandler(event) {\n  var request = event.request;\n  request.uri = request.uri + "index.html";\n  return request;\n}\n';
  let { result } = await run({ keys: { cfg: cfg() }, options: { handlerCode: rewrite }, ev: { uri: '/docs/' } });
  assert.equal(result.uri, '/docs/index.html');
  const redirect = "function siteHandler(event) {\n  return { statusCode: 301, statusDescription: 'Moved Permanently', headers: { location: { value: 'https://example.org/' } } };\n}\n";
  ({ result } = await run({ keys: { cfg: cfg() }, options: { handlerCode: redirect } }));
  assert.deepEqual(result, { statusCode: 301, statusDescription: 'Moved Permanently', headers: { location: { value: 'https://example.org/' } } });
});

test('T7: with the guard off and nothing else, the code is the site logic exactly', () => {
  const site = "function handler(event) {\n    // routing\n    return event.request;\n}\n";
  const rendered = render({ guard: 'off', storeArn: null, handlerCode: site });
  assert.equal(rendered.code, site);
  assert.ok(rendered.passthrough);
});

test('T8: a refusal writes one line with the reason, address, host, path, user agent and version', async () => {
  const { lines } = await run({ keys: { cfg: cfg() }, ev: { uri: '/.env', ip: '203.0.113.77', headers: { 'user-agent': 'scanner' } } });
  assert.equal(lines.length, 1);
  // In this order: the waf-probe-ban job (python-lambdas, GUARD_QUERY) finds the address by the line's first three fields.
  assert.deepEqual(Object.keys(lines[0]), ['g', 'r', 'ip', 'h', 'u', 'ua', 'v']);
  assert.deepEqual([lines[0].ip, lines[0].h, lines[0].u, lines[0].ua, lines[0].v], ['203.0.113.77', 'example.org', '/.env', 'scanner', render().version]);
});

test('T9: log records and labels, off does nothing', async () => {
  let { result, lines } = await run({ keys: { cfg: cfg({ ...BLOCK_ALL, probe: 'log' }) }, ev: { uri: '/.env' } });
  assert.equal(result.headers['x-guard-signals'].value, 'probe');
  assert.deepEqual([lines[0].g, lines[0].r], ['would', 'probe']);
  ({ result, lines } = await run({ keys: { cfg: cfg({ ...BLOCK_ALL, probe: 'off' }) }, ev: { uri: '/.env' } }));
  assert.equal(result.headers['x-guard-signals'], undefined);
  assert.equal(lines.length, 0);
});

// The list itself is infra-shared's (edge_guard_config.tf); these names stand for each form an entry takes.
const SCAN = ['/.', '~/', '.sql/', '.zip/', '/env.js/', 'config.js/', 'credentials.json/', '/_profiler', '/cvs/root/'];
const scanCfg = (mode = 'block', scan = SCAN) => ({ cfg: cfg({ ...BLOCK_ALL, scan: mode }, { scan_names: scan.join(' ') }) });

test('T26 scan: a name on the list is refused wherever the path holds it, after decoding and lowercasing', async () => {
  const uris = ['/.npmrc', '/es/.docker/config.json', '/backup.sql', '/BACKUP.ZIP', '/old/site.zip/', '/%2essh/id_rsa', '/%252essh/key',
    '/index.html~', '/env.js', '/api/env.js', '/runtime-config.js', '/gcp-credentials.json', '/_profiler/latest', '/cvs/root', '/../../etc/hosts',
    '/.well-known/.npmrc', '/a.zip/b'];
  for (const uri of uris) {
    const { result, lines } = await run({ keys: scanCfg(), ev: { uri } });
    assert.ok(refused(result), uri);
    assert.deepEqual([lines.length, lines[0].g, lines[0].r], [1, 'block', 'scan'], uri);
  }
});

test('T26 scan: what the sites serve passes: installers, .well-known, page scripts, words that only look like a name', async () => {
  const uris = ['/', '/install/windows.ps1', '/install/macos.sh', '/release.json', '/.well-known/security.txt', '/.well-known/web-analytics-installation.json',
    '/es/.well-known/x', '/_next/static/chunks/03ecf6fenv.js', '/_next/static/chunks/2329.172230001041c4ec.js', '/configuracion', '/envios', '/cvs',
    '/descargas/autoevaluacion.xlsx', '/sitemap.xml', '/actuators', '/sql/', '/zip', '/a/./b', '/a/b/../c', '/precios.html', '/site.webmanifest'];
  for (const uri of uris) {
    const { result, lines } = await run({ keys: scanCfg(), ev: { uri } });
    assert.equal(result.uri, uri);
    assert.deepEqual(lines, [], uri);
  }
});

test('T26 scan: log records it, and no switch, no list or an empty list refuses nothing', async () => {
  let { result, lines } = await run({ keys: scanCfg('log'), ev: { uri: '/backup.sql' } });
  assert.equal(result.headers['x-guard-signals'].value, 'scan');
  assert.deepEqual([lines[0].g, lines[0].r], ['would', 'scan']);
  // The guard's release and the store's list land at different times: either alone does nothing.
  for (const keys of [{ cfg: cfg(BLOCK_ALL, { scan_names: SCAN.join(' ') }) }, { cfg: cfg({ ...BLOCK_ALL, scan: 'block' }) }, scanCfg('block', [])]) {
    ({ result, lines } = await run({ keys, ev: { uri: '/backup.sql' } }));
    assert.equal(result.uri, '/backup.sql');
    assert.deepEqual(lines, []);
  }
  // A path both rules know is the probe rule's, which the ban job counts; a trusted address passes.
  ({ lines } = await run({ keys: scanCfg(), ev: { uri: '/.env' } }));
  assert.equal(lines[0].r, 'probe');
  ({ result } = await run({ keys: { cfg: cfg({ ...BLOCK_ALL, scan: 'block' }, { scan_names: SCAN.join(' '), trust: ['203.0.113.50/32'] }) }, ev: { uri: '/backup.sql' } }));
  assert.equal(result.uri, '/backup.sql');
});

const netKeys = (mode, nets, extra = {}) => ({ cfg: cfg({ ...BLOCK_ALL, net: mode }), ...nets, ...extra });

test('net: an address in a listed network is refused, its neighbours and every IPv6 address pass', async () => {
  const nets = { 'net:198.18': '[0,16,255]', 'net:1.10': '[1]' };
  for (const ip of ['198.18.0.1', '198.18.16.255', '198.18.255.9', '1.10.1.200']) {
    const { result, lines } = await run({ keys: netKeys('block', nets), ev: { ip, uri: '/about' } });
    assert.ok(refused(result), ip);
    assert.deepEqual([lines.length, lines[0].g, lines[0].r], [1, 'block', 'net'], ip);
  }
  for (const ip of ['198.18.1.1', '198.18.160.1', '198.18.6.1', '198.19.0.1', '11.0.1.1', '1.101.1.1', '110.1.1.1', '1.10.10.1', '2001:db8::1', '::1', '1::10']) {
    const { result, lines } = await run({ keys: netKeys('block', nets), ev: { ip, uri: '/about' } });
    assert.equal(result.uri, '/about', ip);
    assert.deepEqual(lines, [], ip);
  }
});

test('net: log records it, no switch does nothing, a trusted address passes, a private site still refuses outsiders', async () => {
  const nets = { 'net:198.18': '[0]' }, ev = { ip: '198.18.0.1', uri: '/about' };
  let { result, lines } = await run({ keys: netKeys('log', nets), ev });
  assert.equal(result.headers['x-guard-signals'].value, 'net');
  assert.deepEqual([lines[0].g, lines[0].r], ['would', 'net']);
  ({ result, lines } = await run({ keys: { cfg: cfg(), ...nets }, ev }));
  assert.equal(result.uri, '/about');
  assert.deepEqual(lines, []);
  ({ result } = await run({ keys: { cfg: cfg({ ...BLOCK_ALL, net: 'block' }, { trust: ['198.18.0.1/32'] }), ...nets }, ev }));
  assert.equal(result.uri, '/about');
  const options = { guard: 'private', privateAllowlist: 'previews' };
  ({ lines } = await run({ keys: netKeys('block', nets, { 'allow:previews': '["198.18.0.0/24"]' }), options, ev }));
  assert.equal(lines[0].r, 'net', 'a listed network on a private list is still refused');
  ({ lines } = await run({ keys: netKeys('block', nets, { 'allow:previews': '[]' }), options, ev }));
  assert.equal(lines[0].r, 'private');
});

test('trap: only the hidden link itself, however it is written, and nothing when no trap is set', async () => {
  const trapCfg = (mode, extra = { trap: '/all-pages.html' }) => ({ cfg: cfg({ ...BLOCK_ALL, trap: mode }, extra) });
  for (const uri of ['/all-pages.html', '//ALL-pages.html', '/a/../all%2Dpages.html']) {
    const { result, lines } = await run({ keys: trapCfg('block'), ev: { uri } });
    assert.ok(refused(result), uri);
    assert.deepEqual([lines.length, lines[0].g, lines[0].r], [1, 'block', 'trap'], uri);
  }
  for (const uri of ['/', '/robots.txt', '/es/all-pages.html', '/all-pages', '/all-pages.html2', '/all-pages.html/', '/all-pages.html/x', '/undefined']) {
    const { result, lines } = await run({ keys: trapCfg('block'), ev: { uri } });
    assert.equal(result.uri, uri);
    assert.deepEqual(lines, [], uri);
  }
  const { result, lines } = await run({ keys: trapCfg('log'), ev: { uri: '/all-pages.html' } });
  assert.equal(result.headers['x-guard-signals'].value, 'trap');
  assert.deepEqual([lines[0].g, lines[0].r], ['would', 'trap']);
  for (const uri of ['/', '/undefined', '/all-pages.html']) assert.equal((await run({ keys: trapCfg('block', {}), ev: { uri } })).result.uri, uri);
});

// A guard and the store's lists are released at different times. A version from before scan_names must find no
// list rather than read the text letter by letter, where "/" is in every path (hence the new name).
test('scan: the list under its old name is not read, and neither form refuses an ordinary page', async () => {
  for (const extra of [{ scan: SCAN }, { scan_names: '' }, {}]) {
    for (const uri of ['/', '/about', '/backup.sql']) {
      const { result, lines } = await run({ keys: { cfg: cfg({ ...BLOCK_ALL, scan: 'block' }, extra) }, ev: { uri } });
      assert.equal(result.uri, uri);
      assert.deepEqual(lines, []);
    }
  }
});

test('T12, T21: an unreadable store keeps a public site open but probes are still refused', async () => {
  assert.equal((await run({ down: true, ev: { uri: '/about' } })).result.uri, '/about');
  const probe = await run({ down: true, ev: { uri: '/.env' } });
  assert.ok(refused(probe.result));
  assert.equal(probe.lines[0].r, 'probe');
  assert.equal((await run({ down: true, ev: { uri: '/about', headers: { 'user-agent': '"quoted' } } })).result.uri, '/about');
  const broken = event({ uri: '/about' });
  delete broken.viewer;
  const thrown = await run({ keys: { cfg: cfg() }, rawEvent: broken });
  assert.equal(thrown.result.uri, '/about');
  assert.equal(thrown.lines[0].g, 'err');
  const privateBroken = event({ uri: '/about' });
  delete privateBroken.viewer;
  assert.ok(refused((await run({ keys: { cfg: cfg() }, options: { guard: 'private', privateAllowlist: 'previews' }, rawEvent: privateBroken })).result));
});

test('T25: only_paths answers 404 for every other path, trusted addresses included', async () => {
  const options = { onlyPaths: ['/api/events'] };
  const keys = { cfg: cfg(BLOCK_ALL, { trust: ['198.51.100.9/32'] }) };
  assert.equal((await run({ keys, options, ev: { uri: '/api/events' } })).result.uri, '/api/events');
  assert.equal((await run({ keys, options, ev: { uri: '/api/events', method: 'OPTIONS' } })).result.uri, '/api/events');
  for (const ip of ['203.0.113.5', '198.51.100.9']) {
    for (const [method, uri] of [['POST', '/api/ba/sign-in'], ['GET', '/'], ['GET', '/api/events/x']]) {
      assert.ok(refused((await run({ keys, options, ev: { ip, method, uri } })).result, 404), `${ip} ${uri}`);
    }
  }
  assert.ok(refused((await run({ keys, options: { ...options, guard: 'off' }, ev: { uri: '/api/ba/sign-in' } })).result, 404), 'guard off');
});

test('T14: a visitor cannot send its own x-guard-signals', async () => {
  const { result } = await run({ keys: { cfg: cfg() }, ev: { headers: { 'x-guard-signals': 'trusted' } } });
  assert.equal(result.headers['x-guard-signals'], undefined);
});

test('the header check refuses a name CloudFront reserves', () => {
  assert.throws(() => assertHeadersAllowed({}, { 'x-edge-signals': { value: 'probe' } }), /reserves the header x-edge-signals/);
  assert.throws(() => assertHeadersAllowed({ host: { value: 'a' } }, { host: { value: 'b' } }), /change host/);
});

test('T18: broken percent-encoding is no error, and the rules still run', async () => {
  assert.equal((await run({ keys: { cfg: cfg() }, ev: { uri: '/%E0%A4%A' } })).result.uri, '/%E0%A4%A');
  assert.ok(refused((await run({ keys: { cfg: cfg() }, ev: { uri: '/%E0%A4%A/.env' } })).result));
});

test('T22: IPv6 bans by the exact address; allow lists take exact IPv6 addresses', async () => {
  const ip = '2001:db8::1';
  assert.equal((await run({ keys: { cfg: cfg(), [`ban:${ip}`]: String(NOW + 60) }, ev: { ip } })).lines[0].r, 'ban');
  const keys = { cfg: cfg(), 'allow:previews': '["2001:db8::1/128","192.0.2.0/24"]' };
  const options = { guard: 'private', privateAllowlist: 'previews' };
  assert.equal((await run({ keys, options, ev: { ip } })).result.uri, '/');
  assert.ok(refused((await run({ keys, options, ev: { ip: '2001:db8::2' } })).result));
});

test('IPv4 ranges: /13 and /32 match by prefix', async () => {
  const options = { guard: 'private', privateAllowlist: 'previews' };
  const keys = { cfg: cfg(), 'allow:previews': '["191.104.0.0/13","190.65.53.12/32"]' };
  for (const ip of ['191.104.0.1', '191.111.255.255', '190.65.53.12']) assert.equal((await run({ keys, options, ev: { ip } })).result.uri, '/', ip);
  for (const ip of ['191.112.0.0', '191.103.255.255', '190.65.53.13']) assert.ok(refused((await run({ keys, options, ev: { ip } })).result), ip);
});

test('IPv4 ranges: every prefix length lets in its first and last address and not the ones beside them', async () => {
  const text = (n) => [24, 16, 8, 0].map((b) => Math.floor(n / 2 ** b) % 256).join('.');
  const options = { guard: 'private', privateAllowlist: 'previews' };
  for (let bits = 1; bits <= 32; bits++) {
    const size = 2 ** (32 - bits), first = Math.floor((((172 * 256 + 20) * 256 + 77) * 256 + 133) / size) * size, last = first + size - 1;
    const keys = { cfg: cfg(), 'allow:previews': JSON.stringify([`${text(first)}/${bits}`]) };
    for (const n of [first, last]) assert.equal((await run({ keys, options, ev: { ip: text(n) } })).result.uri, '/', `${text(n)} /${bits}`);
    for (const n of [first - 1, last + 1]) if (n >= 0 && n < 2 ** 32) assert.ok(refused((await run({ keys, options, ev: { ip: text(n) } })).result), `${text(n)} /${bits}`);
  }
});

test('origin_verify: the header is set from the store after the guard, and left off when the read fails', async () => {
  const options = { originVerify: { key: 'x-origin-verify', header_names: ['x-origin-verify'] } };
  let { result } = await run({ keys: { cfg: cfg(), 'x-origin-verify': 'secret-value' }, options });
  assert.equal(result.headers['x-origin-verify'].value, 'secret-value');
  ({ result } = await run({ keys: { cfg: cfg() }, options }));
  assert.equal(result.headers['x-origin-verify'], undefined);
});

test('T11 budget: the guard part fits its 4,500 bytes with every site setting in use, 3,800 on a public site', () => {
  const origin = { key: 'x-origin-verify', header_names: ['x-origin-verify', 'x-origin-verify-fn'] };
  assert.ok(render({ originVerify: origin }).guardPartBytes <= 3800);
  assert.ok(render({ onlyPaths: ['/api/events'], originVerify: origin }).guardPartBytes <= 3800);
  assert.ok(render({ guard: 'private', privateAllowlist: 'avance-salud-preview', onlyPaths: ['/api/events'], originVerify: origin }).guardPartBytes <= 4500);
  assert.ok(readFileSync(new URL('main.tf', import.meta.url), 'utf8').includes('local.guard_part_bytes <= 4500'));
});

test('a function holds only the code of the settings it uses, and no tag', () => {
  const holds = (options, name) => render(options).code.includes(name);
  const every = { guard: 'private', privateAllowlist: 'site', onlyPaths: ['/api/events'], originVerify: { key: 'k', header_names: ['x-origin-verify'] } };
  for (const name of ['EG_ALLOW', 'egIn', 'egNet', "'private'", 'EG_ONLY', 'EG_ORIGIN']) {
    assert.ok(holds(every, name), name);
    assert.ok(!holds({}, name), name);
  }
  assert.ok(!/\/\/ @/.test(render(every).code) && !/\/\/ @/.test(render().code));
  for (const file of ['guard.js', 'wrapper.js']) {
    for (const [, tag] of readFileSync(new URL(file, import.meta.url), 'utf8').matchAll(/ \/\/ @([a-z]+)$/gm)) assert.ok(['private', 'only', 'origin', 'off'].includes(tag), tag);
  }
});

// render.mjs builds the text by hand as main.tf does. These are main.tf's own expressions, run here.
test('render.mjs keeps and strips the same lines as main.tf', () => {
  const tf = readFileSync(new URL('main.tf', import.meta.url), 'utf8');
  const engine = /^ {2}engine_text += (.*)$/m.exec(tf)[1];
  const [, keepPattern, tagPattern] = /^replace\(replace\("\$\{local\.guard_source\}\\n\$\{local\.wrapper_source\}", "\/(.*?)\/", ""\), "\/(.*?)\/", ""\)$/.exec(engine);
  const source = ['guard.js', 'wrapper.js'].map((f) => readFileSync(new URL(f, import.meta.url), 'utf8')).join('\n');
  const toJs = (pattern) => new RegExp(JSON.parse(`"${pattern}"`).replace('(?m)', ''), 'gm');
  const compact = (t) => t.replace(/^[ \t]+/gm, '').replace(/^\/\/[^\n]*\n/gm, '').replace(/\n\n+/g, '\n');
  for (const [options, unused] of [[{}, 'none|private|only|origin|off'], [{ guard: 'private', privateAllowlist: 'a' }, 'none|only|origin|off'], [{ guard: 'off', onlyPaths: ['/a'] }, 'none|private|origin']]) {
    const text = compact(source.replace(toJs(keepPattern.replace('${local.unused_tags}', unused)), '').replace(toJs(tagPattern), ''));
    assert.ok(render(options).code.includes(text), JSON.stringify(options));
  }
});

// cloudfront-js-2.0 refuses what Node accepts: "await in arguments not supported" (the first prod self-test,
// 2026-12-23) and async closures. One line at a time: an await must not sit inside a call's open parenthesis.
const NOT_A_CALL = new Set(['if', 'while', 'for', 'switch', 'catch', 'function', 'return', 'typeof', 'in', 'of']);
function awaitInArguments(code) {
  const found = [];
  code.split('\n').forEach((line, i) => {
    const text = line.replace(/'(?:[^'\\]|\\.)*'|"(?:[^"\\]|\\.)*"/g, '""');
    for (const m of text.matchAll(/\bawait\b/g)) {
      const open = [];
      const before = text.slice(0, m.index);
      for (let j = 0; j < before.length; j++) {
        if (before[j] === '(') {
          const word = /([\w$]+)\s*$/.exec(before.slice(0, j));
          const prev = before.slice(0, j).trimEnd().slice(-1);
          open.push(word ? !NOT_A_CALL.has(word[1]) : prev === ')' || prev === ']');
        } else if (before[j] === ')') open.pop();
      }
      if (open.includes(true)) found.push(`${i + 1}: ${line.trim()}`);
    }
  });
  return found;
}
const asyncNotTopLevel = (source) => source.split('\n').filter((l) => /\basync\b/.test(l.replace(/\/\/.*$/, '')) && !/^async function [\w$]+\(/.test(l));

test('cloudfront-js-2.0 syntax: no await inside a call\'s arguments, and async only on top-level functions', () => {
  assert.deepEqual(awaitInArguments('return JSON.parse(await kvs.get(k));\nif (post) egNames(x, await rn);\nf(a, (await b));'), [
    '1: return JSON.parse(await kvs.get(k));',
    '2: if (post) egNames(x, await rn);',
    '3: f(a, (await b));',
  ]);
  assert.deepEqual(awaitInArguments("var v = await kvs.get(k);\nif (await x) y();\nvar s = 'f(await';"), []);
  assert.deepEqual(asyncNotTopLevel('async function a(e) {\n  var f = async (x) => x;\n  async function b() {}\n}'), ['  var f = async (x) => x;', '  async function b() {}']);
  for (const options of [{}, { guard: 'private', privateAllowlist: 'site' }, { originVerify: { key: 'k', header_names: ['x-origin-verify'] } }]) {
    assert.deepEqual(awaitInArguments(render(options).code), []);
  }
  for (const file of ['guard.js', 'wrapper.js']) {
    assert.deepEqual(asyncNotTopLevel(readFileSync(new URL(file, import.meta.url), 'utf8')), [], file);
  }
});

test("CloudFront's per-request regex cap: no regex split, and no regex replace with a callback (once per match)", () => {
  const code = render({ originVerify: { key: 'k', header_names: ['x-origin-verify'] } }).code;
  assert.deepEqual(code.split('\n').filter((l) => /\.split\(\s*(\/|new RegExp)/.test(l) || /\.replace\([^;]*,\s*function\b/.test(l)), []);
  assert.ok(/\.replace\([^;]*,\s*function\b/.test("u = u.replace(/%([0-9a-fA-F]{2})/g, function (m, h) {"));
  assert.ok(/\.split\(\s*(\/|new RegExp)/.test('var t = x.ua.toLowerCase().split(/[\\s;()\\/]+/);'));
});

// The regex-free decoding and tokenizing (CloudFront's per-request regex limit, 2026-12-23) against the
// regex versions they replaced, on random input. Not compared: whitespace other than space and tab in a user
// agent (the old split also broke on, for example, a no-break space).
const engine = new Function('kvs', `${readFileSync(new URL('guard.js', import.meta.url), 'utf8')}\nreturn { egPath };`)(null);
function regexPath(u) {
  for (let k = 0; k < 2; k++) u = u.replace(/%([0-9a-fA-F]{2})/g, (m, h) => String.fromCharCode(parseInt(h, 16)));
  u = u.toLowerCase().replace(/\/\/+/g, '/').replace(/\/\.(?=\/|$)/g, '');
  while (u != (u = u.replace(/\/(?!\.\.\/)[^\/]+\/\.\.(?=\/|$)/, '')));
  return u;
}
function regexNames(x, n) {
  const t = x.ua.toLowerCase().split(/[\s;()\/]+/);
  for (const k in n) for (let i = 0; i < t.length; i++) if (n[k].indexOf(t[i]) >= 0 && x.l.indexOf(k + ':' + t[i]) < 0) x.l.push(k + ':' + t[i]);
}
function randomText(alphabet, max, seed) {
  let s = seed, out = '';
  const next = () => (s = (s * 1103515245 + 12345) % 2147483648);
  for (let n = next() % (max + 1); n > 0; n--) out += alphabet[next() % alphabet.length];
  return out;
}

test('egPath without a regex per escape decodes exactly as the regex did', () => {
  const alphabet = ['%', '%', '%', '2', '5', '4', '1', '0', 'a', 'F', 'f', 'g', 'G', '/', '/', '.', '.', 'x', ' ', '\t', '+', '-', 'é'];
  for (let seed = 1; seed <= 20000; seed++) {
    const u = randomText(alphabet, 18, seed);
    assert.equal(engine.egPath(u), regexPath(u), JSON.stringify(u));
  }
  assert.equal(engine.egPath('/a%41b'.repeat(200)), '/aab'.repeat(200));
});

// The native decode gives a non-ASCII letter as itself, the regex one character per byte. No probe pattern
// reads either, so runs of them compare as one mark, and the patterns must judge both paths alike.
test('egPath decodes valid UTF-8 natively: ASCII and the probe verdict are as the regex gave them', () => {
  const fold = (t) => t.replace(/[^\x00-\x7f]+/g, '¤');
  const probe = new RegExp(`(?:${edgeRulesPatterns().join(')|(?:')})`);
  const parts = ['/', '/', '.', '..', 'a', '%2F', '%2e', '%2E', '%41', '%20', '%25', '%252e', '%252F', '%C3%A9', '%D8%A7%D9%84', '%E4%B8%AD', '%F0%9F%98%80', '%25C3%25A9', '%', '%zz', '%C3', '%FF', '.env', 'env', '.git', 'wp-admin', '%70hp', '.php', 'é'];
  let probes = 0, native = 0;
  for (let seed = 1; seed <= 40000; seed++) {
    const u = '/' + randomText(parts, 9, seed);
    const now = engine.egPath(u), before = regexPath(u);
    assert.equal(fold(now), fold(before), JSON.stringify(u));
    assert.equal(probe.test(now), probe.test(before), JSON.stringify(u));
    if (probe.test(now)) probes++;
    if (now !== before) native++;
  }
  assert.ok(probes > 1000 && native > 1000, `probes ${probes}, native ${native}`);
});

test('the one probe expression matches what the patterns match one by one', () => {
  const rendered = new Function(`return ${/EG_PROBE = (\/.*\/)[,;]/.exec(render().code)[1]};`)();
  const patterns = edgeRulesPatterns().map((p) => new RegExp(p));
  const names = ['.env', '.git', '.svn', '.hg', '.aws/credentials', 'proc/self/environ', 'proc/12/environ', 'proc//environ', 'etc/passwd', 'etc/shadow', 'package.json', 'package-lock.json', 'pnpm-lock.yaml', 'yarn.lock',
    'next.config.js', 'next.config.mjs', 'next.config.css', 'serverless.yml', 'serverless.yaml', 'terraform.tfstate', 'terraform.tfstate.backup', '.tfvars', 'x.tfvars', 'x.tfvars.json', 'vendor/phpunit/phpunit/src/util/php/eval-stdin.php',
    'vendor/phpunit/phpunit/util/php/eval-stdin.php', 'wp-config.php', '.htaccess', '.htpasswd', 'composer.json', 'composer.lock', 'auth.json', 'appsettings.json', 'appsettings.dev.json', 'appsettings.a/b.json', 'index.php', 'index.php7',
    'index.php77', '.php', 'wp-admin', 'wp-content', 'wp-includes', 'wp-json', 'wp-other', 'wordpress', 'wp', 'cgi-bin', 'xmlrpc', 'about', 'app.js'];
  const before = ['', '/', '//', 'a', '/a', '/a/', 'a/', '/a/b/', '.', '/.', '/-', '/wp/', '/x.php/'], after = ['', '/', '/a', '//', 'a', '.', '.a', '.json', '/x.php', '-', '7', ' ', '\n'];
  let paths = 0, matches = 0;
  for (const name of names) for (const x of before) for (const y of after) {
    const path = x + name + y, expected = patterns.some((p) => p.test(path));
    assert.equal(rendered.test(path), expected, JSON.stringify(path));
    paths++;
    if (expected) matches++;
  }
  assert.ok(matches > 1500 && paths - matches > 1500, `${matches} of ${paths} match`);
});

test("egPath does no work per escape on valid UTF-8 (CloudFront's cap on a request's work), and falls back on the rest", () => {
  const source = readFileSync(new URL('guard.js', import.meta.url), 'utf8');
  let calls = 0;
  const counted = Object.assign((v) => String(v), { fromCharCode: (c) => (calls++, String.fromCharCode(c)) });
  const { egPath } = new Function('kvs', 'String', `${source}\nreturn { egPath };`)(null, counted);
  assert.equal(egPath(`/ar/${'%D8%A7'.repeat(200)}`), `/ar/${'ا'.repeat(200)}`);
  assert.equal(egPath('/_next/%5Bslug%5D'.repeat(40)), '/_next/[slug]'.repeat(40));
  assert.equal(calls, 0);
  // A link cut inside a letter, and a stray %: the loop, and a probe beside them is still seen.
  assert.equal(egPath('/%2eenv/%D8'), '/.env/\u00d8'.toLowerCase());
  assert.equal(egPath('/%2eenv/100%'), '/.env/100%');
  assert.ok(calls > 0);
});

test('labels without a regex split name what the split did', async () => {
  const names = { ai: ['ab', 'b', 'claudebot'], script: ['a', 'ba', 'python-requests'] };
  const alphabet = ['a', 'b', 'A', 'B', 'ab', ' ', ' ', '\t', ';', '(', ')', '/', '-', 'claudebot', 'python-requests', '1.0'];
  const handler = load(render().code, { kvs: store({ cfg: cfg(), names: JSON.stringify(names) }) });
  let labelled = 0;
  for (let seed = 1; seed <= 20000; seed++) {
    const ua = randomText(alphabet, 14, seed), expected = { ua, l: [] };
    regexNames(expected, names);
    const { headers } = await handler(event({ method: 'POST', headers: { 'user-agent': ua } }));
    const labels = headers['x-guard-signals'] ? headers['x-guard-signals'].value.split(',') : [];
    assert.deepEqual(labels.sort(), expected.l.sort(), JSON.stringify(ua));
    if (labels.length) labelled++;
  }
  assert.ok(labelled > 2000, `labelled ${labelled}`);
});

test('the code runs in strict mode, as CloudFront runs it: an undeclared name is an error', () => {
  assert.throws(() => load('function siteHandler() {}\nfunction handler() { undeclared = 1; }')(), ReferenceError);
});
