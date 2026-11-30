resource "aws_wafv2_ip_set" "trusted" {
  count              = local.create_trusted_ip_set ? 1 : 0
  name               = "${local.resource_prefix}-allowed-ips"
  scope              = "CLOUDFRONT"
  ip_address_version = "IPV4"
  addresses          = var.trusted_ip_cidrs
  tags               = var.tags
}

resource "aws_wafv2_ip_set" "host_allowlist" {
  for_each           = { for entry in var.host_ip_allowlists : entry.name => entry }
  name               = "${local.resource_prefix}-${each.key}-allowed-ips"
  scope              = "CLOUDFRONT"
  ip_address_version = "IPV4"
  addresses          = each.value.cidrs
  tags               = var.tags
}

# Addresses banned for 24 hours after repeated HighConfidencePath blocks. The
# waf-probe-ban job (infra-lambdas) owns the addresses, so Terraform ignores them.
resource "aws_wafv2_ip_set" "probe_ban" {
  for_each           = var.probe_ban_enabled ? { ipv4 = "IPV4", ipv6 = "IPV6" } : {}
  name               = "${local.resource_prefix}-probe-ban-${each.key}"
  scope              = "CLOUDFRONT"
  ip_address_version = each.value
  addresses          = []
  tags               = var.tags

  lifecycle {
    ignore_changes = [addresses]
  }
}

# Read guard: each crawler list's published ranges, one set per address family. A job outside this module
# (waf-read-guard, infra-lambdas) writes the addresses, so Terraform ignores them.
resource "aws_wafv2_ip_set" "read_guard_crawler" {
  for_each           = local.read_guard_crawler_sets
  name               = "${local.resource_prefix}-readguard-${each.value.list}-${each.value.family}"
  scope              = "CLOUDFRONT"
  ip_address_version = each.value.version
  addresses          = []
  tags               = var.tags

  lifecycle {
    ignore_changes = [addresses]
  }
}

# Read guard: addresses of clients over the reading limits, written by the same job and read by ReadGuardVolume.
resource "aws_wafv2_ip_set" "read_guard_volume" {
  for_each           = local.read_guard_enabled ? { ipv4 = "IPV4", ipv6 = "IPV6" } : {}
  name               = "${local.resource_prefix}-readguard-volume-${each.key}"
  scope              = "CLOUDFRONT"
  ip_address_version = each.value
  addresses          = []
  tags               = var.tags

  lifecycle {
    ignore_changes = [addresses]
  }
}
