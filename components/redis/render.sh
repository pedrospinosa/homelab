#!/usr/bin/env bash
#
# render.sh — regenerate components/redis/manifests/ (spec P3-3).
#
#   manifests/01-namespace.yaml   the redis namespace
#   manifests/02-redis.yaml       extra/redis.yaml.tmpl: the Deployment, its
#                                 Service, and the NetworkPolicy that lets only
#                                 the KFP namespace connect
#
# There is no upstream chart or manifest to fetch: the only pin is
# REDIS_IMAGE. Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require envsubst
[[ -n "${REDIS_IMAGE:-}" && -n "${KFP_NAMESPACE:-}" ]] || die "redis: REDIS_IMAGE and KFP_NAMESPACE must be set (versions.env, profiles/common.env)"

here="$HL_ROOT/components/redis"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT

{ hl_rendered_header components/redis/render.sh "the redis namespace @ ${REDIS_IMAGE%@*}"
  cat <<'NS'
apiVersion: v1
kind: Namespace
metadata:
  name: redis
NS
} > "$tmp/01-namespace.yaml"
# shellcheck disable=SC2016   # the literal variable names envsubst replaces
{ hl_rendered_header components/redis/render.sh "extra/redis.yaml.tmpl @ ${REDIS_IMAGE%@*}"
  envsubst '${REDIS_IMAGE} ${KFP_NAMESPACE}' < "$here/extra/redis.yaml.tmpl"; } > "$tmp/02-redis.yaml"

mkdir -p "$here/manifests"
for f in 01-namespace.yaml 02-redis.yaml; do
  mv "$tmp/$f" "$here/manifests/$f"
  ok "rendered manifests/$f ($(grep -c '^kind:' "$here/manifests/$f") objects)"
done
