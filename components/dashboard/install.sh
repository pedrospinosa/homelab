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
# reported, here and by drift.sh, for a person to delete on purpose.
#
# On a manual-sync profile (platform) the Profiles wait for a person to sync
# the dashboard's Application; run up again afterwards.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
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

if [[ "$(kc -n kubeflow get deploy profiles-deployment -o jsonpath='{.status.availableReplicas}' 2>/dev/null || true)" != 1 ]]; then
  info "dashboard: no Profiles made yet: the Profile controller is not running (sync the dashboard's Application, then run up again)"
  exit 0
fi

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
# Each Profile's namespace, with its owner's binding: what the controller
# makes (a Profile has no status to wait on).
names="$(jq -r '.items[].metadata.name' <<<"$desired")"
for (( i = 0; i < 60; i++ )); do
  left=0
  while read -r n; do
    kc -n "$n" get rolebinding namespaceAdmin >/dev/null 2>&1 || left=1
  done <<<"$names"
  (( left )) || break
  sleep 2
done
(( ! left )) || die "dashboard: the Profile controller did not make every listed person's namespace in 2 min"
ok "dashboard: a Profile and namespace for each of the $(jq '.items | length' <<<"$desired") listed"

# Profiles from the list whose person is no longer on it: kept (deleting one
# deletes its namespace and everything in it), reported.
gone="$(kc get profiles.kubeflow.org -l homelab.dagship.io/users-list=true -o json | jq -r --argjson want "$desired" '
  ($want.items | map(.metadata.name)) as $w | .items[].metadata.name | select(IN($w[]) | not)')" \
  || die "dashboard: cannot list the Profiles"
if [[ -n "$gone" ]]; then
  err "dashboard: these Profiles' people are no longer on the list. They can no longer log in, but the Profiles stay until deleted on purpose, which deletes each namespace and everything in it:"
  while read -r n; do printf '      kubectl delete profile %s\n' "$n" >&2; done <<<"$gone"
fi
ok "dashboard: ready at $PLATFORM_URL/"
