# Account-level alerting objects that exist in Cloudflare and belong in the tree.
#
# Same rule as the zone imports: an object created in the dashboard is adopted by id so a
# lost state can be rebuilt, and a dashboard edit shows up as a difference.

import {
  to = cloudflare_notification_policy.aop_certificate_expiry
  id = "8c4bb66b8910ded785480b1599dac8e2/54898829d44d4f1fb9942278eb431c09"
}
