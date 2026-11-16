# components/istio

Istio as the Kubeflow Community Distribution ships it at
`KUBEFLOW_DIST_VERSION` (26.03.1 when written: Istio 1.30.1), in the
distribution's default (sidecar) mode with the oauth2-proxy overlay, on the
platform profiles (spec P4-2). It also carries the `kubeflow` and
`kubeflow-system` namespaces and `kubeflow-gateway`, the Gateway every
Kubeflow web app is routed through, since everything after this needs them.

## Why this version

The distribution's, unchanged apart from the patches below: P4 renders every
multi-user component from one pinned distribution tag (D17).

## What is in it

| File | From | What |
|---|---|---|
| `manifests/01-crds.yaml` | `common/istio/istio-crds/base` | Istio's CRDs |
| `manifests/02-istio-system.yaml` | `common/istio/istio-namespace/base` (+ one policy) | `istio-system` (Pod Security `restricted`) and its NetworkPolicies |
| `manifests/03-istio.yaml` | `common/istio/istio-install/overlays/oauth2-proxy` | istiod, the ingress gateway, Istio CNI (a DaemonSet in `kube-system`), the deny-all and gateway AuthorizationPolicies, and the hook that sends requests to oauth2-proxy for authentication |
| `manifests/04-kubeflow.yaml` | `common/kubeflow-namespace/base`, `common/istio/kubeflow-istio-resources/base` | the `kubeflow` (restricted, sidecar injection on) and `kubeflow-system` namespaces with their NetworkPolicies, `kubeflow-gateway`, and the `kubeflow-istio-*` ClusterRoles |

Istio CNI sets up each pod's traffic redirection, so no workload needs a
privileged `istio-init` container, and that is what lets `kubeflow` enforce
the restricted Pod Security standard; `verify --smoke` proves it with a pod
there.

## Our patches (render.sh)

1. **The gateway is a NodePort Service** (30880 HTTP, 30443 HTTPS), which the
   platform profiles' kind config maps the host's gateway ports to (8880 and
   8443; 18880 and 18443 on `platform-test`). P4-1 planned to give the
   gateway pod the node's ports 80 and 443 as `hostPort`; `istio-system`
   enforces the restricted Pod Security standard, which forbids that, so the
   plan changed before any cluster depended on it (docs/kind.md).
2. **The gateway's listeners admit traffic from anywhere** (a NetworkPolicy on
   8080 and 8443 of the gateway pods only). The distribution's
   `allow-knative-to-istio-gateways` selects the gateway pods, which then
   admit only `knative-serving` and their own namespace; NodePort traffic,
   which arrives NATed from a node, was dropped and requests hung.
   Upstream's kind instructions reach the gateway by port-forward, which no
   policy sees. Who may pass is decided behind it, by oauth2-proxy.
3. **Istio's own resources** (Gateway, AuthorizationPolicy, Sidecar) carry an
   Argo CD sync wave after the rest, so istiod, whose webhook validates
   them, is healthy first.
4. **No HorizontalPodAutoscalers** for istiod and the gateway: kind has no
   metrics API (no metrics-server; the distribution ships none), so they can
   never compute a replica count, and Argo CD rightly reports them Degraded,
   which failed the sync. Both run one replica on one box; a metrics-server
   component would let them come back.

Fields istiod rewrites on purpose (its validating webhook's `caBundle` and
`failurePolicy`, which it turns to `Fail` once it is ready) are not drift:
Argo CD ignores fields owned by `pilot-discovery` (components/argocd).

## Install, verify, uninstall

- On a GitOps profile `install.sh` applies the Application and waits for
  Argo CD (C13). Elsewhere it applies the four files itself, waiting for
  istiod and Istio CNI before the resources istiod validates.
- `verify.sh`: the CRDs, istiod and the gateway rolled out, Istio CNI on
  every node, both namespaces enforcing restricted Pod Security, sidecar
  injection on in `kubeflow`, the NodePorts, `kubeflow-gateway`, the gateway
  answering on the host's port (`server: istio-envoy`), two refusals, and on
  a GitOps profile that Argo CD synced this commit healthy. `--smoke` runs a
  restricted pod in `kubeflow` and checks it got an Istio sidecar set up by
  CNI, with no `istio-init`.
- `uninstall.sh` deletes the Application (or the files): the mesh and the
  `kubeflow` namespaces go, with everything in them, so it asks first.

A break in what Argo CD applies here is undone by its self-heal (T8), so the
negative cases for this layer are Argo CD's own.

## What has gone wrong before

- **The HPAs failed the first sync** (above, patch 4): five retries, then the
  early stop named them.
- **The gateway accepted connections and never answered** (patch 2): the
  connection opened through kind and the NodePort, and the NetworkPolicy
  dropped it at the pod.
- **The Application stayed OutOfSync after a good sync**: istiod's webhook
  fields and an aggregated ClusterRole's rules, rewritten by their
  controllers; Argo CD now ignores fields those two managers own.
- **A hostPort gateway was planned and could not work** (patch 1).
