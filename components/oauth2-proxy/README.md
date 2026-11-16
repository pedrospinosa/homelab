# components/oauth2-proxy

oauth2-proxy as the Kubeflow Community Distribution ships it at
`KUBEFLOW_DIST_VERSION` (26.03.1 when written: oauth2-proxy v7.15.2), with
the overlay for kind clusters, `common/oauth2-proxy/overlays/m2m-dex-and-kind`
(spec P4-2). It is what makes the platform's gateway authenticate: from here
on, a request through the gateway needs a login (oauth2-proxy, which signs in
through Dex) or a token Istio can verify (Dex's, or a Kubernetes service
account's). It goes right after `istio` in `components/ORDER`, because until
it is there the gateway lets everything through.

## Why this version

The distribution's, unchanged apart from the patches below: P4 renders every
multi-user component from one pinned distribution tag (D17). The kind overlay
because P4-9 has `dship` reach Kubeflow Pipelines through the gateway with a
service account token, and this is the overlay that accepts one on kind; it
is also the one upstream's own kind test installs.

## How a request is decided

At the gateway, in Istio's order (CUSTOM, then DENY, then ALLOW):

1. **No `Authorization` header** (a browser): the CUSTOM policy
   `istio-ingressgateway-oauth2-proxy` asks oauth2-proxy. Without its
   cookie, a page gets oauth2-proxy's sign-in page (403) and an API path
   (`/api/`, `/apis/`, `/ml_metadata`) a 401. With it, oauth2-proxy answers
   yes and hands the gateway the user's Dex token as `Authorization`.
2. **An `Authorization: Bearer` token** skips oauth2-proxy. Two
   RequestAuthentications verify it: `dex-jwt` (Dex's issuer) and
   `m2m-token-issuer` (the cluster's service account issuer,
   `https://kubernetes.default.svc`, whose keys `cluster-jwks-proxy` serves
   to Istio over plain HTTP: kind's own endpoint is self-signed). A token
   neither can verify is refused with 401.
3. The DENY policy `istio-ingressgateway-require-jwt` refuses anything
   without a verified token, so step 1's "yes" only counts because of the
   token it adds.
4. Both RequestAuthentications write the token's identity into the
   `kubeflow-userid` and `kubeflow-groups` headers (Dex: email and groups; a
   service account: `system:serviceaccount:<ns>:<name>`), overwriting any the
   client sent. Kubeflow's apps read who is asking from there.

Exempt from 1 and 3: `/dex/` (the login itself, once Dex is there) and
`/oauth2/` (oauth2-proxy's own pages, routed to it by its VirtualService).

**Step 1 only happens on a routed path.** Envoy skips its external
authorization check when no route matches the request, so a path nothing
routes goes straight to step 3 and is refused there: 403, `RBAC: access
denied`. Found on the first install, when nothing was routed and the gateway
never asked oauth2-proxy; a refusal either way, but `verify --smoke` adds a
throwaway route to see the sign-in page.

**Until Dex is installed** nobody can log in: the sign-in page's button leads
to `/dex/auth`, which nothing serves yet (404), and Istio cannot fetch Dex's
keys, so a Dex token is refused. Service account tokens work.

## What is in it

| File | What |
|---|---|
| `manifests/01-namespace.yaml` | the `oauth2-proxy` namespace, Pod Security `restricted`. Alone, so `install.sh` can create the Secret in it before Argo CD syncs the rest |
| `manifests/02-oauth2-proxy.yaml` | oauth2-proxy (two replicas, no Kubernetes permissions), its configuration, Service, the `/oauth2/` VirtualService on `kubeflow-gateway`, and NetworkPolicies admitting only the gateway and its own namespace |
| `manifests/03-gateway-auth.yaml` | in `istio-system`: the two AuthorizationPolicies and two RequestAuthentications above, and `cluster-jwks-proxy` (`kubectl proxy`, GET on the issuer's two discovery paths only) |

## Our patches (render.sh)

Each asserts what it expects upstream to ship, so a change there fails the
render rather than the cluster.

1. **No Secret in git** (D5). Upstream generates `oauth2-proxy` with a
   published client secret and cookie secret. It is dropped; `install.sh`
   creates `oauth2-proxy` with random ones (below).
2. **Stable ConfigMap names.** Kustomize names generated ConfigMaps after a
   hash of their contents, so a changed setting would be a new object, and
   the old one would stay (pruning is off, P4-13) and stop the next install
   until deleted by hand. The names lose the hash; the hash moves to a
   pod-template annotation, `homelab.dagship.io/config-sha256`, so a changed
   configuration still rolls the pods.
3. **`cluster-jwks-proxy` runs a pinned kubectl.** Upstream's
   `bitnamisecure/kubectl:latest` is not a pin, and `latest` is the only tag
   that repository publishes for free. `CLUSTER_JWKS_PROXY_IMAGE` is
   Kubernetes' own `registry.k8s.io/kubectl` at the platform kubectl's
   version, by digest. It runs as root by default, so the pod names user
   65532 (Pod Security restricted).

Not patched, for later rows: `FORCE_HTTPS=false` (the cookie is not marked
`Secure`) until the gateway serves HTTPS (P4-5), and
`ALLOW_SELF_SIGNED_ISSUER=true`, which only matters for an issuer reached
over HTTPS; Dex is reached over plain HTTP inside the cluster.

## The Secret

`oauth2-proxy/oauth2-proxy`, made by `install.sh`, never in git (D5):

- `client-id`: `kubeflow-oidc-authservice`, the client Dex knows
  oauth2-proxy as;
- `client-secret`: random; Dex's install copies it from here;
- `cookie-secret`: random, 32 bytes, encrypts the session cookie.

Generated in Python and handed to `kubectl create -f -` on stdin: never
printed, never on a command line. Kept if present. `drift.sh` (part of
`hl diff`) checks its shape, never its values. To rotate both secrets:
delete it, run `up`, then restart oauth2-proxy (and, once it exists,
reinstall Dex so it copies the new client secret):

```bash
~/.local/bin/kubectl-<platform kubectl version> --context kind-homelab-kf-test -n oauth2-proxy delete secret oauth2-proxy
./hl -p platform-test up
~/.local/bin/kubectl-<platform kubectl version> --context kind-homelab-kf-test -n oauth2-proxy rollout restart deploy/oauth2-proxy
```

Everyone signed in is signed out (their cookies no longer decrypt).

## Install, verify, uninstall

- `install.sh` applies the namespace, creates the Secret, then on a GitOps
  profile applies the Application and waits for Argo CD; elsewhere it
  applies oauth2-proxy, waits for it, then the gateway's policies, so the
  gateway never asks an oauth2-proxy that is not there yet.
- `verify.sh` asks the gateway on the host's `GATEWAY_HTTP_PORT`, as a
  peer would, on a path nothing routes: no credentials, or a Basic header,
  get 403; a forged service account token (the cluster's issuer, a key it
  never signed with) 401; a real one (`default/default`'s, ten minutes, kept
  in a file) gets through to a 404. `/oauth2/` reaches oauth2-proxy. Plus
  the rollouts, the mesh's authorizer, both policies, and what the two
  service accounts may not do (C7). `--smoke` adds a throwaway route and
  sees oauth2-proxy's sign-in page on it (an API path: 401), and has a pod
  elsewhere reach neither oauth2-proxy nor `cluster-jwks-proxy`.
- `uninstall.sh` is refused while the gateway routes anything but
  `/oauth2/`, or a later component's Application exists: without this
  component the gateway lets everything through.

## What has gone wrong before

- **The first install looked like the CUSTOM policy did nothing.** Every
  request got `RBAC: access denied` and oauth2-proxy logged no check. Envoy
  skips external authorization when no route matches, and nothing was routed
  yet (above); with a route it asks oauth2-proxy. `verify --smoke` covers
  both.
