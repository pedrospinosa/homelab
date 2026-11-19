# components/cert-manager

cert-manager as the Kubeflow Community Distribution ships it at
`KUBEFLOW_DIST_VERSION` (26.03.1 when written: cert-manager v1.20.2), in
namespace `cert-manager`, on the platform profiles (spec P4-2). It is the
first component Argo CD applies (P4, "order inside the phase"), and the one
that issues the certificates the rest of the stack uses: Kubeflow's own
webhooks now, the gateway's wildcard certificate from Let's Encrypt later
(P4-5).

## Why this version

The distribution's, unchanged: P4 renders every multi-user component from one
pinned distribution tag (D17), so the pieces are the ones upstream tests
together.

## What is in it

| File | From | What |
|---|---|---|
| `manifests/01-cert-manager.yaml` | `common/cert-manager/base` | cert-manager itself: namespace (Pod Security `restricted`), CRDs, controller, cainjector, webhook |
| `manifests/02-kubeflow.yaml` | `common/cert-manager/overlays/kubeflow` | the `kubeflow-self-signing-issuer` ClusterIssuer and two NetworkPolicies |

`render.sh` builds both with the pinned kustomize (`KUSTOMIZE_VERSION`, the
one the distribution's own test script installs) from a checkout of
`kubeflow/manifests` at the tag, refused unless its commit is
`KUBEFLOW_DIST_COMMIT`. One patch, ours: the ClusterIssuer carries an Argo CD
sync wave after the rest, so it is applied once the webhook, which must admit
it, is healthy.

## Install, verify, uninstall

- On a GitOps profile `install.sh` applies the Application and waits for
  Argo CD (C13); there is no Secret to create. Elsewhere it applies the two
  files itself, waiting for the webhook in between.
- `verify.sh`: the six CRDs, the three Deployments rolled out, the
  ClusterIssuer Ready, the namespace's restricted Pod Security, and on a
  GitOps profile that Argo CD synced this commit and finds it healthy.
  `--smoke` issues a Certificate from the ClusterIssuer and checks its Secret
  holds one, in a throwaway namespace.
- `uninstall.sh` deletes the Application (or the manifests): every
  Certificate and Issuer on the cluster goes with the CRDs, so it asks first.

A break in what Argo CD applies here is undone by its self-heal within
seconds (T8), so the negative cases for this layer are Argo CD's own
(`tests/negative.sh`).

## What has gone wrong before

- **The upgrade to 26.10.0 (P4-10), cert-manager 1.21.2:** its
  `cert-manager-tokenrequest` Role and RoleBinding left the release; with
  pruning off they stayed on `platform-test` until deleted by hand, which
  `up` reports.

- **Its GitOps uninstall left the six CRDs** (found with Istio's, P4-2).
  Upstream marks them `helm.sh/resource-policy: keep`, which Argo CD
  honours, so deleting the Application kept them; `hl_app_uninstall` now
  deletes what Argo CD keeps.
