# Zone-level Authenticated Origin Pulls certificate.
#
# The leaf and its key are minted by scripts/mint-aop-cert.sh and arrive as
# TF_VAR_aop_leaf_cert and TF_VAR_aop_leaf_key from `sops exec-env`. Uploading this
# certificate is what moves the zone off Cloudflare's shared origin-pull
# certificate, so the origin verifies a certificate only this zone can present.
#
# Both values are sensitive: the provider marks private_key sensitive and the plan
# redacts it, but the leaf certificate is only kept out of logs by the same flag.

resource "cloudflare_authenticated_origin_pulls_certificate" "lukapg" {
  # Absent until the minted pair is in SOPS, so a merge never fails CI for a key
  # that has not been added yet.
  count = var.aop_leaf_cert == null ? 0 : 1

  zone_id     = cloudflare_zone.lukapg.id
  certificate = var.aop_leaf_cert
  private_key = var.aop_leaf_key
}

# Zone-level enablement is its own endpoint, not a zone setting: tls_client_auth is
# the Global toggle, which uses Cloudflare's shared certificate. This one makes the
# zone use the certificate uploaded above, and it is gated on that certificate
# existing so enabling it can never point at nothing.
resource "cloudflare_authenticated_origin_pulls_settings" "lukapg" {
  count   = var.aop_leaf_cert == null ? 0 : 1
  zone_id = cloudflare_zone.lukapg.id
  enabled = true
}
