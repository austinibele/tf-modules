variable "name" {
  description = "Web ACL name and ACL-level CloudWatch metric name. Also the default prefix for child resources and rule metrics when name_prefix / metric_name_prefix are unset."
  type        = string
}

variable "name_prefix" {
  description = "Optional prefix for child resources (IP set, regex sets, log group). Defaults to `name`."
  type        = string
  default     = null
}

variable "metric_name_prefix" {
  description = "Prefix for per-rule CloudWatch metric names. Defaults to `name`. The ACL-level metric always uses `name` so it stays independent of this prefix."
  type        = string
  default     = null
}

variable "tags" {
  description = "Tags applied to module resources."
  type        = map(string)
  default     = {}
}

variable "default_action" {
  description = "Web ACL default action."
  type        = string
  default     = "allow"

  validation {
    condition     = contains(["allow", "block"], var.default_action)
    error_message = "default_action must be allow or block."
  }
}

variable "token_domains" {
  description = "Hostnames that may accept aws-waf-token cookies issued by Challenge."
  type        = list(string)
  default     = []
}

variable "challenge_immunity_time_seconds" {
  description = "Challenge token immunity time in seconds."
  type        = number
  default     = 300

  validation {
    condition     = var.challenge_immunity_time_seconds >= 60 && var.challenge_immunity_time_seconds <= 259200
    error_message = "challenge_immunity_time_seconds must be between 60 and 259200."
  }
}

# -----------------------------------------------------------------------------
# Trusted IPs and internal webhook bypass
# -----------------------------------------------------------------------------

variable "trusted_ip_set_arn" {
  description = "Existing CloudFront-scope IP set ARN. Takes precedence over trusted_ip_cidrs."
  type        = string
  default     = null
}

variable "trusted_ip_cidrs" {
  description = "IPv4 CIDRs used to create a CloudFront-scope IP set when trusted_ip_set_arn is unset."
  type        = list(string)
  default     = []
}

variable "bypass_header_name" {
  description = "Header name inspected for the internal webhook allow rule (WAF requires lowercase)."
  type        = string
  default     = "x-waf-bypass-secret"
}

variable "bypass_header_values" {
  description = "Exact header values that allow internal webhook traffic. Empty omits the allow rule."
  type        = list(string)
  default     = []
  sensitive   = true
}

variable "bypass_host_suffixes" {
  description = "If non-empty, the bypass rule also requires Host to ENDS_WITH one of these suffixes (lowercased)."
  type        = list(string)
  default     = []
}

# -----------------------------------------------------------------------------
# Custom rules that can be left out (all on by default)
#
# Each rule costs $1 a month and capacity whether it blocks or only counts. A
# consumer that neither blocks on a rule nor reads its counter turns it off.
# -----------------------------------------------------------------------------

variable "header_rules_enabled" {
  description = "Create InvalidClientIdentityCompound and InvalidClientIdentityXffOnly (a client-IP header that claims localhost). False leaves both out: about 260 WCU."
  type        = bool
  default     = true
}

variable "traversal_rule_enabled" {
  description = "Create Traversal (a path containing /../). False leaves it out: about 33 WCU."
  type        = bool
  default     = true
}

variable "dynamic_rate_rules_enabled" {
  description = "Create HardDynamicRate and SoftDynamicRate (per-client request rates on non-static paths). False leaves both out: about 212 WCU and two of the ten rate-based rules AWS allows."
  type        = bool
  default     = true
}

variable "static_observation_rule_enabled" {
  description = "Create StaticObservationRate (a count-only per-client rate on static assets). False leaves it out: about 95 WCU and one rate-based rule."
  type        = bool
  default     = true
}

# -----------------------------------------------------------------------------
# Custom rule actions (new rules default to count)
# -----------------------------------------------------------------------------

variable "header_compound_action" {
  description = "Action for the compound invalid-identity header rule (XFF AND a second header)."
  type        = string
  default     = "count"

  validation {
    condition     = contains(["count", "block"], var.header_compound_action)
    error_message = "header_compound_action must be count or block."
  }
}

