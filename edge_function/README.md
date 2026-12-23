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
- The guard's budget is 4,900 bytes after compaction (leading spaces, whole-line
  `//` comments and blank lines removed), so comments and indentation are free.
  It includes the site's own settings (`only_paths`, header names), so a site
  that uses them all is the one that reaches it first; test T11 renders it.
  A function is at most 10,240 bytes; the plan fails before either is passed.
- CloudFront refuses syntax Node accepts, and Node has none of its limits; the
  tests check what can be checked here:
  - No `await` inside a call's arguments (`f(await x)`), and `async` only on
    top-level functions: the parser refuses both.
  - One request's regex work is capped, the guard and the site logic together.
    Past the cap the function ends with `RangeError: Regex execute instruction
    limit exceeded` (no `try` catches it), and the visitor gets an error. Each
    match costs far more than the text scanned: a regex `split` of a browser's
    user agent went over alone. So no regex runs once per character, token or
    escape of the request; use `split`, `indexOf` and loops.
  - All of one request's work is capped too (`RangeError: Instruction limit
    exceeded`): a loop over 333 escapes in a path went over. Prefer one native
    call, as `egPath` does with `decodeURIComponent`, to a loop over the input.
  - CloudFront reserves some header names (`X-Edge-*`, `X-Cache`, `X-Real-IP`
    and more) and answers 502 to a request a function adds one to. TestFunction
    accepts them, so infra-shared's self-test alone can't show it: the first
    label header, `x-edge-signals`, failed every labelled request on prod for 12
    minutes on 2026-12-23. `run()` in the tests checks every result's headers.
    An address on the trusted list skips the guard, so a check from one proves
    nothing about it: read `FunctionValidationErrors` after a release.

Stacks load this module, and `static_site`, at `?ref=edge-stable`. A guard
change goes to `main`; infra-shared's self-test runs it in CloudFront's runtime;
then `edge-stable` moves to that commit.

Tests, in Node (not CloudFront's runtime):

```bash
node --test terraform/modules/edge_function/guard.test.mjs
```

`render.mjs` builds the function's text as `main.tf` does, for the tests and the
replay (`replay.mjs`); a change to the rendering in one is made in the other.
