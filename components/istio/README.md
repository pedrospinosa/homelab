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
| `manifests/03-istio.yaml` | `common/istio/istio-install/overlays/oauth2-proxy` | istiod, the ingress gateway, Istio CNI (a DaemonSet in `kube-system`), the deny-all AuthorizationPolicy and the gateway's ALLOW-all one, and oauth2-proxy *declared* as the mesh's external authorizer (see below) |
| `manifests/04-kubeflow.yaml` | `common/kubeflow-namespace/base`, `common/istio/kubeflow-istio-resources/base` | the `kubeflow` and `kubeflow-system` namespaces (both restricted, sidecar injection on) with their NetworkPolicies, `kubeflow-gateway`, two Sidecars upstream ships with the mesh, and the `kubeflow-istio-*` ClusterRoles |

Istio CNI sets up each pod's traffic redirection, so no workload needs a
privileged `istio-init` container, and that is what lets `kubeflow` enforce
the restricted Pod Security standard; `verify --smoke` proves it with a pod
there.

## Nothing authenticates without oauth2-proxy

The distribution's `istio-ingressgateway` AuthorizationPolicy allows every
request, and this overlay only *declares* oauth2-proxy as an extension
provider in the mesh config. The CUSTOM policy that sends requests to it,
and the RequestAuthentications that check tokens, come with the oauth2-proxy
component (`components/oauth2-proxy`), right after `istio` in
`components/ORDER`. Without it the gateway answers 404 to everything, since
nothing is routed; no component may add a VirtualService before it, and its
`uninstall.sh` is refused while one exists.

## Our patches (render.sh)

Each asserts what it expects upstream to ship, so a change there fails the
render rather than the cluster.

1. **The gateway is a NodePort Service** (30008 HTTP, 30043 HTTPS), which the
   platform profiles' kind config maps the host's gateway ports to (8880 and
   8443; 18880 and 18443 on `platform-test`). Lint checks the profiles'
   `GATEWAY_NODE_*_PORT` equal these. Both are in the NodePort range's static
   band, which the API server never assigns on its own. P4-1 planned to give
   the gateway pod the node's ports 80 and 443 as `hostPort`; `istio-system`
   enforces the restricted Pod Security standard, which forbids that, so the
   plan changed before any cluster depended on it (docs/kind.md).
2. **The gateway runs on the control plane** (the `ingress-ready` node kind
   publishes the ports on; a nodeSelector and a toleration, both allowed by
   Pod Security), and its Service has `externalTrafficPolicy: Local`.
   Traffic then arrives unNATed, with its client's address: without it,
   kube-proxy rewrote the source to a node's address, which could be one in
   the pod range.
3. **The gateway's listeners admit traffic from outside the cluster** (a
   NetworkPolicy on 8080 and 8443 of the gateway pods, from `0.0.0.0/0`
   except kind's pod subnet `10.244.0.0/16`). The distribution's
   `allow-knative-to-istio-gateways` selects the gateway pods, which then
   admit only `knative-serving` and their own namespace, so traffic from the
   host was dropped and requests hung. Upstream's kind instructions reach
   the gateway by port-forward, which no policy sees. The cluster's own pods
   stay refused, as upstream intends; `verify` checks every node's pod range
   is inside the excepted one, and `--smoke` that a pod cannot reach it.
4. **No HorizontalPodAutoscalers, and one replica each.** kind has no metrics
   API (no metrics-server; the distribution ships none), so the HPAs could
   never compute a replica count, and Argo CD rightly reported them Degraded,
   which failed the sync. Upstream leaves `replicas` to the HPA; git now sets
   `replicas: 1` on istiod and the gateway, so scaling either is drift that
   Argo CD reverts. A metrics-server component would let the HPAs come back.
5. **Nothing in git that a controller rewrites** (C12). istiod turns its
   validating webhook's `failurePolicy` from `Ignore` to `Fail` once it
   serves, so git says `Fail`; the webhook only selects objects labelled
   `istio.io/rev=default`, none of which this repository applies. An
   aggregated ClusterRole's `rules` are filled in by Kubernetes, so git
   leaves them out. Neither Argo CD nor `hl diff` compares a field git does
   not set, so nothing needs ignoring.
6. **Two Sidecars move to `04-kubeflow.yaml`.** Upstream's mesh install
   carries `ml-pipeline-ui-exception` and `notebook-controller-exception` in
   namespace `kubeflow`, which `04-kubeflow.yaml` creates.
7. **The kubeflow namespaces outlive their Application**
   (`argocd.argoproj.io/sync-options: Delete=false`): later components live
   in them, so deleting the Application by hand must not delete those.
