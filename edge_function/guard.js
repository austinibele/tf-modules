// Edge guard: runs first in every viewer-request function the edge_function module renders.
// edgeGuard(event) returns null to let the request through, or a response that refuses it.
//
// The module writes these before this file:
//   kvs         the account's key value store
//   EG_VERSION  first 8 characters of a hash of this file, wrapper.js and the patterns
//   EG_CFG      the store key holding the switches: cfg (the self-test functions read their own)
//   EG_PROBE    the probe patterns from module edge_rules, as one regular expression
//   EG_ALLOW    private sites: the store key allow:<name>, the addresses let in
//   EG_ONLY     with only_paths: every other path answers 404
//   EG_ORIGIN   with origin_verify: the store key and the headers wrapper.js sets
// Store keys, each JSON: cfg {m: switches by rule, trust: single addresses (a.b.c.d/32, IPv6 /128), scan_names:
// names in a path that only scanners ask for, one text with a space between them, trap: the hidden link's path},
// allow:<name> (a list of ranges), ban:<address> (an epoch second), net:<a.b> (the third numbers of the listed
// networks a.b.*.0/24, IPv4 only), names {ai: [...], script: [...]} (lowercase names to label on a form post).
//
// A line that ends in "// @private", "// @only", "// @origin" or "// @off" is kept only in a function that uses
// that setting. The module removes the tags, leading spaces and whole-line comments: only code costs anything.
//
// Less code is the point. Where a function has not run lately CloudFront has to load it first, and that is
// most of what the guard costs: on 2026-12-24 quiet sites used 65 to 94% of CloudFront's time limit, the
// busy one 38%. bench.mjs measures a change against an earlier commit; run it before and after. Shorter names
// save bytes and no time. The limits: 10,240 bytes a function, and the guard's own budget in main.tf.
// Plain syntax on purpose (var, function, async/await) for cloudfront-js-2.0, whose parser also refuses
// await inside a call's arguments (f(await x)) and async closures: await only as a statement's own value
// (var v = await x;), and async only on top-level functions. guard.test.mjs checks both; Node accepts them.
// Plan: CRM docs/plans/2026-12-22_0936_shared-edge-guard-function.md, item 1.2.

// A store value, parsed, or null when the key is missing, the store can't be read or the value isn't JSON.
async function egGet(k) {
  try {
    var v = await kvs.get(k);
    return JSON.parse(v);
  } catch (e) {
    return null;
  }
}

// A refusal.
function egNo(c) {
  return { statusCode: c, headers: { 'cache-control': { value: 'no-store' } } };
}

// The first b bits of an IPv4 address as a number; NaN for an IPv6 one, which equals nothing.
function egNet(t, b) { // @private
  var p = t.split('.'); // @private
  return Math.floor((((p[0] * 256 + +p[1]) * 256 + +p[2]) * 256 + +p[3]) / Math.pow(2, 32 - b)); // @private
} // @private

// Whether ip is on a private site's list: IPv4 ranges by prefix, IPv6 by the exact address (with or without /128).
function egIn(ip, list) { // @private
  for (var i = 0; list && i < list.length; i++) { // @private
    var c = list[i].toLowerCase().split('/'), b = c[1]; // @private
    if (c[0] == ip ? !b || b == 128 || ip.indexOf(':') < 0 : b < 32 && egNet(ip, b) == egNet(c[0], b)) return true; // @private
  } // @private
  return false; // @private
} // @private

// The path as AWS's firewall reads it: two URL decodes, lowercase, then // . and .. resolved (a leading ..
// is kept). A broken escape is left as it is, never an error.
// CloudFront caps the regex work of one request (RangeError: Regex execute instruction limit exceeded,
// which ends the function: no try catches it), and each match costs far more than the text scanned. So
// nothing here runs a regex once per escape or per character. It caps all work too (RangeError: Instruction
// limit exceeded), so a path is decoded in one native call; only one that is not valid UTF-8, or has a stray
// %, is decoded escape by escape. The native call gives an accented or Arabic letter as itself, the loop as
// one character per byte: no probe pattern reads either, and ASCII comes out the same.
function egPath(u) {
  for (var k = 0; k < 2; k++) {
    try {
      u = decodeURIComponent(u);
    } catch (e) {
      var p = u.split('%');
      for (var i = 1; i < p.length; i++) {
        // Exactly two hex digits give 256 to 511; one digit, a space or any other character gives less or NaN.
        var c = Number('0x1' + p[i].slice(0, 2)) - 256;
        p[i] = c >= 0 ? String.fromCharCode(c) + p[i].slice(2) : '%' + p[i];
      }
      u = p.join('');
    }
  }
  u = u.toLowerCase().replace(/\/\/+/g, '/').replace(/\/\.(?=\/|$)/g, '');
  // Remove one "segment/.." at a time until none is left.
  while (u != (u = u.replace(/\/(?!\.\.\/)[^\/]+\/\.\.(?=\/|$)/, '')));
  return u;
}

