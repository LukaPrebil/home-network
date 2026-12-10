# Certificate expiry notification for the zone-level Authenticated Origin Pulls
# certificate. Without it the first sign of a lapsed certificate is every public route
# returning 525, because the origin requires a client certificate that Cloudflare can no
# longer present.
#
# The policy predates this file: it was created in the dashboard under the name "Default
# notification". Declaring it adopts it rather than adding a second one, which would
# email the same address twice for the same event.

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
