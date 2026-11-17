#!/usr/bin/env bash
#
# verify.sh — the Spark Operator on a platform profile: running behind its
# guard, and a Profile's people with SparkApplications in their own
# namespace and nowhere else. One `ok` or `FAIL` line per assertion; exit 1
# if any failed.
#
#   verify.sh           read-only: the controller and the webhook; the guard
#                       in place, and every case of guard-cases.yaml answered
#                       as written there (server-side dry runs: nothing is
#                       created); for each listed person's namespace, what
#                       its default-editor (the service account a pipeline
#                       step runs as) must be allowed and must be refused
#                       (C7); on a GitOps profile, that Argo CD has synced
#                       this commit and finds it healthy
#   verify.sh --smoke   also, with two throwaway Profiles A and B, each walled
#                       as install.sh walls a listed person's: A's
#                       default-editor runs spark-pi to COMPLETED, driver and
#                       executor outside the mesh; the same account is
#                       refused a SparkApplication whose driver would start
#                       in B, and changing its finished one into that; B's
#                       people are refused A's SparkApplications
#
# Smoke objects carry homelab.dagship.io/smoke=true and are deleted on exit.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/dashboard/lib.sh
source "$HL_ROOT/components/dashboard/lib.sh"
# shellcheck source=components/kfp-multi-user/lib.sh
source "$HL_ROOT/components/kfp-multi-user/lib.sh"
hl_load_profile
hl_require jq python3-yaml
smoke=0
case "${1:-}" in --smoke) smoke=1 ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/spark-operator-multi-user"
SA=sparkapplications.sparkoperator.k8s.io
SSA=scheduledsparkapplications.sparkoperator.k8s.io
GUARDS=(homelab-sparkapplication-guard homelab-scheduledsparkapplication-guard)

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"

