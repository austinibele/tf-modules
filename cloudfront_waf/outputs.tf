output "web_acl_arn" {
  description = "ARN of the CloudFront-scope Web ACL."
  value       = aws_wafv2_web_acl.this.arn
}

output "log_group_name" {
  description = "CloudWatch log group receiving WAF logs."
  value       = aws_cloudwatch_log_group.waf.name
}

output "log_group_arn" {
  description = "ARN of the CloudWatch log group receiving WAF logs."
  value       = aws_cloudwatch_log_group.waf.arn
}

output "probe_ban_ip_sets" {
  description = "The probe-ban IP sets as { ipv4 = { arn, id, name }, ipv6 = { ... } }, or null when probe_ban_enabled is false."
  value = var.probe_ban_enabled ? {
    for version, set in aws_wafv2_ip_set.probe_ban : version => { arn = set.arn, id = set.id, name = set.name }
  } : null
}

output "read_guard" {
  description = "The read guard as { host, own_rule, verified_label, crawler_sets = { <list> = { ipv4 = { arn, id, name }, ipv6 = { ... } } }, volume_sets = { ipv4 = { arn, id, name }, ipv6 = { ... } } }, or null when read_guard_host is null. own_rule is null when ReadGuardOwn is not created. In the firewall log the label appears with the ACL's namespace in front, awswaf:<account>:webacl:<name>:<verified_label>."
  value = local.read_guard_enabled ? {
    host           = var.read_guard_host
    own_rule       = local.read_guard_own_enabled ? "ReadGuardOwn" : null
    verified_label = local.read_guard_verified_label
    crawler_sets = {
      for list in keys(var.read_guard_crawler_lists) : list => {
        for family in ["ipv4", "ipv6"] : family => {
          arn  = aws_wafv2_ip_set.read_guard_crawler["${list}-${family}"].arn
          id   = aws_wafv2_ip_set.read_guard_crawler["${list}-${family}"].id
          name = aws_wafv2_ip_set.read_guard_crawler["${list}-${family}"].name
        }
      }
    }
    volume_sets = {
      for family, set in aws_wafv2_ip_set.read_guard_volume : family => { arn = set.arn, id = set.id, name = set.name }
    }
  } : null
}

output "rule_actions" {
  description = "Rule name to action mode for plan review. omitted means the rule is not created."
  value = merge({
    AllowTrustedIPs                       = local.trusted_ips_enabled ? "allow" : "omitted"
    AllowInternalWebhooks                 = local.bypass_enabled ? "allow" : "omitted"
    BlockProbeBan                         = var.probe_ban_enabled ? "block" : "omitted"
    InvalidClientIdentityCompound         = var.header_rules_enabled ? var.header_compound_action : "omitted"
    InvalidClientIdentityXffOnly          = var.header_rules_enabled ? var.header_xff_only_action : "omitted"
    HighConfidencePath                    = var.path_rule_action
    HighConfidencePathRemainder           = local.path_remainder_rule_enabled ? "count" : "omitted"
    Traversal                             = var.traversal_rule_enabled ? var.traversal_action : "omitted"
    AWSManagedRulesAmazonIpReputationList = var.enable_amazon_ip_reputation ? (var.amazon_ip_reputation_override_count ? "count" : "none") : "omitted"
    AWSManagedRulesCommonRuleSet          = var.enable_common_rule_set ? (var.common_rule_set_override_count ? "count" : "none") : "omitted"
    AWSManagedRulesSQLiRuleSet            = var.enable_sqli ? (var.sqli_override_count ? "count" : "none") : "omitted"
    AWSManagedRulesKnownBadInputsRuleSet  = var.enable_known_bad_inputs ? (var.known_bad_inputs_override_count ? "count" : "none") : "omitted"
    HardDynamicRate                       = var.dynamic_rate_rules_enabled ? var.hard_rate_action : "omitted"
    SoftDynamicRate                       = var.dynamic_rate_rules_enabled ? var.soft_rate_action : "omitted"
    StaticObservationRate                 = var.static_observation_rule_enabled ? "count" : "omitted"
    RateLimitBetterAuth                   = var.better_auth_rate_enabled ? var.better_auth_rate_action : "omitted"
    ReadGuardOwn                          = local.read_guard_own_enabled ? "allow" : "omitted"
    ReadGuardCrawler                      = local.read_guard_crawler_enabled ? "count" : "omitted"
    ReadGuardScriptShape                  = local.read_guard_enabled ? var.read_guard_actions.script_shape : "omitted"
    ReadGuardBrowserHeaders               = local.read_guard_enabled ? var.read_guard_actions.browser_headers : "omitted"
    ReadGuardVolume                       = local.read_guard_enabled ? var.read_guard_actions.volume : "omitted"
    ReadGuardSpeed                        = local.read_guard_speed_enabled ? var.read_guard_actions.speed : "omitted"
    ReadGuardFakeChrome                   = local.read_guard_enabled ? var.read_guard_actions.fake_chrome : "omitted"
    ReadGuardCloudBrowser                 = local.read_guard_cloud_browser_enabled ? var.read_guard_actions.cloud_browser : "omitted"
  }, { for entry in var.host_ip_allowlists : "BlockHost-${entry.name}-UnlistedIPs" => "block" }, { for entry in var.host_path_rate_limits : "RateLimit-${entry.name}" => entry.action }, { for entry in var.label_blocks : "LabelBlock-${entry.name}" => "block" }, { for entry in var.label_blocks : "LabelBlockExempt-${entry.name}" => "count" if length(entry.except_hosts) > 0 })
}