variable "header_xff_only_action" {
  description = "Action for the XFF-only invalid-identity header rule."
  type        = string
  default     = "count"

  validation {
    condition     = contains(["count", "block"], var.header_xff_only_action)
    error_message = "header_xff_only_action must be count or block."
  }
}

variable "path_block_mode" {
  description = "full: all high-confidence path patterns in the action-capable rule. impossible_only: application-impossible patterns in that rule; remainder COUNT-only."
  type        = string
  default     = "full"

  validation {
    condition     = contains(["full", "impossible_only"], var.path_block_mode)
    error_message = "path_block_mode must be full or impossible_only."
  }
}

variable "path_rule_action" {
  description = "Action for the high-confidence path rule (impossible-only subset, or all patterns when path_block_mode is full)."
  type        = string
  default     = "count"

  validation {
    condition     = contains(["count", "block"], var.path_rule_action)
    error_message = "path_rule_action must be count or block."
  }
}

variable "probe_patterns" {
  description = "Extra URI path regexes for HighConfidencePath, for probes of software the sites behind this ACL never run (PHP, WordPress, CGI). Matched after two URL decodes, lowercasing and path normalization, like the built-in patterns. Default empty: no pattern set is created and the rule is unchanged. Requires path_block_mode full."
  type        = list(string)
  default     = []

  validation {
    condition     = length(var.probe_patterns) <= 10 && alltrue([for pattern in var.probe_patterns : length(pattern) <= 200 && can(regexall(pattern, ""))])
    error_message = "probe_patterns takes at most 10 valid regexes of at most 200 characters (one WAF regex pattern set)."
  }

  validation {
    condition     = length(var.probe_patterns) == 0 || var.path_block_mode == "full"
    error_message = "probe_patterns requires path_block_mode full (they join the HighConfidencePath OR statement)."
  }
}

variable "traversal_action" {
  description = "Action for the URI traversal rule."
  type        = string
  default     = "count"

  validation {
    condition     = contains(["count", "block"], var.traversal_action)
    error_message = "traversal_action must be count or block."
  }
}

variable "soft_rate_action" {
  description = "Action for the soft dynamic rate rule. Challenge is only valid here."
  type        = string
  default     = "count"

  validation {
    condition     = contains(["count", "block", "challenge"], var.soft_rate_action)
    error_message = "soft_rate_action must be count, block, or challenge."
  }
}

variable "hard_rate_action" {
  description = "Action for the hard dynamic rate rule."
  type        = string
  default     = "count"

  validation {
    condition     = contains(["count", "block"], var.hard_rate_action)
    error_message = "hard_rate_action must be count or block."
  }
}

# -----------------------------------------------------------------------------
# Rate limits and webhook / static scope
# -----------------------------------------------------------------------------

variable "soft_rate_limit" {
  description = "Soft dynamic rate limit (requests per evaluation window)."
  type        = number
  default     = 120
}

variable "hard_rate_limit" {
  description = "Hard dynamic rate limit (requests per evaluation window)."
  type        = number
  default     = 300
}

variable "static_rate_limit" {
  description = "Static-asset observation rate limit (COUNT only)."
  type        = number
  default     = 1500
}

variable "rate_evaluation_window_sec" {
  description = "Rate-rule evaluation window in seconds."
  type        = number
  default     = 60

  validation {
    condition     = contains([60, 120, 300, 600], var.rate_evaluation_window_sec)
    error_message = "rate_evaluation_window_sec must be 60, 120, 300, or 600."
  }
}

variable "static_uri_prefixes" {
  description = "URI prefixes treated as static assets (excluded from dynamic rate rules)."
  type        = list(string)
  default     = ["/_next/static/", "/_next/image", "/images/", "/fonts/"]

  validation {
    condition     = length(var.static_uri_prefixes) >= 1
    error_message = "static_uri_prefixes must contain at least one prefix so static observation or_statement has two or more children."
  }
}

