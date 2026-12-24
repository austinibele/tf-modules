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
- Less code is the point. On a site that has not had a visitor lately CloudFront
  loads the function first, and that is most of what the guard costs there: on
  2026-12-24 quiet sites used 65 to 94% of CloudFront's time limit, the busy one
  38%, and a function that answered 404 before its first store read still used 52
  to 94%. Shorter names save bytes and no time; less code saves both.
  - Measure a change with `bench.mjs`: bytes and time against an earlier commit,
    in two engines without a JIT. Read the ratio, never the microseconds.
  - A line of `guard.js` or `wrapper.js` that ends in `// @private`, `// @only`,
    `// @origin` or `// @off` is only in the functions that use that setting.
  - The trusted list (`cfg.trust`) takes single addresses, compared as text. Ranges
    work on a private site's list, whose code only private sites carry.
  - A long list is one store key per lookup, never a value to search: `net:<a.b>`
    holds the third numbers of the listed `a.b.*.0/24` networks, so 59,000 of them
    cost each request one read. A short list of words is one text
    (`cfg.scan_names`), smaller than a JSON list.
  - The guard's budget is 4,500 bytes after compaction (tags, leading spaces,
    whole-line `//` comments and blank lines removed), with every setting in use;
    test T11 renders it. A function is at most 10,240 bytes. The plan fails before
    either is passed.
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

The store changes before the sites' guards do, so a new form of a value gets a new
name (`scan_names` after `scan`). A guard that reads the old name then finds
nothing and lets everyone through; reading the new form under the old name, it
would refuse everyone.

Tests, in Node (not CloudFront's runtime):

```bash
node --test terraform/modules/edge_function/guard.test.mjs
```

A change that should decide nothing differently: random requests through both
versions, every difference printed (none is a pass).

```bash
node terraform/modules/edge_function/bench.mjs --decisions 200000 --against <commit>
```

Size and speed against an earlier commit (about 20 seconds):

```bash
node terraform/modules/edge_function/bench.mjs --against <commit>
```

`render.mjs` builds the function's text as `main.tf` does, for the tests and the
replay (`replay.mjs`); a change to the rendering in one is made in the other.
