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
   neither can verify is refused with 401, and one minted for another
   audience with 403 (`Audiences in Jwt are not allowed`): Dex's must name oauth2-proxy's client, a service account's the
   API server (`kubectl create token`'s default) or `pipelines.kubeflow.org`.
   Istio checks signature, expiry and audience, not revocation: a service
   account token stays good at the gateway until it expires, even if its
   pod is gone. Kubeflow Pipelines asks the API server about each token
   itself (a TokenReview), which does see that.
3. The DENY policy `istio-ingressgateway-require-jwt` refuses anything
   without a verified token, so step 1's "yes" only counts because of the
   token it adds.
4. Both RequestAuthentications write the token's identity into the
   `kubeflow-userid` and `kubeflow-groups` headers (Dex: email and groups; a
   service account: `system:serviceaccount:<ns>:<name>`). What the client
   sent under those names never arrives: Istio replaces `kubeflow-userid`
   and drops `kubeflow-groups` even when the token has no groups claim (a
   service account token never does). Checked by `verify --smoke` against
   a backend that echoes what it receives; the review had asked. Kubeflow's
   apps read who is asking from there.

Exempt from 1 and 3: `/dex/` (the login itself, once Dex is there) and
`/oauth2/` (oauth2-proxy's own pages, routed to it by its VirtualService).
That is only safe while nothing else answers under them, and the
dashboard's VirtualService routes all of `/`: with Dex absent, `/dex/...`
would reach the dashboard unauthenticated. So Dex comes before the dashboard
in `ORDER`, Dex's uninstall must refuse while anything routes `/`, and
`verify` asserts an unknown path under `/dex/` is a 404 and one under
`/oauth2/` oauth2-proxy's sign-in page.

**Step 1 only happens on a routed path.** Envoy skips its external
authorization check when no route matches the request, so a path nothing
routes goes straight to step 3 and is refused there: 403, `RBAC: access
denied`. Found on the first install, when nothing was routed and the gateway
never asked oauth2-proxy; a refusal either way, but `verify --smoke` adds a
throwaway route to see the sign-in page.

**Logins go through Dex** (components/dex), with GitHub. Without Dex
installed, nobody can log in: the sign-in page's button leads to `/dex/auth`,
which nothing serves (404). Service account tokens work either way.

**Only listed people get in** (P4-3). Upstream admits any email Dex vouches
for (`email_domains = ["*"]`), which with GitHub login is anyone with a GitHub
account. Here oauth2-proxy reads `authenticated_emails_file` instead: the
Secret `oauth2-proxy-users`, which `install.sh` sets from the untracked list
at `HL_USERS` (`~/.config/homelab/users`, format in `profiles/users.example`)
on every run. Dex cannot do this itself: its GitHub connector restricts only
to organizations.

**Dex's issuer is this cluster's `PLATFORM_URL/dex`**, the address browsers
reach it at (components/dex explains why). oauth2-proxy takes it from the
environment, out of the ConfigMap `oauth2-proxy-platform` that `install.sh`
makes. The gateway's `dex-jwt` has one rule per platform profile's issuer,
which render reads from `profiles/*.env`, each with this cluster's Dex keys.

## What is in it

| File | What |
|---|---|
| `manifests/01-namespace.yaml` | the `oauth2-proxy` namespace, Pod Security `restricted`. Alone, so `install.sh` can create the Secret in it before Argo CD syncs the rest |
| `manifests/02-oauth2-proxy.yaml` | oauth2-proxy (two replicas, no Kubernetes permissions), its configuration, Service, the `/oauth2/` VirtualService on `kubeflow-gateway`, and NetworkPolicies admitting only the gateway and its own namespace |
| `manifests/03-cluster-jwks-proxy.yaml` | in `istio-system`: `cluster-jwks-proxy` (`kubectl proxy`, GET on the issuer's two discovery paths only) |
| `manifests/04-gateway-auth.yaml` | in `istio-system`: the two AuthorizationPolicies and two RequestAuthentications above. Sync wave 1: Argo CD applies them once everything else here is healthy |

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
   65532 (Pod Security restricted). Its path filter is exactly the two
   discovery paths: upstream's regex anchored each half at one end only.
4. **Audiences** on both RequestAuthentications, which upstream leaves open
   (above).
5. **Sync wave 1** on the gateway's policies, so on a GitOps profile they
   arrive once oauth2-proxy and `cluster-jwks-proxy` are healthy, as
   `install.sh` orders them elsewhere. istiod fetches a
   RequestAuthentication's keys when it arrives; if `cluster-jwks-proxy` is
   not serving yet, it keeps a placeholder that refuses every service
   account token until its next try, a minute later (found in T2: the first
   `verify` after `up` refused a real token).

6. **Only the listed emails** (above): `email_domains = ["*"]` becomes
   `authenticated_emails_file`, from the Secret `oauth2-proxy-users`.
7. **Dex's issuer per cluster** (above): the configuration's in-cluster
   `oidc_issuer_url` goes, and the environment sets it from
   `oauth2-proxy-platform`. `dex-jwt` has one rule per platform profile's
   issuer, each with `jwksUri` set to the in-cluster Dex's keys. Upstream's
   single rule found its keys through the issuer, and istiod cannot reach a
   browser URL.

oauth2-proxy's own image stays upstream's tag, `v7.15.2`, as every image the
distribution names does: P4 runs what the distribution was tested with, and
the upgrade (P4-10) moves them together.

Not patched, for later rows: `FORCE_HTTPS=false` (the cookie is not marked
`Secure`) until the gateway serves HTTPS (P4-5), and
`ALLOW_SELF_SIGNED_ISSUER=true`, which only matters for an issuer reached
over HTTPS; Dex is reached over plain HTTP inside the cluster.

## The Secret

Besides the one below, `install.sh` sets `oauth2-proxy-users` (the list, every
run) and the ConfigMap `oauth2-proxy-platform` (Dex's issuer). A change to
either restarts oauth2-proxy. `drift.sh` compares both with their sources.

`oauth2-proxy/oauth2-proxy`, made by `install.sh`, never in git (D5):

- `client-id`: `kubeflow-oidc-authservice`, the client Dex knows
  oauth2-proxy as;
- `client-secret`: random; Dex's install copies it from here;
- `cookie-secret`: random, 32 bytes, encrypts the session cookie.

Generated in Python and handed to `kubectl create -f -` on stdin: never
printed, never on a command line. Kept if present. `drift.sh` (part of
`hl diff`) checks its shape, never its values. When it creates the Secret
while oauth2-proxy is running, `install.sh` restarts it, since its pods read
the Secret only at start. To rotate both secrets, delete it and run `up`
(once Dex exists, its install copies the new client secret):

```bash
~/.local/bin/kubectl-<platform kubectl version> --context kind-homelab-kf-test -n oauth2-proxy delete secret oauth2-proxy
./hl -p platform-test up
```

Everyone signed in is signed out (their cookies no longer decrypt).

## Install, verify, uninstall

- `install.sh` refuses without the list of who may log in or the profile's
  `PLATFORM_URL`. It applies the namespace, creates the Secrets, then on a GitOps
  profile applies the Application and waits for Argo CD; elsewhere it
  applies oauth2-proxy, waits for it, then the gateway's policies, so the
  gateway never asks an oauth2-proxy that is not there yet.
- `verify.sh` asks the gateway on the host's `GATEWAY_HTTP_PORT`, as a
  peer would, on a path nothing serves: no credentials, or a Basic header,
  are refused; a forged service account token (the cluster's issuer, a key
  it never signed with) gets 401, one for another audience 403; a real one
  (`default/default`'s, ten minutes, kept in a file) gets through.
  `/oauth2/` reaches oauth2-proxy, and nothing but Dex and oauth2-proxy
  answers under `/dex/` and `/oauth2/`. Plus
  the rollouts, the mesh's authorizer, both policies, and what the two
  service accounts may not do (C7). `--smoke` adds a throwaway route to a
  backend that echoes its identity headers: without credentials it gets
  oauth2-proxy's sign-in page (an API path: 401); with a real token and
  forged `kubeflow-userid`/`kubeflow-groups`, the backend sees only the
  token's identity. It also has a pod elsewhere reach neither oauth2-proxy
  nor `cluster-jwks-proxy`.
- `uninstall.sh` is refused while the gateway routes anything but
  `/oauth2/`, or a later component's Application exists: without this
  component the gateway lets everything through.

## What has gone wrong before

- **A first `up` from nothing failed in Argo CD's install.** `kubectl wait
  --for=condition=established` on CRDs created a moment earlier failed at
  once (`accessor error: <nil>`, kubectl 1.36) instead of waiting; Argo CD
  was left half-installed and every sync after it timed out. Every
  component now waits with `hl_crds_established`, which polls.
- **The review's findings (before merge).** Tokens of any audience were
  accepted; the jwks proxy's path filter was looser than it read; the
  gateway's policies could arrive before oauth2-proxy on a GitOps sync;
  `verify` assumed nothing would ever route its test path; an API error
  could read as "no VirtualServices" in both this and istio's uninstall.
  All fixed as described above.
- **The first install looked like the CUSTOM policy did nothing.** Every
  request got `RBAC: access denied` and oauth2-proxy logged no check. Envoy
  skips external authorization when no route matches, and nothing was routed
  yet (above); with a route it asks oauth2-proxy. `verify --smoke` covers
  both.
