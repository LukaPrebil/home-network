# Inputs that are not credentials
#
# CLOUDFLARE_API_TOKEN and the S3 key arrive as environment variables through
# `sops exec-env iac/secrets.sops.yaml 'tofu ...'`, so nothing here has a
# default and nothing here is written into a var file.

variable "state_passphrase" {
  description = <<-EOT
    Passphrase for OpenTofu state encryption at rest (pbkdf2, minimum 16
    characters). Supplied as TF_VAR_state_passphrase by sops exec-env.
  EOT
  type        = string
  sensitive   = true
  nullable    = false
}

variable "cloudflare_account_id" {
  description = <<-EOT
    The one Cloudflare account both zones belong to. Not a credential - it
    appears in every API URL and in the state - so it is a plain default
    rather than another SOPS key. Override it to run this root against a
    different account.
  EOT
  type        = string
  nullable    = false
  default     = "8c4bb66b8910ded785480b1599dac8e2"
}

variable "lukapg_public_ipv4" {
  description = <<-EOT
    Origin address behind the proxied lukapg.dev A records. Supplied as
    TF_VAR_lukapg_public_ipv4 by sops exec-env. Sensitive on purpose: the records
    are proxied, so publishing the origin in a plan log or a PR comment would
    hand out the address the proxy exists to hide.
  EOT
  type        = string
  sensitive   = true
  nullable    = false
}

variable "aop_leaf_cert" {
  description = <<-EOT
    Client certificate Cloudflare presents to the origin, minted by
    scripts/mint-aop-cert.sh and supplied as TF_VAR_aop_leaf_cert by sops exec-env. The
    matching CA certificate is committed, because a CA certificate is public; only the
    leaf key is secret.
  EOT
  type        = string
  sensitive   = true
  nullable    = false
}

variable "aop_leaf_key" {
  description = <<-EOT
    Private key for the certificate above, supplied as TF_VAR_aop_leaf_key by sops
    exec-env. Cloudflare presents the certificate, so it holds a copy by design; this
    copy is what Terraform uploads on every apply.
  EOT
  type        = string
  sensitive   = true
  nullable    = false
}

variable "alert_email" {
  description = <<-EOT
    Inbox for the certificate expiry notification. The same address already receives the
    Let's Encrypt notices through traefik_acme_email in host_vars/traefik.yml, so one inbox
    holds every certificate that can take the public routes down. Ansible and OpenTofu
    cannot read each other's variables, hence the second copy.
  EOT
  type        = string
  nullable    = false
  default     = "luka.prebil.grintal@proton.me"
}
