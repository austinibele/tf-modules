locals {
  resource_prefix    = coalesce(var.name_prefix, var.name)
  metric_name_prefix = coalesce(var.metric_name_prefix, var.name)
  log_group_name     = coalesce(var.log_group_name, "aws-waf-logs-${local.resource_prefix}")

  create_trusted_ip_set = var.trusted_ip_set_arn == null && length(var.trusted_ip_cidrs) > 0
  trusted_ip_set_arn = var.trusted_ip_set_arn != null ? var.trusted_ip_set_arn : (
    local.create_trusted_ip_set ? aws_wafv2_ip_set.trusted[0].arn : null
  )
  trusted_ips_enabled = local.trusted_ip_set_arn != null
  bypass_enabled      = length(var.bypass_header_values) > 0

  # Verbatim from the plan's Invalid client-identity header policy (183 chars).
  invalid_identity_regex = "^\\s*(localhost(\\.localdomain)?|0(\\.[0-9]{1,3}){3}|127(\\.[0-9]{1,3}){1,3}|2130706433|0x7f000001|0177\\.0\\.0\\.1|::1|\\[::1\\]|0:0:0:0:0:0:0:1|::ffff:127(\\.[0-9]{1,3}){3}|::ffff:7f00:1)\\s*$"

  identity_second_headers = [
    "x-real-ip",
    "x-client-ip",
    "true-client-ip",
    "x-originating-ip",
    "x-azure-clientip",
    "x-azure-socketip",
  ]

  # Probe patterns live in edge_rules, which the edge guard reads too (CRM plan
  # docs/plans/2026-12-22_0936_shared-edge-guard-function.md, item 1.1).
  path_patterns_impossible = module.edge_rules.path_patterns_impossible
  path_patterns_remainder  = module.edge_rules.path_patterns_remainder

  traversal_regex = "(^|/)\\.\\.(/|$)"

  static_extension_regex = "\\.(css|js|mjs|map|woff|woff2|ttf|eot|png|jpg|jpeg|gif|webp|svg|ico|avif)$"

  path_remainder_rule_enabled = var.path_block_mode == "impossible_only"
  probe_paths_enabled         = length(var.probe_patterns) > 0

  # One count rule (only when an entry spares hosts) and one block rule per
  # label_blocks entry, in pairs from priority 101. The count rule adds the
  # exempt label that the block rule checks, which keeps each statement within
  # the nesting depth the other rules already use.
  label_block_rules = [
    for index, entry in var.label_blocks : merge(entry, {
      exempt_priority = local.priority.label_blocks + 2 * index
      block_priority  = local.priority.label_blocks + 2 * index + 1
      exempt_label    = "label-block-exempt:${entry.name}"
      host_regex      = "^(${join("|", [for host in entry.except_hosts : replace(host, ".", "\\.")])})$"
    })
  ]

  # Every rate_based_statement in main.tf: HardDynamicRate and SoftDynamicRate, StaticObservationRate,
  # RateLimitBetterAuth and ReadGuardSpeed, each when on, and one per host_path_rate_limits entry. AWS allows 10
  # in one web ACL; the precondition on aws_wafv2_web_acl.this fails the plan above that, where AWS would fail
  # the apply.
  rate_based_rule_limit = 10
  rate_based_rule_count = (var.dynamic_rate_rules_enabled ? 2 : 0) + (var.static_observation_rule_enabled ? 1 : 0) + (var.better_auth_rate_enabled ? 1 : 0) + (local.read_guard_speed_enabled ? 1 : 0) + length(var.host_path_rate_limits)

  priority = {
    trusted_ips          = 10
    host_ip_allowlist    = 11 # one per entry, 11 to 19
    internal_webhooks    = 20
    probe_ban            = 21
    header_compound      = 30
    header_xff_only      = 40
    high_confidence_path = 50
    path_remainder_count = 60
    traversal            = 70
    amazon_ip_reputation = 80
    common_rule_set      = 90
    sqli                 = 100
    label_blocks         = 101 # two per entry, 101 to 108
    known_bad_inputs     = 110
    hard_dynamic_rate    = 120
    soft_dynamic_rate    = 130
    static_observation   = 140
    better_auth_rate     = 150
    host_path_rate       = 160 # one per entry, 160 to 169

    # Read guard, 200 to 209 reserved.
    read_guard_own             = 200
    read_guard_crawler         = 201
    read_guard_script_shape    = 202
    read_guard_browser_headers = 203
    read_guard_volume          = 204
    read_guard_speed           = 205
    read_guard_fake_chrome     = 206
    read_guard_cloud_browser   = 207
  }

  # Read guard (variables.tf "Read guard"). Every piece hangs on read_guard_enabled, which reads no sensitive
  # input, so it can drive for_each.
  read_guard_enabled         = var.read_guard_host != null
  read_guard_own_enabled     = local.read_guard_enabled && var.read_guard_own_header_name != null
  read_guard_crawler_enabled = local.read_guard_enabled && length(var.read_guard_crawler_lists) > 0
  read_guard_speed_enabled   = local.read_guard_enabled && var.read_guard_speed_limit != null

  read_guard_cloud_browser_enabled = local.read_guard_enabled && length(var.read_guard_cloud_asns) > 0

  read_guard_verified_label = "readguard:crawler:verified"

  # One address set per crawler list and address family, keyed "<list>-ipv4" / "<list>-ipv6".
  read_guard_crawler_sets = {
    for pair in setproduct(keys(var.read_guard_crawler_lists), ["ipv4", "ipv6"]) : "${pair[0]}-${pair[1]}" => {
      list        = pair[0]
      family      = pair[1]
      version     = upper(pair[1])
      agent_regex = var.read_guard_crawler_lists[pair[0]]
    } if local.read_guard_enabled
  }

  read_guard_blocked_crawler_regex = length(var.read_guard_blocked_crawler_names) > 0 ? join("|", [for crawler in var.read_guard_blocked_crawler_names : replace(crawler, ".", "\\.")]) : null

  # The paths below are matched percent-decoded.
  # The directory's profile page: /perfil/<slug>, with or without the closing slash, or its index.html.
  read_guard_profile_page_regex = "^/perfil/[^/]+/?(index\\.html)?$"
  # Every path that returns a profile's data: the page; its page data, which the site's own links load (index.txt,
  # __next._full.txt, __next.perfil.<...>.__PAGE__.txt; not __next._tree.txt, which holds only the page's layout);
  # the profile list API; and one profile from the API.
  read_guard_profile_data_regex = "^/perfil/[^/]+/?(index\\.(html|txt)|__next\\.(_full|[^/]*__PAGE__)\\.txt)?$|^/api/v1/profiles(/[^/]+)?/?$"
  # A browser's user agent: Mozilla/ first and a browser engine token. Matched after lowercasing.
  read_guard_browser_agent_regex = "^mozilla/.*(chrome|safari|firefox|edg|opr)/"
  # Words that put a browser-like user agent outside "a browser that names no crawler".
  read_guard_crawler_word_regex = "bot|crawl|spider|scrap|fetch|archiv|externalhit|-user|google|lighthouse|headless"
  # Chrome 100 or newer, or a browser built on it. Matched after lowercasing.
  read_guard_chrome_agent_regex = "^mozilla/.*chrome/[1-9][0-9][0-9]\\."
  # A crawler word, or an Android app's built-in browser: an old one may leave out headers Chrome sends.
  read_guard_not_chrome_agent_regex = "${local.read_guard_crawler_word_regex}|; wv\\)|version/4\\.0"
  # JA4 of TLS 1.3 with a server name, Chrome's 15 ciphers (their hash), any number of extensions, and HTTP/1.1 as
  # the only protocol offered. Chrome itself reads t13d15<n>h2_8daaf6152771_.
  read_guard_fake_chrome_ja4_regex = "^t13d15[0-9][0-9]h1_8daaf6152771_"
}
