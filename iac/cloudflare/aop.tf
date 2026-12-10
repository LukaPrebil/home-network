# Zone-level Authenticated Origin Pulls certificate, minted by scripts/mint-aop-cert.sh and
# supplied as TF_VAR_aop_leaf_cert and TF_VAR_aop_leaf_key from SOPS or repository secrets.

locals {
  # SOPS values end with a newline; repository secrets may not.
  aop_leaf_fingerprint = sha256(join("", [
    trimspace(var.aop_leaf_cert),
    trimspace(var.aop_leaf_key),
  ]))
}

# A new pair changes the fingerprint, which replaces the certificate.
resource "terraform_data" "aop_leaf" {
  input = local.aop_leaf_fingerprint
}

resource "cloudflare_authenticated_origin_pulls_certificate" "lukapg" {
  zone_id     = cloudflare_zone.lukapg.id
  certificate = trimspace(var.aop_leaf_cert)
  private_key = trimspace(var.aop_leaf_key)

  # The provider cannot update this in place, so replacement is the only path.
  lifecycle {
    ignore_changes       = [certificate, private_key]
    replace_triggered_by = [terraform_data.aop_leaf]
  }
}

# tls_client_auth is the Global toggle; this switches the zone to the certificate above.
resource "cloudflare_authenticated_origin_pulls_settings" "lukapg" {
  zone_id = cloudflare_zone.lukapg.id
  enabled = true
}
