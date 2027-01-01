// Builds a function's code as main.tf does, for the tests and the replay. A change to the rendering in
// main.tf is made here too. Node only: CloudFront's own run of the rendered code is infra-shared's self-test.
import { readFileSync } from 'node:fs';
import { createHash } from 'node:crypto';

const here = new URL('.', import.meta.url);
const read = (name) => readFileSync(new URL(name, here), 'utf8');

// The patterns as module edge_rules outputs them (path_patterns), read from its HCL.
export function edgeRulesPatterns() {
  const hcl = read('../edge_rules/outputs.tf');
  const list = (name) => {
    const block = hcl.match(new RegExp(`\\n  ${name} = \\[\\n([\\s\\S]*?)\\n  \\]`));
    if (!block) throw new Error(`edge_rules: ${name} not found`);
    return [...block[1].matchAll(/^\s*"((?:[^"\\]|\\.)*)",?\s*$/gm)].map((m) => JSON.parse(`"${m[1]}"`));
  };
  return [...list('path_patterns_impossible'), ...list('path_patterns_remainder'), ...list('path_patterns_probe')];
}

function compact(text) {
  return text.replace(/^[ \t]+/gm, '').replace(/^\/\/[^\n]*\n/gm, '').replace(/\n\n+/g, '\n');
}

// Terraform's jsonencode sorts object keys.
function jsonencode(value) {
  if (Array.isArray(value)) return `[${value.map(jsonencode).join(',')}]`;
  if (value && typeof value === 'object') {
    return `{${Object.keys(value).sort().map((k) => `${JSON.stringify(k)}:${jsonencode(value[k])}`).join(',')}}`;
  }
  return JSON.stringify(value === undefined ? null : value);
}

export function render({
  profile = 'current',
  guard = 'public',
  storeArn = 'arn:aws:cloudfront::000000000000:key-value-store/test',
  privateAllowlist = null,
  configKey = 'cfg',
  onlyPaths = [],
  originVerify = null,
  handlerCode = null,
} = {}) {
  const passthrough = guard === 'off' && originVerify === null && onlyPaths.length === 0;
  const guardSource = read('guard.js');
  const wrapperSource = read('wrapper.js');
  const patterns = edgeRulesPatterns();
  const version = createHash('sha256').update([guardSource, wrapperSource, jsonencode(patterns)].join('\n')).digest('hex').slice(0, 8);
  const start = '(^|/)';
  const probe = [
    `${start}(${patterns.filter((p) => p.startsWith(start)).map((p) => p.slice(start.length)).join('|')})`,
    ...patterns.filter((p) => !p.startsWith(start)),
  ].join('|').split('/').join('\\/');
  const settings = [
    `EG_VERSION = ${JSON.stringify(version)}`,
    `EG_CFG = ${JSON.stringify(configKey)}`,
    `EG_PROBE = /${probe}/`,
    guard === 'private' ? `EG_ALLOW = ${JSON.stringify(`allow:${privateAllowlist}`)}` : null,
    onlyPaths.length > 0 ? `EG_ONLY = ${jsonencode(onlyPaths)}` : null,
    originVerify === null ? null : `EG_ORIGIN = ${jsonencode(originVerify)}`,
  ].filter((s) => s !== null).join(', ');
  const unused = ['none', guard === 'private' ? null : 'private', onlyPaths.length > 0 ? null : 'only', originVerify === null ? 'origin' : null, guard === 'off' ? null : 'off'].filter((t) => t !== null);
  const engineKept = `${guardSource}\n${wrapperSource}`
    .replace(new RegExp(`^.*// @(${unused.join('|')})\\n`, 'gm'), '')
    .replace(/ *\/\/ @[a-z]+$/gm, '');
  const handlerSource = handlerCode ? handlerCode : 'function siteHandler(event) {\n  return event.request;\n}\n';
  const engineCompact = compact(engineKept);
  const handlerCompact = handlerSource.includes('`') ? handlerSource : compact(handlerSource);
  const storeImport = storeArn === null ? 'var kvs = null;' : "import cf from 'cloudfront';\nvar kvs = cf.kvs();";
  if (profile !== 'current') {
    if (!storeArn || !(profile === 'alb' ? guard === 'public' && originVerify :
        profile === 'site' && !originVerify && (guard === 'public' || (guard === 'private' && privateAllowlist)))) {
      throw new Error('Invalid origin profile');
    }
    const helpers = guardSource.split(profile === 'alb' ? '// The first b bits' : '// One log line:')[0];
    const source = (helpers + '\n' + read(profile + '.js'))
      .replace(new RegExp(`^.*// @(${unused.join('|')})\\n`, 'gm'), '')
      .replace(/ *\/\/ @[a-z]+$/gm, '');
    const profileSettings = [
      profile === 'site' ? `EG_CFG = ${jsonencode(configKey === 'cfg' ? 'cfg:site' : configKey)}` : null,
      profile === 'site' ? `EG_PROBE = /${probe}/` : null,
      guard === 'private' ? `EG_ALLOW = ${jsonencode('allow:' + privateAllowlist)}` : null,
      onlyPaths.length ? `EG_ONLY = ${jsonencode(onlyPaths)}` : null,
      originVerify ? `EG_ORIGIN = ${jsonencode(originVerify)}` : null,
    ].filter(Boolean).join(', ');
    const profileCode = `var ${profileSettings};\n${compact(source)}`;
    const version = createHash('sha256').update([profile, profileCode, handlerCompact].join('\n')).digest('hex').slice(0, 8);
    const part = `${storeImport}\nvar EG_VERSION = "${version}";\n${profileCode}`;
    const code = part + '\n' + handlerCompact;
    return { code, version, passthrough: false, codeBytes: Buffer.byteLength(code), guardPartBytes: Buffer.byteLength(part) };
  }
  const guardPart = [storeImport, `var ${settings};`, engineCompact].join('\n');
  const code = passthrough ? handlerSource : `${guardPart}\n${handlerCompact}`;
  return { code, version, passthrough, codeBytes: Buffer.byteLength(code), guardPartBytes: Buffer.byteLength(guardPart) };
}

// Loads rendered code in Node with a fake store and console. Returns the function's handler. Strict, as the
// deployed code is (its import makes it a module): there an assignment to an undeclared name is an error.
export function load(code, { kvs = null, console: logger = { log() {} } } = {}) {
  const body = code.replace("import cf from 'cloudfront';\nvar kvs = cf.kvs();", '');
  return new Function('kvs', 'console', `'use strict';\n${body}\nreturn handler;`)(kvs, logger);
}
