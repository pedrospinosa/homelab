#!/usr/bin/env bash
#
# uninstall.sh — remove Knative Serving. Refused while KServe is installed
# (its InferenceServices are Knative services), and on a long-lived cluster
# without --yes-destroy-live. Deletes every Knative service with the CRDs.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_profile
m="$HL_ROOT/components/knative-serving/manifests"

yes=0 live=0
for a in "$@"; do
  case "$a" in --yes) yes=1 ;; --yes-destroy-live) live=1 ;; *) die "Unknown argument: $a" ;; esac
done
if [[ "$LONG_LIVED" == 1 ]]; then
  (( live )) || die "'$CLUSTER_NAME' is long-lived. Pass --yes-destroy-live to remove Knative Serving from it."
elif (( ! yes && ! live )); then
  read -rp "Uninstall Knative Serving (and every Knative service) from '$CLUSTER_NAME'? [y/N] " go
  [[ "$go" =~ ^[yY]([eE][sS])?$ ]] || die "Left in place."
fi
ef="$(mktemp)"; trap 'rm -f "$ef"' EXIT
if kc get crd inferenceservices.serving.kserve.io >/dev/null 2>"$ef"; then
  die "knative-serving: KServe is installed (components/kserve); uninstall it first"
elif ! grep -q NotFound "$ef"; then
  die "knative-serving: cannot tell whether KServe is installed"
fi

if hl_gitops; then
  hl_app_uninstall knative-serving
else
  kc delete --ignore-not-found -f "$m/04-serving.yaml" >/dev/null
  kc delete --ignore-not-found -f "$m/03-cluster.yaml" >/dev/null
  kc delete --ignore-not-found -f "$m/02-crds.yaml" >/dev/null
  kc delete --ignore-not-found -f "$m/01-namespace.yaml" >/dev/null
fi
ok "knative-serving removed from $CLUSTER_NAME"