variable "webhook_exempt_paths" {
  description = "Exact URI paths excluded from the soft (Challenge-capable) rate rule."
  type        = list(string)
  default = [
    "/api/payments/stripe/webhook",
    "/api/payments/paypal/webhook",
    "/api/scheduling/google/webhook",
    "/api/fb-login/deauthorize",
    "/api-mv/payments/notification",
    "/api-mv/payments/stripe-notification",
  ]
}

variable "webhook_exempt_prefixes" {
  description = "URI prefixes excluded from the soft (Challenge-capable) rate rule."
  type        = list(string)
  default = [
    "/api-m/receiver/",
    "/api-m/myvisa-receiver/",
  ]
}

# -----------------------------------------------------------------------------
# Managed groups
# -----------------------------------------------------------------------------

variable "enable_amazon_ip_reputation" {
  description = "Include AWSManagedRulesAmazonIpReputationList."
  type        = bool
  default     = true
}

variable "amazon_ip_reputation_override_count" {
  description = "When true, the Amazon IP Reputation group uses override_action count."
  type        = bool
  default     = false
}

variable "ip_reputation_exclude_country_codes" {
  description = "Country codes excluded from the IP Reputation group via scope-down (existing CRM behavior excludes CO)."
  type        = list(string)
  default     = ["CO"]
}

variable "enable_common_rule_set" {
  description = "Include AWSManagedRulesCommonRuleSet."
  type        = bool
  default     = true
}

variable "common_rule_set_override_count" {
  description = "When true, the Common Rule Set uses override_action count."
  type        = bool
  default     = false
}

variable "common_rule_set_rule_action_overrides" {
  description = "Per-rule action overrides for the Common Rule Set. Default matches existing SizeRestrictions_BODY count."
  type = list(object({
    name   = string
    action = string
  }))
  default = [
    {
      name   = "SizeRestrictions_BODY"
      action = "count"
    }
  ]

  validation {
    condition = alltrue([
      for override in var.common_rule_set_rule_action_overrides :
      contains(["count", "allow", "block", "captcha", "challenge"], override.action)
    ])
    error_message = "Each Common Rule Set override action must be count, allow, block, captcha, or challenge."
  }
}

variable "enable_sqli" {
  description = "Include AWSManagedRulesSQLiRuleSet."
  type        = bool
  default     = true
}

variable "sqli_override_count" {
  description = "When true, the SQLi group uses override_action count."
  type        = bool
  default     = false
}

variable "sqli_rule_action_overrides" {
  description = "Per-rule action overrides for the SQLi group, like common_rule_set_rule_action_overrides. Default empty: every SQLi rule keeps its own action."
  type = list(object({
    name   = string
    action = string
  }))
  default = []

  validation {
    condition = alltrue([
      for override in var.sqli_rule_action_overrides :
      contains(["count", "allow", "block", "captcha", "challenge"], override.action)
    ])
    error_message = "Each SQLi override action must be count, allow, block, captcha, or challenge."
  }
}

# -----------------------------------------------------------------------------
# Label blocks: re-block a counted managed rule everywhere but chosen hosts
# -----------------------------------------------------------------------------

