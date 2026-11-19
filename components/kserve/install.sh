#!/usr/bin/env bash
#
# install.sh — KServe and its Models web application (P5-1), on Knative
# Serving, and a model reader for each listed person's namespace (D18,
# P5-3): a store user allowed to read that namespace's MLflow artifacts
# only, its key in the Secret kserve-models-s3 there, with the annotations
# KServe's storage initializer reads, attached to the ServiceAccount
# kserve-models. An InferenceService run as kserve-models reads its model
# from the store; MLflow stays the only writer. A reader whose namespace is
# gone is deleted. Server-side apply, safe to re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
# shellcheck source=components/kserve/lib.sh
source "$(dirname "$0")/lib.sh"
hl_load_profile
hl_require jq openssl python3
m="$HL_ROOT/components/kserve/manifests"

kc get crd services.serving.knative.dev >/dev/null 2>&1 \
  || die "kserve: no Knative Serving; components/knative-serving installs it (earlier in components/ORDER)"
kc -n kubeflow get deploy seaweedfs >/dev/null 2>&1 \
  || die "kserve: no store (deploy/seaweedfs); components/kfp-multi-user installs it (earlier in components/ORDER)"

if hl_gitops; then
  hl_app_install kserve
  if [[ "${GITOPS_AUTOSYNC:-0}" != 1 ]] && ! kc -n kserve get deploy kserve-controller-manager >/dev/null 2>&1; then
    info "kserve: not synced yet; sync its Application, then run up again"
    exit 0
  fi
else
  hl_apply -f "$m/01-namespace.yaml" >/dev/null
  hl_apply -f "$m/02-crds.yaml" >/dev/null
  hl_crds_established -f "$m/02-crds.yaml" || die "kserve: its CRDs were not established in 2 min"
  hl_apply -f "$m/04-kserve.yaml" >/dev/null
  kc -n kserve rollout status deploy/kserve-controller-manager --timeout=600s >/dev/null || die "kserve: its controller did not finish rolling out"
  hl_apply -f "$m/03-cluster.yaml" -f "$m/05-ui.yaml" >/dev/null
fi
for d in kserve-controller-manager kserve-models-web-application; do
  kc -n kserve rollout status "deploy/$d" --timeout=600s >/dev/null || die "kserve: $d did not finish rolling out"
done

# --- the model readers (D18) ----------------------------------------------------

names=""
if users="$(hl_users)" && desired="$(printf '%s\n' "$users" | python3 -I "$HL_ROOT/components/dashboard/profiles.py")"; then
  names="$(jq -r '.items[].metadata.name' <<<"$desired")"
fi
ids="$(kserve_models_identities)" || die "kserve: cannot read the store's users"
for n in $names; do
  kc get namespace "$n" >/dev/null 2>&1 || { info "kserve: namespace $n is not there yet; its model reader comes at the next up"; continue; }
  kserve_models_reader "$n" "$ids"
done
# Readers whose namespace is gone. The store was read before the namespaces
# (kfp-multi-user's lib.sh says why that order).
have="$(kc get namespaces -o jsonpath='{range .items[*]}{.metadata.name}{"\n"}{end}')" || die "kserve: cannot list namespaces"
grep -qxF kubeflow <<<"$have" || die "kserve: the namespace list has no kubeflow; not judging readers by it"
while read -r u _; do
  [[ -n "$u" ]] || continue
  n="${u#models_}"
  grep -qxF "$n" <<<"$have" && continue
  kserve_models_user_delete "$n" || die "kserve: cannot delete $u"
  ok "kserve: model reader $u deleted (its namespace is gone)"
done <<<"$ids"
ok "kserve: ready; a model answers at <name>-<namespace>.$SERVING_DOMAIN, read as kserve-models"
