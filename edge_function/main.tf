# -----------------------------------------------------------------------------
# One viewer-request function: the edge guard, then the origin secret, then the
# site's own logic (handler_code, which defines siteHandler).
#
# The guard (guard.js) and the entry point (wrapper.js) are written once, here;
# a stack passes only its own logic and settings. Lists, switches and bans are
# keys in the account's key value store (infra-shared edge_guard_config.tf), so
# a change to them needs no deploy. Whether a site is private is compiled in:
# a deleted key or a failed read never opens it.
#
# guard off, no origin_verify and no only_paths: handler_code is emitted
# unchanged, so a function moved into this module sees no change.
#
# render.mjs builds the same text for the tests and the replay; a change to the
# rendering here is made there too.
# Plan: CRM docs/plans/2026-12-22_0936_shared-edge-guard-function.md, item 1.2.
# -----------------------------------------------------------------------------

module "edge_rules" {
  source = "../edge_rules"
}

locals {
  passthrough = var.guard == "off" && var.origin_verify == null && length(var.only_paths) == 0

  guard_source   = file("${path.module}/guard.js")
  wrapper_source = file("${path.module}/wrapper.js")
  patterns       = module.edge_rules.path_patterns

  # Two functions with the same version run the same guard: nobody raises a number by hand.
  legacy_version = substr(sha256(join("\n", [local.guard_source, local.wrapper_source, jsonencode(local.patterns)])), 0, 8)
  guard_version  = var.profile == "current" ? local.legacy_version : substr(sha256(join("\n", [var.profile, local.profile_code, local.handler_compact])), 0, 8)

  # The patterns as one regular expression. Nearly all begin with (^|/): written once, a path is tried against
  # them only after a slash. split and join, because replace() reads a "/" as the mark of a pattern.
  probe_start = "(^|/)"
  probe = join("\\/", split("/", join("|", concat(
    ["${local.probe_start}(${join("|", [for p in local.patterns : substr(p, length(local.probe_start), -1) if startswith(p, local.probe_start)])})"],
    [for p in local.patterns : p if !startswith(p, local.probe_start)],
  ))))

  settings = join(", ", compact([
    "EG_VERSION = ${jsonencode(local.guard_version)}",
    "EG_CFG = ${jsonencode(var.config_key)}",
    "EG_PROBE = /${local.probe}/",
    var.guard == "private" ? "EG_ALLOW = ${jsonencode("allow:${coalesce(var.private_allowlist, "missing")}")}" : "",
    length(var.only_paths) > 0 ? "EG_ONLY = ${jsonencode(var.only_paths)}" : "",
    var.origin_verify == null ? "" : "EG_ORIGIN = ${jsonencode(var.origin_verify)}",
  ]))

  # A line tagged "// @<setting>" is only in the functions that use that setting: code a site never runs would
  # still be loaded each time it starts. "none" keeps the pattern valid when every setting is in use.
  unused_tags = join("|", compact([
    "none",
    var.guard == "private" ? "" : "private",
    length(var.only_paths) > 0 ? "" : "only",
    var.origin_verify == null ? "origin" : "",
    var.guard == "off" ? "" : "off",
  ]))

  handler_source = var.handler_code == null || var.handler_code == "" ? "function siteHandler(event) {\n  return event.request;\n}\n" : var.handler_code

  # Compact: leading spaces and tabs, whole-line // comments and blank lines removed. Text holding a
  # backtick (a template literal, whose lines are data) is left as it is.
  engine_text    = replace(replace("${local.guard_source}\n${local.wrapper_source}", "/(?m)^.*// @(${local.unused_tags})\\n/", ""), "/(?m) *// @[a-z]+$/", "")
  engine_compact = replace(replace(replace(local.engine_text, "/(?m)^[ \\t]+/", ""), "/(?m)^//[^\\n]*\\n/", ""), "/\\n\\n+/", "\n")
  handler_compact = (
    strcontains(local.handler_source, "`") ? local.handler_source :
    replace(replace(replace(local.handler_source, "/(?m)^[ \\t]+/", ""), "/(?m)^//[^\\n]*\\n/", ""), "/\\n\\n+/", "\n")
  )

  store_import = var.store_arn == null ? "var kvs = null;" : "import cf from 'cloudfront';\nvar kvs = cf.kvs();"
  legacy_part = join("\n", [
    local.store_import,
    "var ${local.settings};",
    local.engine_compact,
  ])

  # Keep the legacy source byte-for-byte stable. Reuse its JSON reader, mandatory access
  # helpers and (site only) exact path normalization without loading the six-rule engine.
  profile_helpers = split(var.profile == "alb" ? "// The first b bits" : "// One log line:", local.guard_source)[0]
  profile_entry   = file("${path.module}/${var.profile == "alb" ? "alb" : "site"}.js")
  profile_text    = replace(replace("${local.profile_helpers}\n${local.profile_entry}", "/(?m)^.*// @(${local.unused_tags})\\n/", ""), "/(?m) *// @[a-z]+$/", "")
  profile_compact = replace(replace(replace(local.profile_text, "/(?m)^[ \\t]+/", ""), "/(?m)^//[^\\n]*\\n/", ""), "/\\n\\n+/", "\n")
  profile_settings = join(", ", compact([
    var.profile == "site" ? "EG_CFG = ${jsonencode(var.config_key == "cfg" ? "cfg:site" : var.config_key)}" : "",
    var.profile == "site" ? "EG_PROBE = /${local.probe}/" : "",
    var.guard == "private" ? "EG_ALLOW = ${jsonencode("allow:${coalesce(var.private_allowlist, "missing")}")}" : "",
    length(var.only_paths) > 0 ? "EG_ONLY = ${jsonencode(var.only_paths)}" : "",
    var.origin_verify == null ? "" : "EG_ORIGIN = ${jsonencode(var.origin_verify)}",
  ]))
  profile_code = join("\n", ["var ${local.profile_settings};", local.profile_compact])
  guard_part   = var.profile == "current" ? local.legacy_part : "${local.store_import}\nvar EG_VERSION = ${jsonencode(local.guard_version)};\n${local.profile_code}"
  code         = local.passthrough ? local.handler_source : "${local.guard_part}\n${local.handler_compact}"

  # Bytes, not characters: base64 without padding has exactly ceil(4n/3) characters for n bytes.
  code_bytes       = floor(length(replace(base64encode(local.code), "=", "")) * 3 / 4)
  guard_part_bytes = floor(length(replace(base64encode(local.guard_part), "=", "")) * 3 / 4)

  profile_label = var.profile == "current" ? var.guard : "${var.profile} ${var.guard}"
  comment       = local.passthrough ? var.comment : substr(trimsuffix("edge guard ${local.guard_version} ${local.profile_label}; ${var.comment}", "; "), 0, 128)
}

