// How heavy the guard is, against an earlier commit: bytes, and time on made-up requests.
//
//   node terraform/modules/edge_function/bench.mjs [--against <commit>] [--seconds 20] [--handler <file>]
//   node terraform/modules/edge_function/bench.mjs --decisions 200000 [--seed 1] [--against <commit>]
//
// --decisions times nothing: it sends that many random requests through both versions and prints every
// difference in the answer, the labels or the log lines (the version and the labels' order aside).
// Only the RATIO between the two versions means anything: this is not CloudFront's hardware or engine.
// To be as close as a laptop gets, both engines here run without a JIT, and V8 compiles every function up
// front (CloudFront's runtime is believed to be a plain interpreter; Node's usual settings hide what a
// cold start costs). Two engines, so that a change that helps only one of them shows.
//   cold: compile the whole function, run its top level, answer one request. What a quiet site pays:
//         on prod the stream function used 52 to 94% of CloudFront's time limit in minutes when it
//         answered 404 before its first store read (2026-12-24), so loading is the larger part.
//   warm: answer one request with the function already loaded. What a busy site pays.
// The two versions are timed in turn, in random order; the figure is the median.
import { execFile, execFileSync } from 'node:child_process';
import { existsSync, mkdtempSync, readFileSync, rmSync, writeFileSync } from 'node:fs';
import { tmpdir } from 'node:os';
import { join } from 'node:path';
import { fileURLToPath, pathToFileURL } from 'node:url';
import { promisify } from 'node:util';

const HERE = fileURLToPath(new URL('.', import.meta.url));
const JSC = '/System/Library/Frameworks/JavaScriptCore.framework/Versions/Current/Helpers/jsc';
const arg = (name, fallback) => {
  const i = process.argv.indexOf(`--${name}`);
  return i < 0 ? fallback : process.argv[i + 1];
};

// Mock data, the size of the real thing: about 57 names and 840 bytes of switches. scan is the list as versions
// before 2026-12-24 read it; the current one reads scan_names.
const UA = 'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/140.0.0.0 Safari/537.36';
const SCAN = ['/.env', '/.ssh', '/.npmrc', '/.docker', '/.kube', '/.vscode', '/.idea', '/.ds_store', '.sql/', '.sql.gz/', '.bak/', '.old/', '.swp/', '.pem/', '.key/', '.tar.gz/', 'backup.zip/', 'dump.zip/', 'id_rsa',
  ...Array.from({ length: 38 }, (_, i) => `/scanner-${String.fromCharCode(97 + (i % 26))}${i}/`)];
export const STORE = {
  cfg: JSON.stringify({ v: 1, m: { ban: 'log', ch_mismatch: 'log', probe: 'log', scan: 'log', ua_quote: 'log' }, scan: SCAN, scan_names: SCAN.join(' '), trust: ['198.51.100.7/32', '192.0.2.128/25', '2001:db8::7'] }),
  names: JSON.stringify({
    ai: ['gptbot', 'oai-searchbot', 'chatgpt-user', 'oai-adsbot', 'claudebot', 'claude-user', 'claude-searchbot', 'anthropic-ai', 'perplexitybot', 'perplexity-user'],
    script: ['curl', 'wget', 'python-requests', 'python-urllib', 'aiohttp', 'go-http-client', 'node-fetch', 'undici', 'axios', 'okhttp', 'java', 'scrapy', 'httpx', 'got', 'deno', 'bun'],
  }),
  'ban:203.0.113.66': '4102444800',
  'x-origin-verify': 'mock',
};
const request = (uri, { ip = '203.0.113.50', method = 'GET', ua = UA, headers = {} } = {}) => ({
  version: '1.0', context: { eventType: 'viewer-request' }, viewer: { ip },
  request: { method, uri, querystring: {}, cookies: {}, headers: Object.fromEntries(Object.entries({
    host: 'www.example.org', 'user-agent': ua, 'sec-ch-ua': '"Chromium";v="140", "Not=A?Brand";v="24", "Google Chrome";v="140"', accept: 'text/html', ...headers }).map(([k, v]) => [k, { value: v }])) },
});
export const REQUESTS = {
  page: request('/es/servicios/calibracion-de-equipos/lectura-de-referencia'),
  'page script': request('/_next/static/chunks/app/layout-0a1b2c3d4e5f6789.js'),
  'accented path': request('/es/servicios/calibraci%C3%B3n-de-equipos/im%C3%A1genes'),
  'form post': request('/api/contact', { method: 'POST' }),
  'trusted address': request('/es/servicios', { ip: '198.51.100.7' }),
  probe: request('/blog/wp-login.php'),
  scan: request('/old/database.sql'),
};

const HARNESS = `
var S = JSON.stringify, P = JSON.parse;
function median(a) { a.sort(function (x, y) { return x - y; }); return a[a.length >> 1]; }
`;

