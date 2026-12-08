# Certificate expiry notification for the zone-level Authenticated Origin Pulls
# certificate. Without it the first sign of a lapsed certificate is every public route
# returning 525, because the origin requires a client certificate that Cloudflare can no
# longer present.
#
# The alert type covers custom uploaded zone-level certificates; Cloudflare sends its
# notices ahead of the expiry date, so the renewal run has time to happen.

resource "cloudflare_notification_policy" "aop_certificate_expiry" {
  account_id = var.cloudflare_account_id
  name       = "lukapg.dev zone-level AOP certificate expiration"
  alert_type = "zone_aop_custom_certificate_expiration_type"
  enabled    = true

  mechanisms = {
    email = [{
      id = var.alert_email
    }]
  }
}
