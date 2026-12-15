#!/usr/bin/env bash
#
# negative.sh — T5 (spec section 6): verify.sh must fail when things are
# broken, and fail for the right reason. For each case: break one thing,
# require the component's verify.sh to exit 1 with the expected FAIL line,
# restore with `hl up`, and require verify.sh to pass again.
#
#   HL_PROFILE=test tests/negative.sh            every case
#   HL_PROFILE=test tests/negative.sh kfp-ui     one case, by name
#
# Cases for a component the profile does not install are skipped.
#
# Disposable profiles only: it refuses a long-lived one, whatever flags it is
# given, because breaking things is the point.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../lib/common.sh"
hl_load_profile
[[ "$LONG_LIVED" == 0 ]] || die "negative.sh breaks things on purpose; '$HL_PROFILE' is long-lived. Use a disposable profile."
hl_cluster_exists || die "No cluster '$CLUSTER_NAME'. Run ./hl -p $HL_PROFILE up first."
ns="$KFP_NAMESPACE"
# Who dispatches TrainJobs (components/trainer/verify.sh): KFP's
# pipeline-runner, or on a profile without kfp Argo's workflow-runner, each
# through its own binding to the same Role.
if hl_installs kfp; then tsa=pipeline-runner; else tsa=workflow-runner; fi
tbind=trainjob-dispatcher-$tsa

# name | component | expected FAIL line (substring) | command that breaks it
CASES=(
  "kfp-ui|kfp|every deployment in $ns Available|kc -n $ns scale deploy ml-pipeline-ui --replicas=0"
  "kfp-nodeport|kfp|NodePort seaweedfs-s3-nodeport is 30333|kc -n $ns delete svc seaweedfs-s3-nodeport"
  "kfp-secret|kfp|Secret ml-pipeline-ui-tensorboard-proxy has the UI's signing key|kc -n $ns delete secret ml-pipeline-ui-tensorboard-proxy"
  "kfp-rolebinding|kfp|workflow-runner can patch workflows|kc -n $ns delete rolebinding workflow-runner-pipeline-runner"
  "trainer-rolebinding|trainer|$tsa can create trainjobs|kc -n $ns delete rolebinding $tbind"
  "trainer-runtime|trainer|runtime torch-distributed exists|kc delete clustertrainingruntime torch-distributed"
  "trainer-controller|trainer|Trainer controller Available|kc -n kubeflow-system scale deploy kubeflow-trainer-controller-manager --replicas=0"
  "spark-rolebinding|spark-operator|$tsa can create sparkapplications|kc -n $ns delete rolebinding spark-application-submitter"
  "spark-controller|spark-operator|controller Available|kc -n spark-operator scale deploy spark-operator-controller --replicas=0"
  "spark-driver-sa|spark-operator|ServiceAccount spark-driver in $ns|kc -n $ns delete sa spark-driver"
  "spark-webhook|spark-operator|webhook Available|kc -n spark-operator scale deploy spark-operator-webhook --replicas=0"
  "redis-down|redis|Deployment redis Available|kc -n redis scale deploy redis --replicas=0"
  "redis-policy|redis|NetworkPolicy redis admits only namespace $ns|kc -n redis delete networkpolicy redis"
  "mlflow-down|mlflow|Deployment mlflow Available|kc -n mlflow scale deploy mlflow --replicas=0"
  "mlflow-secret|mlflow|Secret mlflow-s3 holds KFP's S3 credentials|kc -n mlflow delete secret mlflow-s3"
  "mlflow-nodeport|mlflow|NodePort mlflow-nodeport is 30888|kc -n mlflow delete svc mlflow-nodeport"
  # Model serving. Each `up` that restores one goes through cert-manager's
  # webhook again, so its own break is last.
  "kserve-controller|kserve|KServe's controller rolled out|kc -n kserve scale deploy kserve-controller-manager --replicas=0"
  "kserve-rolebinding|kserve|$tsa can create inferenceservices|kc -n $ns delete rolebinding inferenceservice-deployer"
  "kserve-runtime|kserve|ClusterServingRuntime kserve-sklearnserver exists|kc delete clusterservingruntimes.serving.kserve.io kserve-sklearnserver"
  "kserve-reader-secret|kserve|the model reader is as install.sh leaves it|kc -n $ns delete secret kserve-models-s3"
  "kserve-reader-sa|kserve|ServiceAccount kserve-models in $ns carries that Secret|kc -n $ns delete sa kserve-models"
  "cert-manager-webhook|cert-manager|cert-manager, cainjector and webhook rolled out|kc -n cert-manager scale deploy cert-manager-webhook --replicas=0"
  "cert-manager-psa|cert-manager|namespace cert-manager enforces the restricted|kc label namespace cert-manager pod-security.kubernetes.io/enforce-"
  # Streaming. The Kafka's own pods and NetworkPolicy are the operator's to
  # put back, within seconds, so the breaks are the operator and what `up`
  # applies.
  "kafka-operator|kafka|Strimzi operator Available|kc -n kafka scale deploy strimzi-cluster-operator --replicas=0"
  "kafka-psa|kafka|namespace kafka enforces the restricted|kc label namespace kafka pod-security.kubernetes.io/enforce-"
  "flink-rolebinding|flink-operator|$tsa can create flinkdeployments|kc -n $ns delete rolebinding flinkdeployment-submitter"
  "flink-operator-down|flink-operator|operator and webhook rolled out|kc -n flink-operator scale deploy flink-kubernetes-operator --replicas=0"
  "flink-webhook-secret|flink-operator|the webhook keystore's password is one install.sh made|kc -n flink-operator delete secret flink-operator-webhook-secret"
  # Argo Workflows as a host: argo-server and who may submit through it.
  "argo-server-down|argo-workflows|Deployment argo-server Available|kc -n $ns scale deploy argo-server --replicas=0"
  "argo-server-nodeport|argo-workflows|NodePort argo-server-nodeport is 32746|kc -n $ns delete svc argo-server-nodeport"
  "argo-submitter-rbac|argo-workflows|workflow-submitter can create workflows|kc -n $ns delete rolebinding workflow-submitter"
)
# What components/argo-workflows brings only where Kubeflow Pipelines does not.
if ! hl_installs kfp; then
  CASES+=(
    "argo-controller-down|argo-workflows|Deployment workflow-controller Available|kc -n $ns scale deploy workflow-controller --replicas=0"
    "argo-runner-rbac|argo-workflows|workflow-runner can create workflowtaskresults|kc -n $ns delete rolebinding workflow-runner"
  )
