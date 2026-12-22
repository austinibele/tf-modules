// The function's entry point: the guard, then the origin secret, then the site's own logic (siteHandler).
// With no store or a failed read the header is left off, and the load balancer's firewall decides,
// as infra-shared's origin-verify function does.
async function handler(e) {
  var no = await edgeGuard(e), O = ORIGIN_VERIFY;
  if (no) return no;
  if (O) {
    try {
      var v = await kvs.get(O.key);
      for (var i = 0; i < O.header_names.length; i++) e.request.headers[O.header_names[i]] = { value: v };
    } catch (err) {
      // No header.
    }
  }
  return siteHandler(e);
}
