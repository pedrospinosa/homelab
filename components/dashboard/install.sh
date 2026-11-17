#!/usr/bin/env bash
#
# install.sh — the central dashboard, the Profile controller and the
# PodDefaults webhook (P4-2), then one Profile per person on the list of who
# may log in (P4-4). Server-side apply, nothing fetched, safe to re-run.
#
# On a GITOPS=1 profile Argo CD applies the manifests (C13). Elsewhere the
# files are applied in order. Either way the Profiles are made here, from
# the untracked list HL_USERS (profiles.py): they name people by email, so
# they cannot be in git. A Profile is never deleted here, since that deletes
# its namespace and everything in it: one whose person left the list is
# reported, here and by drift.sh, for a person to delete on purpose. A
# Profile namespace whose Pod Security label was relaxed gets baseline back.
#
# On a manual-sync profile (platform) the Profiles wait for a person to sync
# the dashboard's Application; run up again afterwards.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
hl_require jq python3
here="$HL_ROOT/components/dashboard"
m="$here/manifests"

# The list first: a bad list stops the install before anything changes.
users="$(hl_users)" || die "dashboard: cannot read the list of who may log in"
desired="$(printf '%s\n' "$users" | python3 -I "$here/profiles.py")" || die "dashboard: cannot make Profiles from the list"
kc -n auth get deploy dex >/dev/null || die "dashboard: Dex is not installed; the dashboard routes / and must come after it (components/ORDER)"

if hl_gitops; then
  hl_app_install dashboard
else
  hl_restore_replicas "$m/02-dashboard.yaml"
  hl_apply -f "$m/01-crds.yaml" >/dev/null
  hl_crds_established -f "$m/01-crds.yaml" || die "dashboard: its CRDs were not established in 2 min"
  hl_apply -f "$m/02-dashboard.yaml" >/dev/null
  for d in dashboard profiles-deployment poddefaults-webhook-deployment; do
    kc -n kubeflow rollout status "deploy/$d" --timeout=600s >/dev/null || die "dashboard: $d did not finish rolling out"
  done
fi

if hl_gitops && [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] \
   && [[ "$(kc -n kubeflow get deploy profiles-deployment -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)" != 1 ]]; then
  info "dashboard: no Profiles made yet: the Profile controller is not running (sync the dashboard's Application, then run up again)"
  exit 0
fi
kc -n kubeflow rollout status deploy/profiles-deployment --timeout=600s >/dev/null \
  || die "dashboard: the Profile controller is not running"

# The webhook's CA, which cert-manager injects: until it is there, no pod can
# be created in a Profile's namespace (the webhook fails closed).
for (( i = 0; i < 60; i++ )); do
  [[ -n "$(kc get mutatingwebhookconfiguration poddefaults-webhook-mutating-webhook-configuration -o jsonpath='{.webhooks[0].clientConfig.caBundle}')" ]] && break
  sleep 2
done
(( i < 60 )) || die "dashboard: cert-manager did not inject the PodDefaults webhook's CA in 2 min"

# The list decides what a Profile says: a field changed by hand (its owner,
# say) is taken back rather than stopping the install on the conflict.
printf '%s' "$desired" | HL_FORCE_CONFLICTS=1 hl_apply -f - >/dev/null
# Each Profile in place, as verify.sh judges it (lib.sh): its namespace,
# annotated with and bound to its listed owner, and its gateway policy.
pairs="$(dashboard_pairs "$desired")" || die "dashboard: no Profile to make"
for (( i = 0; i < 60; i++ )); do
  left=()
  while IFS=$'\t' read -r n o; do
    dashboard_made "$n" "$o" || left+=("$n")
  done <<<"$pairs"
  (( ${#left[@]} )) || break
  sleep 2
done
if (( ${#left[@]} )); then
  err "dashboard: in 2 min the Profile controller did not give these their namespace, bound to their listed owner (a namespace of that name owned by someone else, or still being deleted?):"
  printf '      %s\n' "${left[@]}" >&2
  exit 1
fi
ok "dashboard: a Profile and namespace for each of the $(jq '.items | length' <<<"$desired") listed"

# Pod Security baseline on every Profile's namespace: the controller sets it
# on a new namespace but never puts back a label changed later.
weak="$(dashboard_weak_namespaces)" || die "dashboard: cannot read the Profile namespaces' Pod Security"
while read -r n l; do
  [[ -n "$n" ]] || continue
  kc label namespace "$n" pod-security.kubernetes.io/enforce=baseline --overwrite >/dev/null
  ok "dashboard: namespace $n enforced Pod Security '$l'; baseline again"
done <<<"$weak"

# And the wall around each one's pods outside the mesh (lib.sh).
open="$(dashboard_open_namespaces)" || die "dashboard: cannot read the Profile namespaces' NetworkPolicies"
while read -r n; do
  [[ -n "$n" ]] || continue
  dashboard_wall "$n" || die "dashboard: cannot put NetworkPolicy $DASHBOARD_WALL in namespace $n"
  ok "dashboard: namespace $n: NetworkPolicy $DASHBOARD_WALL in place (its pods outside the mesh answer their own namespace only)"
done <<<"$open"

# Profiles from the list whose person is no longer on it: kept (deleting one
# deletes its namespace and everything in it), reported.
gone="$(kc get profiles.kubeflow.org -l homelab.dagship.io/users-list=true -o json | jq -r --argjson want "$desired" '
  ($want.items | map(.metadata.name)) as $w | .items[].metadata.name | select(IN($w[]) | not)')" \
  || die "dashboard: cannot list the Profiles"
if [[ -n "$gone" ]]; then
  err "dashboard: these Profiles' people are no longer on the list. They cannot log in through a browser, but what they had stays (their namespace, its workloads and service accounts, their contributor bindings) until the Profile is deleted on purpose, which deletes its namespace and everything in it:"
  while read -r n; do printf '      kubectl delete profile %s\n' "$n" >&2; done <<<"$gone"
fi
ok "dashboard: ready at $PLATFORM_URL/"