8. **No Kubernetes Ingress on the gateway** (mesh `ingressControllerMode:
   OFF`). Istio's default serves any Ingress of class `istio` on the ingress
   gateway, and a Profile's editors may create Ingresses
   (components/kubeflow-roles): one could route the gateway, `/dex/`
   included. Routes come from VirtualServices only, which no user may write.
   Found by the kubeflow-roles review; its `verify --smoke` asserts an
   editor's Ingress routes nothing.

## Install, verify, uninstall

- On a GitOps profile `install.sh` applies the Application and waits for
  Argo CD (C13). Elsewhere it applies the four files itself, in order,
  waiting for istiod, the gateway and Istio CNI before the kubeflow
  namespaces.
- `verify.sh`: the CRDs; istiod and the gateway rolled out with one replica
  each; Istio CNI on every node; restricted Pod Security on `istio-system`
  and both kubeflow namespaces, and sidecar injection on in the latter; the
  gateway's Service (NodePort at the profile's `GATEWAY_NODE_*_PORT`,
  `externalTrafficPolicy: Local`), that it runs on the control plane, that
  the kind node maps the host's gateway ports to those NodePorts, and that
  the node pod ranges sit inside the policy's exception; `kubeflow-gateway`;
  the gateway answering on the host's port (`server: istio-envoy`); C7: the
  gateway's ServiceAccount reads Secrets in `istio-system` and not in
  `kubeflow` or `cert-manager`, Istio CNI's reads none, and
  `istio-reader-service-account` (upstream's, cluster-wide Secret reads,
  used only for multicluster, kept as shipped) creates no pod and changes no
  Secret; and on a GitOps profile that Argo CD synced this commit healthy.
  `--smoke` runs a restricted pod in `kubeflow` and checks it got an Istio
  sidecar set up by CNI, with no `istio-init`; and a pod outside the mesh
  that reaches the API server but not the gateway.
- `uninstall.sh` refuses while anything later lives in the mesh: a later
  component's Application, a pod in either kubeflow namespace, or a
  VirtualService. Then it deletes the Application (or the files), asking
  first. Argo CD keeps the two namespaces (`Delete=false`) and Istio's CRDs
  (upstream marks them `helm.sh/resource-policy: keep`) when the Application
  goes, and `hl_app_uninstall` deletes them after it.

A break in what git sets here is undone by Argo CD's self-heal (T8),
including a Deployment scaled down, so the negative cases for this layer
are Argo CD's own.

## What has gone wrong before

- **The upgrade to 26.10.0 (P4-10), Istio 1.31.3:** its images come from
  Docker Hub (`docker.io/istio`) again, not `registry.istio.io`. The
  `kubeflow` NetworkPolicies for KServe and the old Training Operator left
  the distribution; with pruning off (P4-13) they stayed on `platform-test`
  until deleted by hand, which `up` reports. Its new rule opening
  `ml-pipeline`'s 8443 to any source (Pipelines 2.18's PipelineVersion
  webhook) is stripped: that webhook does not run with pipelines in MySQL.

- **The HPAs failed the first sync** (patch 4): five retries, then the
  early stop named them.
- **The gateway accepted connections and never answered** (patch 3): the
  connection opened through kind and the NodePort, and the NetworkPolicy
  dropped it at the pod.
- **The Application stayed OutOfSync after a good sync**: istiod's webhook
  `failurePolicy` and an aggregated ClusterRole's rules, rewritten by their
  controllers. A first fix had Argo CD ignore fields those two managers own,
  cluster-wide; the review showed anyone could hide a change behind those
  names, so render keeps the fields out of git instead (patch 5).
- **A hostPort gateway was planned and could not work** (patch 1).
- **The review's other findings (before merge).** Without the HPAs nothing
  set the replicas, so a scaled-down gateway was no drift; a first install
  without Argo CD failed on the Sidecars in a namespace not yet created,
  behind an apply whose errors were silenced; the refusals asked of an
  account with no rights, so they could not fail; uninstall would have
  deleted every later component's objects with the namespaces; the README
  said the gateway authenticated through oauth2-proxy, which it does not
  yet. All fixed as described above.
- **The GitOps uninstall left Istio's CRDs** (found re-testing the fixes).
  Upstream's chart marks them `helm.sh/resource-policy: keep`, which Argo CD
  honours; `kubectl delete -f` does not, so only the non-GitOps path removed
  them. cert-manager's CRDs carry the same mark. `hl_app_uninstall` now
  deletes what Argo CD keeps.
