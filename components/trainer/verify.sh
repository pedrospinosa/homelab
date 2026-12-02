#!/usr/bin/env bash
#
# verify.sh — are Trainer and JobSet running, and does the ServiceAccount a
# Dispatch Step runs as have exactly the grants it needs? One `ok` or `FAIL`
# line per assertion; exit 1 if any failed.
#
# TrainJobs run in KFP_NAMESPACE with either host, and that ServiceAccount is
# the host's: pipeline-runner on a profile with kfp, workflow-runner on one
# with argo-workflows alone (manifests/05-dagship-rbac.yaml binds both). The
# store is the one that namespace's mlpipeline-minio-artifact opens.
#
#   verify.sh                 read-only
#   verify.sh --smoke         also (b) a TrainJob pod round-trips an object in
#                             the store, and (c) the Dispatch Step's whole
#                             lifecycle runs as that ServiceAccount
#   verify.sh --smoke=heavy   also (a) two torch ranks rendezvous. Pulls the
#                             stock runtime image, about 3 GB (spec section 6)
#
# Smoke objects carry homelab.dagship.io/smoke=true and are deleted on exit.
# The grants are asserted both ways (C7): what dagship's RBAC must allow, and
# what least privilege says it must not.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
smoke="" ; case "${1:-}" in --smoke) smoke=light ;; --smoke=heavy) smoke=heavy ;; "") ;; *) die "Unknown argument: $1" ;; esac
# Both hosts run their steps in KFP_NAMESPACE and bring the same store.
ns="$KFP_NAMESPACE"
STORE_ENDPOINT="http://seaweedfs.${KFP_NAMESPACE}:8333" STORE_BUCKET=mlpipeline
if hl_installs kfp; then
  sa_name=pipeline-runner
elif hl_installs argo-workflows; then
  sa_name=workflow-runner
else
  die "trainer: this profile installs neither kfp nor argo-workflows, so nothing dispatches TrainJobs"
fi
SA="system:serviceaccount:${ns}:${sa_name}"
here="$HL_ROOT/components/trainer"

available() { [[ "$(kc -n kubeflow-system get deploy "$1" -o jsonpath='{.status.availableReplicas}')" -ge 1 ]]; }
runtime_count_is() { [[ "$(kc get clustertrainingruntimes --no-headers | wc -l)" -eq "$1" ]]; }

hl_check "JobSet controller Available" available jobset-controller-manager
hl_check "Trainer controller Available" available kubeflow-trainer-controller-manager
hl_check "runtime torch-distributed exists" kc get clustertrainingruntime torch-distributed
hl_check "runtime dagship-torch exists" kc get clustertrainingruntime dagship-torch
hl_check "9 ClusterTrainingRuntimes (8 stock + dagship-torch)" runtime_count_is 9

for v in create get list watch patch delete; do
  hl_check "$sa_name can $v trainjobs in $ns" hl_can "$SA" "$v" trainjobs.trainer.kubeflow.org -n "$ns"
done
for v in get list watch; do
  hl_check "$sa_name can $v pods in $ns" hl_can "$SA" "$v" pods -n "$ns"
done
hl_check "$sa_name can read pod logs in $ns" hl_can "$SA" get pods --subresource=log -n "$ns"
# Least privilege: none of these may be granted.
hl_check "$sa_name refused: update trainjobs" hl_refused hl_can "$SA" update trainjobs.trainer.kubeflow.org -n "$ns"
hl_check "$sa_name refused: create jobsets" hl_refused hl_can "$SA" create jobsets.jobset.x-k8s.io -n "$ns"
hl_check "$sa_name refused: delete jobsets" hl_refused hl_can "$SA" delete jobsets.jobset.x-k8s.io -n "$ns"
hl_check "$sa_name refused: create clustertrainingruntimes" hl_refused hl_can "$SA" create clustertrainingruntimes.trainer.kubeflow.org
hl_check "$sa_name refused: delete clustertrainingruntimes" hl_refused hl_can "$SA" delete clustertrainingruntimes.trainer.kubeflow.org
hl_check "$sa_name refused: create trainjobs in default" hl_refused hl_can "$SA" create trainjobs.trainer.kubeflow.org -n default

if [[ -n "$smoke" ]]; then
  # Any Python will do for a rank that prints where it is, and any S3 client
  # for the round trip: the smokes prove Trainer, the grants and the store,
  # not a runner image.
  export SMOKE_PYTHON_IMAGE="$PYTHON_BASE_IMAGE"
  export TRAINJOB_NAMESPACE="$ns" DISPATCHER_SA="$sa_name" STORE_ENDPOINT STORE_BUCKET
  cleanup() {
    kc -n "$ns" delete trainjob,pod -l "${HL_SMOKE_LABEL}=true" --ignore-not-found --wait=false >/dev/null 2>&1 || true
    # (c) creates its own TrainJob, which carries no label; it deletes it
    # itself on success, and this catches a failed run.
    kc -n "$ns" delete trainjob dagship-smoke-c --ignore-not-found --wait=false >/dev/null 2>&1 || true
  }
  trap cleanup EXIT
  cleanup
  create() {  # template: render with the pins and create it
    # shellcheck disable=SC2016   # the literal variable names envsubst replaces
    envsubst '${SMOKE_PYTHON_IMAGE} ${SMOKE_KUBECTL_IMAGE} ${REGISTRY_PORT} ${TRAINJOB_NAMESPACE} ${DISPATCHER_SA} ${STORE_ENDPOINT} ${STORE_BUCKET}' \
      < "$here/smoke/$1.yaml.tmpl" | kc create -f - >/dev/null
  }
  lifecycle_ok() {
    kc -n "$ns" wait pod/dagship-smoke-c-dispatcher --for=jsonpath='{.status.phase}'=Succeeded --timeout=300s >/dev/null \
      && kc -n "$ns" logs dagship-smoke-c-dispatcher | grep -qx DISPATCH-LIFECYCLE-OK
  }

  create b-store
  hl_check "smoke (b): a TrainJob pod in $ns, as default, round-trips an object in $STORE_ENDPOINT" \
    kc -n "$ns" wait trainjob/dagship-smoke-b --for=condition=Complete --timeout=300s
  create c-as-dispatcher
  hl_check "smoke (c): Dispatch Step lifecycle as $sa_name in $ns" lifecycle_ok
  if [[ "$smoke" == heavy ]]; then
    create a-torch-2node
    hl_check "smoke (a): two torch ranks rendezvous over gloo" \
      kc -n "$ns" wait trainjob/dagship-smoke-a --for=condition=Complete --timeout=900s
  fi
fi

hl_verify_done
