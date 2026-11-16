# shellcheck shell=bash
#
# lib.sh — what install.sh, drift.sh and verify.sh mean by a Profile that is
# in place, so all three judge it the same way. Sourced after lib/common.sh.

# dashboard_made NAME OWNER: Profile NAME is owned by OWNER, and the Profile
# controller has made what it grants: the namespace annotated with that
# owner, the owner bound to kubeflow-admin there, and the policy admitting
# them at the gateway. (A Profile has no status to read.) The controller
# refuses a namespace whose owner annotation names someone else, so this is
# also what tells a Profile that did not take its namespace.
dashboard_made() {
  local ns="$1" owner="$2"
  kc get profiles.kubeflow.org "$ns" -o json 2>/dev/null | jq -e --arg o "$owner" '.spec.owner == {kind: "User", name: $o}' >/dev/null \
    && kc get namespace "$ns" -o json 2>/dev/null | jq -e --arg o "$owner" '.metadata.annotations.owner == $o' >/dev/null \
    && kc -n "$ns" get rolebinding namespaceAdmin -o json 2>/dev/null | jq -e --arg o "$owner" '
         .roleRef.name == "kubeflow-admin" and .subjects == [{apiGroup: "rbac.authorization.k8s.io", kind: "User", name: $o}]' >/dev/null \
    && kc -n "$ns" get authorizationpolicy.security.istio.io ns-owner-access-istio -o json 2>/dev/null | jq -e --arg o "$owner" '
         any(.spec.rules[]; any(.when[]?; .key == "request.headers[kubeflow-userid]" and .values == [$o]))' >/dev/null
}

# dashboard_weak_namespaces: the Profile namespaces (every Profile's, the
# list's or not) whose Pod Security enforce label is not baseline or
# restricted, one "NAME LABEL" per line. Without baseline, anyone who may
# create a pod there owns the node (components/kubeflow-roles); the Profile
# controller sets it on a new namespace but never puts back one changed
# later. Fails when the cluster cannot be asked.
dashboard_weak_namespaces() {
  local names n l
  names="$(kc get profiles.kubeflow.org -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" || return 1
  while read -r n; do
    [[ -n "$n" ]] || continue
    kc get namespace "$n" >/dev/null 2>&1 || continue  # not made yet: dashboard_made says so
    l="$(kc get namespace "$n" -o jsonpath='{.metadata.labels.pod-security\.kubernetes\.io/enforce}')" || return 1
    [[ "$l" == baseline || "$l" == restricted ]] || printf '%s %s\n' "$n" "${l:-(none)}"
  done <<<"$names"
}

# dashboard_pairs DESIRED: "NAME<TAB>OWNER" per Profile in profiles.py's
# output. Fails on output with no Profile in it, so a loop over it never
# passes by having nothing to check.
dashboard_pairs() {
  local out
  out="$(jq -r '.items[] | "\(.metadata.name)\t\(.spec.owner.name)"' <<<"$1")" || return 1
  [[ -n "$out" ]] || return 1
  printf '%s\n' "$out"
}