variable "label_blocks" {
  description = "Block rules on labels that a Common Rule Set or SQLi rule adds while overridden to count (common_rule_set_rule_action_overrides, sqli_rule_action_overrides), so the block can spare chosen hosts. For each entry, a request carrying any of labels is blocked unless its Host header is one of except_hosts and, when except_path_prefix is set, its URI path starts with that prefix. Labels are case-sensitive, e.g. awswaf:managed:aws:core-rule-set:SizeRestrictions_QueryString. Rules sit at 101 to 108, after both groups."
  type = list(object({
    name               = string
    labels             = list(string)
    except_hosts       = optional(list(string), [])
    except_path_prefix = optional(string)
  }))
  default = []

  validation {
    condition     = length(var.label_blocks) <= 4
    error_message = "label_blocks takes at most 4 entries (two rules each, priorities 101 to 108)."
  }

  validation {
    condition     = length(distinct([for entry in var.label_blocks : entry.name])) == length(var.label_blocks) && alltrue([for entry in var.label_blocks : can(regex("^[a-z0-9][a-z0-9-]*$", entry.name))])
    error_message = "Each label_blocks name must be unique and match ^[a-z0-9][a-z0-9-]*$."
  }

  # Only groups evaluated before priority 101 can have added the label.
  validation {
    condition = alltrue([for entry in var.label_blocks : length(entry.labels) > 0 && alltrue([
      for label in entry.labels : startswith(label, "awswaf:managed:aws:core-rule-set:") || startswith(label, "awswaf:managed:aws:sql-database:")
    ])])
    error_message = "Each label_blocks entry needs at least one label, each from awswaf:managed:aws:core-rule-set: or awswaf:managed:aws:sql-database:."
  }

  validation {
    condition     = alltrue([for entry in var.label_blocks : alltrue([for host in entry.except_hosts : can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", host))])])
    error_message = "Each label_blocks except_hosts entry must be one full lowercase hostname, such as example.com."
  }

  validation {
    condition     = alltrue([for entry in var.label_blocks : entry.except_path_prefix == null ? true : length(entry.except_hosts) > 0 && startswith(entry.except_path_prefix, "/") && entry.except_path_prefix == lower(entry.except_path_prefix)])
    error_message = "A label_blocks except_path_prefix needs except_hosts, must start with / and be lowercase (the rule lowercases the request path)."
  }

  validation {
    condition     = alltrue([for entry in var.label_blocks : length(join("|", entry.except_hosts)) <= 160])
    error_message = "A label_blocks entry's except_hosts must fit one 200-character WAF regex (at most 160 characters joined)."
  }
}

# -----------------------------------------------------------------------------
# Probe ban (24 h, maintained by the waf-probe-ban job)
# -----------------------------------------------------------------------------

variable "probe_ban_enabled" {
  description = "Create two empty IP sets (IPv4, IPv6) and a BlockProbeBan rule at priority 21 that blocks their addresses. A job outside this module writes the addresses; Terraform ignores them. Default false."
  type        = bool
  default     = false
}

# Opt-in: this rule set was not part of the pre-module inline CRM ACL, and it costs
# 200 of the 1500 WCU ceiling. Defaulting it off keeps the CRM cutover like-for-like
# and preserves WCU headroom; adopters enable it deliberately.
variable "enable_known_bad_inputs" {
  description = "Include AWSManagedRulesKnownBadInputsRuleSet (200 WCU)."
  type        = bool
  default     = false
}

variable "known_bad_inputs_override_count" {
  description = "When true, Known Bad Inputs uses override_action count."
  type        = bool
  default     = true
}

# -----------------------------------------------------------------------------
# Existing /api/ba/ rate rule (infra-crm parity)
# -----------------------------------------------------------------------------

variable "better_auth_rate_enabled" {
  description = "Include the existing /api/ba/ rate rule."
  type        = bool
  default     = true
}

variable "better_auth_rate_limit" {
  description = "Better Auth rate limit (requests per evaluation window)."
  type        = number
  default     = 200
}

variable "better_auth_rate_path_prefix" {
  description = "URI prefix scoped by the Better Auth rate rule."
  type        = string
  default     = "/api/ba/"
}

variable "better_auth_rate_action" {
  description = "Action for the Better Auth rate rule. Defaults to block to match existing waf.tf."
  type        = string
  default     = "block"

  validation {
    condition     = contains(["count", "block"], var.better_auth_rate_action)
    error_message = "better_auth_rate_action must be count or block."
  }
}

# -----------------------------------------------------------------------------
# Per-host IP allowlists
# -----------------------------------------------------------------------------

variable "host_ip_allowlists" {
  description = "Hosts on this ACL that only listed IPv4 CIDRs may reach. For each entry, a request whose Host header equals host is blocked unless its source IP is in cidrs or, when bypass_header_name is set, it carries that header with the value host_ip_allowlist_bypass_values[name]. Requests for other hosts never match."
  type = list(object({
    name               = string
    host               = string
    cidrs              = list(string)
    bypass_header_name = optional(string)
  }))
  default = []

  validation {
    condition     = length(var.host_ip_allowlists) <= 9
    error_message = "host_ip_allowlists takes at most 9 entries (rule priorities 11 to 19)."
  }

  validation {
    condition     = length(distinct([for entry in var.host_ip_allowlists : entry.name])) == length(var.host_ip_allowlists) && alltrue([for entry in var.host_ip_allowlists : can(regex("^[a-z0-9][a-z0-9-]*$", entry.name))])
    error_message = "Each host_ip_allowlists name must be unique and match ^[a-z0-9][a-z0-9-]*$."
  }

  # The host is matched exactly. An empty or partial host would block the other sites on the ACL.
  validation {
    condition     = alltrue([for entry in var.host_ip_allowlists : can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", entry.host))])
    error_message = "Each host_ip_allowlists host must be one full lowercase hostname, such as example.com."
  }

  validation {
    condition     = alltrue([for entry in var.host_ip_allowlists : length(entry.cidrs) > 0 && alltrue([for cidr in entry.cidrs : can(cidrnetmask(cidr))])])
    error_message = "Each host_ip_allowlists entry needs at least one IPv4 CIDR."
  }

  validation {
    condition     = alltrue([for entry in var.host_ip_allowlists : entry.bypass_header_name == null || can(regex("^[a-z0-9-]+$", entry.bypass_header_name))])
    error_message = "bypass_header_name must be lowercase letters, digits and hyphens (WAF requires lowercase)."
  }
}

variable "host_ip_allowlist_bypass_values" {
  description = "Exact header value per host_ip_allowlists name. Required for each entry that sets bypass_header_name. Kept apart from host_ip_allowlists because a sensitive value cannot key a resource for_each."
  type        = map(string)
  default     = {}
  sensitive   = true
}

# -----------------------------------------------------------------------------
# Per-host path rate limits
# -----------------------------------------------------------------------------

variable "host_path_rate_limits" {
  description = "Rate limits for one path prefix on one host or a set of hosts, counted per source IP. Each entry gives either host (one hostname) or hosts (one or more hostnames, counted together). For each entry, a source IP that sends more than limit requests whose Host header equals host, or any of hosts, and whose URI path starts with path_prefix within evaluation_window_sec seconds gets action (block or count) on the excess until its rate drops: with hosts, the requests to all of them add up to one count. With method, only requests of that HTTP method count, so a form's POST can be limited while the reads that share its path are not. Requests for other hosts, paths or methods never match. Trusted IPs are allowed before this rule runs. Each entry is one rate-based rule, and AWS allows 10 in a web ACL, the module's own (up to 5) included."
  type = list(object({
    name                  = string
    host                  = optional(string)
    hosts                 = optional(list(string), [])
    path_prefix           = string
    method                = optional(string)
    limit                 = number
    evaluation_window_sec = optional(number, 300)
    action                = optional(string, "block")
  }))
  default = []

  validation {
    condition     = length(var.host_path_rate_limits) <= 7
    error_message = "host_path_rate_limits takes at most 7 entries: AWS allows 10 rate-based rules in a web ACL and the module has up to 3 of its own (HardDynamicRate, SoftDynamicRate, StaticObservationRate; fewer entries still fit with RateLimitBetterAuth or ReadGuardSpeed on; the web ACL's precondition checks the total)."
  }

  validation {
    condition     = length(distinct([for entry in var.host_path_rate_limits : entry.name])) == length(var.host_path_rate_limits) && alltrue([for entry in var.host_path_rate_limits : can(regex("^[a-z0-9][a-z0-9-]*$", entry.name))])
    error_message = "Each host_path_rate_limits name must be unique and match ^[a-z0-9][a-z0-9-]*$."
  }

  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : (entry.host == null) != (length(entry.hosts) == 0)])
    error_message = "Each host_path_rate_limits entry gives either host or a non-empty hosts, not both."
  }

  # The host is matched exactly, as in host_ip_allowlists: a partial host would rate-limit the other sites on the ACL.
  validation {
    condition = alltrue(flatten([for entry in var.host_path_rate_limits : [
      for host in concat(entry.host == null ? [] : [entry.host], entry.hosts) : can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", host))
    ]]))
    error_message = "Each host_path_rate_limits host, and each entry of hosts, must be one full lowercase hostname, such as example.com."
  }

  # hosts becomes one inline regex, ^(a\.com|b\.com)$ (main.tf), and AWS WAF takes at most 512 characters in one.
  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : length("^(${join("|", [for host in entry.hosts : replace(host, ".", "\\.")])})$") <= 512])
    error_message = "Each host_path_rate_limits hosts list must fit one 512-character regex: shorten it or split the entry."
  }

  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : startswith(entry.path_prefix, "/") && entry.path_prefix == lower(entry.path_prefix)])
    error_message = "Each host_path_rate_limits path_prefix must start with / and be lowercase (the rule lowercases the request path before matching)."
  }

  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : entry.method == null || contains(["GET", "HEAD", "POST", "PUT", "PATCH", "DELETE"], coalesce(entry.method, "-"))])
    error_message = "Each host_path_rate_limits method, when given, must be one uppercase HTTP method: GET, HEAD, POST, PUT, PATCH or DELETE."
  }

  # 10 is the smallest limit AWS WAF accepts for a rate-based rule.
  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : entry.limit >= 10 && floor(entry.limit) == entry.limit])
    error_message = "Each host_path_rate_limits limit must be a whole number of at least 10."
  }

  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : contains([60, 120, 300, 600], entry.evaluation_window_sec)])
    error_message = "Each host_path_rate_limits evaluation_window_sec must be 60, 120, 300, or 600."
  }

  validation {
    condition     = alltrue([for entry in var.host_path_rate_limits : contains(["count", "block"], entry.action)])
    error_message = "Each host_path_rate_limits action must be count or block."
  }
}

