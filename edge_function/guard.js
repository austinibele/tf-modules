// Edge guard: runs first in every viewer-request function the edge_function module renders.
// edgeGuard(event) returns null to let the request through, or a response that refuses it.
// The module defines GUARD and kvs (the store, or null):
//   GUARD.version   first 8 characters of a hash of this file, wrapper.js and the patterns
//   GUARD.cfg       the store key holding the switches: cfg (the self-test functions read their own)
//   GUARD.profile   public | private | off
//   GUARD.allow     private: the store key allow:<allow> lists the addresses let in
//   GUARD.skip      rules this function never applies
//   GUARD.only      when not empty, every other path answers 404
//   GUARD.patterns  the probe patterns from module edge_rules
// Store keys, each JSON: cfg {m: switches by rule, trust: CIDRs, scan: names in a path that only
// scanners ask for}, allow:<name> (a list),
// ban:<address> (an epoch second), names {ai: [...], script: [...]} (lowercase names to label on a form post).
//
// Size matters: a function is at most 10,240 bytes and the guard's budget is 4,900 (main.tf). The module
// removes leading spaces and whole-line comments, so indentation and comments cost nothing; code does.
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

function egNo(c) {
  return { statusCode: c, headers: { 'cache-control': { value: 'no-store' } } };
}

// An IPv4 address as a number, or -1.
function egV4(t) {
  var p = String(t).split('.'), n = 0;
  if (p.length != 4) return -1;
  for (var i = 0; i < 4; i++) {
    var b = p[i] === '' ? -1 : Number(p[i]);
    if (!(b >= 0 && b <= 255)) return -1;
    n = n * 256 + b;
  }
  return n;
}

// Whether ip is on the list: IPv4 ranges by prefix, IPv6 by the exact address (with or without /128).
function egIn(ip, list) {
  var v = egV4(ip);
  for (var i = 0; list && i < list.length; i++) {
    var c = String(list[i]).split('/'), b = c.length > 1 ? Number(c[1]) : 32, n = egV4(c[0]), s = Math.pow(2, 32 - b);
    if (v < 0 ? c[0].toLowerCase() == ip.toLowerCase() && (c.length == 1 || c[1] == '128') : n >= 0 && b >= 0 && b <= 32 && Math.floor(v / s) == Math.floor(n / s)) return true;
  }
  return false;
}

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

function egOn(x, r) {
  return GUARD.skip.indexOf(r) < 0 && (x.m[r] == 'log' || x.m[r] == 'block');
}

// One log line: g block | would | err, r the rule(s), ip, h host, u path, ua user agent, v version.
function egLog(x, g, r) {
  var q = x.e.request;
  console.log(JSON.stringify({ g: g, r: r, ip: x.ip, h: (q.headers.host || {}).value, u: q.uri.slice(0, 200), ua: x.ua.slice(0, 200), v: GUARD.version }));
}

// A rule matched. Switch block: refuse with one log line. log: label it, and log at the end. off: nothing.
function egHit(x, r) {
  if (!egOn(x, r)) return null;
  if (x.m[r] == 'block') {
    egLog(x, 'block', r);
    return egNo(403);
  }
  x.w.push(r);
  x.l.push(r);
  return null;
}

// Labels a declared AI agent or script library (ai:<name>, script:<name>) by a whole token of the user
// agent: never refused. Tokens are split on space, tab, ; ( ) and / without a regex (see egPath): a regex
// split of a browser's user agent alone went over CloudFront's limit.
function egNames(x, n) {
  var t = x.ua.toLowerCase(), s = '\t;()/';
  for (var j = 0; j < 5; j++) t = t.split(s[j]).join(' ');
  t = t.split(' ');
  for (var k in n) {
    for (var i = 0; i < t.length; i++) {
      if (n[k].indexOf(t[i]) >= 0 && x.l.indexOf(k + ':' + t[i]) < 0) x.l.push(k + ':' + t[i]);
    }
  }
}

async function edgeGuard(e) {
  // own: a private site, which lets in only its own list. S: the header that carries the labels to the site;
  // CloudFront reserves names such as X-Edge-* and answers 502 to a request that carries one (README).
  var q = e.request, h = q.headers, G = GUARD, own = G.profile == 'private', S = 'x-guard-signals';
  try {
    // A visitor's own x-guard-signals is never trusted.
    delete h[S];
    if (G.only.length && G.only.indexOf(q.uri) < 0) return egNo(404);
    if (G.profile == 'off') return null;
    var ip = e.viewer.ip, post = q.method == 'POST';
    // The reads start together; a failed read counts as a missing key.
    var rc = egGet(G.cfg), rb = egGet('ban:' + ip), ra = own ? egGet('allow:' + G.allow) : null;
    var rn = post ? egGet('names') : null;
    var cfg = await rc, ban = await rb, allow = await ra;
    var ua = h['user-agent'] ? h['user-agent'].value : '';
    cfg = cfg || {};
    // x: the request's state. m: the switches. When cfg can't be read only probes are refused, as AWS's
    // firewall does; no bans, no trusted list.
    var x = { e: e, ip: ip, ua: ua, m: cfg.m || { probe: 'block' }, w: [], l: [] }, no = null;
    if (egIn(ip, cfg.trust)) return null;
    // A private site refuses every address not on its list, and refuses when the list can't be read.
    if (own && !egIn(ip, allow)) {
      egLog(x, 'block', 'private');
      return egNo(403);
    }
    if (ban > Date.now() / 1000) no = egHit(x, 'ban');
    var path = egPath(q.uri);
    if (!no && new RegExp('(?:' + G.patterns.join(')|(?:') + ')').test(path)) no = egHit(x, 'probe');
    // cfg.scan: each name is looked for anywhere in the path with a / added at its end, so ".sql/" is the end
    // of a file's name and "/.env" the start of one. A text search, no regex (see egPath). /.well-known is the
    // one hidden folder a site serves.
    path = (path + '/').replace('/.well-known/', '/');
    if (!no && (cfg.scan || []).some(function (d) {
      return path.indexOf(d) >= 0;
    })) no = egHit(x, 'scan');
    if (!no && ua.charAt(0) == '"') no = egHit(x, 'ua_quote');
    if (no) return no;
    // Chrome's version in the user agent against sec-ch-ua: label only, whatever its switch says.
    var cv = /Chrome\/(\d+)/.exec(ua), sv = /"Chromium";v="(\d+)"/.exec((h['sec-ch-ua'] || {}).value);
    if (cv && sv && cv[1] != sv[1] && egOn(x, 'ch_mismatch')) x.l.push('ch_mismatch');
    var nm = await rn;
    if (nm) egNames(x, nm);
    if (x.w.length) egLog(x, 'would', x.w.join(','));
    if (x.l.length) h[S] = { value: x.l.join(',') };
    return null;
  } catch (err) {
    // The guard failed: a public site goes on to its own logic, a private site refuses. The only-paths check
    // ran before anything that can fail.
    delete h[S];
    console.log(JSON.stringify({ g: 'err', e: String(err).slice(0, 200), v: G.version }));
    return own ? egNo(403) : null;
  }
}
