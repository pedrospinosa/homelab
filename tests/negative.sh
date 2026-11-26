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
# Who dispatches TrainJobs, and where (components/trainer/verify.sh): KFP's
# pipeline-runner, or on a profile without kfp Argo's workflow-runner.
if hl_installs kfp; then tns="$ns" tsa=pipeline-runner; else tns="$ARGO_RUNS_NAMESPACE" tsa=workflow-runner; fi

# The first listed person's Profile (components/dashboard/profiles.py).
dash_first() { hl_users | head -n 1 | python3 -I "$HL_ROOT/components/dashboard/profiles.py" | jq -r '.items[0].metadata.name'; }

# name | component | expected FAIL line (substring) | command that breaks it
CASES=(
  "kfp-ui|kfp|every deployment in $ns Available|kc -n $ns scale deploy ml-pipeline-ui --replicas=0"
  "kfp-nodeport|kfp|NodePort seaweedfs-s3-nodeport is 30333|kc -n $ns delete svc seaweedfs-s3-nodeport"
  "kfp-secret|kfp|Secret axl-object-store has its five keys|kc -n $ns delete secret axl-object-store"
  "kfp-rolebinding|kfp|workflow-runner can patch workflows|kc -n $ns delete rolebinding workflow-runner-pipeline-runner"
  "trainer-rolebinding|trainer|$tsa can create trainjobs|kc -n $tns delete rolebinding dagship-trainjob-dispatcher"
  "trainer-runtime|trainer|runtime dagship-torch exists|kc delete clustertrainingruntime dagship-torch"
  "trainer-controller|trainer|Trainer controller Available|kc -n kubeflow-system scale deploy kubeflow-trainer-controller-manager --replicas=0"
  "spark-rolebinding|spark-operator|pipeline-runner can create sparkapplications|kc -n $ns delete rolebinding spark-application-submitter"
  "spark-controller|spark-operator|controller Available|kc -n spark-operator scale deploy spark-operator-controller --replicas=0"
  "spark-driver-sa|spark-operator|ServiceAccount spark-driver in $ns|kc -n $ns delete sa spark-driver"
  "spark-webhook|spark-operator|webhook Available|kc -n spark-operator scale deploy spark-operator-webhook --replicas=0"
  "redis-down|redis|Deployment redis Available|kc -n redis scale deploy redis --replicas=0"
  "redis-policy|redis|NetworkPolicy redis admits only namespace $ns|kc -n redis delete networkpolicy redis"
  "mlflow-down|mlflow|Deployment mlflow Available|kc -n mlflow scale deploy mlflow --replicas=0"
  "mlflow-secret|mlflow|Secret mlflow-s3 holds KFP's S3 credentials|kc -n mlflow delete secret mlflow-s3"
  "mlflow-nodeport|mlflow|NodePort mlflow-nodeport is 30888|kc -n mlflow delete svc mlflow-nodeport"
  # Standalone Argo Workflows (the `argo` profile).
  "argo-server-down|argo-workflows|Deployment argo-server Available|kc -n argo scale deploy argo-server --replicas=0"
  "argo-server-nodeport|argo-workflows|NodePort argo-server-nodeport is 32746|kc -n argo delete svc argo-server-nodeport"
  "argo-runner-rbac|argo-workflows|workflow-runner can create workflowtaskresults|kc -n $ARGO_RUNS_NAMESPACE delete rolebinding workflow-runner"
  "argo-submitter-rbac|argo-workflows|workflow-submitter can create workflows|kc -n $ARGO_RUNS_NAMESPACE delete rolebinding workflow-submitter"
  "argo-runs-secret|argo-workflows|Secret mlpipeline-minio-artifact in argo and|kc -n $ARGO_RUNS_NAMESPACE delete secret mlpipeline-minio-artifact"
  # The dashboard's Profiles (P4-4), which install.sh makes and Argo CD does
  # not heal: one re-owned by hand, and one's namespace relaxed below Pod
  # Security baseline (the Profile controller never puts that label back).
  "dashboard-owner|dashboard|each listed person has their Profile|kc patch profile \"\$(dash_first)\" --type merge -p '{\"spec\":{\"owner\":{\"kind\":\"User\",\"name\":\"hl-negative@example.invalid\"}}}'"
  "dashboard-pss|dashboard|Pod Security baseline or stricter|kc label namespace \"\$(dash_first)\" pod-security.kubernetes.io/enforce=privileged --overwrite"
  "dashboard-wall|dashboard|walls its pods labelled out of the mesh|kc -n \"\$(dash_first)\" delete networkpolicy outside-the-mesh"
  # Pipelines' store administrator, which install.sh makes and Argo CD does
  # not heal: lost, `up` makes a new one and restarts what reads it.
  "kfp-store-admin|kfp-multi-user|random credentials, not upstream's published ones|kc -n kubeflow delete secret mlpipeline-minio-artifact"
  # A second administrator key in the store, as a replaced one would stay:
  # up deletes it.
  "kfp-store-admin-key|kfp-multi-user|the store's administrator has one key|printf 's3.configure -user kubeflow-admin -access_key hlnegative -secret_key hlnegativehlnegative -apply\\n' | kc -n kubeflow exec -i deploy/seaweedfs -c seaweedfs -- weed shell"
  # A store user whose namespace is gone, as a deleted Profile leaves: up
  # deletes it, with its keys.
  "kfp-store-orphan|kfp-multi-user|no store user outlives its namespace|printf 's3.configure -user hl-negative-gone -access_key hlnegorphan -secret_key hlnegorphanhlnegorphan -actions Read -buckets mlpipeline/private-artifacts/hl-negative-gone/* -apply\\n' | kc -n kubeflow exec -i deploy/seaweedfs -c seaweedfs -- weed shell"
  # MLflow's store user (P4-7), which install.sh makes and Argo CD does not
  # heal: gone, MLflow cannot reach its artifacts; up gives it its key back.
  "mlflow-store-user|mlflow-multi-user|store user mlflow_multi_user holds|printf 's3.configure -user mlflow_multi_user -delete -apply\\n' | kc -n kubeflow exec -i deploy/seaweedfs -c seaweedfs -- weed shell"
  # Argo CD itself (P4-12): what it cannot heal on its own. A break in a
  # component it applies is undone by its self-heal (T8), not by `hl up`.
  "argocd-repo-secret|argocd|repository Secret repo-homelab holds the deploy key|kc -n argocd delete secret repo-homelab"
  "argocd-repo-server|argocd|every Argo CD workload rolled out|kc -n argocd scale deploy argocd-repo-server --replicas=0"
  "argocd-controller|argocd|every Argo CD workload rolled out|kc -n argocd scale statefulset argocd-application-controller --replicas=0"
)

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
