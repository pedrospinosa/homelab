# components/cert-manager

cert-manager, `CERT_MANAGER_VERSION` in `versions.env` (v1.21.3 when
written), in namespace `cert-manager`: the controller, cainjector and the
webhook, and its six CRDs. It is here for one thing, the certificates
webhooks serve: KServe's ([`components/kserve`](../kserve/README.md)) and the
Flink operator's ([`components/flink-operator`](../flink-operator/README.md)),
so it comes before both in `components/ORDER`. Nothing else in the homelab
uses it: no ClusterIssuer is made, no ACME account, no ingress certificate.

## Why this version

v1.21.3 was the latest stable release when this was pinned (2026-10-23;
1.22 was at its first alpha). It removes a compromised root from its images
and closes a way to copy a private key through a Certificate's status.
1.21.2 ran on this Kubernetes minor (1.36) in the retired multi-user stack.

It is rendered from cert-manager's own release manifest, `cert-manager.yaml`,
checked by SHA-256, and not from the Kubeflow distribution, which the
multi-user stack took it from: that distribution is gone from this
repository, and its copy brought a Kubeflow ClusterIssuer and NetworkPolicies
that nothing here needs.

## Choices, and why

| Choice | Why |
|---|---|
| The namespace enforces Pod Security `restricted` | Upstream's namespace carries no label. Its three pods already meet `restricted`, and `render.sh` checks they still do, so the label costs nothing and a later release that needs more fails the render, not the install. |
| No ClusterIssuer | KServe and the Flink operator each ship their own namespaced self-signed `Issuer`. A cluster-wide issuer would be something any namespace's Certificate could use, for nobody. |
| `install.sh` waits until the webhook admits an Issuer | The Deployments are Available some seconds before cainjector writes the webhook's `caBundle`. KServe's install, which comes next, applies an Issuer at once and would be refused in between. The wait is a server-side dry run: it goes through the webhook and creates nothing. |
| Nothing in git that a controller rewrites (C12) | The two webhook configurations are committed without a `caBundle`; cainjector writes it in the cluster, and `hl diff` does not see it, since server-side apply never owned the field. `render.sh` refuses a release that ships one, or a CRD with a conversion webhook. |

## Files

| Path | What |
|---|---|
| `render.sh` | Fetches the release manifest (refused unless its SHA-256 is the pin), checks what it expects of it, labels the namespace. Byte-identical when re-run. |
| `manifests/01-cert-manager.yaml` | The exact YAML applied: 47 objects. Two Roles and their bindings are in `kube-system`, where it keeps its leader-election leases. |
| `install.sh` | Applies it, waits for the CRDs, the three rollouts, and the webhook. No Secret to make: cert-manager makes its own (`cert-manager-webhook-ca`). |
| `verify.sh` | Read-only: the six CRDs, the three Deployments rolled out at the pinned version, the namespace's Pod Security, the `caBundle` cainjector wrote in both webhooks, and eight refusals (C7): a pod's default ServiceAccount, `pipeline-runner` and `workflow-runner` can make no Issuer, ClusterIssuer or Certificate and read no Secret of cert-manager's. `--smoke` adds a self-signed Issuer and a Certificate that becomes Ready, in a throwaway namespace. |
| `uninstall.sh` | Removes it. Every Certificate and Issuer on the cluster goes with the CRDs, so it asks first, and it refuses while KServe or the Flink operator is installed. |

There is no `drift.sh`: `install.sh` creates nothing outside `manifests/`.

## What has gone wrong before

- **The first `install.sh` here waited ten minutes and then went on as if
  nothing had happened** (2026-12-02, on `test`). It handed the whole
  manifest to `hl_crds_established`, which asks every object in it whether
  it is Established, and only a CRD ever is. The six CRDs are named now.
- **In the multi-user stack, an upgrade left objects behind** (1.21.2
  dropped the `cert-manager-tokenrequest` Role and RoleBinding; nothing
  pruned them). `hl up` applies and never prunes, so a bump that removes an
  object needs that object deleted by hand: compare the old and new
  `manifests/01-cert-manager.yaml`.
- **Upstream marks its CRDs `helm.sh/resource-policy: keep`.** Only Helm and
  Argo CD read that; `uninstall.sh` uses `kubectl delete` and does remove
  them.