// One log line: g block | would, r the rule(s), ip, h host, u path, ua user agent, v version.
function egLog(e, g, r, ua) {
  var q = e.request;
  console.log(JSON.stringify({ g: g, r: r, ip: e.viewer.ip, h: (q.headers.host || {}).value, u: q.uri.slice(0, 200), ua: ua.slice(0, 200), v: EG_VERSION }));
}

async function edgeGuard(e) {
  // S: the header that carries the labels to the site. CloudFront reserves names such as X-Edge-* and answers
  // 502 to a request that carries one (README). l: the labels.
  var q = e.request, h = q.headers, S = 'x-guard-signals';
  try {
    // A visitor's own x-guard-signals is never trusted.
    delete h[S];
    if (EG_ONLY.indexOf(q.uri) < 0) return egNo(404); // @only
    return null; // @off
    var ip = e.viewer.ip, l = [];
    // The reads start together; a failed read counts as a missing key. An IPv6 address has no net: key.
    var o = ip.split('.'), rc = egGet(EG_CFG), rb = egGet('ban:' + ip), rx = egGet('net:' + o[0] + '.' + o[1]);
    var rn = q.method == 'POST' ? egGet('names') : null;
    var ra = egGet(EG_ALLOW); // @private
    var cfg = await rc, ban = await rb, net = await rx;
    cfg = cfg || {};
    var ua = h['user-agent'] ? h['user-agent'].value : '';
    // A trusted address passes every check. One comparison per address, no ranges: every site pays for this line.
    var t = cfg.trust || [];
    if (t.indexOf(ip + '/32') >= 0 || t.indexOf(ip + '/128') >= 0) return null;
    // A private site refuses every address not on its list, and refuses when the list can't be read.
    var allow = await ra; // @private
    if (!egIn(ip, allow)) { // @private
      egLog(e, 'block', 'private', ua); // @private
      return egNo(403); // @private
    } // @private
    // m: the switches. When cfg can't be read only probes are refused, as AWS's firewall does; no bans, no
    // trusted list. end: cfg.scan_names are looked for anywhere in the path with a / added at its end, so
    // ".sql/" is the end of a file's name and "/.env" the start of one. A text search, no regex (see egPath).
    // /.well-known is the one hidden folder a site serves.
    var m = cfg.m || { probe: 'block' }, path = egPath(q.uri), s = cfg.scan_names ? cfg.scan_names.split(' ') : [], i = s.length;
    var end = (path + '/').replace('/.well-known/', '/');
    while (i-- && end.indexOf(s[i]) < 0);
    // The rules, in order. Switch block: the first that matches refuses, with one log line. log: label it, and
    // one line names them all. Anything else: nothing. net: a network on a public list of networks run by
    // criminals. trap: the link no person sees, which robots.txt asks every crawler to leave alone.
    var hit = {
      ban: ban > Date.now() / 1000, net: (net || []).indexOf(+o[2]) >= 0, trap: path == cfg.trap,
      probe: EG_PROBE.test(path), scan: i >= 0, ua_quote: ua.charAt(0) == '"'
    };
    for (var r in hit) {
      if (hit[r] && m[r] == 'block') {
        egLog(e, 'block', r, ua);
        return egNo(403);
      }
      if (hit[r] && m[r] == 'log') l.push(r);
    }
    if (l.length) egLog(e, 'would', l.join(','), ua);
    // Chrome's version in the user agent against sec-ch-ua: label only, whatever its switch says.
    var cv = /Chrome\/(\d+)/.exec(ua), sv = /"Chromium";v="(\d+)"/.exec((h['sec-ch-ua'] || {}).value);
    if (cv && sv && cv[1] != sv[1] && (m.ch_mismatch == 'log' || m.ch_mismatch == 'block')) l.push('ch_mismatch');
    // A form post: label a declared AI agent or script library (ai:<name>, script:<name>) by a whole token of
    // the user agent, never refused. Split on space, tab, ; ( ) and / without a regex (see egPath): a regex
    // split of a browser's user agent alone went over CloudFront's limit.
    var n = await rn;
    if (n) {
      var j = '\t;()/';
      t = ' ' + ua.toLowerCase() + ' ';
      for (i = 0; i < 5; i++) t = t.split(j[i]).join(' ');
      for (r in n) {
        for (i = 0; i < n[r].length; i++) if (t.indexOf(' ' + n[r][i] + ' ') >= 0) l.push(r + ':' + n[r][i]);
      }
    }
    if (l.length) h[S] = { value: l.join(',') };
  } catch (err) {
    // The guard failed: a public site goes on to its own logic, a private site refuses. The only-paths check
    // ran before anything that can fail.
    delete h[S];
    console.log(JSON.stringify({ g: 'err', e: String(err).slice(0, 200), v: EG_VERSION }));
    return egNo(403); // @private
  }
  return null;
}
