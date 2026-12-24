// Replays AWS firewall log rows through the edge guard, with every rule at block, and reports what the guard
// would have done: of the rows the firewall's own rules blocked, how many the guard also refuses; of the rows
// the firewall allowed, which the guard would refuse. Node, against the rendered function (render.mjs).
//
// Usage: node replay.mjs <config.json> <rows.jsonl>... > report.json
//   config.json  { "trust": [CIDR...], "private": { "<host>": [CIDR...] }, "scan": ["<name>"...] }: the trusted list, each
//                private host's allow list and the scan names, as the store holds them (infra-shared
//                edge_guard_config.tf). Without scan that rule is off.
//   rows.jsonl   one Logs Insights result row per line (stats ... by ...), with any of the fields
//                host, httpRequest.uri, httpRequest.clientIp, httpRequest.httpMethod, terminatingRuleId,
//                action, and n (the row's count). A missing uri is "/", a missing address a documentation one.
//
// The rows come from the firewall's log group (aws-waf-logs-<namespace>-<env>-crm), read-only, with
//   parse @message /"name":"[Hh][Oo][Ss][Tt]","value":"(?<host>[^"]*)"/
// and, per day so no result reaches the 10,000-row limit:
//   blocked by a probe pattern:  filter terminatingRuleId = "HighConfidencePath" | stats count(*) as n by host, httpRequest.uri
//   blocked by a private list:   filter terminatingRuleId like /^BlockHost-/ | stats count(*) as n by terminatingRuleId, host, httpRequest.clientIp
//   blocked by a ban:            filter terminatingRuleId = "BlockProbeBan" | stats count(*) as n by host, httpRequest.clientIp
//   allowed, path could match:   filter action = "ALLOW" and httpRequest.uri like /(?i)(env|git|svn|hg|aws|passwd|shadow|package|lock|yml|yaml|config|serverless|tfstate|tfvars|php|wp|htaccess|htpasswd|composer|auth|appsettings|wordpress|cgi|xmlrpc|%)/
//                                | stats count(*) as n by host, httpRequest.uri, terminatingRuleId
// Every probe pattern needs one of those words after decoding and lowercasing (or a % before), so the last
// query holds every allowed row the guard's patterns could refuse.
// A ban row is replayed with ban:<address> in the store, as the ban job would have written it: it checks the
// address form, not the job. An allowed row on a private host with no address can't be judged and is counted
// apart. Lists that changed during the window show as differences: replay with the lists of that time.
// Plan: CRM docs/plans/2026-12-22_0936_shared-edge-guard-function.md, item 1.4.
import { readFileSync } from 'node:fs';
import { render, load } from './render.mjs';

const OWN_RULES = /^(HighConfidencePath|BlockProbeBan|BlockHost-.+)$/;
const NEUTRAL_IP = '203.0.113.200';
const SWITCHES = { ban: 'block', probe: 'block', scan: 'block', ua_quote: 'block', ch_mismatch: 'log' };

const [configPath, ...files] = process.argv.slice(2);
if (!configPath || files.length === 0) {
  console.error('Usage: node replay.mjs <config.json> <rows.jsonl>...');
  process.exit(2);
}
const config = JSON.parse(readFileSync(configPath, 'utf8'));
const trust = config.trust || [];
const privateHosts = config.private || {};

const code = {
  public: render({ guard: 'public' }).code,
  private: render({ guard: 'private', privateAllowlist: 'replay' }).code,
};

async function guard(row) {
  const host = row.host || '';
  const isPrivate = Object.prototype.hasOwnProperty.call(privateHosts, host);
  // A row with no address: an address on the trusted list when the firewall let it in as trusted, else one on no list.
  const ip = row['httpRequest.clientIp'] || (row.terminatingRuleId === 'AllowTrustedIPs' && trust.length ? trust[0].split('/')[0] : NEUTRAL_IP);
  const keys = { cfg: JSON.stringify({ v: 1, m: SWITCHES, trust, scan_names: (config.scan || []).join(' ') }), 'allow:replay': JSON.stringify(privateHosts[host] || []) };
  if (row.terminatingRuleId === 'BlockProbeBan') keys[`ban:${ip}`] = '4102444800';
  const kvs = { get: (k) => (k in keys ? Promise.resolve(keys[k]) : Promise.reject(new Error('Key not found'))) };
  const lines = [];
  const handler = load(isPrivate ? code.private : code.public, { kvs, console: { log: (s) => lines.push(JSON.parse(s)) } });
  const event = {
    version: '1.0',
    context: { eventType: 'viewer-request' },
    viewer: { ip },
    request: { method: row['httpRequest.httpMethod'] || 'GET', uri: row['httpRequest.uri'] || '/', querystring: {}, headers: { host: { value: host } }, cookies: {} },
  };
  const result = await handler(event);
  const block = lines.find((line) => line.g === 'block');
  return result && result.statusCode ? (block ? block.r : `status ${result.statusCode}`) : null;
}

const report = { blocked: {}, allowed: { rows: 0, refused: 0, byReason: {}, privateWithoutAddress: 0 }, notRefused: [], refusedAllowed: [] };
for (const file of files) {
  for (const text of readFileSync(file, 'utf8').split('\n')) {
    if (!text.trim()) continue;
    const row = JSON.parse(text);
    const n = Number(row.n || 1);
    const isBlocked = row.action === 'BLOCK' || OWN_RULES.test(row.terminatingRuleId || '');
    if (!isBlocked && !row['httpRequest.clientIp'] && Object.prototype.hasOwnProperty.call(privateHosts, row.host || '')) {
      report.allowed.privateWithoutAddress += n;
      continue;
    }
    const reason = await guard(row);
    if (isBlocked) {
      const rule = row.terminatingRuleId || 'unknown';
      const tally = (report.blocked[rule] ||= { rows: 0, refused: 0, byReason: {} });
      tally.rows += n;
      if (reason) {
        tally.refused += n;
        tally.byReason[reason] = (tally.byReason[reason] || 0) + n;
      } else {
        report.notRefused.push({ rule, host: row.host, uri: row['httpRequest.uri'], n });
      }
    } else {
      report.allowed.rows += n;
      if (reason) {
        report.allowed.refused += n;
        report.allowed.byReason[reason] = (report.allowed.byReason[reason] || 0) + n;
        report.refusedAllowed.push({ reason, rule: row.terminatingRuleId, host: row.host, uri: row['httpRequest.uri'], n });
      }
    }
  }
}
report.notRefused.sort((a, b) => b.n - a.n);
report.refusedAllowed.sort((a, b) => b.n - a.n);
const own = Object.values(report.blocked);
report.summary = {
  ownRuleRows: own.reduce((s, t) => s + t.rows, 0),
  ownRuleRefused: own.reduce((s, t) => s + t.refused, 0),
  allowedRowsReplayed: report.allowed.rows,
  allowedRowsRefused: report.allowed.refused,
  guardVersion: render().version,
};
report.summary.ownRuleShare = report.summary.ownRuleRows ? +(report.summary.ownRuleRefused / report.summary.ownRuleRows).toFixed(5) : null;
console.log(JSON.stringify(report, null, 2));