export function body(code) {
  return code.replace("import cf from 'cloudfront';\nvar kvs = cf.kvs();", 'var kvs = KVS;').replace(/^import cf from 'cloudfront';?\s*/, '').replace(/cf\.kvs\(\)/, 'KVS');
}

// One worker: times every version on every request until its seconds are up. Runs in node --jitless, and in jsc.
function workerSource(codes, seconds, requests) {
  return `${HARNESS}
var CODES = ${JSON.stringify(codes)}, STORE = ${JSON.stringify(STORE)}, REQ = ${JSON.stringify(requests)}, SECONDS = ${seconds};
var now, make, drain, out;
if (typeof process !== 'undefined') {
  var vm = require('node:vm');
  now = function () { return Number(process.hrtime.bigint()) / 1000; };
  make = function (src) {
    var g = vm.createContext({ KVS: KVS, console: { log: function () {} } });
    return { load: function () { new vm.Script(src).runInContext(g); return g.handler; } };
  };
  out = function (s) { process.stdout.write(s + '\\n'); };
} else {
  now = function () { return preciseTime() * 1e6; };
  make = function (src) {
    var g = createGlobalObject(); g.KVS = KVS; g.console = { log: function () {} };
    return { load: function () { g.loadString(src); return g.handler; } };
  };
  out = print;
}
var KVS = { get: function (k, o) { return k in STORE ? Promise.resolve(o && o.format == 'json' ? P(STORE[k]) : STORE[k]) : Promise.reject(new Error('Key not found')); } };
var names = Object.keys(CODES), kinds = Object.keys(REQ), cold = {}, warm = {}, n = 0, v;
names.forEach(function (v) { cold[v] = {}; warm[v] = {}; kinds.forEach(function (k) { cold[v][k] = []; warm[v][k] = []; }); });
(async function () {
  var end = now() + SECONDS * 1e6;
  while (now() < end) {
    var jobs = [];
    names.forEach(function (v) { kinds.forEach(function (k) { jobs.push([v, k]); }); });
    for (var i = jobs.length - 1; i > 0; i--) { var j = Math.floor(Math.random() * (i + 1)), t = jobs[i]; jobs[i] = jobs[j]; jobs[j] = t; }
    for (i = 0; i < jobs.length; i++) {
      v = jobs[i][0];
      var k = jobs[i][1];
      // A comment that differs each time keeps the engine from reusing the compiled code.
      var m = make(CODES[v] + '\\n//' + (n++)), ev = P(S(REQ[k])), a = now(), h = m.load();
      await h(ev);
      cold[v][k].push(now() - a);
      var evs = []; for (var r = 0; r < 8; r++) evs.push(P(S(REQ[k])));
      a = now();
      for (r = 0; r < 8; r++) await h(evs[r]);
      warm[v][k].push((now() - a) / 8);
    }
  }
  var res = {};
  names.forEach(function (v) { res[v] = { cold: {}, warm: {} }; kinds.forEach(function (k) { res[v].cold[k] = median(cold[v][k]); res[v].warm[k] = median(warm[v][k]); }); });
  out(S({ samples: cold[names[0]][kinds[0]].length, res: res }));
})().catch(function (e) { out(S({ error: String(e) + ' in ' + v })); });
`;
}

// The engines run side by side: each is one thread, and only the ratio within one engine is read.
export async function runEngines(codes, seconds, dir, requests = REQUESTS) {
  const engines = existsSync(JSC) ? ['v8', 'jsc'] : ['v8'];
  return Promise.all(engines.map(async (engine) => {
    const file = join(dir, `${engine}.cjs`);
    writeFileSync(file, workerSource(codes, seconds, requests));
    const [cmd, args, env] = engine === 'v8'
      ? [process.execPath, ['--jitless', '--no-lazy', '--no-compilation-cache', '--no-warnings', file], {}]
      : [JSC, [file], { JSC_useJIT: 'false', JSC_useRegExpJIT: 'false' }];
    const { stdout, stderr } = await promisify(execFile)(cmd, args, { env: { ...process.env, ...env }, maxBuffer: 1e8 });
    if (!stdout.trim()) throw new Error(`${engine}: ${stderr || 'no output'}`);
    const result = JSON.parse(stdout.trim().split('\n').pop());
    if (result.error) throw new Error(`${engine}: ${result.error}`);
    return { engine, ...result };
  }));
}

export async function renderAt(commit, options, dir) {
  if (!commit) return (await import('./render.mjs')).render(options);
  const root = execFileSync('git', ['-C', HERE, 'rev-parse', '--show-toplevel'], { encoding: 'utf8' }).trim();
  const target = mkdtempSync(join(dir, 'base-'));
  const tar = execFileSync('git', ['-C', root, 'archive', commit, 'edge_function', 'edge_rules'], { maxBuffer: 1e8 });
  execFileSync('tar', ['-x', '-C', target], { input: tar });
  return (await import(pathToFileURL(join(target, 'edge_function/render.mjs')).href)).render(options);
}

