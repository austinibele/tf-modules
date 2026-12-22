# -----------------------------------------------------------------------------
# One home for the probe patterns and the user-agent name lists.
#
# Readers: cloudfront_waf (its two built-in pattern sets), the stacks that pass
# probe_patterns to cloudfront_waf, and edge_function (the edge guard). So the
# sites that keep AWS's firewall and the sites the guard protects match the same
# paths. Every pattern is written for both engines: RE2 (AWS WAF) and JavaScript
# (the guard), with no lookarounds and no backreferences.
# Matched on the path after two URL decodes, lowercasing and path normalisation.
# Plan: CRM docs/plans/2026-12-22_0936_shared-edge-guard-function.md, item 1.1.
# -----------------------------------------------------------------------------

locals {
  path_patterns_impossible = [
    "(^|/)\\.env($|[./])",
    "(^|/)\\.(git|svn|hg)($|/)",
    "(^|/)\\.aws/credentials$",
    "(^|/)proc/(self|[0-9]+)/environ$",
    "(^|/)etc/(passwd|shadow)$",
  ]

  path_patterns_remainder = [
    "(^|/)(package(-lock)?\\.json|pnpm-lock\\.yaml|yarn\\.lock|next\\.config\\.(js|mjs|cjs|ts)|serverless\\.ya?ml|terraform\\.tfstate(\\.backup)?|[^/]+\\.tfvars(\\.json)?)$",
    "(^|/)vendor/phpunit/phpunit/(src/)?util/php/eval-stdin\\.php$",
    "(^|/)(wp-config\\.php|\\.htaccess|\\.htpasswd|composer\\.(json|lock)|auth\\.json|appsettings(\\.[^/]+)?\\.json)$",
  ]

  # Software none of these sites run. 30 days of firewall logs (to 2026-11-03) matched 98k prod and 27k live
  # requests, all scanners, and no CRM, MyVisa, BuscaDoc or website route.
  path_patterns_probe = [
    "\\.php[0-9]?$",
    "(^|/)wp-(admin|content|includes|json)(/|$)",
    "(^|/)(wordpress|wp)(/|$)",
    "(^|/)cgi-bin(/|$)",
    "(^|/)xmlrpc$",
  ]

  # Crawler and agent names by operator, lowercase. A list's name is the name of the address list
  # the waf-read-guard Lambda fills from that operator's published ranges.
  agent_names = {
    "google-crawlers" = ["googlebot", "googleother", "google-inspectiontool", "google-cloudvertexbot", "storebot-google", "adsbot-google", "mediapartners-google", "apis-google", "google-safety"]
    # Kept apart from google-crawlers: these ranges include App Engine addresses any customer can use.
    "google-fetchers" = ["google-read-aloud", "google-site-verification", "feedfetcher-google", "chrome-lighthouse"]
    "openai"          = ["gptbot", "oai-searchbot", "chatgpt-user", "oai-adsbot"]
    "anthropic"       = ["claudebot", "claude-user", "claude-searchbot", "anthropic-ai"]
    "microsoft"       = ["bingbot", "bingpreview", "adidxbot", "microsoftpreview", "msnbot"]
    "apple"           = ["applebot"]
    "meta"            = ["facebookexternalhit", "facebot", "meta-externalagent", "meta-externalfetcher", "meta-webindexer", "meta-externalads"]
    "perplexity"      = ["perplexitybot", "perplexity-user"]
    "amazon"          = ["amazonbot", "amzn-searchbot", "amzn-user"]
  }

  # Script libraries, lowercase: the scraper investigation's classifier (UserAgentFamily.SCRIPTS). Matched as a
  # whole token of the user agent, or the whole user agent "node".
  script_names = [
    "curl", "wget", "python-requests", "python-urllib", "python-httpx", "aiohttp", "go-http-client", "node-fetch",
    "undici", "axios", "okhttp", "java", "libwww-perl", "scrapy", "phantomjs", "apache-httpclient", "httrack",
    "httpx", "dart", "ruby", "fasthttp", "got", "postmanruntime", "insomnia", "zgrab", "masscan", "nmap",
    "l9explore", "nuclei", "winhttp", "restsharp", "guzzlehttp", "colly", "bun", "deno", "reqwest", "lua-resty",
    "cfnetwork", "dalvik",
  ]

  # The AI assistants and their crawlers: the names the guard labels "ai:<name>" on a form post.
  ai_agent_lists = ["openai", "anthropic", "perplexity"]
}

output "path_patterns_impossible" {
  description = "Paths no site serves: secrets, version control, system files (cloudfront_waf's paths_impossible set)."
  value       = local.path_patterns_impossible
}

output "path_patterns_remainder" {
  description = "Build and dependency files a scanner asks for (cloudfront_waf's paths_remainder set)."
  value       = local.path_patterns_remainder
}

output "path_patterns_probe" {
  description = "Paths of software none of these sites run: PHP, WordPress, CGI, xmlrpc. Passed to cloudfront_waf as probe_patterns."
  value       = local.path_patterns_probe
}

output "path_patterns" {
  description = "Every probe pattern, the three lists joined: what the edge guard matches."
  value       = concat(local.path_patterns_impossible, local.path_patterns_remainder, local.path_patterns_probe)
}

output "agent_names" {
  description = "Crawler and agent names by operator list, lowercase."
  value       = local.agent_names
}

output "ai_agent_names" {
  description = "The names of the AI assistant lists (openai, anthropic, perplexity), flattened: what the guard labels ai:<name>."
  value       = flatten([for list in local.ai_agent_lists : local.agent_names[list]])
}

output "script_names" {
  description = "Script and HTTP-library names, lowercase, matched as a whole token of the user agent."
  value       = local.script_names
}
