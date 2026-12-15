#!/usr/bin/env bash
#
# drift.sh — is the object install.sh creates instead of committing (D5) as
# install.sh would leave it? The webhook keystore's password Secret, holding
# a password of the shape install.sh makes. Read-only; prints no password.
# Exit 0 as it should be, 1 not (with a line saying why), 2 cannot ask.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
# shellcheck source=components/flink-operator/lib.sh
source "$(dirname "$0")/lib.sh"

if ! kc -n flink-operator get secret "$FLINK_WEBHOOK_SECRET" >/dev/null 2>&1; then
  kc get namespace flink-operator >/dev/null 2>&1 || { printf '      namespace flink-operator: missing (install.sh creates it)\n'; exit 1; }
  printf '      Secret flink-operator/%s: missing (install.sh creates it)\n' "$FLINK_WEBHOOK_SECRET"
  exit 1
fi
if ! flink_webhook_password_shape "$(flink_webhook_password)"; then
  printf '      Secret flink-operator/%s: its password is not one install.sh made\n' "$FLINK_WEBHOOK_SECRET"
  exit 1
fi
exit 0