# -----------------------------------------------------------------------------
# Read guard: eight rules (priorities 200 to 207) and 20 address sets that watch
# how many directory pages each client reads on one host. Off unless
# read_guard_host is set. ReadGuardOwn allows the site's own build;
# ReadGuardCrawler only counts and labels; the other six count or act by
# read_guard_actions, and block with read_guard_block_status_code.
# -----------------------------------------------------------------------------

variable "read_guard_host" {
  description = "The one host the read guard watches, matched exactly after lowercasing. Null (default) creates none of its rules or address sets."
  type        = string
  default     = null

  # The host is matched exactly, as in host_ip_allowlists: a partial host would count or block the other sites on the ACL.
  validation {
    condition     = var.read_guard_host == null || can(regex("^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$", var.read_guard_host))
    error_message = "read_guard_host must be one full lowercase hostname, such as example.com."
  }
}

variable "read_guard_own_header_name" {
  description = "Header the site's own build sends with read_guard_own_header_value. ReadGuardOwn allows a request for read_guard_host that carries it, before any other read-guard rule. Null (default) omits ReadGuardOwn."
  type        = string
  default     = null

  validation {
    condition     = var.read_guard_own_header_name == null || can(regex("^[a-z0-9-]+$", var.read_guard_own_header_name))
    error_message = "read_guard_own_header_name must be lowercase letters, digits and hyphens (WAF requires lowercase)."
  }
}

