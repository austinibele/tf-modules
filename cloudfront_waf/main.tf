# WCU budget (Linux rule set intentionally omitted). Up to 1,500 is the base request price, 1,500 to 2,000
# the next tier.
#
# | Component                                                  |     WCU |
# | ---------------------------------------------------------- | ------: |
# | AWSManagedRulesCommonRuleSet                               |     700 |
# | AWSManagedRulesSQLiRuleSet                                 |     200 |
# | AWSManagedRulesAmazonIpReputationList                      |      25 |
# | AWSManagedRulesKnownBadInputsRuleSet (opt-in, off)         |   (200) |
# | Allow rules and the path rule without its probe set        |     ~60 |
# | Six optional watch rules (the *_enabled inputs), measured  |         |
# |   each removed alone: header compound 235, XFF-only 25,    |         |
# |   traversal 33, hard rate 97, soft rate 115, static 95     |    ~600 |
# | Per-host IP allowlist rules (host_ip_allowlists), each     |     ~15 |
# | Per-host path rate rules (host_path_rate_limits), each     |     ~25 |
# |   (an entry with hosts: one regex match, about +1;         |         |
# |   with method: one byte match, about +2)                   |         |
# | Probe path set in HighConfidencePath (probe_patterns)      |     ~65 |
# | Label blocks (label_blocks), each pair                     |  ~20-40 |
# | Probe ban rule (probe_ban_enabled)                         |      ~2 |
# | Read guard (read_guard_host) with infra-crm's 9 crawler    |         |
# |   lists, all eight rules (check-capacity)                  |    ~215 |
# | infra-crm prod, every option on, no read guard (measured)  |   1,708 |
# | infra-crm prod plus the read guard (measured 2026-12-04)   |   1,862 |
# | infra-crm prod without the six watch rules and the label   |         |
# |   blocks (check-capacity)                                  |   1,238 |
# | infra-crm prod as deployed 2026-12-23, with the eight      |         |
# |   read-guard rules (check-capacity; live measures 1,293)   |   1,304 |
#
# "measured" is AWS check-capacity on the rendered rule list.
#
# Do not add AWSManagedRulesLinuxRuleSet (200 WCU). Anonymous IP List and
# Common Bot Control are deferred (cost + WCU).

