# components/dashboard

The Kubeflow central dashboard with Profiles, as the Kubeflow Community
Distribution ships it at `KUBEFLOW_DIST_VERSION` (26.03.1 when written:
dashboard v2.0.0), from `applications/dashboard/overlays/istio`, in
namespace `kubeflow` (components/istio's), on the platform profiles (spec
P4-2, P4-4). Three things:

- **the dashboard**, the gateway's `/`: the landing page, the namespace
  picker, and an owner's page for adding contributors to their namespace;
- **the Profile controller**, which turns a `Profile` into a namespace of
  its own for one person: the owner bound to `kubeflow-admin`
  (components/kubeflow-roles), service accounts `default-editor` and
  `default-viewer`, an Istio policy admitting the owner at the gateway, and
  Pod Security `baseline`. Its sidecar, KFAM (access management), is the API
  the dashboard calls to add or remove contributors;
- **the PodDefaults webhook**, which applies a namespace's `PodDefault`s
  (an environment variable, a volume) to the pods there that ask for them.

It goes after `kubeflow-roles` in `components/ORDER`, since a Profile binds
its roles, and after `dex`: the dashboard routes `/`, and `/dex/` skips the
gateway's authentication (components/oauth2-proxy).

## One Profile per person on the list (P4-4)

The list of who may log in (`HL_USERS`, `~/.config/homelab/users`; see
`profiles/users.example`) also says who gets a namespace. `install.sh`
makes one Profile per email, through `profiles.py`:

| | |
|---|---|
| Name (and namespace) | `kubeflow-` and the email in lower case, every run of other characters than a-z and 0-9 made one `-`, as the distribution's own example: `bob@example.org` gets `kubeflow-bob-example-org` |
| Owner | the email exactly as listed, which is what `kubeflow-userid` carries after a login |
| Label | `homelab.dagship.io/users-list=true`, marking the Profiles made from the list |

A list where a name would be longer than 63 characters, or two emails would
give the same name, is refused, naming the entries by their place.

The Profiles are not in git, since they name people by email (D5's reason
for the list): they are the one part of this component applied by
`install.sh` rather than Argo CD, as the list's Secret is for oauth2-proxy.
On `platform` (manual sync), they are made on the first `up` after a person
has synced the dashboard's Application.

**Someone taken off the list keeps their Profile.** Deleting a Profile
deletes its namespace and everything in it, so `install.sh` never does it:
it reports the Profile, and so does `hl diff`, until a person deletes it on
purpose (`kubectl delete profile <name>`). They can no longer log in
(components/dex), and their namespace admits only their identity.

A person on the list who logs in but has no Profile yet sees the dashboard
with no namespace; there is no page for making one (below).

## Our patches (render.sh)

Each asserts what it expects upstream to ship, so a change there fails the
render rather than the cluster.

1. **Three of the dashboard's calls are refused at the gateway.** Its
   route answers them with a 403 itself (`refused by the platform
   (components/dashboard)`), matched without case, as the dashboard's
   server (Express) matches routes:
   - `/api/workgroup/create` makes a Profile with the owner and the name the
     request body gives. Upstream turns the page that calls it off
     (`REGISTRATION_FLOW=false`), but the call stays open: on
     `platform-test`, a pod's service account token made a namespace owned
     by someone else. With the Profile controller holding `cluster-admin`,
     that is a namespace for anyone, named anything.
   - `/api/workgroup/get-all-namespaces` lists every namespace and its
     owner's email, to anyone. Only the page for cluster administrators
     calls it, and there are none.
   - `/api/workgroup/nuke-self` deletes the caller's Profile. No page calls
     it, and the list decides who has one.
2. **The menu** lists Kubeflow Pipelines (components/kfp-multi-user, the
   next component), not
   upstream's Notebooks, TensorBoards, Volumes, Katib, KServe and Model
   Registry, which this platform does not install.
3. **Nothing a controller rewrites is in git** (C12): the webhook's empty
   `caBundle`, which cert-manager's CA injector fills in, and the empty
   rules of the two aggregated PodDefault roles.
4. **Stable ConfigMap names**, as components/oauth2-proxy: the hash suffix
   moves to a pod-template annotation, which still rolls the pods.

