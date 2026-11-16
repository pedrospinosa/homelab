#!/usr/bin/env bash
#
# render-kind.sh — print the profile's kind config: cluster/kind.yaml.tmpl
# with the name, the node image and the host ports filled in (spec C4).
#
#   HL_PROFILE=test cluster/render-kind.sh > /tmp/kind.yaml
#
# Only the variables listed below are substituted, so any other `$` in the
# template stays as written. The 80/443 block between the hl:gateway markers
# is kept only when the profile has gateway ports; the marker lines
# themselves never reach the output. Any other mapping whose host port the
# profile leaves empty is dropped too: the platform profiles publish only the
# API server and the gateway (spec 5.2).

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile
hl_require envsubst python3-yaml

# shellcheck disable=SC2016   # the literal list envsubst substitutes
vars='${CLUSTER_NAME} ${KIND_NODE_IMAGE} ${API_PORT} ${KFP_UI_PORT} ${S3_PORT} ${PORT_30888} ${ARGO_PORT} ${GATEWAY_HTTP_PORT} ${GATEWAY_HTTPS_PORT}'

gateway=0
[[ -n "${GATEWAY_HTTP_PORT:-}" && -n "${GATEWAY_HTTPS_PORT:-}" ]] && gateway=1

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
awk -v keep="$gateway" '
  /# hl:gateway-begin/ { inblock = 1; next }
  /# hl:gateway-end/   { inblock = 0; next }
  inblock && !keep     { next }
  { print }
' "$HL_ROOT/cluster/kind.yaml.tmpl" | envsubst "$vars" > "$tmp"
# A mapping rendered with an empty host port parses as hostPort: null.
if grep -qE '^\s*hostPort:\s*$' "$tmp"; then
  python3 -I -c '
import sys, yaml
c = yaml.safe_load(open(sys.argv[1]))
for n in c.get("nodes", []):
    if "extraPortMappings" in n:
        n["extraPortMappings"] = [m for m in n["extraPortMappings"] if m.get("hostPort") is not None]
        if not n["extraPortMappings"]:
            del n["extraPortMappings"]
print(yaml.safe_dump(c, sort_keys=False, default_flow_style=False), end="")
' "$tmp"
else
  cat "$tmp"
fi