resource "aws_wafv2_web_acl" "this" {
  name  = var.name
  scope = "CLOUDFRONT"

  default_action {
    dynamic "allow" {
      for_each = var.default_action == "allow" ? [1] : []
      content {}
    }
    dynamic "block" {
      for_each = var.default_action == "block" ? [1] : []
      content {}
    }
  }

  challenge_config {
    immunity_time_property {
      immunity_time = var.challenge_immunity_time_seconds
    }
  }

  token_domains = length(var.token_domains) > 0 ? var.token_domains : null

  # ---------------------------------------------------------------------------
  # 10 — Trusted IPs
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = local.trusted_ips_enabled ? [1] : []
    content {
      name     = "AllowTrustedIPs"
      priority = local.priority.trusted_ips

      action {
        allow {}
      }

      statement {
        ip_set_reference_statement {
          arn = local.trusted_ip_set_arn
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-allowed-ips"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 11–19 — Per-host IP allowlists: block one host unless the source IP is
  # listed or the request carries that host's bypass header
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.host_ip_allowlists
    content {
      name     = "BlockHost-${rule.value.name}-UnlistedIPs"
      priority = local.priority.host_ip_allowlist + rule.key

      action {
        block {}
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = rule.value.host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                ip_set_reference_statement {
                  arn = aws_wafv2_ip_set.host_allowlist[rule.value.name].arn
                }
              }
            }
          }

          dynamic "statement" {
            for_each = rule.value.bypass_header_name != null ? [1] : []
            content {
              not_statement {
                statement {
                  byte_match_statement {
                    search_string         = var.host_ip_allowlist_bypass_values[rule.value.name]
                    positional_constraint = "EXACTLY"
                    field_to_match {
                      single_header {
                        name = rule.value.bypass_header_name
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-${rule.value.name}-host-allowlist"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 20 — Internal webhook bypass header
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = local.bypass_enabled ? [1] : []
    content {
      name     = "AllowInternalWebhooks"
      priority = local.priority.internal_webhooks

      action {
        allow {}
      }

      statement {
        dynamic "byte_match_statement" {
          for_each = length(var.bypass_header_values) == 1 && length(var.bypass_host_suffixes) == 0 ? [1] : []
          content {
            search_string         = var.bypass_header_values[0]
            positional_constraint = "EXACTLY"
            field_to_match {
              single_header {
                name = var.bypass_header_name
              }
            }
            text_transformation {
              priority = 0
              type     = "NONE"
            }
          }
        }

        dynamic "or_statement" {
          for_each = length(var.bypass_header_values) > 1 && length(var.bypass_host_suffixes) == 0 ? [1] : []
          content {
            dynamic "statement" {
              for_each = var.bypass_header_values
              content {
                byte_match_statement {
                  search_string         = statement.value
                  positional_constraint = "EXACTLY"
                  field_to_match {
                    single_header {
                      name = var.bypass_header_name
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "NONE"
                  }
                }
              }
            }
          }
        }

        dynamic "and_statement" {
          for_each = length(var.bypass_host_suffixes) > 0 ? [1] : []
          content {
            dynamic "statement" {
              for_each = length(var.bypass_header_values) == 1 ? [1] : []
              content {
                byte_match_statement {
                  search_string         = var.bypass_header_values[0]
                  positional_constraint = "EXACTLY"
                  field_to_match {
                    single_header {
                      name = var.bypass_header_name
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "NONE"
                  }
                }
              }
            }

            dynamic "statement" {
              for_each = length(var.bypass_header_values) > 1 ? [1] : []
              content {
                or_statement {
                  dynamic "statement" {
                    for_each = var.bypass_header_values
                    content {
                      byte_match_statement {
                        search_string         = statement.value
                        positional_constraint = "EXACTLY"
                        field_to_match {
                          single_header {
                            name = var.bypass_header_name
                          }
                        }
                        text_transformation {
                          priority = 0
                          type     = "NONE"
                        }
                      }
                    }
                  }
                }
              }
            }

            dynamic "statement" {
              for_each = length(var.bypass_host_suffixes) == 1 ? [1] : []
              content {
                byte_match_statement {
                  search_string         = lower(var.bypass_host_suffixes[0])
                  positional_constraint = "ENDS_WITH"
                  field_to_match {
                    single_header {
                      name = "host"
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }
            }

            dynamic "statement" {
              for_each = length(var.bypass_host_suffixes) > 1 ? [1] : []
              content {
                or_statement {
                  dynamic "statement" {
                    for_each = var.bypass_host_suffixes
                    content {
                      byte_match_statement {
                        search_string         = lower(statement.value)
                        positional_constraint = "ENDS_WITH"
                        field_to_match {
                          single_header {
                            name = "host"
                          }
                        }
                        text_transformation {
                          priority = 0
                          type     = "LOWERCASE"
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-internal-webhooks"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 21 — Probe ban: addresses the waf-probe-ban job listed after repeated
  # HighConfidencePath blocks. After the two allow rules (trusted IPs, internal
  # webhooks), so those are never banned. Anything else can be, including an
  # address in a host_ip_allowlists range or a NAT shared with a scanner;
  # deleting its row from the job's table lifts the ban on the next run.
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.probe_ban_enabled ? [1] : []
    content {
      name     = "BlockProbeBan"
      priority = local.priority.probe_ban

      action {
        block {}
      }

      statement {
        or_statement {
          statement {
            ip_set_reference_statement {
              arn = aws_wafv2_ip_set.probe_ban["ipv4"].arn
            }
          }
          statement {
            ip_set_reference_statement {
              arn = aws_wafv2_ip_set.probe_ban["ipv6"].arn
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-probe-ban"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 30 — Invalid client-identity (compound: XFF AND any second header)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.header_rules_enabled ? [1] : []
    content {
      name     = "InvalidClientIdentityCompound"
      priority = local.priority.header_compound

      action {
        dynamic "count" {
          for_each = var.header_compound_action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.header_compound_action == "block" ? [1] : []
          content {}
        }
      }

      statement {
        and_statement {
          statement {
            regex_pattern_set_reference_statement {
              arn = aws_wafv2_regex_pattern_set.invalid_identity.arn
              field_to_match {
                single_header {
                  name = "x-forwarded-for"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }
          statement {
            or_statement {
              dynamic "statement" {
                for_each = local.identity_second_headers
                content {
                  regex_pattern_set_reference_statement {
                    arn = aws_wafv2_regex_pattern_set.invalid_identity.arn
                    field_to_match {
                      single_header {
                        name = statement.value
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-invalid-identity-compound"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 40 — Invalid client-identity (XFF only)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.header_rules_enabled ? [1] : []
    content {
      name     = "InvalidClientIdentityXffOnly"
      priority = local.priority.header_xff_only

      action {
        dynamic "count" {
          for_each = var.header_xff_only_action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.header_xff_only_action == "block" ? [1] : []
          content {}
        }
      }

      statement {
        regex_pattern_set_reference_statement {
          arn = aws_wafv2_regex_pattern_set.invalid_identity.arn
          field_to_match {
            single_header {
              name = "x-forwarded-for"
            }
          }
          text_transformation {
            priority = 0
            type     = "LOWERCASE"
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-invalid-identity-xff"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 50 — High-confidence public paths (action-capable)
  # ---------------------------------------------------------------------------
  rule {
    name     = "HighConfidencePath"
    priority = local.priority.high_confidence_path

    action {
      dynamic "count" {
        for_each = var.path_rule_action == "count" ? [1] : []
        content {}
      }
      dynamic "block" {
        for_each = var.path_rule_action == "block" ? [1] : []
        content {}
      }
    }

    statement {
      dynamic "or_statement" {
        for_each = var.path_block_mode == "full" ? [1] : []
        content {
          statement {
            regex_pattern_set_reference_statement {
              arn = aws_wafv2_regex_pattern_set.paths_impossible.arn
              field_to_match {
                uri_path {}
              }
              text_transformation {
                priority = 0
                type     = "URL_DECODE"
              }
              text_transformation {
                priority = 1
                type     = "URL_DECODE"
              }
              text_transformation {
                priority = 2
                type     = "LOWERCASE"
              }
              text_transformation {
                priority = 3
                type     = "NORMALIZE_PATH"
              }
            }
          }
          statement {
            regex_pattern_set_reference_statement {
              arn = aws_wafv2_regex_pattern_set.paths_remainder.arn
              field_to_match {
                uri_path {}
              }
              text_transformation {
                priority = 0
                type     = "URL_DECODE"
              }
              text_transformation {
                priority = 1
                type     = "URL_DECODE"
              }
              text_transformation {
                priority = 2
                type     = "LOWERCASE"
              }
              text_transformation {
                priority = 3
                type     = "NORMALIZE_PATH"
              }
            }
          }
          dynamic "statement" {
            for_each = local.probe_paths_enabled ? [1] : []
            content {
              regex_pattern_set_reference_statement {
                arn = aws_wafv2_regex_pattern_set.paths_probe[0].arn
                field_to_match {
                  uri_path {}
                }
                text_transformation {
                  priority = 0
                  type     = "URL_DECODE"
                }
                text_transformation {
                  priority = 1
                  type     = "URL_DECODE"
                }
                text_transformation {
                  priority = 2
                  type     = "LOWERCASE"
                }
                text_transformation {
                  priority = 3
                  type     = "NORMALIZE_PATH"
                }
              }
            }
          }
        }
      }

      dynamic "regex_pattern_set_reference_statement" {
        for_each = var.path_block_mode == "impossible_only" ? [1] : []
        content {
          arn = aws_wafv2_regex_pattern_set.paths_impossible.arn
          field_to_match {
            uri_path {}
          }
          text_transformation {
            priority = 0
            type     = "URL_DECODE"
          }
          text_transformation {
            priority = 1
            type     = "URL_DECODE"
          }
          text_transformation {
            priority = 2
            type     = "LOWERCASE"
          }
          text_transformation {
            priority = 3
            type     = "NORMALIZE_PATH"
          }
        }
      }
    }

    visibility_config {
      cloudwatch_metrics_enabled = true
      metric_name                = "${local.metric_name_prefix}-high-confidence-path"
      sampled_requests_enabled   = var.sampled_requests_enabled
    }
  }

  # ---------------------------------------------------------------------------
  # 60 — Remainder path patterns (COUNT only, tenant-content split)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = local.path_remainder_rule_enabled ? [1] : []
    content {
      name     = "HighConfidencePathRemainder"
      priority = local.priority.path_remainder_count

      action {
        count {}
      }

      statement {
        regex_pattern_set_reference_statement {
          arn = aws_wafv2_regex_pattern_set.paths_remainder.arn
          field_to_match {
            uri_path {}
          }
          text_transformation {
            priority = 0
            type     = "URL_DECODE"
          }
          text_transformation {
            priority = 1
            type     = "URL_DECODE"
          }
          text_transformation {
            priority = 2
            type     = "LOWERCASE"
          }
          text_transformation {
            priority = 3
            type     = "NORMALIZE_PATH"
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-high-confidence-path-remainder"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 70 — Traversal (no NORMALIZE_PATH)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.traversal_rule_enabled ? [1] : []
    content {
      name     = "Traversal"
      priority = local.priority.traversal

      action {
        dynamic "count" {
          for_each = var.traversal_action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.traversal_action == "block" ? [1] : []
          content {}
        }
      }

      statement {
        regex_match_statement {
          regex_string = local.traversal_regex
          field_to_match {
            uri_path {}
          }
          text_transformation {
            priority = 0
            type     = "URL_DECODE"
          }
          text_transformation {
            priority = 1
            type     = "URL_DECODE"
          }
          text_transformation {
            priority = 2
            type     = "LOWERCASE"
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-traversal"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 80 — Amazon IP Reputation
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.enable_amazon_ip_reputation ? [1] : []
    content {
      name     = "AWSManagedRulesAmazonIpReputationList"
      priority = local.priority.amazon_ip_reputation

      override_action {
        dynamic "count" {
          for_each = var.amazon_ip_reputation_override_count ? [1] : []
          content {}
        }
        dynamic "none" {
          for_each = var.amazon_ip_reputation_override_count ? [] : [1]
          content {}
        }
      }

      statement {
        managed_rule_group_statement {
          name        = "AWSManagedRulesAmazonIpReputationList"
          vendor_name = "AWS"

          dynamic "scope_down_statement" {
            for_each = length(var.ip_reputation_exclude_country_codes) > 0 ? [1] : []
            content {
              not_statement {
                statement {
                  geo_match_statement {
                    country_codes = var.ip_reputation_exclude_country_codes
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-ip-reputation"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 90 — Common Rule Set
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.enable_common_rule_set ? [1] : []
    content {
      name     = "AWSManagedRulesCommonRuleSet"
      priority = local.priority.common_rule_set

      override_action {
        dynamic "count" {
          for_each = var.common_rule_set_override_count ? [1] : []
          content {}
        }
        dynamic "none" {
          for_each = var.common_rule_set_override_count ? [] : [1]
          content {}
        }
      }

      statement {
        managed_rule_group_statement {
          name        = "AWSManagedRulesCommonRuleSet"
          vendor_name = "AWS"

          dynamic "rule_action_override" {
            for_each = var.common_rule_set_rule_action_overrides
            content {
              name = rule_action_override.value.name
              action_to_use {
                dynamic "count" {
                  for_each = rule_action_override.value.action == "count" ? [1] : []
                  content {}
                }
                dynamic "allow" {
                  for_each = rule_action_override.value.action == "allow" ? [1] : []
                  content {}
                }
                dynamic "block" {
                  for_each = rule_action_override.value.action == "block" ? [1] : []
                  content {}
                }
                dynamic "captcha" {
                  for_each = rule_action_override.value.action == "captcha" ? [1] : []
                  content {}
                }
                dynamic "challenge" {
                  for_each = rule_action_override.value.action == "challenge" ? [1] : []
                  content {}
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-common-rules"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 100 — SQLi
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.enable_sqli ? [1] : []
    content {
      name     = "AWSManagedRulesSQLiRuleSet"
      priority = local.priority.sqli

      override_action {
        dynamic "count" {
          for_each = var.sqli_override_count ? [1] : []
          content {}
        }
        dynamic "none" {
          for_each = var.sqli_override_count ? [] : [1]
          content {}
        }
      }

      statement {
        managed_rule_group_statement {
          name        = "AWSManagedRulesSQLiRuleSet"
          vendor_name = "AWS"

          dynamic "rule_action_override" {
            for_each = var.sqli_rule_action_overrides
            content {
              name = rule_action_override.value.name
              action_to_use {
                dynamic "count" {
                  for_each = rule_action_override.value.action == "count" ? [1] : []
                  content {}
                }
                dynamic "allow" {
                  for_each = rule_action_override.value.action == "allow" ? [1] : []
                  content {}
                }
                dynamic "block" {
                  for_each = rule_action_override.value.action == "block" ? [1] : []
                  content {}
                }
                dynamic "captcha" {
                  for_each = rule_action_override.value.action == "captcha" ? [1] : []
                  content {}
                }
                dynamic "challenge" {
                  for_each = rule_action_override.value.action == "challenge" ? [1] : []
                  content {}
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-sqli"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 101–108 — Label blocks: block a request carrying a label that a counted
  # Common Rule Set or SQLi rule added, except on the entry's hosts (and path
  # prefix). The count rule of a pair marks the spared requests with an exempt
  # label; the block rule skips requests that carry it.
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = [for entry in local.label_block_rules : entry if length(entry.except_hosts) > 0]
    content {
      name     = "LabelBlockExempt-${rule.value.name}"
      priority = rule.value.exempt_priority

      action {
        count {}
      }

      rule_label {
        name = rule.value.exempt_label
      }

      statement {
        dynamic "regex_match_statement" {
          for_each = rule.value.except_path_prefix == null ? [1] : []
          content {
            regex_string = rule.value.host_regex
            field_to_match {
              single_header {
                name = "host"
              }
            }
            text_transformation {
              priority = 0
              type     = "LOWERCASE"
            }
          }
        }

        dynamic "and_statement" {
          for_each = rule.value.except_path_prefix != null ? [1] : []
          content {
            statement {
              regex_match_statement {
                regex_string = rule.value.host_regex
                field_to_match {
                  single_header {
                    name = "host"
                  }
                }
                text_transformation {
                  priority = 0
                  type     = "LOWERCASE"
                }
              }
            }
            statement {
              byte_match_statement {
                search_string         = rule.value.except_path_prefix
                positional_constraint = "STARTS_WITH"
                field_to_match {
                  uri_path {}
                }
                text_transformation {
                  priority = 0
                  type     = "LOWERCASE"
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-${rule.value.name}-label-block-exempt"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  dynamic "rule" {
    for_each = local.label_block_rules
    content {
      name     = "LabelBlock-${rule.value.name}"
      priority = rule.value.block_priority

      action {
        block {}
      }

      statement {
        dynamic "label_match_statement" {
          for_each = length(rule.value.except_hosts) == 0 && length(rule.value.labels) == 1 ? rule.value.labels : []
          content {
            scope = "LABEL"
            key   = label_match_statement.value
          }
        }

        dynamic "or_statement" {
          for_each = length(rule.value.except_hosts) == 0 && length(rule.value.labels) > 1 ? [1] : []
          content {
            dynamic "statement" {
              for_each = rule.value.labels
              iterator = label
              content {
                label_match_statement {
                  scope = "LABEL"
                  key   = label.value
                }
              }
            }
          }
        }

        dynamic "and_statement" {
          for_each = length(rule.value.except_hosts) > 0 ? [1] : []
          content {
            dynamic "statement" {
              for_each = length(rule.value.labels) == 1 ? rule.value.labels : []
              iterator = label
              content {
                label_match_statement {
                  scope = "LABEL"
                  key   = label.value
                }
              }
            }

            dynamic "statement" {
              for_each = length(rule.value.labels) > 1 ? [1] : []
              content {
                or_statement {
                  dynamic "statement" {
                    for_each = rule.value.labels
                    iterator = label
                    content {
                      label_match_statement {
                        scope = "LABEL"
                        key   = label.value
                      }
                    }
                  }
                }
              }
            }

            statement {
              not_statement {
                statement {
                  label_match_statement {
                    scope = "LABEL"
                    key   = rule.value.exempt_label
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-${rule.value.name}-label-block"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 110 — Known Bad Inputs
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.enable_known_bad_inputs ? [1] : []
    content {
      name     = "AWSManagedRulesKnownBadInputsRuleSet"
      priority = local.priority.known_bad_inputs

      override_action {
        dynamic "count" {
          for_each = var.known_bad_inputs_override_count ? [1] : []
          content {}
        }
        dynamic "none" {
          for_each = var.known_bad_inputs_override_count ? [] : [1]
          content {}
        }
      }

      statement {
        managed_rule_group_statement {
          name        = "AWSManagedRulesKnownBadInputsRuleSet"
          vendor_name = "AWS"
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-known-bad-inputs"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 120 — Hard dynamic rate (before soft Challenge)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.dynamic_rate_rules_enabled ? [1] : []
    content {
      name     = "HardDynamicRate"
      priority = local.priority.hard_dynamic_rate

      action {
        dynamic "count" {
          for_each = var.hard_rate_action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.hard_rate_action == "block" ? [1] : []
          content {}
        }
      }

      statement {
        rate_based_statement {
          limit                 = var.hard_rate_limit
          evaluation_window_sec = var.rate_evaluation_window_sec
          aggregate_key_type    = "CUSTOM_KEYS"

          custom_key {
            ip {}
          }

          custom_key {
            header {
              name = "host"
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          # Keep OPTIONS + static prefix/extension composition aligned with
          # SoftDynamicRate and StaticObservationRate. Hard intentionally omits
          # webhook and Better Auth exemptions so floods on those paths still count.
          scope_down_statement {
            not_statement {
              statement {
                or_statement {
                  statement {
                    byte_match_statement {
                      search_string         = "OPTIONS"
                      positional_constraint = "EXACTLY"
                      field_to_match {
                        method {}
                      }
                      text_transformation {
                        priority = 0
                        type     = "NONE"
                      }
                    }
                  }

                  dynamic "statement" {
                    for_each = var.static_uri_prefixes
                    content {
                      byte_match_statement {
                        search_string         = statement.value
                        positional_constraint = "STARTS_WITH"
                        field_to_match {
                          uri_path {}
                        }
                        text_transformation {
                          priority = 0
                          type     = "LOWERCASE"
                        }
                      }
                    }
                  }

                  statement {
                    regex_pattern_set_reference_statement {
                      arn = aws_wafv2_regex_pattern_set.static_extensions.arn
                      field_to_match {
                        uri_path {}
                      }
                      text_transformation {
                        priority = 0
                        type     = "LOWERCASE"
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-hard-dynamic-rate"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 130 — Soft dynamic rate (Challenge-capable; webhook- and Better Auth-exempt)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.dynamic_rate_rules_enabled ? [1] : []
    content {
      name     = "SoftDynamicRate"
      priority = local.priority.soft_dynamic_rate

      action {
        dynamic "count" {
          for_each = var.soft_rate_action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.soft_rate_action == "block" ? [1] : []
          content {}
        }
        dynamic "challenge" {
          for_each = var.soft_rate_action == "challenge" ? [1] : []
          content {}
        }
      }

      statement {
        rate_based_statement {
          limit                 = var.soft_rate_limit
          evaluation_window_sec = var.rate_evaluation_window_sec
          aggregate_key_type    = "CUSTOM_KEYS"

          custom_key {
            ip {}
          }

          custom_key {
            header {
              name = "host"
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          # Keep OPTIONS + static prefix/extension composition aligned with
          # HardDynamicRate and StaticObservationRate. Soft also exempts webhooks
          # and Better Auth (below); those extras must stay off the hard rule.
          scope_down_statement {
            not_statement {
              statement {
                or_statement {
                  statement {
                    byte_match_statement {
                      search_string         = "OPTIONS"
                      positional_constraint = "EXACTLY"
                      field_to_match {
                        method {}
                      }
                      text_transformation {
                        priority = 0
                        type     = "NONE"
                      }
                    }
                  }

                  dynamic "statement" {
                    for_each = var.static_uri_prefixes
                    content {
                      byte_match_statement {
                        search_string         = statement.value
                        positional_constraint = "STARTS_WITH"
                        field_to_match {
                          uri_path {}
                        }
                        text_transformation {
                          priority = 0
                          type     = "LOWERCASE"
                        }
                      }
                    }
                  }

                  statement {
                    regex_pattern_set_reference_statement {
                      arn = aws_wafv2_regex_pattern_set.static_extensions.arn
                      field_to_match {
                        uri_path {}
                      }
                      text_transformation {
                        priority = 0
                        type     = "LOWERCASE"
                      }
                    }
                  }

                  dynamic "statement" {
                    for_each = var.webhook_exempt_prefixes
                    content {
                      byte_match_statement {
                        search_string         = statement.value
                        positional_constraint = "STARTS_WITH"
                        field_to_match {
                          uri_path {}
                        }
                        text_transformation {
                          priority = 0
                          type     = "LOWERCASE"
                        }
                      }
                    }
                  }

                  dynamic "statement" {
                    for_each = var.webhook_exempt_paths
                    content {
                      byte_match_statement {
                        search_string         = statement.value
                        positional_constraint = "EXACTLY"
                        field_to_match {
                          uri_path {}
                        }
                        text_transformation {
                          priority = 0
                          type     = "LOWERCASE"
                        }
                      }
                    }
                  }

                  # Better Auth is governed by RateLimitBetterAuth (priority 150)
                  # and must not be challenged by this soft rule when that rule is on.
                  dynamic "statement" {
                    for_each = var.better_auth_rate_enabled ? [var.better_auth_rate_path_prefix] : []
                    content {
                      byte_match_statement {
                        search_string         = statement.value
                        positional_constraint = "STARTS_WITH"
                        field_to_match {
                          uri_path {}
                        }
                        text_transformation {
                          priority = 0
                          type     = "LOWERCASE"
                        }
                      }
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-soft-dynamic-rate"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 140 — Static observation (COUNT only; inverse of dynamic static-asset match)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.static_observation_rule_enabled ? [1] : []
    content {
      name     = "StaticObservationRate"
      priority = local.priority.static_observation

      action {
        count {}
      }

      statement {
        rate_based_statement {
          limit                 = var.static_rate_limit
          evaluation_window_sec = var.rate_evaluation_window_sec
          aggregate_key_type    = "CUSTOM_KEYS"

          custom_key {
            ip {}
          }

          custom_key {
            header {
              name = "host"
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          # Inverse of the static-asset match shared with HardDynamicRate and
          # SoftDynamicRate; keep prefix/extension lists aligned with those rules.
          scope_down_statement {
            or_statement {
              dynamic "statement" {
                for_each = var.static_uri_prefixes
                content {
                  byte_match_statement {
                    search_string         = statement.value
                    positional_constraint = "STARTS_WITH"
                    field_to_match {
                      uri_path {}
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }

              statement {
                regex_pattern_set_reference_statement {
                  arn = aws_wafv2_regex_pattern_set.static_extensions.arn
                  field_to_match {
                    uri_path {}
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-static-observation-rate"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 150 — Better Auth /api/ba/ rate (existing infra-crm rule, input-driven)
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.better_auth_rate_enabled ? [1] : []
    content {
      name     = "RateLimitBetterAuth"
      priority = local.priority.better_auth_rate

      action {
        dynamic "count" {
          for_each = var.better_auth_rate_action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.better_auth_rate_action == "block" ? [1] : []
          content {}
        }
      }

      statement {
        rate_based_statement {
          limit                 = var.better_auth_rate_limit
          evaluation_window_sec = var.rate_evaluation_window_sec
          aggregate_key_type    = "IP"

          scope_down_statement {
            byte_match_statement {
              search_string         = var.better_auth_rate_path_prefix
              positional_constraint = "STARTS_WITH"
              field_to_match {
                uri_path {}
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-ba-rate-limit"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 160 — Per-host path rate limits (host_path_rate_limits), one rule per entry, on one host or several
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = var.host_path_rate_limits
    content {
      name     = "RateLimit-${rule.value.name}"
      priority = local.priority.host_path_rate + rule.key

      action {
        dynamic "count" {
          for_each = rule.value.action == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = rule.value.action == "block" ? [1] : []
          content {}
        }
      }

      statement {
        rate_based_statement {
          limit                 = rule.value.limit
          evaluation_window_sec = rule.value.evaluation_window_sec
          # The scope-down pins the host (or the hosts), so the source IP alone is the key: one counter per
          # IP for this path on these hosts together, independent of the ACL-wide dynamic rate rules (which
          # only count).
          aggregate_key_type = "IP"

          scope_down_statement {
            and_statement {
              # host: the Host header equals it. hosts: one inline regex anchored on both ends, so any one of
              # them exactly; a regex also covers a single host, where an or_statement would need two.
              statement {
                dynamic "byte_match_statement" {
                  for_each = rule.value.host != null ? [rule.value.host] : []
                  content {
                    search_string         = byte_match_statement.value
                    positional_constraint = "EXACTLY"
                    field_to_match {
                      single_header {
                        name = "host"
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }

                dynamic "regex_match_statement" {
                  for_each = rule.value.host == null ? ["^(${join("|", [for host in rule.value.hosts : replace(host, ".", "\\.")])})$"] : []
                  content {
                    regex_string = regex_match_statement.value
                    field_to_match {
                      single_header {
                        name = "host"
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }

              statement {
                byte_match_statement {
                  search_string         = rule.value.path_prefix
                  positional_constraint = "STARTS_WITH"
                  field_to_match {
                    uri_path {}
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }

              # method: only requests of that HTTP method count, so a form's POST is limited and the reads that
              # share its path are not. Without it every method counts.
              dynamic "statement" {
                for_each = rule.value.method != null ? [rule.value.method] : []
                content {
                  byte_match_statement {
                    search_string         = statement.value
                    positional_constraint = "EXACTLY"
                    field_to_match {
                      method {}
                    }
                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-${rule.value.name}-rate-limit"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # ---------------------------------------------------------------------------
  # 200–207 — Read guard (read_guard_host): how many directory pages each client
  # reads on one host. ReadGuardOwn allows the site's own build. ReadGuardCrawler
  # only counts and adds the verified label, on any host. The other six match
  # only read_guard_host and requests without the verified label, and count or
  # act by read_guard_actions; a block answers read_guard_block_status_code with
  # Retry-After. The provider nests at most three levels of and / or / not, and
  # two in a rate rule's scope-down; ReadGuardScriptShape and ReadGuardSpeed use
  # all of theirs.
  # Profile paths are matched percent-decoded: the site serves /%70erfil/<slug>/
  # as /perfil/<slug>/.
  # ---------------------------------------------------------------------------
  dynamic "rule" {
    for_each = local.read_guard_own_enabled ? [1] : []
    content {
      name     = "ReadGuardOwn"
      priority = local.priority.read_guard_own

      action {
        allow {}
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = var.read_guard_host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            byte_match_statement {
              search_string         = var.read_guard_own_header_value
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = var.read_guard_own_header_name
                }
              }
              text_transformation {
                priority = 0
                type     = "NONE"
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-own"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # A crawler is verified only from its own operator's addresses: one branch per
  # list and address family, each "that list's user agents AND that list's set".
  dynamic "rule" {
    for_each = local.read_guard_crawler_enabled ? [1] : []
    content {
      name     = "ReadGuardCrawler"
      priority = local.priority.read_guard_crawler

      action {
        count {}
      }

      rule_label {
        name = local.read_guard_verified_label
      }

      statement {
        or_statement {
          dynamic "statement" {
            for_each = local.read_guard_crawler_sets
            iterator = branch
            content {
              and_statement {
                statement {
                  regex_match_statement {
                    regex_string = branch.value.agent_regex
                    field_to_match {
                      single_header {
                        name = "user-agent"
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }

                statement {
                  ip_set_reference_statement {
                    arn = aws_wafv2_ip_set.read_guard_crawler[branch.key].arn
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-crawler"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # A script, not a browser: a script library's user agent, a blocked crawler
  # name, or a browser's user agent with no Accept, or with Accept-Encoding absent
  # or identity. An absent header is "not (size >= 0)": a missing header never
  # matches the inner statement. The headers are asked only of a client that says
  # it is a browser: apps that fetch a link preview from a person's own phone or
  # computer (WhatsApp, Superhuman) leave some out, and so do crawlers that give
  # their name.
  # Static files are left out: Chrome on an iPhone asks for /icon.png with no
  # Accept, and a static file holds nothing worth protecting.
  dynamic "rule" {
    for_each = local.read_guard_enabled ? [1] : []
    content {
      name     = "ReadGuardScriptShape"
      priority = local.priority.read_guard_script_shape

      action {
        dynamic "count" {
          for_each = var.read_guard_actions.script_shape == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.read_guard_actions.script_shape == "block" ? [1] : []
          content {
            custom_response {
              response_code = var.read_guard_block_status_code
              response_header {
                name  = "Retry-After"
                value = tostring(var.read_guard_retry_after_seconds)
              }
            }
          }
        }
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = var.read_guard_host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                label_match_statement {
                  scope = "LABEL"
                  key   = local.read_guard_verified_label
                }
              }
            }
          }

          dynamic "statement" {
            for_each = var.read_guard_exempt_path_prefixes
            iterator = prefix
            content {
              not_statement {
                statement {
                  byte_match_statement {
                    search_string         = prefix.value
                    positional_constraint = "STARTS_WITH"
                    field_to_match {
                      uri_path {}
                    }
                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }

          statement {
            not_statement {
              statement {
                regex_match_statement {
                  regex_string = local.static_extension_regex
                  field_to_match {
                    uri_path {}
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }
            }
          }

          statement {
            or_statement {
              statement {
                regex_match_statement {
                  regex_string = local.read_guard_browser_agent_regex

                  field_to_match {
                    single_header {
                      name = "user-agent"
                    }
                  }

                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }

              dynamic "statement" {
                for_each = var.read_guard_script_agent_regex != null ? [var.read_guard_script_agent_regex] : []
                iterator = agent_regex

                content {
                  regex_match_statement {
                    regex_string = agent_regex.value

                    field_to_match {
                      single_header {
                        name = "user-agent"
                      }
                    }

                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }

              dynamic "statement" {
                for_each = local.read_guard_blocked_crawler_regex != null ? [local.read_guard_blocked_crawler_regex] : []
                iterator = crawler_regex

                content {
                  regex_match_statement {
                    regex_string = crawler_regex.value

                    field_to_match {
                      single_header {
                        name = "user-agent"
                      }
                    }

                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }
            }
          }

          statement {
            or_statement {
              dynamic "statement" {
                for_each = var.read_guard_script_agent_regex != null ? [var.read_guard_script_agent_regex] : []
                iterator = agent_regex
                content {
                  regex_match_statement {
                    regex_string = agent_regex.value
                    field_to_match {
                      single_header {
                        name = "user-agent"
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }

              dynamic "statement" {
                for_each = local.read_guard_blocked_crawler_regex != null ? [local.read_guard_blocked_crawler_regex] : []
                iterator = crawler_regex
                content {
                  regex_match_statement {
                    regex_string = crawler_regex.value
                    field_to_match {
                      single_header {
                        name = "user-agent"
                      }
                    }
                    text_transformation {
                      priority = 0
                      type     = "LOWERCASE"
                    }
                  }
                }
              }

              statement {
                not_statement {
                  statement {
                    size_constraint_statement {
                      comparison_operator = "GE"
                      size                = 0
                      field_to_match {
                        single_header {
                          name = "accept"
                        }
                      }
                      text_transformation {
                        priority = 0
                        type     = "NONE"
                      }
                    }
                  }
                }
              }

              statement {
                not_statement {
                  statement {
                    size_constraint_statement {
                      comparison_operator = "GE"
                      size                = 0
                      field_to_match {
                        single_header {
                          name = "accept-encoding"
                        }
                      }
                      text_transformation {
                        priority = 0
                        type     = "NONE"
                      }
                    }
                  }
                }
              }

              statement {
                byte_match_statement {
                  search_string         = "identity"
                  positional_constraint = "EXACTLY"
                  field_to_match {
                    single_header {
                      name = "accept-encoding"
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-script-shape"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # A user agent of Chrome 100 or newer (naming no crawler, and not an app's
  # built-in browser) reading profile data without the Sec-Fetch-Mode header
  # Chrome sends on every https request.
  dynamic "rule" {
    for_each = local.read_guard_enabled ? [1] : []
    content {
      name     = "ReadGuardBrowserHeaders"
      priority = local.priority.read_guard_browser_headers

      action {
        dynamic "count" {
          for_each = var.read_guard_actions.browser_headers == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.read_guard_actions.browser_headers == "block" ? [1] : []
          content {
            custom_response {
              response_code = var.read_guard_block_status_code
              response_header {
                name  = "Retry-After"
                value = tostring(var.read_guard_retry_after_seconds)
              }
            }
          }
        }
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = var.read_guard_host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                label_match_statement {
                  scope = "LABEL"
                  key   = local.read_guard_verified_label
                }
              }
            }
          }

          statement {
            regex_match_statement {
              regex_string = local.read_guard_profile_data_regex
              field_to_match {
                uri_path {}
              }
              text_transformation {
                priority = 0
                type     = "URL_DECODE"
              }
            }
          }

          statement {
            regex_match_statement {
              regex_string = local.read_guard_chrome_agent_regex
              field_to_match {
                single_header {
                  name = "user-agent"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                regex_match_statement {
                  regex_string = local.read_guard_not_chrome_agent_regex
                  field_to_match {
                    single_header {
                      name = "user-agent"
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }
            }
          }

          statement {
            not_statement {
              statement {
                size_constraint_statement {
                  comparison_operator = "GE"
                  size                = 0
                  field_to_match {
                    single_header {
                      name = "sec-fetch-mode"
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "NONE"
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-browser-headers"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # Addresses the waf-read-guard job found over the reading limits.
  dynamic "rule" {
    for_each = local.read_guard_enabled ? [1] : []
    content {
      name     = "ReadGuardVolume"
      priority = local.priority.read_guard_volume

      action {
        dynamic "count" {
          for_each = var.read_guard_actions.volume == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.read_guard_actions.volume == "block" ? [1] : []
          content {
            custom_response {
              response_code = var.read_guard_block_status_code
              response_header {
                name  = "Retry-After"
                value = tostring(var.read_guard_retry_after_seconds)
              }
            }
          }
        }
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = var.read_guard_host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                label_match_statement {
                  scope = "LABEL"
                  key   = local.read_guard_verified_label
                }
              }
            }
          }

          statement {
            or_statement {
              statement {
                ip_set_reference_statement {
                  arn = aws_wafv2_ip_set.read_guard_volume["ipv4"].arn
                }
              }
              statement {
                ip_set_reference_statement {
                  arn = aws_wafv2_ip_set.read_guard_volume["ipv6"].arn
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-volume"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # More than read_guard_speed_limit reads of profile data in the window from one
  # address. Only what opens a profile counts: a browser showing a list also sends
  # a HEAD request for each link and preloads each profile's page data (with
  # Next-Router-Prefetch), and one visitor's reached 138 in 10 minutes. A client
  # that sends that header itself is not counted here; the waf-read-guard job
  # counts it, unless it asks for page data and also loads the site's scripts.
  dynamic "rule" {
    for_each = local.read_guard_speed_enabled ? [1] : []
    content {
      name     = "ReadGuardSpeed"
      priority = local.priority.read_guard_speed

      action {
        dynamic "count" {
          for_each = var.read_guard_actions.speed == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.read_guard_actions.speed == "block" ? [1] : []
          content {
            custom_response {
              response_code = var.read_guard_block_status_code
              response_header {
                name  = "Retry-After"
                value = tostring(var.read_guard_retry_after_seconds)
              }
            }
          }
        }
      }

      statement {
        rate_based_statement {
          limit                 = var.read_guard_speed_limit
          evaluation_window_sec = var.read_guard_speed_window_sec
          # The scope-down pins the host and path, so the source IP alone is the key.
          aggregate_key_type = "IP"

          scope_down_statement {
            and_statement {
              statement {
                byte_match_statement {
                  search_string         = var.read_guard_host
                  positional_constraint = "EXACTLY"
                  field_to_match {
                    single_header {
                      name = "host"
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }

              statement {
                regex_match_statement {
                  regex_string = local.read_guard_profile_data_regex
                  field_to_match {
                    uri_path {}
                  }
                  text_transformation {
                    priority = 0
                    type     = "URL_DECODE"
                  }
                }
              }

              statement {
                byte_match_statement {
                  search_string         = "GET"
                  positional_constraint = "EXACTLY"
                  field_to_match {
                    method {}
                  }
                  text_transformation {
                    priority = 0
                    type     = "NONE"
                  }
                }
              }

              statement {
                not_statement {
                  statement {
                    size_constraint_statement {
                      comparison_operator = "GE"
                      size                = 0
                      field_to_match {
                        single_header {
                          name = "next-router-prefetch"
                        }
                      }
                      text_transformation {
                        priority = 0
                        type     = "NONE"
                      }
                    }
                  }
                }
              }

              statement {
                not_statement {
                  statement {
                    label_match_statement {
                      scope = "LABEL"
                      key   = local.read_guard_verified_label
                    }
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-speed"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # A browser's user agent and Chrome's TLS cipher list on a connection that does
  # not offer HTTP/2: a script imitating Chrome. Brave Search's crawler connects the
  # same way under its own name, so the rule asks for a browser's user agent too.
  # Chrome offers HTTP/2 on every page request; it leaves it out only for a
  # WebSocket, which this host does not have (exempt its path if one is ever
  # added). The pattern names Chrome's cipher list of 2026-12: when Chrome changes
  # that list, the rule matches nothing.
  dynamic "rule" {
    for_each = local.read_guard_enabled ? [1] : []
    content {
      name     = "ReadGuardFakeChrome"
      priority = local.priority.read_guard_fake_chrome

      action {
        dynamic "count" {
          for_each = var.read_guard_actions.fake_chrome == "count" ? [1] : []
          content {}
        }
        dynamic "block" {
          for_each = var.read_guard_actions.fake_chrome == "block" ? [1] : []
          content {
            custom_response {
              response_code = var.read_guard_block_status_code
              response_header {
                name  = "Retry-After"
                value = tostring(var.read_guard_retry_after_seconds)
              }
            }
          }
        }
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = var.read_guard_host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                label_match_statement {
                  scope = "LABEL"
                  key   = local.read_guard_verified_label
                }
              }
            }
          }

          dynamic "statement" {
            for_each = var.read_guard_exempt_path_prefixes
            iterator = prefix
            content {
              not_statement {
                statement {
                  byte_match_statement {
                    search_string         = prefix.value
                    positional_constraint = "STARTS_WITH"
                    field_to_match {
                      uri_path {}
                    }
                    text_transformation {
                      priority = 0
                      type     = "NONE"
                    }
                  }
                }
              }
            }
          }

          statement {
            regex_match_statement {
              regex_string = local.read_guard_browser_agent_regex

              field_to_match {
                single_header {
                  name = "user-agent"
                }
              }

              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            regex_match_statement {
              regex_string = local.read_guard_fake_chrome_ja4_regex
              field_to_match {
                ja4_fingerprint {
                  fallback_behavior = "NO_MATCH"
                }
              }
              text_transformation {
                priority = 0
                type     = "NONE"
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-fake-chrome"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  # A browser's user agent (naming no crawler) opening a profile page from a
  # cloud provider's network. Some people browse through one, so this rule never
  # blocks: its action is WAF's silent browser check, which answers the page with
  # a script the browser solves by itself. Only the page itself: the check cannot
  # be solved from an API or page-data request. Before turning it on, the site's
  # domain must be in token_domains.
  dynamic "rule" {
    for_each = local.read_guard_cloud_browser_enabled ? [1] : []
    content {
      name     = "ReadGuardCloudBrowser"
      priority = local.priority.read_guard_cloud_browser

      action {
        dynamic "count" {
          for_each = var.read_guard_actions.cloud_browser == "count" ? [1] : []
          content {}
        }
        dynamic "challenge" {
          for_each = var.read_guard_actions.cloud_browser == "challenge" ? [1] : []
          content {}
        }
      }

      statement {
        and_statement {
          statement {
            byte_match_statement {
              search_string         = var.read_guard_host
              positional_constraint = "EXACTLY"
              field_to_match {
                single_header {
                  name = "host"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                label_match_statement {
                  scope = "LABEL"
                  key   = local.read_guard_verified_label
                }
              }
            }
          }

          statement {
            asn_match_statement {
              asn_list = var.read_guard_cloud_asns
            }
          }

          statement {
            byte_match_statement {
              search_string         = "GET"
              positional_constraint = "EXACTLY"
              field_to_match {
                method {}
              }
              text_transformation {
                priority = 0
                type     = "NONE"
              }
            }
          }

          statement {
            regex_match_statement {
              regex_string = local.read_guard_profile_page_regex
              field_to_match {
                uri_path {}
              }
              text_transformation {
                priority = 0
                type     = "URL_DECODE"
              }
            }
          }

          statement {
            regex_match_statement {
              regex_string = local.read_guard_browser_agent_regex
              field_to_match {
                single_header {
                  name = "user-agent"
                }
              }
              text_transformation {
                priority = 0
                type     = "LOWERCASE"
              }
            }
          }

          statement {
            not_statement {
              statement {
                regex_match_statement {
                  regex_string = local.read_guard_crawler_word_regex
                  field_to_match {
                    single_header {
                      name = "user-agent"
                    }
                  }
                  text_transformation {
                    priority = 0
                    type     = "LOWERCASE"
                  }
                }
              }
            }
          }
        }
      }

      visibility_config {
        cloudwatch_metrics_enabled = true
        metric_name                = "${local.metric_name_prefix}-read-guard-cloud-browser"
        sampled_requests_enabled   = var.sampled_requests_enabled
      }
    }
  }

  visibility_config {
    cloudwatch_metrics_enabled = true
    metric_name                = var.name
    sampled_requests_enabled   = var.sampled_requests_enabled
  }

  tags = var.tags

  lifecycle {
    # ReadGuardScriptShape lists the user agents it looks at in an or_statement, which needs two.
    precondition {
      condition     = !local.read_guard_enabled || var.read_guard_script_agent_regex != null || local.read_guard_blocked_crawler_regex != null
      error_message = "read_guard_host needs read_guard_script_agent_regex or read_guard_blocked_crawler_names."
    }

    precondition {
      condition     = local.rate_based_rule_count <= local.rate_based_rule_limit
      error_message = "This web ACL would hold ${local.rate_based_rule_count} rate-based rules and AWS allows ${local.rate_based_rule_limit}: HardDynamicRate and SoftDynamicRate when dynamic_rate_rules_enabled, StaticObservationRate when static_observation_rule_enabled, RateLimitBetterAuth when better_auth_rate_enabled, ReadGuardSpeed when read_guard_host and read_guard_speed_limit are set, and one per host_path_rate_limits entry. Give an entry several hosts instead of adding entries."
    }
  }
}
