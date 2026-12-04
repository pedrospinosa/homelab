#!/usr/bin/env bash
#
# render-kind.sh — print the profile's kind config: cluster/kind.yaml.tmpl
# with the name, the node image and the host ports filled in (spec C4).
#
#   HL_PROFILE=test cluster/render-kind.sh > /tmp/kind.yaml
#
# Only the variables listed below are substituted, so any other `$` in the
# template stays as written. A mapping whose host port the profile leaves
# empty is dropped: a profile publishes only what it runs.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile
hl_require envsubst python3-yaml

# shellcheck disable=SC2016   # the literal list envsubst substitutes
vars='${CLUSTER_NAME} ${KIND_NODE_IMAGE} ${IMAGE_GC_MAX_AGE} ${API_PORT} ${KFP_UI_PORT} ${S3_PORT} ${PORT_30888} ${ARGO_PORT}'

# Every port must be set by the profile, empty or not: an unset one (a typo,
# a forgotten line) would otherwise drop a create-time mapping silently.
for v in API_PORT KFP_UI_PORT S3_PORT PORT_30888 ARGO_PORT; do
  [[ -n "${!v+x}" ]] || die "render-kind: profile '$HL_PROFILE' does not set $v (set it, empty if unpublished)"
done
[[ -n "$API_PORT" ]] || die "render-kind: profile '$HL_PROFILE' has an empty API_PORT"
# The gateway is all four ports (host and node side) or none.
[[ "$IMAGE_GC_MAX_AGE" =~ ^[0-9]+[smh]$ ]] || die "render-kind: IMAGE_GC_MAX_AGE is '$IMAGE_GC_MAX_AGE', not a duration such as 168h"

tmp="$(mktemp)"
trap 'rm -f "$tmp"' EXIT
envsubst "$vars" < "$HL_ROOT/cluster/kind.yaml.tmpl" > "$tmp"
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
print(yaml.safe_dump(c, sort_keys=False, default_flow_style=False, width=float("inf")), end="")
' "$tmp"
else
  cat "$tmp"
fi