available() { [[ "$(kc -n kubeflow get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
# Both policies bound to deny, in every namespace, and read by the API
# server without a complaint about their expressions.
guard_in_place() {
  local g rc=0 p b
  for g in "${GUARDS[@]}"; do
    p="$(kc get validatingadmissionpolicy "$g" -o json)" || { echo "no policy $g"; rc=1; continue; }
    b="$(kc get validatingadmissionpolicybinding "$g" -o json)" || { echo "no binding $g"; rc=1; continue; }
    jq -e '.spec.failurePolicy == "Fail" and ((.status.typeChecking.expressionWarnings // []) | length) == 0' <<<"$p" >/dev/null \
      || { echo "$g: does not fail closed, or the API server warns about its expressions"; rc=1; }
    jq -e --arg g "$g" '.spec.policyName == $g and .spec.validationActions == ["Deny"] and (.spec.matchResources // {}) == {}' <<<"$b" >/dev/null \
      || { echo "$g: its binding does not deny everywhere"; rc=1; }
  done
  return "$rc"
}
# Every case, as both kinds: accepted, or refused by the guard in the words
# the case names. A refusal by anything else (the operator's own webhook, a
# schema) does not count.
guard_cases() {
  local n kind name refuse out rc bad=0 count=0 want
  mkdir "$tmp/cases"
  python3 -I "$here/guard_cases.py" "$here/guard-cases.yaml" default "$tmp/cases" > "$tmp/cases.index" || return 1
  while IFS=$'\t' read -r n kind name refuse; do
    count=$(( count + 1 ))
    rc=0; out="$(kc create --dry-run=server -f "$tmp/cases/$n.yaml" 2>&1)" || rc=$?
    if [[ -z "$refuse" ]]; then
      (( rc == 0 )) || { bad=$(( bad + 1 )); printf 'not accepted (%s): %s: %s\n' "$kind" "$name" "$(tail -1 <<<"$out" | cut -c1-300)"; }
    elif (( rc == 0 )); then
      bad=$(( bad + 1 )); printf 'NOT REFUSED (%s): %s\n' "$kind" "$name"
    elif ! grep -qF "ValidatingAdmissionPolicy 'homelab-" <<<"$out" || ! grep -qF -- "$refuse" <<<"$out"; then
      bad=$(( bad + 1 )); printf 'refused, but not by the guard for this (%s): %s: %s\n' "$kind" "$name" "$(tail -1 <<<"$out" | cut -c1-300)"
    fi
  done < "$tmp/cases.index"
  # Two manifests per case (both kinds), every case of the file.
  want=$(( 2 * $(python3 -I -c 'import sys, yaml; print(yaml.safe_load(open(sys.argv[1]))["cases_count"])' "$here/guard-cases.yaml") ))
  (( count == want )) || { echo "$count cases were sent, not $want"; return 1; }
  (( bad == 0 ))
}
# allowed SUBJECT NAMESPACE / refused SUBJECT NAMESPACE: what
# kubeflow-spark-edit gives in NAMESPACE, and what it must not. Prints what
# is not as it should be.
allowed() {
  local s="$1" n="$2" v r bad=()
  for r in "$SA" "$SSA"; do
    for v in create get list watch patch update delete; do hl_can "$s" "$v" "$r" -n "$n" || bad+=("$v ${r%%.*}"); done
  done
  hl_can "$s" get "$SA" --subresource=status -n "$n" || bad+=("get sparkapplications/status")
  # What a driver running as this account needs for its executors.
  for r in pods services configmaps persistentvolumeclaims; do
    for v in create get list watch delete; do hl_can "$s" "$v" "$r" -n "$n" || bad+=("$v $r"); done
  done
  hl_can "$s" get pods --subresource=log -n "$n" || bad+=("get pods/log")
  (( ${#bad[@]} == 0 )) || { printf 'not allowed: %s\n' "${bad[*]}"; return 1; }
}
refused() {
  local s="$1" n="$2" v o bad=()
  # A status is the operator's: writing one fakes a COMPLETED.
  for v in update patch; do
    hl_cannot "$s" "$v" "$SA" --subresource=status -n "$n" || bad+=("$v sparkapplications/status")
    hl_cannot "$s" "$v" "$SSA" --subresource=status -n "$n" || bad+=("$v scheduledsparkapplications/status")
  done
  # A SparkConnect is a server that stays; upstream grants it to nobody.
  for v in create get; do hl_cannot "$s" "$v" sparkconnects.sparkoperator.k8s.io -n "$n" || bad+=("$v sparkconnects"); done
  for o in default kubeflow kube-system; do
    hl_cannot "$s" create "$SA" -n "$o" || bad+=("create sparkapplications in $o")
    hl_cannot "$s" get "$SA" -n "$o" || bad+=("get sparkapplications in $o")
  done
  (( ${#bad[@]} == 0 )) || { printf 'not refused: %s\n' "${bad[*]}"; return 1; }
}

hl_check "Spark Operator controller Available" available spark-operator-controller
hl_check "Spark Operator webhook Available" available spark-operator-webhook
hl_check "the guard is in place: both admission policies fail closed and are bound to deny, in every namespace" guard_in_place
hl_check "the guard answers every case of guard-cases.yaml as written, for a SparkApplication and for a ScheduledSparkApplication's template (dry runs)" guard_cases

# Each listed person's namespace: its default-editor, both ways (C7).
names=""
if users="$(hl_users)" && desired="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py")"; then
  names="$(jq -r '.items[].metadata.name' <<<"$desired")"
fi
listed() {
  [[ -n "$names" ]] || { echo "no list of who may log in, so no namespace to check"; return 1; }
  local n out rc=0 others o
  while read -r n; do
    out="$(allowed "system:serviceaccount:$n:default-editor" "$n")" || { echo "$n: $out"; rc=1; }
    out="$(refused "system:serviceaccount:$n:default-editor" "$n")" || { echo "$n: $out"; rc=1; }
    # And nothing in any other listed person's namespace.
    others="$(grep -vxF "$n" <<<"$names" || true)"
    while read -r o; do
      [[ -n "$o" ]] || continue
      if ! hl_cannot "system:serviceaccount:$n:default-editor" create "$SA" -n "$o" || ! hl_cannot "system:serviceaccount:$n:default-editor" get "$SA" -n "$o"; then
        echo "$n: its default-editor is not refused SparkApplications in $o"; rc=1
      fi
    done <<<"$others"
  done <<<"$names"
  return "$rc"
}
hl_check "each listed person's namespace: its default-editor makes, changes and deletes SparkApplications there and what their driver needs, and is refused writing a status, SparkConnects, and SparkApplications anywhere else" listed
if hl_gitops; then
  hl_check "Argo CD synced spark-operator-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced spark-operator-multi-user
fi

if (( smoke )); then
  A=hl-smoke-sp-a B=hl-smoke-sp-b
  EDITOR_A="system:serviceaccount:$A:default-editor"
  cleanup() {
    local p
    # SparkApplications first, while their namespace is whole and the
    # operator can delete what it made.
    for p in "$A" "$B"; do
      kc -n "$p" delete "$SA" "$SSA" --all --wait=true --timeout=120s >/dev/null 2>&1 || true
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    done
    for p in "$A" "$B"; do
      kc delete profiles.kubeflow.org "$p" --ignore-not-found --wait=true --timeout=180s >/dev/null 2>&1 || true
      kc -n default delete serviceaccount "$p-owner" "$p-viewer" --ignore-not-found >/dev/null 2>&1 || true
    done
    # The store users Kubeflow Pipelines gave the two namespaces.
    if kc -n kubeflow get deploy kubeflow-pipelines-profile-controller >/dev/null 2>&1; then
      kfp_store_forget "$A" "$B"
    fi
    rm -rf "$tmp"
  }
  trap cleanup EXIT
  cleanup; mkdir -m 700 "$tmp"
  kc wait --for=delete "namespace/$A" "namespace/$B" --timeout=180s >/dev/null 2>&1 || true

  profiles() {
    local p i
    for p in "$A" "$B"; do
      kc -n default create serviceaccount "$p-owner" >/dev/null && kc -n default label serviceaccount "$p-owner" "${HL_SMOKE_LABEL}=true" >/dev/null || return 1
      kc create -f - >/dev/null <<YAML || return 1
apiVersion: kubeflow.org/v1
kind: Profile
metadata: {name: $p, labels: {${HL_SMOKE_LABEL}: "true"}}
spec: {owner: {kind: User, name: "system:serviceaccount:default:$p-owner"}}
YAML
    done
    for (( i = 0; i < 90; i++ )); do
      dashboard_made "$A" "system:serviceaccount:default:$A-owner" && dashboard_made "$B" "system:serviceaccount:default:$B-owner" \
        && kc -n "$A" get serviceaccount default-editor >/dev/null 2>&1 && kc -n "$B" get serviceaccount default-editor >/dev/null 2>&1 && break
      sleep 2
    done
    (( i < 90 )) || { echo "the Profile controller did not finish the two namespaces in 3 min"; return 1; }
    # The wall, as install.sh puts it around a listed person's namespace.
    dashboard_wall "$A" && dashboard_wall "$B" || return 1
    local open
    open="$(dashboard_open_namespaces)" || { echo "cannot read the namespaces' NetworkPolicies"; return 1; }
    ! grep -qxF -e "$A" -e "$B" <<<"$open"
  }
  # The pinned Spark version is the image's tag.
  spark_version="${SPARK_IMAGE#*:}"; spark_version="${spark_version%%@*}"
  pi_manifest() {
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    NS="$A" SPARK_VERSION="$spark_version" envsubst '${NS} ${SPARK_IMAGE} ${SPARK_VERSION}' < "$here/smoke/spark-pi.yaml.tmpl"
  }
  state() { kc -n "$A" get "$SA/hl-smoke-spark-pi" -o jsonpath='{.status.applicationState.state}' 2>/dev/null || true; }

  hl_check "smoke: two Profiles, each walled as install.sh walls a listed person's" profiles
  if (( HL_LAST_OK )); then
    hl_check "smoke: A's default-editor is allowed what a listed person's is" allowed "$EDITOR_A" "$A"
    hl_check "smoke: A's default-editor is refused what a listed person's is" refused "$EDITOR_A" "$A"

    pi() {
      local i s=""
      pi_manifest | kc --as="$EDITOR_A" create -f - >/dev/null || { echo "A's default-editor could not create the SparkApplication"; return 1; }
      # The Spark image is pulled on first use (about 600 MB).
      for (( i = 0; i < 300; i++ )); do
        s="$(state)"
        [[ "$s" == COMPLETED ]] && break
        case "$s" in FAILED|SUBMISSION_FAILED|FAILING|INVALIDATING|UNKNOWN)
          echo "state $s: $(kc -n "$A" get "$SA/hl-smoke-spark-pi" -o jsonpath='{.status.applicationState.errorMessage}' | cut -c1-400)"
          kc -n "$A" logs hl-smoke-spark-pi-driver --tail=8 2>&1 | cut -c1-300
          return 1 ;;
        esac
        sleep 4
      done
      [[ "$s" == COMPLETED ]] || { echo "state '$s' after 20 min"; kc -n "$A" get pods -o wide 2>&1 | tail -4; return 1; }
      # Read whole, then searched: grep -q stopping early would kill the
      # read with SIGPIPE and fail the pipeline (pipefail).
      kc -n "$A" logs hl-smoke-spark-pi-driver > "$tmp/pi.log" || { echo "cannot read the driver's log"; return 1; }
      grep -q '^Pi is roughly 3\.1' "$tmp/pi.log" || { echo "the driver's log has no 'Pi is roughly 3.1'"; tail -5 "$tmp/pi.log"; return 1; }
    }
    hl_check "smoke: A's default-editor runs spark-pi in A to COMPLETED, driver and executor as A's default-editor" pi
    if (( HL_LAST_OK )); then
      # One container, no init container, and the label the wall selects.
      no_sidecar() {
        kc -n "$A" get pod hl-smoke-spark-pi-driver -o json | jq -e '
          ([.spec.containers[].name] == ["spark-kubernetes-driver"]) and ((.spec.initContainers // []) | length) == 0
          and .metadata.labels["sidecar.istio.io/inject"] == "false" and .spec.serviceAccountName == "default-editor"' >/dev/null
      }
      hl_check "smoke: its driver ran outside the mesh (no sidecar), behind the wall's label, as default-editor" no_sidecar
    fi

    # The escape, asked for in earnest by the account a step runs as.
    elsewhere() {
      local out
      if out="$(pi_manifest | sed 's/name: hl-smoke-spark-pi$/name: hl-smoke-spark-away/' \
           | python3 -I -c 'import sys, yaml; d = yaml.safe_load(sys.stdin); d["spec"]["sparkConf"] = {"spark.kubernetes.namespace": sys.argv[1]}; print(yaml.safe_dump(d))' "$B" \
           | kc --as="$EDITOR_A" create -f - 2>&1)"; then
        echo "created"; return 1
      fi
      grep -qF "ValidatingAdmissionPolicy 'homelab-sparkapplication-guard'" <<<"$out" || { echo "refused, but not by the guard: $(tail -1 <<<"$out" | cut -c1-300)"; return 1; }
      [[ -z "$(kc -n "$A" get "$SA/hl-smoke-spark-away" --ignore-not-found -o name)" ]] || { echo "the SparkApplication exists"; return 1; }
      sleep 10
      # Spark's pods only: B has its own (Kubeflow Pipelines' artifact UI).
      [[ -z "$(kc -n "$B" get pods -l sparkoperator.k8s.io/launched-by-spark-operator -o name)" && -z "$(kc -n "$B" get pods -l spark-app-name -o name)" ]] \
        || { echo "Spark pods in B: $(kc -n "$B" get pods -l spark-app-name -o name | tr '\n' ' ')"; return 1; }
    }
    hl_check "smoke: refused: A's default-editor creating a SparkApplication whose driver would start in B (spark.kubernetes.namespace); nothing was made in B" elsewhere
    changed() {
      local out
      [[ -n "$(kc -n "$A" get "$SA/hl-smoke-spark-pi" --ignore-not-found -o name)" ]] || { echo "no SparkApplication to change"; return 1; }
      # The control: the same account may change it.
      kc --as="$EDITOR_A" -n "$A" patch "$SA/hl-smoke-spark-pi" --type merge -p '{"spec":{"sparkConf":{"spark.sql.session.timeZone":"UTC"}}}' >/dev/null \
        || { echo "A's default-editor could not change its own SparkApplication at all"; return 1; }
      if out="$(kc --as="$EDITOR_A" -n "$A" patch "$SA/hl-smoke-spark-pi" --type merge -p "{\"spec\":{\"sparkConf\":{\"spark.kubernetes.namespace\":\"$B\"}}}" 2>&1)"; then
        echo "changed"; return 1
      fi
      grep -qF "ValidatingAdmissionPolicy 'homelab-sparkapplication-guard'" <<<"$out" || { echo "refused, but not by the guard: $(tail -1 <<<"$out" | cut -c1-300)"; return 1; }
    }
    hl_check "smoke: refused: A's default-editor changing its own SparkApplication into that; another change is accepted" changed

    # B's people, and someone who only views A.
    others() {
      local bad=() viewer="system:serviceaccount:default:$A-viewer" s
      kc -n default create serviceaccount "$A-viewer" >/dev/null && kc -n default label serviceaccount "$A-viewer" "${HL_SMOKE_LABEL}=true" >/dev/null || return 1
      kc -n "$A" create rolebinding hl-smoke-viewer --clusterrole=kubeflow-view --serviceaccount="default:$A-viewer" >/dev/null || return 1
      for s in "system:serviceaccount:$B:default-editor" "system:serviceaccount:default:$B-owner"; do
        hl_cannot "$s" create "$SA" -n "$A" || bad+=("$s creates SparkApplications in A")
        hl_cannot "$s" get "$SA" -n "$A" || bad+=("$s reads SparkApplications in A")
        hl_cannot "$s" delete "$SA" -n "$A" || bad+=("$s deletes SparkApplications in A")
        hl_cannot "$s" get pods --subresource=log -n "$A" || bad+=("$s reads pod logs in A")
      done
      # The controls: A's owner does, and A's viewer reads.
      hl_can "system:serviceaccount:default:$A-owner" create "$SA" -n "$A" || bad+=("A's owner cannot create SparkApplications in A")
      hl_cannot "system:serviceaccount:default:$A-owner" create sparkconnects.sparkoperator.k8s.io -n "$A" || bad+=("A's owner creates SparkConnects in A")
      hl_cannot "system:serviceaccount:default:$A-owner" patch "$SA" --subresource=status -n "$A" || bad+=("A's owner writes a status in A")
      hl_can "$viewer" get "$SA" -n "$A" || bad+=("A's viewer cannot read SparkApplications in A")
      hl_cannot "$viewer" create "$SA" -n "$A" || bad+=("A's viewer creates SparkApplications in A")
      hl_cannot "$viewer" delete "$SA" -n "$A" || bad+=("A's viewer deletes SparkApplications in A")
      (( ${#bad[@]} == 0 )) || { printf '%s\n' "${bad[@]}"; return 1; }
    }
    hl_check "smoke: refused: B's default-editor and B's owner creating, reading or deleting SparkApplications or reading pod logs in A, A's owner a SparkConnect or a status, and A's view-only contributor creating or deleting one; A's owner creates, the viewer reads" others
  fi
fi

hl_verify_done