variable "read_guard_own_header_value" {
  description = "Exact value of read_guard_own_header_name. Required when that name is set. Kept apart from it because a sensitive value cannot drive a dynamic block's for_each."
  type        = string
  default     = null
  sensitive   = true

  validation {
    condition     = var.read_guard_own_header_name == null || var.read_guard_own_header_value != null
    error_message = "read_guard_own_header_value is required when read_guard_own_header_name is set."
  }
}

variable "read_guard_crawler_lists" {
  description = "Crawler lists, list name => user-agent regex (lowercase; matched after lowercasing the user agent). Each list gets two empty address sets, <name_prefix>-readguard-<list>-ipv4 and -ipv6, that a job outside this module fills with the operator's published ranges. ReadGuardCrawler labels readguard:crawler:verified a request whose user agent matches a list's regex and whose address is in that same list's sets, on any host. Default empty: no ReadGuardCrawler rule."
  type        = map(string)
  default     = {}

  validation {
    condition     = alltrue([for list in keys(var.read_guard_crawler_lists) : can(regex("^[a-z0-9][a-z0-9-]*$", list)) && list != "volume"])
    error_message = "Each read_guard_crawler_lists name must match ^[a-z0-9][a-z0-9-]*$ (it names two address sets) and must not be volume (the volume sets' name)."
  }

  # 512 characters is the longest inline regex WAF accepts.
  validation {
    condition     = alltrue([for pattern in values(var.read_guard_crawler_lists) : length(pattern) > 0 && length(pattern) <= 512 && pattern == lower(pattern) && can(regexall(pattern, ""))])
    error_message = "Each read_guard_crawler_lists regex must be a valid lowercase regex of 1 to 512 characters."
  }
}

