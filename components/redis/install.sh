#!/usr/bin/env bash
#
# install.sh — Redis, Feast's online store (spec P3-3): the namespace, then
# the Deployment, Service and NetworkPolicy, waited for. Server-side apply,
# nothing fetched, nothing to create: Redis has no password here, so there is
# no Secret. Safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/redis/manifests"

hl_restore_replicas "$m/02-redis.yaml"
hl_apply -f "$m/01-namespace.yaml" >/dev/null
hl_apply -f "$m/02-redis.yaml" >/dev/null
kc -n redis rollout status deploy/redis --timeout=300s >/dev/null
ok "redis: ready at redis.redis.svc.cluster.local:6379; its NetworkPolicy admits $KFP_NAMESPACE"
