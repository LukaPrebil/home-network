# Zone-level Authenticated Origin Pulls certificate.
#
# The leaf and its key are minted by scripts/mint-aop-cert.sh and arrive as
# TF_VAR_aop_leaf_cert and TF_VAR_aop_leaf_key from `sops exec-env`, or from repository
# secrets in CI. The matching CA certificate is committed, because a CA certificate is
# public; only the leaf key is secret.

locals {
  # trimspace because a SOPS value carries a trailing newline and a repository secret may
  # not. Without it the two differ by one byte and every CI run plans an update.
  aop_leaf_fingerprint = sha256(join("", [
    trimspace(var.aop_leaf_cert),
    trimspace(var.aop_leaf_key),
  ]))
}

# The fingerprint is the rotation trigger. Replacing this resource replaces the certificate
# with it, so publishing a new leaf is a normal apply rather than an argument somebody has
# to remember.
resource "terraform_data" "aop_leaf" {
  input = local.aop_leaf_fingerprint
}

resource "cloudflare_authenticated_origin_pulls_certificate" "lukapg" {
  zone_id     = cloudflare_zone.lukapg.id
  certificate = trimspace(var.aop_leaf_cert)
  private_key = trimspace(var.aop_leaf_key)

  # The provider cannot update this resource in place: an update returns the attributes
  # re-encoded and Terraform aborts with "inconsistent result after apply". Ignoring the
  # attributes leaves replacement as the only path, which is the one that works.
  lifecycle {
    ignore_changes       = [certificate, private_key]
    replace_triggered_by = [terraform_data.aop_leaf]
  }
}

# Zone-level enablement is its own endpoint, not a zone setting: tls_client_auth is the
# Global toggle, which uses Cloudflare's shared certificate. This one makes the zone use
# the certificate uploaded above.
resource "cloudflare_authenticated_origin_pulls_settings" "lukapg" {
  zone_id = cloudflare_zone.lukapg.id
  enabled = true
}