variable "read_guard_script_agent_regex" {
  description = "User-agent regex of script libraries (lowercase; matched after lowercasing the user agent). One of the checks of ReadGuardScriptShape. Null (default) leaves the check out; with read_guard_host set, this or read_guard_blocked_crawler_names is needed."
  type        = string
  default     = null

  validation {
    condition     = var.read_guard_script_agent_regex == null || try(length(var.read_guard_script_agent_regex) > 0 && length(var.read_guard_script_agent_regex) <= 512 && var.read_guard_script_agent_regex == lower(var.read_guard_script_agent_regex) && can(regexall(var.read_guard_script_agent_regex, "")), false)
    error_message = "read_guard_script_agent_regex must be a valid lowercase regex of 1 to 512 characters."
  }
}

variable "read_guard_blocked_crawler_names" {
  description = "Crawler names (lowercase) that ReadGuardScriptShape matches anywhere in the user agent, so a crawler that keeps reading past the limits from changing addresses is stopped by name once that rule blocks. A verified crawler (readguard:crawler:verified) never matches. Default empty."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for crawler in var.read_guard_blocked_crawler_names : can(regex("^[a-z0-9][a-z0-9._-]*$", crawler))])
    error_message = "Each read_guard_blocked_crawler_names entry must be lowercase letters, digits, dots, underscores and hyphens."
  }

  # The names join into one inline regex, and 512 characters is the longest WAF accepts.
  validation {
    condition     = length(join("|", [for crawler in var.read_guard_blocked_crawler_names : replace(crawler, ".", "\\.")])) <= 512
    error_message = "read_guard_blocked_crawler_names is too long for one 512-character WAF regex."
  }
}

variable "read_guard_exempt_path_prefixes" {
  description = "URI path prefixes ReadGuardScriptShape and ReadGuardFakeChrome never match (compared as sent, case-sensitive), for callers that carry their own credential, such as a server calling an internal API. Default empty."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for prefix in var.read_guard_exempt_path_prefixes : startswith(prefix, "/")])
    error_message = "Each read_guard_exempt_path_prefixes entry must start with /."
  }
}

variable "read_guard_speed_limit" {
  description = "ReadGuardSpeed: more than this many GET requests for profile data (page, page data or API, without the preloads a browser sends for links on screen) for read_guard_host from one address within read_guard_speed_window_sec. Null (default) omits ReadGuardSpeed."
  type        = number
  default     = null

  # 10 is the smallest limit AWS WAF accepts for a rate-based rule.
  validation {
    condition     = var.read_guard_speed_limit == null || try(var.read_guard_speed_limit >= 10 && floor(var.read_guard_speed_limit) == var.read_guard_speed_limit, false)
    error_message = "read_guard_speed_limit must be a whole number of at least 10."
  }
}

variable "read_guard_speed_window_sec" {
  description = "Evaluation window of ReadGuardSpeed in seconds."
  type        = number
  default     = 600

  validation {
    condition     = contains([60, 120, 300, 600], var.read_guard_speed_window_sec)
    error_message = "read_guard_speed_window_sec must be 60, 120, 300, or 600."
  }
}