// Random requests, each with its own store: made of the words the rules look for, their encodings and near misses.
function randomCases(seed) {
  let state = seed >>> 0;
  const next = () => { state = (state + 0x6d2b79f5) >>> 0; let t = state; t = Math.imul(t ^ (t >>> 15), t | 1); t ^= t + Math.imul(t ^ (t >>> 7), t | 61); return ((t ^ (t >>> 14)) >>> 0) / 4294967296; };
  const pick = (list) => list[Math.floor(next() * list.length)];
  const some = (list, most) => Array.from({ length: Math.floor(next() * (most + 1)) }, () => pick(list));
  const words = ['.env', '.env.local', '.git', '.svn', '.hg', '.aws/credentials', 'proc/self/environ', 'proc/12/environ', 'etc/passwd', 'package.json', 'package-lock.json', 'pnpm-lock.yaml', 'yarn.lock',
    'next.config.mjs', 'serverless.yml', 'terraform.tfstate', 'x.tfvars', 'x.tfvars.json', 'vendor/phpunit/phpunit/src/util/php/eval-stdin.php', 'wp-config.php', '.htaccess', 'composer.lock', 'auth.json',
    'appsettings.json', 'appsettings.prod.json', 'index.php', 'x.php7', 'wp-admin', 'wp-json', 'wordpress', 'wp', 'cgi-bin', 'xmlrpc', 'backup.sql', 'dump.sql.gz', 'x.bak', '.ssh', 'id_rsa', '.well-known', 'es', 'servicios',
    'calibraci%C3%B3n', '%D8%A7%D9%84', 'layout-0a1b.js', 'a', 'php', 'env', 'wpx', 'xmlrpcs', 'package.jsonx', '..', '.', '...', '%2e%2e', '%2E', '%252e%252e', '%', '%zz', '%C3', '%FF', '%2f', '%252f', ' ', '%00', '%0a', 'É'];
  const twist = (w) => pick([(x) => x, (x) => x, (x) => x, (x) => x.toUpperCase(), (x) => x.replace(/[a-z]/, (c) => `%${c.charCodeAt(0).toString(16)}`), (x) => x.replace(/[./]/, (c) => `%25${c.charCodeAt(0).toString(16)}`)])(w);
  const ips = ['203.0.113.50', '203.0.113.66', '198.51.100.7', '198.51.100.8', '192.0.2.5', '192.0.2.200', '191.104.0.1', '191.112.0.0', '2001:db8::7', '2001:db8::8', '10.0.0.1'];
  const both = (scan) => ({ scan, scan_names: scan.join(' ') });
  const uaParts = ['Mozilla/5.0', '(Windows NT 10.0; Win64; x64)', 'Chrome/140.0.0.0', 'Chrome/139.0.0.0', 'Safari/537.36', 'GPTBot/1.2', '(compatible; Claude-User/1.0; +x@y)', 'curl/8.4', 'python-requests/2.31', 'notcurl', 'curl', 'Chrome/', 'node', '\t', ';', '"Mozilla'];
  return () => {
    const mode = () => pick(['block', 'block', 'log', 'log', 'off', undefined]);
    const m = {}; for (const rule of ['ban', 'probe', 'scan', 'ua_quote', 'ch_mismatch']) { const v = mode(); if (v) m[rule] = v; }
    const cfg = pick([1, 1, 1, 1, 1, 1, 1, 0]) ? JSON.stringify({ v: 1, ...(next() < 0.95 ? { m } : {}), ...(next() < 0.9 ? { trust: some(['198.51.100.7/32', '192.0.2.5/32', '2001:db8::7/128', '10.0.0.1/32'], 3) } : {}), ...(next() < 0.9 ? both(some([...SCAN.slice(0, 19), '/.', '~/'], 12)) : {}) }) : pick([undefined, 'not json', 'null']);
    const store = { 'x-origin-verify': next() < 0.9 ? 'mock' : undefined, cfg, names: next() < 0.9 ? STORE.names : undefined, 'allow:site': pick([undefined, '[]', '["191.104.0.0/13","192.0.2.128/25","2001:db8::8/128"]', '["203.0.113.50/32","2001:db8::7","0.0.0.0/0"]', '["198.51.100.0/24"]', '["198.51.100.6/31","192.0.2.4/30"]']),
      'ban:203.0.113.66': pick(['4102444800', '1', 'x']), 'ban:2001:db8::8': '4102444800' };
    const ev = request(`${pick(['/', '/', '/', ''])}${some(words, 5).map(twist).join(pick(['/', '/', '/', '//', '']))}${pick(['', '', '/'])}`, { ip: pick(ips), method: pick(['GET', 'GET', 'POST']), ua: some(uaParts, 5).join(pick([' ', ' ', ''])),
      headers: pick([{}, {}, { 'x-guard-signals': 'forged' }, { 'sec-ch-ua': '"Chromium";v="139"' }, { 'sec-ch-ua': '"Not A";v="8"' }]) });
    if (next() < 0.05) delete ev.request.headers['user-agent'];
    if (next() < 0.05) delete ev.request.headers['sec-ch-ua'];
    if (next() < 0.01) delete ev.viewer;
    if (next() < 0.1) ev.request.uri = '/api/events';
    return { ev, store };
  };
}

