// Mandatory route and private controls precede observations. No optional rule can deny a request.
async function handler(e) {
  var q = e.request, h = q.headers, ip = (e.viewer || {}).ip;
  delete h['x-guard-signals'];
  delete h['x-guard-viewer-ip'];
  delete h['x-guard-cohort'];
  if (EG_ONLY.indexOf(q.uri) < 0) return egNo(404); // @only
  var rc = egGet(EG_CFG), rb = egGet('ban:' + ip);
  var c = await rc, ban = await rb;
  var ok = c && c.v == 1 && Array.isArray(c.trust) && c.m;
  var trusted = ok && (c.trust.indexOf(ip + '/32') >= 0 || c.trust.indexOf(ip + '/128') >= 0);
  if (!trusted) { // @private
    if (!ip) return egNo(403); // @private
    var allow = await egGet(EG_ALLOW); // @private
    if (!Array.isArray(allow) || !egIn(ip, allow)) return egNo(403); // @private
  } // @private
  if (!ok) {
    console.log(JSON.stringify({g:'err',r:'settings',v:EG_VERSION}));
  } else if (!trusted) {
    var l = [];
    if (c.m.probe && c.m.probe != 'off' && EG_PROBE.test(egPath(q.uri))) l.push('probe');
    if (c.m.ban && c.m.ban != 'off' && ban > Date.now() / 1000) l.push('ban');
    if (l.length) console.log(JSON.stringify({g:'would',r:l.join(','),v:EG_VERSION}));
  }
  return siteHandler(e);
}