variable "read_guard_cloud_asns" {
  description = "Network numbers (ASNs) of cloud providers. ReadGuardCloudBrowser matches a browser's user agent that opens a profile page from one of them. Default empty: no ReadGuardCloudBrowser rule."
  type        = list(number)
  default     = []

  # WAF accepts at most 100 in one statement.
  validation {
    condition     = length(var.read_guard_cloud_asns) <= 100 && alltrue([for asn in var.read_guard_cloud_asns : asn >= 1 && asn <= 4294967295 && floor(asn) == asn])
    error_message = "read_guard_cloud_asns must be at most 100 whole numbers from 1 to 4294967295."
  }
}

variable "read_guard_actions" {
  description = "Action of each switchable read-guard rule, each count by default. script_shape (ReadGuardScriptShape), browser_headers (ReadGuardBrowserHeaders), volume (ReadGuardVolume), speed (ReadGuardSpeed) and fake_chrome (ReadGuardFakeChrome) take count or block; cloud_browser (ReadGuardCloudBrowser) takes count or challenge, because people behind a cloud network must be able to pass."
  type = object({
    script_shape    = optional(string, "count")
    browser_headers = optional(string, "count")
    volume          = optional(string, "count")
    speed           = optional(string, "count")
    fake_chrome     = optional(string, "count")
    cloud_browser   = optional(string, "count")
  })
  default = {}

  validation {
    condition     = alltrue([for rule, action in var.read_guard_actions : contains(rule == "cloud_browser" ? ["count", "challenge"] : ["count", "block"], action)])
    error_message = "Each read_guard_actions value must be count or block, and cloud_browser count or challenge."
  }
}

# A firewall block is a 403, which CloudFront's custom error responses turn into the site's "page not found".
# A read-guard block answers with this code and a Retry-After header instead.
variable "read_guard_block_status_code" {
  description = "Status code a read-guard rule answers with when its action is block."
  type        = number
  default     = 429

  validation {
    condition     = var.read_guard_block_status_code >= 200 && var.read_guard_block_status_code <= 599 && floor(var.read_guard_block_status_code) == var.read_guard_block_status_code
    error_message = "read_guard_block_status_code must be a whole number from 200 to 599."
  }
}

variable "read_guard_retry_after_seconds" {
  description = "Value of the Retry-After header on a read-guard block."
  type        = number
  default     = 600

  validation {
    condition     = var.read_guard_retry_after_seconds >= 0 && floor(var.read_guard_retry_after_seconds) == var.read_guard_retry_after_seconds
    error_message = "read_guard_retry_after_seconds must be a whole number of seconds."
  }
}

# -----------------------------------------------------------------------------
# Logging
# -----------------------------------------------------------------------------

variable "log_group_name" {
  description = "CloudWatch log group name. Must start with aws-waf-logs-. Defaults to aws-waf-logs-<name_prefix>."
  type        = string
  default     = null

  validation {
    condition     = var.log_group_name == null || try(startswith(var.log_group_name, "aws-waf-logs-"), false)
    error_message = "log_group_name must start with aws-waf-logs-."
  }
}

variable "log_retention_days" {
  description = "CloudWatch log group retention in days."
  type        = number
  default     = 30
}

variable "log_redacted_header_names" {
  description = "Request headers whose values the WAF logs replace with REDACTED (lowercase; WAF matches header names case-insensitively). The bypass header is always redacted on top of these. Session cookies and bearer tokens would otherwise sit in the log group for log_retention_days, readable by anyone with CloudWatch Logs read access."
  type        = list(string)
  default     = ["authorization", "cookie"]

  validation {
    condition     = alltrue([for name in var.log_redacted_header_names : name == lower(name)])
    error_message = "log_redacted_header_names must be lowercase."
  }
}

variable "sampled_requests_enabled" {
  description = "Enable WAF sampled-request visibility on rules."
  type        = bool
  default     = true
}
