#!/usr/bin/env bash
#
# render.sh — regenerate components/redis-multi-user/manifests/ (spec P4-7).
#
#   manifests/01-controller.yaml  extra/controller.yaml.tmpl with the hook
#                                 (extra/sync.py) inside its ConfigMap: the
#                                 hook's Deployment, Service and
#                                 NetworkPolicy, metacontroller's right to
#                                 NetworkPolicies, and the DecoratorController
#
# There is no upstream manifest to fetch: the pins are REDIS_IMAGE and
# PYTHON312_BASE_IMAGE. Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require envsubst sha256sum
[[ -n "${REDIS_IMAGE:-}" && -n "${PYTHON312_BASE_IMAGE:-}" ]] \
  || die "redis-multi-user: REDIS_IMAGE and PYTHON312_BASE_IMAGE must be set (versions.env)"

here="$HL_ROOT/components/redis-multi-user"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

# The hook, indented into the ConfigMap's block scalar. Empty lines stay
# empty, so no line ends in spaces.
SYNC_PY="$(sed 's/^\(.\)/    \1/' "$here/extra/sync.py")"
SYNC_PY_SHA256="$(sha256sum "$here/extra/sync.py" | cut -d' ' -f1)"
export SYNC_PY SYNC_PY_SHA256

# shellcheck disable=SC2016   # the literal variable names envsubst replaces
{ hl_rendered_header components/redis-multi-user/render.sh "extra/controller.yaml.tmpl and extra/sync.py @ ${REDIS_IMAGE%@*}, ${PYTHON312_BASE_IMAGE%@*}"
  envsubst '${SYNC_PY} ${SYNC_PY_SHA256} ${REDIS_IMAGE} ${PYTHON312_BASE_IMAGE}' < "$here/extra/controller.yaml.tmpl"; } > "$tmp/01-controller.yaml"

mkdir -p "$here/manifests"
mv "$tmp/01-controller.yaml" "$here/manifests/01-controller.yaml"
ok "rendered manifests/01-controller.yaml ($(grep -c '^kind:' "$here/manifests/01-controller.yaml") objects)"
