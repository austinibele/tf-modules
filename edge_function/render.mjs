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
  guard = 'public',
  storeArn = 'arn:aws:cloudfront::000000000000:key-value-store/test',
  privateAllowlist = null,
  skipRules = [],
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
  const settings = { version, cfg: configKey, profile: guard, allow: privateAllowlist, skip: skipRules, only: onlyPaths, patterns };
  const handlerSource = handlerCode ? handlerCode : 'function siteHandler(event) {\n  return event.request;\n}\n';
  const engineCompact = compact(`${guardSource}\n${wrapperSource}`);
  const handlerCompact = handlerSource.includes('`') ? handlerSource : compact(handlerSource);
  const storeImport = storeArn === null ? 'var kvs = null;' : "import cf from 'cloudfront';\nvar kvs = cf.kvs();";
  const guardPart = [storeImport, `var GUARD = ${jsonencode(settings)};`, `var ORIGIN_VERIFY = ${jsonencode(originVerify)};`, engineCompact].join('\n');
  const code = passthrough ? handlerSource : `${guardPart}\n${handlerCompact}`;
  return { code, version, passthrough, codeBytes: Buffer.byteLength(code), guardPartBytes: Buffer.byteLength(guardPart) };
}

// Loads rendered code in Node with a fake store and console. Returns the function's handler.
export function load(code, { kvs = null, console: logger = { log() {} } } = {}) {
  const body = code.replace("import cf from 'cloudfront';\nvar kvs = cf.kvs();", '');
  return new Function('kvs', 'console', `${body}\nreturn handler;`)(kvs, logger);
}
