# Zone-level Authenticated Origin Pulls certificate.
#
# The leaf and its key are minted by scripts/mint-aop-cert.sh and arrive as
# TF_VAR_aop_leaf_cert and TF_VAR_aop_leaf_key from `sops exec-env`, or from repository
# secrets in CI. The matching CA certificate is committed, because a CA certificate is
# public; only the leaf key is secret.

resource "cloudflare_authenticated_origin_pulls_certificate" "lukapg" {
  zone_id     = cloudflare_zone.lukapg.id
  certificate = trimspace(var.aop_leaf_cert)
  private_key = trimspace(var.aop_leaf_key)

  # The provider cannot update this resource in place: an update comes back re-encoded and
  # Terraform aborts with "inconsistent result after apply". The attributes are therefore
  # ignored, and a new certificate is published with an explicit replace, which is the path
  # that works. trimspace exists because a SOPS value ends with a newline and a repository
  # secret may not, which otherwise plans an update on every CI run.
  lifecycle {
    ignore_changes = [certificate, private_key]
  }
}

# Zone-level enablement is its own endpoint, not a zone setting: tls_client_auth is the
# Global toggle, which uses Cloudflare's shared certificate. This one makes the zone use
# the certificate uploaded above.
resource "cloudflare_authenticated_origin_pulls_settings" "lukapg" {
  zone_id = cloudflare_zone.lukapg.id
  enabled = true
}