Kept as upstream ships it, asserted: Profile namespaces get Pod Security
`baseline` (the `kubeflow-pss` overlay). Without it, anyone who may create a
pod in their namespace owns the node, and on kind the cluster
(components/kubeflow-roles).

## What is in it

| File | What |
|---|---|
| `manifests/01-crds.yaml` | `profiles.kubeflow.org` and `poddefaults.kubeflow.org` |
| `manifests/02-dashboard.yaml` | in `kubeflow`: the three Deployments, their RBAC, configuration, Services, the webhook's self-signed certificate (cert-manager), the `/` and `/kfam/` routes, NetworkPolicies and AuthorizationPolicies |
| `profiles.py` | the Profiles the list asks for; shared by `install.sh`, `drift.sh` and `verify.sh` |

## Accepted, as upstream ships it

- **The Profile controller and KFAM run as `cluster-admin`.** The controller
  binds owners to `kubeflow-admin`, which needs the `bind` and `escalate`
  that make a narrower role little narrower. KFAM trusts the
  `kubeflow-userid` header, and only the dashboard reaches it: its Istio
  policy admits the dashboard's service account alone (the `/kfam/` route
  on the gateway gets `RBAC: access denied`), and its NetworkPolicy
  `istio-system` and `kubeflow`. It refuses a contributor added by anyone
  but the namespace's owner (checked on `platform-test`).
- **Contributors' emails.** `/api/workgroup/get-contributors/<namespace>`
  answers for any namespace, so a logged-in person can read who contributes
  to another's. They are all on the list already; the owner's page needs
  the call.
- **PodDefaults are read-only to owners.** Upstream aggregates only reading
  them into `kubeflow-edit` and `kubeflow-admin`; an administrator makes
  them.
- **The images** are upstream's tags, like every distribution image.

## Install, verify, uninstall

- `install.sh` refuses a bad list, or no Dex. It then applies (Argo CD on a
  GitOps profile, the files in order elsewhere), waits for cert-manager to
  inject the webhook's CA (until then no pod can start in a Profile's
  namespace: the webhook fails closed), applies the Profiles, and waits for
  each listed person's namespace and binding.
- `drift.sh` (part of `hl diff`): a listed person's Profile missing or
  owned by someone else, or one made from the list whose person left it.
- `verify.sh`:
  - the three Deployments rolled out and the CA injected;
  - each listed person has their Profile, namespace, binding and gateway
    policy, and every Profile's namespace enforces Pod Security `baseline`
    or stricter;
  - refused for each listed person (impersonated): changing their
    namespace (so its Pod Security label), making a Profile, pods in
    `kubeflow`;
  - through the gateway, a token reaches the dashboard as itself; the three
    calls above are refused in any case, and nothing is made; KFAM is
    refused;
  - C7 for the dashboard's and the webhook's service accounts.
  - `--smoke` makes a Profile owned by a throwaway service account, whose
    token then logs in as its owner:
    - its namespace and labels;
    - the owner's pods, and their privileged pod refused;
    - a PodDefault applied by the webhook;
    - through the gateway, the owner reaches a backend in their namespace
      and another identity gets `RBAC: access denied`. This is the wall
      between two people, as T9 will test with two GitHub logins;
    - the dashboard lists the namespace for its owner alone;
    - a pod in the namespace reaches neither the dashboard nor KFAM
      directly.
- `uninstall.sh` is refused while any Profile exists, since deleting the
  CRD would delete them all with their namespaces, or while a later
  component's Application exists. It removes what the cluster made for it in
  `kubeflow`: the webhook's certificate Secret and the controller's Lease.

## What has gone wrong before

- **Anyone could make a Profile** (patch 1), found while reading the
  dashboard's server for this component: the `create` call worked with a
  service account token before the route refused it.
- **Other components' checks assumed nothing routes `/`.** Once the
  dashboard does, every path is routed, so "RBAC: access denied" (the
  gateway's answer on an unrouted path without credentials) no longer comes
  back. kubeflow-roles' Ingress check now compares a token's answer before
  and after the Ingress. oauth2-proxy's identity check now waits for its own
  backend, not merely for something other than a 503.
