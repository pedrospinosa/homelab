#!/usr/bin/env bash
#
# render.sh — regenerate components/cert-manager/manifests/.
#
#   manifests/01-cert-manager.yaml   cert-manager's own release manifest,
#                                    cert-manager.yaml at CERT_MANAGER_VERSION:
#                                    the namespace, six CRDs, the controller,
#                                    cainjector and webhook
#
# Upstream is the release asset, refused unless it matches
# CERT_MANAGER_SHA256 (C2). One change, ours: the namespace enforces the
# restricted Pod Security standard, which upstream's pods already meet.
# Checked first, so a release that changes it stops the render: every
# Deployment's image is at the pin, no Secret is shipped, and no webhook
# carries a caBundle (C12: cainjector writes it in the cluster, so git must
# not hold one).
#
# Never touches a cluster; byte-identical when re-run.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl python3-yaml
for v in CERT_MANAGER_VERSION CERT_MANAGER_SHA256; do
  [[ -n "${!v:-}" ]] || die "cert-manager render: $v is not set in versions.env"
done

here="$HL_ROOT/components/cert-manager"
src="cert-manager/cert-manager cert-manager.yaml @ ${CERT_MANAGER_VERSION}"
tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
hl_fetch "https://github.com/cert-manager/cert-manager/releases/download/${CERT_MANAGER_VERSION}/cert-manager.yaml" \
  "$CERT_MANAGER_SHA256" "$tmp/upstream.yaml"

python3 -I - "$tmp/upstream.yaml" "$tmp/out.yaml" "$CERT_MANAGER_VERSION" <<'PY'
import collections, sys, yaml
src, out, version = sys.argv[1:4]
docs = [d for d in yaml.safe_load_all(open(src)) if d]
kinds = collections.Counter(d["kind"] for d in docs)
want = {"Namespace": 1, "CustomResourceDefinition": 6, "ServiceAccount": 3, "ClusterRole": 13,
        "ClusterRoleBinding": 10, "Role": 3, "RoleBinding": 3, "Service": 3, "Deployment": 3,
        "MutatingWebhookConfiguration": 1, "ValidatingWebhookConfiguration": 1}
assert dict(kinds) == want, f"cert-manager ships other objects now; review: {dict(kinds)}"
# Its leader-election Roles live in kube-system; everything else namespaced is its own.
spaces = {d["metadata"].get("namespace") for d in docs}
assert spaces == {None, "cert-manager", "kube-system"}, spaces
for d in docs:
    k, m = d["kind"], d["metadata"]
    if k == "Namespace":
        assert m == {"name": "cert-manager"}, f"upstream's namespace changed: {m}"
        m["labels"] = {"pod-security.kubernetes.io/enforce": "restricted"}
    if k == "Deployment":
        assert d["spec"]["replicas"] == 1, m["name"]
        pod = d["spec"]["template"]["spec"]
        assert pod["securityContext"]["runAsNonRoot"] is True and pod["securityContext"]["seccompProfile"] == {"type": "RuntimeDefault"}, m["name"]
        for c in pod["containers"]:
            assert c["image"].startswith("quay.io/jetstack/cert-manager-") and c["image"].endswith(":" + version), c["image"]
            sc = c["securityContext"]
            assert sc["allowPrivilegeEscalation"] is False and sc["capabilities"] == {"drop": ["ALL"]}, f"{m['name']} no longer meets restricted"
    if k.endswith("WebhookConfiguration"):
        assert m["annotations"] == {"cert-manager.io/inject-ca-from-secret": "cert-manager/cert-manager-webhook-ca"}, m
        for w in d["webhooks"]:
            assert "caBundle" not in w["clientConfig"], f"{m['name']} now ships a caBundle"
    if k == "CustomResourceDefinition":
        assert "conversion" not in d["spec"], f"{m['name']} now has a conversion webhook, whose caBundle cainjector would write"
open(out, "w").write(yaml.safe_dump_all(docs, sort_keys=False, default_flow_style=False, width=1000))
PY

mkdir -p "$here/manifests"
{ hl_rendered_header components/cert-manager/render.sh "$src (+ the namespace's restricted Pod Security)"
  cat "$tmp/out.yaml"; } > "$tmp/01-cert-manager.yaml"
mv "$tmp/01-cert-manager.yaml" "$here/manifests/01-cert-manager.yaml"
ok "rendered manifests/01-cert-manager.yaml ($(grep -c '^kind:' "$here/manifests/01-cert-manager.yaml") objects)"