async function compareDecisions(against, count, seed, dir) {
  const shapes = [{}, {}, { originVerify: { key: 'x-origin-verify', header_names: ['x-origin-verify'] } }, { guard: 'private', privateAllowlist: 'site' }, { onlyPaths: ['/api/events'], originVerify: { key: 'x-origin-verify', header_names: ['x-origin-verify', 'x-origin-verify-fn'] } }, { guard: 'off', onlyPaths: ['/api/events'] }];
  let now = { lines: [], store: {} };
  const kvs = { get: (k) => (now.store[k] === undefined ? Promise.reject(new Error('Key not found')) : Promise.resolve(now.store[k])) };
  const logger = { log: (s) => now.lines.push(s) };
  const { load } = await import('./render.mjs');
  const pairs = [];
  for (const options of shapes) pairs.push([load((await renderAt(against, options, dir)).code, { kvs, console: logger }), load((await renderAt(null, options, dir)).code, { kvs, console: logger })]);
  const run = async (handler, { ev, store }) => {
    now = { lines: [], store };
    const result = await handler(JSON.parse(JSON.stringify(ev)));
    const signals = result && result.headers && result.headers['x-guard-signals'];
    if (signals) signals.value = signals.value.split(',').sort().join(',');
    return JSON.stringify({ result, lines: now.lines.map((l) => ({ ...JSON.parse(l), v: 0 })) });
  };
  const make = randomCases(seed), seen = {}, differences = [];
  for (let i = 0; i < count; i++) {
    const c = make(), n = i % pairs.length;
    const before = await run(pairs[n][0], c), after = await run(pairs[n][1], c);
    const line = now.lines[0] ? JSON.parse(now.lines[0]) : null;
    const kind = line ? `${line.g} ${line.r || ''}`.trim() : /"statusCode":404/.test(after) ? 'not found' : /x-guard-signals/.test(after) ? 'label only' : 'passed';
    seen[kind] = (seen[kind] || 0) + 1;
    if (before !== after) differences.push({ shape: shapes[n], ...c, before, after });
  }
  return { seen, differences };
}

async function main() {
  const against = arg('against', '54d97b8'), seconds = Number(arg('seconds', 20)), handlerFile = arg('handler', null);
  const options = { guard: 'public', handlerCode: handlerFile ? readFileSync(handlerFile, 'utf8') : null };
  const dir = mkdtempSync(join(tmpdir(), 'edge-bench-'));
  try {
    if (arg('decisions', null)) {
      const { seen, differences } = await compareDecisions(against, Number(arg('decisions')), Number(arg('seed', 1)), dir);
      console.log(JSON.stringify(Object.fromEntries(Object.entries(seen).sort((a, b) => b[1] - a[1]).slice(0, 25))));
      for (const d of differences.slice(0, 5)) console.log(JSON.stringify(d, null, 1));
      console.log(`${differences.length} differences in ${arg('decisions')} requests against ${against}`);
      process.exitCode = differences.length ? 1 : 0;
      return;
    }
    const before = await renderAt(against, options, dir), after = await renderAt(null, options, dir);
    const codes = { before: body(before.code), after: body(after.code) };
    console.log(`guard part: ${before.guardPartBytes} bytes at ${against} (${before.version}), ${after.guardPartBytes} now (${after.version}): ${after.guardPartBytes - before.guardPartBytes}`);
    for (const { engine, samples, res } of await runEngines(codes, seconds, dir)) {
      console.log(`\n${engine}, no JIT, ${samples} samples each. Microseconds, before -> now (now as a share of before)`);
      for (const kind of Object.keys(REQUESTS)) {
        const cell = (t) => `${res.before[t][kind].toFixed(0).padStart(5)} -> ${res.after[t][kind].toFixed(0).padStart(5)} (${Math.round((100 * res.after[t][kind]) / res.before[t][kind])}%)`;
        console.log(`  ${kind.padEnd(16)} cold ${cell('cold')}   warm ${cell('warm')}`);
      }
    }
  } finally {
    rmSync(dir, { recursive: true, force: true });
  }
}

if (process.argv[1] && fileURLToPath(import.meta.url) === process.argv[1]) await main();
