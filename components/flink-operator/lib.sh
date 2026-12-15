# shellcheck shell=bash
# lib.sh — the webhook keystore's password, shared by install.sh, drift.sh
# and verify.sh. Sourced after lib/common.sh and hl_load_profile.
#
# The chart ships it as a Secret with a public default (`password1234`);
# render.sh leaves that out and install.sh makes it with a random one (D5).
# cert-manager writes the webhook's PKCS#12 keystore under that password, and
# the webhook container opens it with the same Secret.
#
# shellcheck disable=SC2034   # read by the scripts that source this file

FLINK_WEBHOOK_SECRET=flink-operator-webhook-secret

# The password, decoded; empty when the Secret or the key is absent.
flink_webhook_password() {
  kc -n flink-operator get secret "$FLINK_WEBHOOK_SECRET" -o jsonpath='{.data.password}' 2>/dev/null | base64 -d 2>/dev/null || true
}
# Only the shape install.sh makes: 32 hex digits, never upstream's default.
flink_webhook_password_shape() { [[ "$1" =~ ^[0-9a-f]{32}$ ]]; }

# The Flink of FLINK_IMAGE, from its tag (<flink>-scala_<scala>-java<java>),
# and as a FlinkDeployment's spec.flinkVersion names it (v<major>_<minor>).
flink_version() { local v="${FLINK_IMAGE%@*}"; v="${v##*:}"; printf '%s\n' "${v%%-*}"; }
flink_api_version() { local v; v="$(flink_version)"; v="${v%.*}"; printf 'v%s\n' "${v//./_}"; }
