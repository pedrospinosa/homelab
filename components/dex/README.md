# components/dex

Dex as the Kubeflow Community Distribution ships it at `KUBEFLOW_DIST_VERSION`
(26.03.1 when written: Dex v2.45.1), from `common/dex/overlays/oauth2-proxy`,
in namespace `auth`, on the platform profiles (spec P4-2, P4-3). It is the
login behind oauth2-proxy: people sign in with **GitHub** (Q5), and only the
emails on an untracked list get in. It goes right after `oauth2-proxy` in
`components/ORDER`, and before anything that routes `/` (the dashboard):
`/dex/` skips the gateway's authentication, so nothing but Dex may answer it.

## How a login goes

1. A browser without a session gets oauth2-proxy's sign-in page and clicks
   "Sign in with Dex": `/oauth2/start`, then `/dex/auth`.
2. Dex has one connector, GitHub, so it goes straight to GitHub's
   authorization page for this cluster's OAuth app.
3. GitHub sends the browser back to `PLATFORM_URL/dex/callback`. Dex reads
   the person's GitHub login and email: their public profile email if they
   set one, otherwise their primary verified email (Dex's GitHub connector).
4. Dex sends the browser to `/oauth2/callback`. oauth2-proxy redeems the code
   with Dex inside the cluster, and **admits the email only if it is on the
   list** (`HL_USERS`, see components/oauth2-proxy). Then it sets its cookie.
5. Every later request carries Dex's ID token to the gateway, where Istio
   checks it (`dex-jwt`) and puts the email in `kubeflow-userid`.

Dex cannot keep people out by itself: its GitHub connector can only restrict
logins to organizations and teams. The list is enforced by oauth2-proxy,
which is the only way to a Dex token: Dex runs only the authorization code
flow, and redeeming a code takes the client secret, which only oauth2-proxy
has. oauth2-proxy checks the list at login and on every later request with
its cookie, so taking someone off the list (and running `up`) ends their
browser session at once.

**The limit:** a request carrying a Dex token as `Authorization: Bearer`
skips oauth2-proxy, and the gateway checks only the token's signature,
issuer, audience and expiry. So a person taken off the list who had copied
their token out of the browser keeps API access until it expires (Dex's ID
tokens last 24 hours). Kubeflow's own authorization (Profiles, P4-4) is the
second line: without a Profile or a contributor binding, a person reaches
nothing.

## Dex's issuer is the browser's URL

Dex insists that its connector's callback sits under its issuer, and GitHub
sends the browser to that callback. So the issuer is the address browsers
reach the platform at, `PLATFORM_URL/dex`, set per profile:

| Profile | `PLATFORM_URL` |
|---|---|
| `platform-test` | `http://homelab:18880` |
| `platform` | `http://homelab:8880` |

(HTTP and the box's name until the domain and its certificate, P4-5.) Three
places must agree, and each takes it from `PLATFORM_URL`:

- **Dex.** Its configuration is a template, `config.yaml.tpl`, which the
  image's entrypoint renders with gomplate at start. Dex itself expands
  `$VARS` only inside a connector's config, and its issuer is not one of
  them. `DEX_ISSUER` comes from the Secret `dex-env`.
- **oauth2-proxy** checks the issuer of the tokens it redeems. It reads it
  from the environment, out of the ConfigMap `oauth2-proxy-platform`.
- **Istio's `dex-jwt`** is in git, shared by both profiles. It has one rule
  per platform profile's issuer, which oauth2-proxy's render reads from
  `profiles/*.env`. Each rule takes its keys from the Dex in this cluster,
  so the other cluster's tokens fail the signature check.

Changing `PLATFORM_URL` means: re-render oauth2-proxy, change the OAuth app's
callback URL on GitHub, then `up`.

## What only Pedro can do: the GitHub OAuth app

One app per cluster, because the callback URL differs. On GitHub: Settings →
Developer settings → OAuth Apps → New OAuth App (under your account, or
under the `dagship-io` organization's settings):

- Application name: `homelab platform-test` (or `homelab platform`)
- Homepage URL: `PLATFORM_URL`, e.g. `http://homelab:18880`
- Authorization callback URL: `PLATFORM_URL/dex/callback`, e.g.
  `http://homelab:18880/dex/callback`

Then "Generate a new client secret", and on the box write both to a file
that only you can read, without them passing through a chat:

```bash
mkdir -p -m 700 ~/.config/homelab
install -m 600 /dev/null ~/.config/homelab/github-oauth-homelab-kf-test.env
${EDITOR:-nano} ~/.config/homelab/github-oauth-homelab-kf-test.env
```

```
GITHUB_CLIENT_ID=<the app's client ID>
GITHUB_CLIENT_SECRET=<the secret GitHub just showed>
```

(`github-oauth-homelab-kf.env` for `platform`.) Also the list of who may
log in: copy `profiles/users.example` to `~/.config/homelab/users`, mode 600,
one email per line (see the file for which email). Then
`./hl -p platform-test up`.

`HL_GITHUB_OAUTH_DIR` and `HL_USERS` override both locations, for a test.

## What is in it

| File | What |
|---|---|
| `manifests/01-namespace.yaml` | `auth`, Pod Security `restricted`. Alone, so `install.sh` can create the Secrets before Argo CD syncs the rest |
| `manifests/02-crds.yaml` | the one Dex CRD upstream ships (`authcodes`); Dex creates the rest of its storage CRDs itself at start |
| `manifests/03-dex.yaml` | Dex (two replicas), its ServiceAccount and ClusterRole (its own `dex.coreos.com` resources, and creating CRDs), configuration, Service, the `/dex/` VirtualService, and NetworkPolicies admitting the gateway, istiod and oauth2-proxy |
| `secrets.py` | builds the two Secrets, shared by `install.sh` and `drift.sh` so both compare the same thing |

## Our patches (render.sh)

Each asserts what it expects upstream to ship, so a change there fails the
render rather than the cluster.

1. **No default user** (P4-3). Upstream enables Dex's password database with
   `user@example.com`, whose password hash is published. Ours has no
   password database and no static passwords; the `dex-passwords` Secret
   goes.
2. **GitHub login.** One connector, GitHub's. Its client ID and secret are
   `$GITHUB_CLIENT_ID` and `$GITHUB_CLIENT_SECRET`, from `dex-env`.
3. **The issuer is a template** (above). The Deployment goes through the
   image's entrypoint (`args`, not `command`), which is what renders it.
4. **No Secret in git** (D5). Upstream generates `dex-oidc-client` with a
   published client secret. `install.sh` copies oauth2-proxy's instead.
5. **Log level info**, not debug.
6. **The configuration's hash** is a pod-template annotation, so a changed
   configuration rolls the pods.

## The Secrets

Made by `install.sh` on every run from their sources, never in git, never
printed or put on a command line. A change restarts Dex.

- `dex-oidc-client`: `OIDC_CLIENT_ID` and `OIDC_CLIENT_SECRET`, copied from
  oauth2-proxy's Secret. Rotating oauth2-proxy's (its README) and running
  `up` carries the new one here.
- `dex-env`: `GITHUB_CLIENT_ID` and `GITHUB_CLIENT_SECRET` from the OAuth app
  file, and `DEX_ISSUER`.

`drift.sh` (part of `hl diff`) compares both with what `install.sh` would
make now, by checksum.

## Install, verify, uninstall

- `install.sh` applies the namespace and sets the Secrets, then on a GitOps
  profile applies the Application and waits for Argo CD. Elsewhere it applies
  the CRD, then Dex. It refuses without `PLATFORM_URL`, without the OAuth app
  file, or without oauth2-proxy.
- `verify.sh`:
  - Dex's discovery document, through the gateway, names this cluster's
    issuer.
  - **The upstream default login fails** (P4-3): the password connector does
    not exist, so `user@example.com` cannot even be tried, and a login
    offers GitHub alone.
  - A login started at oauth2-proxy ends at GitHub's authorization page for
    this cluster's app and callback URL.
  - oauth2-proxy admits only the listed emails.
  - What Dex's ServiceAccount may not do (C7): read Secrets, change or delete
    CRDs, create pods.
  - `--smoke`: a pod elsewhere cannot reach Dex.
  - **Not covered: a real GitHub login,** which needs a person and a GitHub
    account. It is checked by hand, once per OAuth app.
- `uninstall.sh` is refused while the gateway routes anything but `/oauth2/`
  and `/dex/`, or a later component's Application exists. Something routing
  `/` would then answer `/dex/` unauthenticated. It also deletes the storage
  CRDs Dex made for itself, which no manifest names.

## What has gone wrong before

- **GitHub's callback was refused by Dex.** The first version kept upstream's
  in-cluster issuer and set the callback URL by itself. Dex refused: "expected
  callback URL http://dex.auth.svc.cluster.local:5556/dex/callback did not
  match the URL in the config". Hence the issuer is `PLATFORM_URL/dex`, above.
- **The review's findings (before merge).** Dex's grant and response types
  were upstream's defaults; nothing checked that the gateway's Dex issuers
  matched the profiles; the list was lowercased, which a Profile named by the
  token's email would not match; the email Dex reports was misdescribed. All
  fixed as described above. Recorded, not changed: the bearer-token limit.
- **Dex does not expand `$VARS` in its issuer** (tested with the image: it
  served `$DEX_ISSUER` literally), only in connectors. Hence the template.
