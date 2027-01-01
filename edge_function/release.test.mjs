// Run in the standalone tf-modules checkout. Only the existing local benchmark uses CRM stack fixtures.
import test from 'node:test';
import assert from 'node:assert/strict';
import { render, load } from './render.mjs';

const originVerify = { key: 'origin:selftest', header_names: ['x-origin-verify'] };
const alb = { profile: 'alb', originVerify };
const site = { profile: 'site' };
const privateSite = { ...site, guard: 'private', privateAllowlist: 'selftest' };
const keys = {
  'origin:selftest': 'test',
  'index:alb': JSON.stringify({ v: 1, t: { gptbot: 1, curl: 2 } }),
  'cfg:site': JSON.stringify({ v: 1, trust: ['192.0.2.100/32'], m: { probe: 'log', ban: 'log' } }),
  'allow:selftest': '["198.51.100.0/24"]',
  'ban:192.0.2.1': '4102444800',
};

async function invoke(options, { data = keys, method = 'POST', uri = '/api/events', ip = '203.0.113.3',
    ua = 'Chrome/140.0 GPTBot/1.0 curl/8', hint = '"Chromium";v="139"' } = {}) {
  const reads = [], logs = [];
  const kvs = { async get(key) {
    reads.push(key);
    if (!data[key]) throw new Error('missing');
    return data[key];
  } };
  const fn = load(render(options).code, { kvs, console: { log(line) { logs.push(JSON.parse(line)); } } });
  const headers = Object.fromEntries(['x-origin-verify','x-guard-viewer-ip','x-guard-signals','x-guard-cohort'].map(
    key => [key, { value: 'caller', multiValue: [{ value: 'caller' }, { value: 'second' }] }]));
  headers['user-agent'] = { value: ua };
  headers['sec-ch-ua'] = { value: hint };
  const result = await fn({ viewer: { ip }, request: { headers, method, uri } });
  return { result, reads, logs };
}

test('ALB authenticates origin independently of advisory signals and rejects no new requests', async () => {
  const { result, reads, logs } = await invoke(alb);
  assert.deepEqual(reads, ['origin:selftest', 'index:alb']);
  assert.deepEqual(result.headers['x-origin-verify'], { value: 'test' });
  assert.deepEqual(result.headers['x-guard-viewer-ip'], { value: '203.0.113.3' });
  assert.deepEqual(result.headers['x-guard-signals'], { value: 'ch_mismatch,ai:gptbot,script:curl' });
  assert.equal(result.headers['x-guard-cohort'], undefined);
  assert.doesNotMatch(JSON.stringify(logs), /203\.0|Chrome|caller|test/);
  const offline = await invoke(alb, { data: {} });
  assert.equal(offline.result.headers['x-origin-verify'], undefined);
  assert.equal(offline.result.headers['x-guard-signals'].value, 'ch_mismatch');
  const get = await invoke(alb, { method: 'GET', hint: '', ip: '2001:db8::7' });
  assert.deepEqual(get.reads, ['origin:selftest']);
  assert.equal(get.result.headers['x-guard-signals'], undefined);
  assert.equal(get.result.headers['x-guard-viewer-ip'].value, '2001:db8::7');
  for (const ua of ['a '.repeat(65), 'a'.repeat(1025)]) {
    const long = await invoke(alb, { ua });
    assert.equal(long.result.headers['x-guard-signals'].value, 'names_incomplete');
    assert.equal(long.result.headers['x-origin-verify'].value, 'test');
  }
});

test('Stream restriction runs first and never consults the store on another path', async () => {
  const options = { ...alb, onlyPaths: ['/api/events'] };
  const wrong = await invoke(options, { uri: '/api/events/extra' });
  assert.equal(wrong.result.statusCode, 404);
  assert.deepEqual(wrong.reads, []);
  assert.equal((await invoke(options)).result.uri, '/api/events');
});

test('Site reports independent probe and ban observations, keeps restrictions and rewrites', async () => {
  const options = { ...site, handlerCode: "function siteHandler(e) { e.request.uri = '/ok'; return e.request; }" };
  const { result, reads, logs } = await invoke(options, { ip: '192.0.2.1', uri: '/wp-login.php' });
  assert.equal(result.uri, '/ok');
  assert.deepEqual(reads, ['cfg:site', 'ban:192.0.2.1']);
  assert.equal(logs[0].g, 'would');
  assert.equal(logs[0].r, 'probe,ban');
  assert.equal(result.headers['x-guard-signals'], undefined);
  assert.equal((await invoke(privateSite, { data: {} })).result.statusCode, 403);
  assert.equal((await invoke(privateSite)).result.statusCode, 403);
  for (const ip of ['198.51.100.4','192.0.2.100']) assert.equal((await invoke(privateSite,{ip})).result.uri, '/api/events');
  assert.equal((await invoke(site, {data:{}})).logs[0].g, 'err');
});

test('Release builds omit unrelated rules and preserve the unselected output', () => {
  assert.equal(render().version, '9b8f76de');
  assert.doesNotMatch(render(alb).code, /egPath|EG_PROBE|ban:|net:|scan_names/);
  assert.doesNotMatch(render(site).code, /sec-ch-ua|index:alb|net:|scan_names/);
  for (const o of [site, privateSite, alb, {...alb, onlyPaths:['/api/events']}]) {
    const build = render(o);
    assert.ok(build.guardPartBytes <= 3800);
    assert.ok(build.codeBytes <= 10240);
    assert.doesNotMatch(build.code, /\/\/ @/);
  }
  for (const o of [{profile:'alb'}, {...site,originVerify}, {...alb,guard:'private'}, {...site,guard:'off'}]) {
    assert.throws(() => render(o));
  }
});
