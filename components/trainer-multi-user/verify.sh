#!/usr/bin/env bash
#
# verify.sh — Trainer and JobSet on a platform profile: running, and a
# Profile's people with TrainJobs in their own namespace and nowhere else.
# One `ok` or `FAIL` line per assertion; exit 1 if any failed.
#
#   verify.sh                 read-only: both controllers; the runtimes, each
#                             with its pods outside the mesh; for each listed
#                             person's namespace, what its default-editor
#                             (the service account a pipeline step runs as)
#                             must be allowed and must be refused (C7; it
#                             may patch a TrainJob, so "update" is not on
#                             the refused side); on a
#                             GitOps profile, that Argo CD has synced this
#                             commit and finds it healthy
#   verify.sh --smoke         also, with two throwaway Profiles A and B, each
#                             walled as install.sh walls a listed person's:
#                             A's default-editor runs a TrainJob that
#                             round-trips an object in the store with A's own
#                             credentials; two ranks of one TrainJob reach
#                             each other, a pod in B is refused the rank and
#                             a pod in A is answered; the Dispatch Step's
#                             whole lifecycle runs as A's default-editor; B's
#                             people are refused A's TrainJobs
#   verify.sh --smoke=heavy   also two torch ranks rendezvous on the stock
#                             runtime image (about 3 GB, spec section 6)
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
smoke=""
case "${1:-}" in --smoke) smoke=light ;; --smoke=heavy) smoke=heavy ;; "") ;; *) die "Unknown argument: $1" ;; esac
here="$HL_ROOT/components/trainer-multi-user"
TJ=trainjobs.trainer.kubeflow.org

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
chmod 700 "$tmp"

