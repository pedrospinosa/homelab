#!/usr/bin/env bash
#
# install.sh — Feast's online store in every Profile namespace (spec P4-7):
# on a GITOPS=1 profile the component's Argo CD Application (C13), or on a
# profile a person syncs, a word that it is not synced yet; elsewhere the
# file. Then waits for the hook, and for feast-redis in each Profile
# namespace there is. No Secret: Redis has no password, each namespace's
# NetworkPolicy is its access control. Fetches nothing; safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/redis-multi-user/manifests"

kc get crd decoratorcontrollers.metacontroller.k8s.io >/dev/null 2>&1 \
  || die "redis-multi-user: no metacontroller; components/kfp-multi-user installs it (earlier in components/ORDER)"
kc get crd profiles.kubeflow.org >/dev/null 2>&1 \
  || die "redis-multi-user: no Profiles; components/dashboard installs them (earlier in components/ORDER)"

if hl_gitops; then
  hl_app_install redis-multi-user
  if [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] && ! kc -n kubeflow get deploy redis-profile-controller >/dev/null 2>&1; then
    info "redis-multi-user: not synced yet; sync its Application, then run up again"
    exit 0
  fi
else
  hl_apply -f "$m/01-controller.yaml" >/dev/null
fi
kc -n kubeflow rollout status deploy/redis-profile-controller --timeout=300s >/dev/null \
  || die "redis-multi-user: the hook did not finish rolling out"

# metacontroller makes each namespace's store at its next sync of it, which
# is at once for a controller it has just been given.
for n in $(kc get ns -l app.kubernetes.io/part-of=kubeflow-profile -o jsonpath='{.items[*].metadata.name}'); do
  for (( i = 0; i < 60; i++ )); do
    kc -n "$n" get deploy feast-redis >/dev/null 2>&1 && break
    sleep 3
  done
  (( i < 60 )) || die "redis-multi-user: metacontroller made no feast-redis in $n in 3 min (kubectl -n kubeflow logs sts/metacontroller)"
  kc -n "$n" rollout status deploy/feast-redis --timeout=300s >/dev/null || die "redis-multi-user: feast-redis in $n did not become ready"
  ok "redis-multi-user: $n has feast-redis"
done
ok "redis-multi-user: ready; in every Profile namespace, Feast's online store is feast-redis:6379, reached from that namespace only"
