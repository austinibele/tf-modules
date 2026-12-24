variable "name" {
  description = "The CloudFront function's name. With the guard on, its log group is /aws/cloudfront/function/<name>."
  type        = string
}

variable "comment" {
  description = "The function's comment. With the guard on, the module puts the guard's version and profile in front of it."
  type        = string
  default     = ""
}

variable "store_arn" {
  description = "The account's key value store (infra-shared output edge_store_arn). Required unless guard is off and origin_verify is null."
  type        = string
  default     = null
}

variable "guard" {
  description = "public: the guard runs, and a site with an unreadable store stays open. private: also refuses every address not on the private_allowlist list, and refuses when it can't be read. off: no checks (only_paths and origin_verify still apply)."
  type        = string
  default     = "public"

  validation {
    condition     = contains(["public", "private", "off"], var.guard)
    error_message = "guard is public, private or off."
  }
}

variable "private_allowlist" {
  description = "With guard private: the name of the store key allow:<name> that lists the addresses let in (JSON list of IPv4 CIDRs or exact IPv6 addresses)."
  type        = string
  default     = null
}

variable "config_key" {
  description = "The store key holding the switches, trusted addresses and denied paths. Only infra-shared's self-test functions read another (cfg:selftest)."
  type        = string
  default     = "cfg"
}

variable "skip_rules" {
  description = "Rules this function never applies, whatever the store's switches say."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for rule in var.skip_rules : contains(["ban", "probe", "scan", "ua_quote", "ch_mismatch"], rule)])
    error_message = "skip_rules takes ban, probe, scan, ua_quote and ch_mismatch."
  }
}

variable "only_paths" {
  description = "When set, every other path answers 404 before any other step, trusted addresses included. It has no switch. For a distribution that sends every path to a shared origin (the CRM's stream hosts)."
  type        = list(string)
  default     = []

  validation {
    condition     = alltrue([for path in var.only_paths : startswith(path, "/")])
    error_message = "Each of only_paths starts with /."
  }
}

variable "origin_verify" {
  description = "Sets these headers from the store key, after the guard and before the site's logic, as infra-shared's origin-verify function does. Null: no header."
  type = object({
    key          = string
    header_names = list(string)
  })
  default = null
}

variable "handler_code" {
  description = "The site's own logic. With the guard on, only_paths or origin_verify, it defines siteHandler(event) and neither handler nor the store import (the module writes both and provides kvs). With guard off and nothing else, it is the whole function, emitted unchanged. Null: the request is returned."
  type        = string
  default     = null
}

variable "log_retention_days" {
  description = "Days the guard's log lines are kept."
  type        = number
  default     = 30
}

variable "tags" {
  description = "Tags for the log group."
  type        = map(string)
  default     = {}
}
