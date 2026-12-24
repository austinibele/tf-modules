// The function's entry point: the guard, then the origin secret, then the site's own logic (siteHandler).
// With no store or a failed read the header is left off, and the load balancer's firewall decides,
// as infra-shared's origin-verify function does.
async function handler(e) {
  var no = await edgeGuard(e);
  if (no) return no;
  try { // @origin
    var v = await kvs.get(EG_ORIGIN.key); // @origin
    for (var i = 0; i < EG_ORIGIN.header_names.length; i++) e.request.headers[EG_ORIGIN.header_names[i]] = { value: v }; // @origin
  } catch (err) { // @origin
    // No header.
  } // @origin
  return siteHandler(e);
}
