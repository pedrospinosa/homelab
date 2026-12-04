#!/usr/bin/env bash
#
# install.sh — Argo Workflows as a host: argo-server, and on a profile without
# Kubeflow Pipelines the workflow controller, the store and workflow-runner
# that Kubeflow Pipelines would have brought (render.sh says which file is
# which). Applied in manifests/' order and waited for. Server-side apply,
# nothing fetched. Safe to re-run.
#
# On a profile without kfp, one Secret is made here and never committed (D5),
# the one Kubeflow Pipelines brings on a profile with it:
#
#   mlpipeline-minio-artifact   the store's key (accesskey, secretkey), random,
#                               created if absent and kept if present.
#                               SeaweedFS reads it at start; the controller's
#                               artifact repository and dagship's Run Config
#                               read it too.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/argo-workflows/manifests"
ns="$KFP_NAMESPACE"

if hl_installs kfp; then
  kc -n "$ns" get deploy workflow-controller >/dev/null 2>&1 \
    || die "argo-workflows: no workflow controller in $ns; Kubeflow Pipelines brings it (components/ORDER installs kfp first)"
  have="$(kc -n "$ns" get deploy workflow-controller -o jsonpath='{.spec.template.spec.containers[0].image}')"
  [[ "$have" == *":$ARGO_WORKFLOWS_VERSION" ]] \
    || die "argo-workflows: Kubeflow Pipelines' workflow controller is $have, and argo-server is $ARGO_WORKFLOWS_VERSION; they must match"
  ok "argo-workflows: using Kubeflow Pipelines' workflow controller ($ARGO_WORKFLOWS_VERSION) and store"
else
  hl_restore_replicas "$m/02-controller.no-kfp.yaml" "$m/03-store.no-kfp.yaml"
  hl_apply -f "$m/01-cluster-scoped.no-kfp.yaml" >/dev/null
  mapfile -t crds < <(kc get -f "$m/01-cluster-scoped.no-kfp.yaml" -o name | grep '^customresourcedefinition')
  hl_crds_established "${crds[@]}" || die "argo-workflows: Argo's CRDs were not established in 2 min"

  # The store's key, before SeaweedFS, which cannot start without it. Values
  # reach kubectl on stdin, never as arguments a `ps` could show.
  if kc -n "$ns" get secret mlpipeline-minio-artifact >/dev/null 2>&1; then
    ok "argo-workflows: Secret $ns/mlpipeline-minio-artifact present, kept"
  else
    ak="$(head -c 15 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 20)"
    sk="$(head -c 30 /dev/urandom | base64 | tr -dc 'A-Za-z0-9' | head -c 40)"
    (( ${#ak} >= 16 && ${#sk} >= 32 )) || die "argo-workflows: could not make a random key"
    kc -n "$ns" create -f - >/dev/null <<SECRET
apiVersion: v1
kind: Secret
metadata:
  name: mlpipeline-minio-artifact
type: Opaque
stringData:
  accesskey: $ak
  secretkey: $sk
SECRET
    unset ak sk
    ok "argo-workflows: Secret $ns/mlpipeline-minio-artifact created, random"
  fi

  hl_apply -f "$m/02-controller.no-kfp.yaml" >/dev/null
  hl_apply -f "$m/03-store.no-kfp.yaml" >/dev/null
  hl_apply -f "$m/04-runs.no-kfp.yaml" >/dev/null
  # Each rollout, not just Available (see components/kfp/install.sh).
  for d in workflow-controller seaweedfs; do
    hl_rolled_out "$ns" "$d" 600 >&2 \
      || die "argo-workflows: $d did not roll out; see kubectl --context $KCTX -n $ns describe deploy/$d"
  done
  ok "argo-workflows: the workflow controller, the store and workflow-runner, as Kubeflow Pipelines brings them"
fi

hl_restore_replicas "$m/05-server.yaml"
hl_apply -f "$m/05-server.yaml" >/dev/null
hl_apply -f "$m/06-submitter.yaml" >/dev/null
hl_rolled_out "$ns" "argo-server" 600 >&2 \
  || die "argo-workflows: argo-server did not roll out; see kubectl --context $KCTX -n $ns describe deploy/argo-server"
# Client auth: without a token it answers 401, which means it is up.
hl_answers "http://localhost:${ARGO_PORT}/api/v1/workflows/$ns" 120 401 >/dev/null \
  || die "argo-workflows: argo-server does not answer on host port $ARGO_PORT"
ok "argo-workflows: argo-server at http://$LAN_HOST_NAME:$ARGO_PORT (client auth), runs in $ns as workflow-runner"
