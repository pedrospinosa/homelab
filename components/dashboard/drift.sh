#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the Profiles
# install.sh makes from the list of who may log in (P4-4). Exit 0 when each
# listed person has their Profile, owned by them, with its namespace bound to
# them (lib.sh), no Profile made from the list is left for someone no longer
# on it, and no Profile namespace enforces less than Pod Security baseline;
# 1 otherwise; 2 when the cluster cannot be asked. Read-only; names
# Profiles, never prints the list. A Profile's name is close to its owner's
# email: redact it from evidence taken on `platform`.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
hl_require jq python3
here="$HL_ROOT/components/dashboard"

users="$(hl_users 2>/dev/null)" || { printf '      cannot read the list of who may log in at %s\n' "$HL_USERS"; exit 1; }
desired="$(printf '%s\n' "$users" | python3 -I "$here/profiles.py" 2>&1)" || { printf '      %s\n' "$desired"; exit 1; }
ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
if ! have="$(kc get profiles.kubeflow.org -o json 2>"$ef")"; then
  if grep -q "the server doesn't have a resource type" "$ef"; then
    printf "      Profiles: none, the dashboard's CRD is not installed (run up, or sync its Application)\n"; exit 1
  fi
  err "dashboard drift: cannot list the Profiles"; exit 2
fi
out="$(jq -r --argjson want "$desired" '
  (.items | map({key: .metadata.name, value: .}) | from_entries) as $have
  | ($want.items[] | . as $w | $have[$w.metadata.name] as $h
     | if $h == null then "Profile \($w.metadata.name): missing (install.sh makes it)"
       elif $h.spec.owner != $w.spec.owner then "Profile \($w.metadata.name): owned by someone else than the listed person"
       elif ($h.metadata.labels["homelab.dagship.io/users-list"] // "") != "true" then "Profile \($w.metadata.name): not marked as made from the list"
       else empty end),
    (($want.items | map(.metadata.name)) as $names
     | .items[] | select(.metadata.labels["homelab.dagship.io/users-list"] == "true" and (.metadata.name | IN($names[]) | not))
     | "Profile \(.metadata.name): its person is no longer on the list; delete it on purpose (it deletes its namespace and everything in it)")
' <<<"$have")" || { err "dashboard drift: cannot compare the Profiles"; exit 2; }
# A Profile that says the right owner, but whose namespace the controller
# did not give them (one of that name owned by someone else, say).
pairs="$(dashboard_pairs "$desired")" || { err "dashboard drift: no Profile in the list's output"; exit 2; }
while IFS=$'\t' read -r n o; do
  if jq -e --arg n "$n" --arg o "$o" 'any(.items[]; .metadata.name == $n and .spec.owner == {kind: "User", name: $o})' >/dev/null <<<"$have" \
     && ! dashboard_made "$n" "$o"; then
    out+="${out:+$'\n'}Profile $n: its namespace is not annotated with, bound to and open to its listed owner"
  fi
done <<<"$pairs"
weak="$(dashboard_weak_namespaces)" || { err "dashboard drift: cannot read the Profile namespaces' Pod Security"; exit 2; }
while read -r n l; do
  [[ -n "$n" ]] && out+="${out:+$'\n'}namespace $n: enforces Pod Security '$l', not baseline (up puts it back)"
done <<<"$weak"
open="$(dashboard_open_namespaces)" || { err "dashboard drift: cannot read the Profile namespaces' NetworkPolicies"; exit 2; }
while read -r n; do
  [[ -n "$n" ]] && out+="${out:+$'\n'}namespace $n: NetworkPolicy $DASHBOARD_WALL is missing or changed (up puts it back)"
done <<<"$open"
[[ -z "$out" ]] && exit 0
while IFS= read -r l; do printf '      %s\n' "$l"; done <<<"$out"
exit 1