fi

only="${1:-}"
passed=0 failed=0
for case in "${CASES[@]}"; do
  IFS='|' read -r name comp expect breaker <<<"$case"
  [[ -n "$only" && "$only" != "$name" ]] && continue
  [[ " $COMPONENTS " == *" $comp "* ]] || { info "case $name: $comp not in profile $HL_PROFILE, skipped"; continue; }
  info "case $name: $breaker"
  start=$SECONDS
  verify="$HL_ROOT/components/$comp/verify.sh"

  "$verify" >/dev/null 2>&1 || die "case $name: $comp was already failing before the break; fix that first."
  eval "$breaker" >/dev/null
  # Scaling to 0 takes a moment to show in availableReplicas.
  sleep 5
  set +e
  out="$("$verify" 2>&1)"; rc=$?
  set -e
  if (( rc == 1 )) && grep -q "^FAIL  .*${expect}" <<<"$out"; then
    caught=1
  else
    caught=0
    printf '%s\n' "$out" | sed 's/^/      /'
  fi

  "$HL_ROOT/hl" -p "$HL_PROFILE" up >/dev/null 2>&1 || { err "case $name: restoring with hl up failed"; failed=$((failed + 1)); continue; }
  restored=0
  "$verify" >/dev/null 2>&1 && restored=1

  if (( caught && restored )); then
    printf 'ok    %-20s verify failed on "%s", hl up restored it (%ss)\n' "$name" "$expect" "$((SECONDS - start))"
    passed=$((passed + 1))
  else
    printf 'FAIL  %-20s caught=%s restored=%s\n' "$name" "$caught" "$restored"
    failed=$((failed + 1))
  fi
done

info "negative: $passed passed, $failed failed"
(( failed == 0 ))
