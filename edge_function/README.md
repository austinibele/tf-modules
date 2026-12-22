# edge_function

One CloudFront viewer-request function: the shared edge guard, then the origin
secret, then the site's own logic. Plan: CRM
`docs/plans/2026-12-22_0936_shared-edge-guard-function.md`.

- `guard.js` is the guard and `wrapper.js` the entry point. `main.tf` renders
  them with the guard's settings, the probe patterns from `edge_rules` and the
  site's `handler_code`, which defines `siteHandler(event)`.
- Lists, switches and bans are keys in the account's key value store, written
  by infra-shared (`edge_guard_config.tf`) and the `waf-probe-ban` job. A change
  to them needs no deploy. Whether a site is private is an input here, never a
  store key.
- With `guard = "off"`, no `origin_verify` and no `only_paths`, the code is
  `handler_code` unchanged.
- The guard's budget is 4,700 bytes after compaction (leading spaces, whole-line
  `//` comments and blank lines removed), so comments and indentation are free.
  A function is at most 10,240 bytes; the plan fails before either is passed.

Stacks load this module, and `static_site`, at `?ref=edge-stable`. A guard
change goes to `main`; infra-shared's self-test runs it in CloudFront's runtime;
then `edge-stable` moves to that commit.

Tests, in Node (not CloudFront's runtime):

```bash
node --test terraform/modules/edge_function/guard.test.mjs
```

`render.mjs` builds the function's text as `main.tf` does, for the tests and the
replay (`replay.mjs`); a change to the rendering in one is made in the other.