resource "aws_cloudwatch_log_group" "this" {
  count = var.guard == "off" ? 0 : 1

  name              = "/aws/cloudfront/function/${var.name}"
  retention_in_days = var.log_retention_days
  tags              = var.tags
}

resource "aws_cloudfront_function" "this" {
  name                         = var.name
  runtime                      = "cloudfront-js-2.0"
  comment                      = local.comment
  publish                      = true
  code                         = local.code
  key_value_store_associations = var.store_arn == null ? [] : [var.store_arn]

  # The log group exists before the first request can write to it.
  depends_on = [aws_cloudwatch_log_group.this]

  lifecycle {
    precondition {
      condition = var.profile == "current" || (
        var.profile == "alb" ? (var.origin_verify != null && var.guard == "public") : (var.origin_verify == null && var.guard != "off")
      )
      error_message = "ALB requires a public guard with origin verification. Site requires a public or private guard without an ALB proof."
    }

    precondition {
      condition     = local.code_bytes <= 10240
      error_message = "${var.name}: the rendered function is ${local.code_bytes} bytes; CloudFront's limit is 10,240. Shorten the site's logic, or move its lists to store keys."
    }

    precondition {
      condition     = local.passthrough || local.guard_part_bytes <= 4500
      error_message = "${var.name}: the guard part is ${local.guard_part_bytes} bytes, over its budget of 4,500. Loading the code is most of what the guard costs a quiet site (README, bench.mjs)."
    }

    precondition {
      condition     = var.guard != "private" || (var.private_allowlist != null && var.store_arn != null)
      error_message = "${var.name}: guard private needs private_allowlist and store_arn."
    }

    precondition {
      condition     = local.passthrough || var.store_arn != null || (var.guard == "off" && var.origin_verify == null)
      error_message = "${var.name}: the guard and origin_verify read the store, so store_arn is required."
    }

    precondition {
      condition     = !local.passthrough || (var.handler_code != null && var.handler_code != "")
      error_message = "${var.name}: with guard off, no origin_verify and no only_paths, handler_code is the whole function and is required."
    }

    precondition {
      condition = local.passthrough || (
        strcontains(local.handler_source, "function siteHandler(") &&
        !strcontains(local.handler_source, "function handler(") &&
        !strcontains(local.handler_source, "import cf")
      )
      error_message = "${var.name}: handler_code must define siteHandler(event), and neither handler nor the store import: the module writes both and provides kvs."
    }
  }
}
