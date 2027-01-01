// Retain origin proof even if the optional classification store isn't available.
async function handler(e) {
  var q = e.request, h = q.headers, ip = (e.viewer || {}).ip;
  delete h['x-guard-signals'];
  delete h['x-guard-viewer-ip'];
  delete h['x-guard-cohort'];
  if (EG_ONLY.indexOf(q.uri) < 0) return egNo(404); // @only
  var names = EG_ORIGIN.header_names, i;
  for (i = 0; i < names.length; i++) delete h[names[i]];
  if (ip) h['x-guard-viewer-ip'] = {value:ip};
  try {
    var v = await kvs.get(EG_ORIGIN.key);
    if (v) for (i = 0; i < names.length; i++) h[names[i]] = {value:v};
  } catch (err) {
    console.log(JSON.stringify({g:'err',r:'origin',v:EG_VERSION}));
  }
  var u = h['user-agent'], ua = u && !u.multiValue && u.value.length <= 1024 ? u.value : '', l = [];
  var ch = h['sec-ch-ua'];
  if (ua && ch && !ch.multiValue && ch.value.length <= 512) {
    var cv = /(?:^| )Chrome\/(\d{1,4})(?:[. ]|$)/.exec(ua);
    var sv = /"Chromium";v="(\d{1,4})"/.exec(ch.value);
    if (cv && sv && cv[1] != sv[1]) l.push('ch_mismatch');
  }
  if (q.method == 'POST' && u && (u.multiValue || u.value.length > 1024)) l.push('names_incomplete');
  if (ua && q.method == 'POST') {
    var n = await egGet('index:alb');
    if (!n || n.v != 1 || !n.t || typeof n.t != 'object') {
      console.log(JSON.stringify({g:'err',r:'names',v:EG_VERSION}));
    } else {
      var t = ua.toLowerCase(), j = '\t;()/';
      for (i = 0; i < 5; i++) t = t.split(j[i]).join(' ');
      t = t.split(' ', 65);
      if (t.length > 64) l.push('names_incomplete');
      else for (i = 0; i < t.length && l.length < 8; i++) {
        var r = n.t[t[i]];
        if (r === 1 || r === 2) {
          var label = (r === 1 ? 'ai:' : 'script:') + t[i];
          if (l.indexOf(label) < 0) l.push(label);
        }
      }
    }
  }
  if (l.length) {
    h['x-guard-signals'] = {value:l.join(',')};
    console.log(JSON.stringify({g:'signal',r:l.join(','),v:EG_VERSION}));
  }
  return siteHandler(e);
}
