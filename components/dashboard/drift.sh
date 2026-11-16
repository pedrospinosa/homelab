#!/usr/bin/env bash
#
# drift.sh — the part of `hl diff` that manifests/ cannot show: the Profiles
# install.sh makes from the list of who may log in (P4-4). Exit 0 when each
# listed person has their Profile, owned by them, and no Profile made from
# the list is left for someone no longer on it; 1 otherwise; 2 when the
# cluster cannot be asked. Read-only; names Profiles, never prints the list.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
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
[[ -z "$out" ]] && exit 0
while IFS= read -r l; do printf '      %s\n' "$l"; done <<<"$out"
exit 1