available() { [[ "$(kc -n kubeflow-system get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
runtime_count_is() { [[ "$(kc get clustertrainingruntimes --no-headers | wc -l)" -eq "$1" ]]; }
# Every pod any runtime makes is outside the mesh (render.sh says why).
outside_the_mesh() {
  kc get clustertrainingruntimes -o json | jq -e '
    [.items[].spec.template.spec.replicatedJobs[] | .template.spec.template.metadata.labels["sidecar.istio.io/inject"] == "false"]
    | length > 0 and all' >/dev/null
}
# allowed SUBJECT NAMESPACE / refused SUBJECT NAMESPACE: what
# kubeflow-trainer-edit gives in NAMESPACE, and what it must not. Prints what
# is not as it should be.
allowed() {
  local s="$1" n="$2" v bad=()
  for v in create get list watch patch delete; do hl_can "$s" "$v" "$TJ" -n "$n" || bad+=("$v trainjobs"); done
  for v in get list watch; do hl_can "$s" "$v" pods -n "$n" || bad+=("$v pods"); done
  hl_can "$s" get pods --subresource=log -n "$n" || bad+=("get pods/log")
  hl_can "$s" get trainingruntimes.trainer.kubeflow.org -n "$n" || bad+=("get trainingruntimes")
  (( ${#bad[@]} == 0 )) || { printf 'not allowed: %s\n' "${bad[*]}"; return 1; }
}
refused() {
  local s="$1" n="$2" bad=()
  hl_cannot "$s" create jobsets.jobset.x-k8s.io -n "$n" || bad+=("create jobsets")
  hl_cannot "$s" delete jobsets.jobset.x-k8s.io -n "$n" || bad+=("delete jobsets")
  hl_cannot "$s" create trainingruntimes.trainer.kubeflow.org -n "$n" || bad+=("create trainingruntimes")
  hl_cannot "$s" create clustertrainingruntimes.trainer.kubeflow.org || bad+=("create clustertrainingruntimes")
  hl_cannot "$s" delete clustertrainingruntimes.trainer.kubeflow.org || bad+=("delete clustertrainingruntimes")
  hl_cannot "$s" create "$TJ" -n default || bad+=("create trainjobs in default")
  hl_cannot "$s" create "$TJ" -n kubeflow || bad+=("create trainjobs in kubeflow")
  hl_cannot "$s" create "$TJ" -n kubeflow-system || bad+=("create trainjobs in kubeflow-system")
  (( ${#bad[@]} == 0 )) || { printf 'not refused: %s\n' "${bad[*]}"; return 1; }
}

hl_check "JobSet controller Available" available jobset-controller-manager
hl_check "Trainer controller Available" available kubeflow-trainer-controller-manager
hl_check "9 ClusterTrainingRuntimes (8 stock + dagship-torch)" runtime_count_is 9
hl_check "every runtime's pods are outside the mesh (sidecar.istio.io/inject: \"false\")" outside_the_mesh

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
      if ! hl_cannot "system:serviceaccount:$n:default-editor" create "$TJ" -n "$o" || ! hl_cannot "system:serviceaccount:$n:default-editor" get "$TJ" -n "$o"; then
        echo "$n: its default-editor is not refused TrainJobs in $o"; rc=1
      fi
    done <<<"$others"
  done <<<"$names"
  return "$rc"
}
hl_check "each listed person's namespace: its default-editor creates, watches and deletes TrainJobs and reads their pods and logs there, and is refused JobSets, making runtimes, and TrainJobs anywhere else" listed
if hl_gitops; then
  hl_check "Argo CD synced trainer-multi-user at its branch's GitHub commit, and finds it healthy" hl_app_synced trainer-multi-user
fi

if [[ -n "$smoke" ]]; then
  A=hl-smoke-tr-a B=hl-smoke-tr-b
  EDITOR_A="system:serviceaccount:$A:default-editor"
  cleanup() {
    local p
    # TrainJobs first, while their namespace is whole: Trainer and JobSet
    # delete the children.
    for p in "$A" "$B"; do
      kc -n "$p" delete "$TJ" --all --wait=true --timeout=120s >/dev/null 2>&1 || true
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
        && kc -n "$A" get serviceaccount default-editor >/dev/null 2>&1 && kc -n "$B" get serviceaccount default-editor >/dev/null 2>&1 \
        && kc -n "$A" get secret mlpipeline-minio-artifact >/dev/null 2>&1 && break
      sleep 2
    done
    (( i < 90 )) || { echo "the Profile controllers did not finish the two namespaces in 3 min"; return 1; }
    # The wall, as install.sh puts it around a listed person's namespace.
    dashboard_wall "$A" && dashboard_wall "$B" || return 1
    local open
    open="$(dashboard_open_namespaces)" || { echo "cannot read the namespaces' NetworkPolicies"; return 1; }
    ! grep -qxF -e "$A" -e "$B" <<<"$open"
  }
  create() {  # create TEMPLATE NAMESPACE [SUBJECT]: render with the pins and create it (as SUBJECT)
    local as=()
    [[ -n "${3:-}" ]] && as=(--as="$3")
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    NS="$2" envsubst '${NS} ${SMOKE_KUBECTL_IMAGE}' < "$here/smoke/$1.yaml.tmpl" | kc "${as[@]}" create -f - >/dev/null
  }
  pods_of() { kc -n "$1" get pods -l "jobset.sigs.k8s.io/jobset-name=$2" -o json; }

  hl_check "smoke: two Profiles, each walled as install.sh walls a listed person's" profiles
  if (( HL_LAST_OK )); then
    hl_check "smoke: A's default-editor is allowed what a listed person's is" allowed "$EDITOR_A" "$A"
    hl_check "smoke: A's default-editor is refused what a listed person's is" refused "$EDITOR_A" "$A"

    # The store, from a TrainJob, with the namespace's own credentials.
    store() {
      create store "$A" "$EDITOR_A" || { echo "A's default-editor could not create the TrainJob"; return 1; }
      kc -n "$A" wait "$TJ/hl-smoke-store" --for=condition=Complete --timeout=300s >/dev/null \
        || { kc -n "$A" get "$TJ/hl-smoke-store" -o jsonpath='{.status.conditions}'; return 1; }
      kc -n "$A" logs -l jobset.sigs.k8s.io/jobset-name=hl-smoke-store -c node --tail=5 | grep -qx STORE-ROUND-TRIP-OK
    }
    hl_check "smoke: A's default-editor runs a TrainJob that writes, reads and deletes an object under A's prefix, with A's store credentials" store
    # ...whose pod had no sidecar: one container, and no init container.
    no_sidecar() {
      pods_of "$A" hl-smoke-store | jq -e '(.items | length) == 1 and all(.items[];
        ([.spec.containers[].name] == ["node"]) and ((.spec.initContainers // []) | length) == 0)' >/dev/null
    }
    hl_check "smoke: that TrainJob's pod ran outside the mesh (no sidecar)" no_sidecar

    # Two ranks, and who else reaches a rank.
    ranks() {
      local i
      create ranks "$A" "$EDITOR_A" || { echo "A's default-editor could not create the TrainJob"; return 1; }
      for (( i = 0; i < 80; i++ )); do
        kc -n "$A" logs -l jobset.sigs.k8s.io/jobset-name=hl-smoke-ranks,batch.kubernetes.io/job-completion-index=1 -c node --tail=5 2>/dev/null | grep -qx RANKS-MET && return 0
        sleep 3
      done
      kc -n "$A" logs -l jobset.sigs.k8s.io/jobset-name=hl-smoke-ranks -c node --tail=5 --prefix 2>&1 | tail -6
      return 1
    }
    hl_check "smoke: two ranks of one TrainJob in A reach each other on the rendezvous port (pod to pod, no Service)" ranks
    if (( HL_LAST_OK )); then
      # ask NAMESPACE IP PORT: what a pod outside the mesh in NAMESPACE reads
      # from IP:PORT, in $tmp/ask.NAMESPACE (an empty line when nothing
      # answered).
      ask() {
        local n="$1" i ph
        kc -n "$n" delete pod hl-smoke-ask --ignore-not-found --wait=true >/dev/null 2>&1 || true
        kc -n "$n" create -f - >/dev/null <<YAML || return 1
apiVersion: v1
kind: Pod
metadata: {name: hl-smoke-ask, labels: {${HL_SMOKE_LABEL}: "true", sidecar.istio.io/inject: "false"}}
spec:
  restartPolicy: Never
  automountServiceAccountToken: false
  activeDeadlineSeconds: 120
  securityContext: {runAsNonRoot: true, runAsUser: 1000, seccompProfile: {type: RuntimeDefault}}
  containers:
  - name: main
    image: $SMOKE_KUBECTL_IMAGE
    command: [sh, -c, 'for i in 1 2 3; do got="\$(nc -w 5 $2 $3 </dev/null 2>/dev/null)"; [ -n "\$got" ] && break; sleep 2; done; echo "GOT=\$got"']
    securityContext: {allowPrivilegeEscalation: false, capabilities: {drop: [ALL]}}
YAML
        for (( i = 0; i < 60; i++ )); do
          ph="$(kc -n "$n" get pod hl-smoke-ask -o jsonpath='{.status.phase}' 2>/dev/null || true)"
          [[ "$ph" == Succeeded || "$ph" == Failed ]] && break
          sleep 2
        done
        # Its answer, read only from a pod that finished and said one: a pod
        # that never ran must not read as "nothing answered".
        [[ "$ph" == Succeeded ]] || return 1
        kc -n "$n" logs hl-smoke-ask > "$tmp/ask.raw" 2>/dev/null || return 1
        grep -q '^GOT=' "$tmp/ask.raw" || return 1
        sed -n 's/^GOT=//p' "$tmp/ask.raw" > "$tmp/ask.$n"
      }
      wall() {
        local ip port
        ip="$(kc -n "$A" get pods -l jobset.sigs.k8s.io/jobset-name=hl-smoke-ranks,batch.kubernetes.io/job-completion-index=0 -o jsonpath='{.items[0].status.podIP}')" || return 1
        port="$(kc -n "$A" get pods -l jobset.sigs.k8s.io/jobset-name=hl-smoke-ranks,batch.kubernetes.io/job-completion-index=0 -o json \
          | jq -r '.items[0].spec.containers[0].env[] | select(.name == "PET_MASTER_PORT") | .value')" || return 1
        [[ -n "$ip" && -n "$port" ]] || { echo "no rank 0 to ask"; return 1; }
        # The control first: the rank does answer its own namespace.
        ask "$A" "$ip" "$port" || { echo "the asking pod in A did not finish"; return 1; }
        [[ "$(cat "$tmp/ask.$A")" == hello-from-rank0 ]] || { echo "a pod in A itself was not answered"; return 1; }
        ask "$B" "$ip" "$port" || { echo "the asking pod in B did not finish"; return 1; }
        [[ -z "$(cat "$tmp/ask.$B")" ]] || { echo "a pod in B read A's rank: $(cat "$tmp/ask.$B")"; return 1; }
        # And the control again, after it: B read nothing while the rank was
        # still answering, not because it had stopped.
        ask "$A" "$ip" "$port" || { echo "the second asking pod in A did not finish"; return 1; }
        [[ "$(cat "$tmp/ask.$A")" == hello-from-rank0 ]] || { echo "the rank had stopped answering by the time B asked; B's silence proves nothing"; return 1; }
      }
      hl_check "smoke: refused: a pod in B reading A's rank (NetworkPolicy $DASHBOARD_WALL); a pod in A is answered, before and after" wall
    fi
    kc -n "$A" delete "$TJ/hl-smoke-ranks" --ignore-not-found --wait=false >/dev/null 2>&1 || true

    # The Dispatch Step's lifecycle, as the service account a step runs as.
    dispatch() {
      create dispatch "$A" || return 1
      if ! kc -n "$A" wait pod/hl-smoke-dispatcher --for=jsonpath='{.status.phase}'=Succeeded --timeout=300s >/dev/null \
         || ! kc -n "$A" logs hl-smoke-dispatcher -c dispatcher | grep -qx DISPATCH-LIFECYCLE-OK; then
        kc -n "$A" logs hl-smoke-dispatcher -c dispatcher --tail=8 2>&1
        return 1
      fi
    }
    hl_check "smoke: the Dispatch Step's lifecycle as A's default-editor, from a pod in A, on the dagship-torch runtime" dispatch

    # B's people, and someone who only views A.
    others() {
      local bad=() viewer="system:serviceaccount:default:$A-viewer" s
      kc -n default create serviceaccount "$A-viewer" >/dev/null && kc -n default label serviceaccount "$A-viewer" "${HL_SMOKE_LABEL}=true" >/dev/null || return 1
      kc -n "$A" create rolebinding hl-smoke-viewer --clusterrole=kubeflow-view --serviceaccount="default:$A-viewer" >/dev/null || return 1
      for s in "system:serviceaccount:$B:default-editor" "system:serviceaccount:default:$B-owner"; do
        hl_cannot "$s" create "$TJ" -n "$A" || bad+=("$s creates TrainJobs in A")
        hl_cannot "$s" get "$TJ" -n "$A" || bad+=("$s reads TrainJobs in A")
        hl_cannot "$s" get pods --subresource=log -n "$A" || bad+=("$s reads pod logs in A")
      done
      # The controls: A's owner does, and A's viewer reads.
      hl_can "system:serviceaccount:default:$A-owner" create "$TJ" -n "$A" || bad+=("A's owner cannot create TrainJobs in A")
      hl_can "$viewer" get "$TJ" -n "$A" || bad+=("A's viewer cannot read TrainJobs in A")
      hl_cannot "$viewer" create "$TJ" -n "$A" || bad+=("A's viewer creates TrainJobs in A")
      hl_cannot "$viewer" delete "$TJ" -n "$A" || bad+=("A's viewer deletes TrainJobs in A")
      (( ${#bad[@]} == 0 )) || { printf '%s\n' "${bad[@]}"; return 1; }
    }
    hl_check "smoke: refused: B's default-editor and B's owner creating or reading TrainJobs or pod logs in A, and A's view-only contributor creating or deleting one; A's owner creates, the viewer reads" others

    if [[ "$smoke" == heavy ]]; then
      torch() {
        create torch-2node "$A" "$EDITOR_A" || return 1
        kc -n "$A" wait "$TJ/hl-smoke-torch" --for=condition=Complete --timeout=1200s >/dev/null \
          || { kc -n "$A" logs -l jobset.sigs.k8s.io/jobset-name=hl-smoke-torch --prefix --tail=5 2>&1 | tail -10; return 1; }
      }
      hl_check "smoke (heavy): two torch ranks rendezvous over gloo in A, on the stock runtime image" torch
    fi
  fi
fi

hl_verify_done
