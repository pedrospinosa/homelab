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
purpose (`kubectl delete profile <name>`). **Taking someone off the list
stops their browser logins only** (components/dex). Until the Profile is
deleted they keep:
- their namespace and whatever runs in it;
- tokens they minted for its service accounts while listed, which the
  gateway accepts until they expire (`default-editor`'s, say: the gateway
  takes any service account token for the API server's audience,
  components/oauth2-proxy);
- their contributor bindings in other people's namespaces;
- a Dex token they copied, for up to 24 hours.

To revoke access, delete the Profile, and remove them as a contributor
wherever they were one.

A person on the list who logs in but has no Profile yet sees the dashboard
with no namespace; there is no page for making one (below).

## Our patches (render.sh)

Each asserts what it expects upstream to ship, so a change there fails the
render rather than the cluster.

1. **The dashboard's API is an allow list at the gateway.** Its route sends
   the dashboard only the calls its pages make (`/api/workgroup/exists`,
   `env-info`, `get-contributors/`, `add-contributor/`,
   `remove-contributor/`, `/api/activities/`, `/api/dashboard-links`,
   `/api/dashboard-settings`). Every other path under `/api` gets a 403 from
   the route itself (`refused by the platform (components/dashboard)`). All
   of it is matched without case, as the dashboard's server (Express)
   matches routes. Found by reading the server (v2.0.0), the rest includes:
   - `/api/workgroup/create`, which makes a Profile with the owner and the
     name the request body gives. Upstream turns the page that calls it off
     (`REGISTRATION_FLOW=false`), but the call stays open: on
     `platform-test`, a pod's service account token made a namespace owned
     by someone else. With the Profile controller holding `cluster-admin`,
     that is a namespace for anyone, named anything.
   - `/api/workgroup/get-all-namespaces` and `/api/namespaces`, which list
     every namespace and its owner's email (the namespace's `owner`
     annotation) to anyone. Only the page for cluster administrators calls
     the first, and there are none.
   - `/api/workgroup/nuke-self`, which deletes the caller's Profile. No page
     calls it, and the list decides who has one.
   - `/api/metrics`, charts from a Prometheus this platform does not have.
2. **The menu** lists Kubeflow Pipelines (components/kfp-multi-user, the
   next component), not
   upstream's Notebooks, TensorBoards, Volumes, Katib, KServe and Model
   Registry, which this platform does not install.
3. **No `/kfam/` route on the gateway.** KFAM is the dashboard's to call
   inside the cluster; upstream also routes it on the gateway, where only
   its AuthorizationPolicy kept out an API that runs as `cluster-admin` and
   trusts `kubeflow-userid`.
4. **The PodDefaults webhook admits no pod**, only the API server (from a
   node's address, as components/istio admits the gateway's callers). It
   authenticates no client, and its answer for a pod in any namespace
   carries that namespace's PodDefaults.
5. **Argo CD keeps the CRDs** (`Delete=false`) when the Application is
   deleted by hand; the button sits next to Sync in its UI. With the Profile
   CRD go every Profile and, by their owner references, every person's
   namespace. `uninstall.sh` deletes the CRDs itself, after refusing while a
   Profile exists.
6. **Nothing a controller rewrites is in git** (C12): the webhook's empty
   `caBundle`, which cert-manager's CA injector fills in, and the empty
   rules of the two aggregated PodDefault roles.
7. **Stable ConfigMap names**, as components/oauth2-proxy: the hash suffix
   moves to a pod-template annotation, which still rolls the pods.

Kept as upstream ships it, asserted: Profile namespaces get Pod Security
`baseline` (the `kubeflow-pss` overlay). Without it, anyone who may create a
pod in their namespace owns the node, and on kind the cluster
(components/kubeflow-roles). The controller sets the label on a new
namespace but never puts back one changed later; `install.sh` does, and
`hl diff` reports it.

Added by `install.sh`, in every Profile namespace: the NetworkPolicy
`outside-the-mesh`. The namespace's Istio policy (the Profile controller's
`ns-owner-access-istio`) admits the namespace itself and its owner at the
gateway, but only a pod with a sidecar enforces it. A pod labelled out of
the mesh (`sidecar.istio.io/inject: "false"`, as every TrainJob rank is,
`components/trainer-multi-user`) answered any pod in the cluster: seen on
`platform-test`, where a pod in another person's namespace read a rank's
port. The NetworkPolicy gives those pods the same wall: their own namespace
only. It selects by label (`sidecar.istio.io/inject` with any value but
`"true"`), which is all a NetworkPolicy can do: a pod taken out of the mesh
by the annotation of that name is not covered. It is not in git because it
lives in namespaces named after people (as the Profiles are not, section
12). A person may delete or change the one in their own namespace, or add a
wider one, which opens their own pods; `up` replaces a changed one and
`hl diff` reports it.

## What is in it

| File | What |
|---|---|
| `manifests/01-crds.yaml` | `profiles.kubeflow.org` and `poddefaults.kubeflow.org`, kept by Argo CD when the Application is deleted |
| `manifests/02-dashboard.yaml` | in `kubeflow`: the three Deployments, their RBAC, configuration, Services, the webhook's self-signed certificate (cert-manager), the `/` route, NetworkPolicies and AuthorizationPolicies |
| `profiles.py` | the Profiles the list asks for; shared by `install.sh`, `drift.sh` and `verify.sh` |
| `lib.sh` | what those three mean by a Profile in place (its namespace annotated with, bound to and open to its owner) and by a namespace below Pod Security baseline |

## Accepted, as upstream ships it

- **The Profile controller and KFAM run as `cluster-admin`.** The controller
  binds owners to `kubeflow-admin`, which needs the `bind` and `escalate`
  that make a narrower role little narrower. KFAM trusts the
  `kubeflow-userid` header, and only the dashboard reaches it: its Istio
  policy admits the dashboard's service account alone, its NetworkPolicy
  `istio-system` and `kubeflow`, and the gateway has no route to it. It
  refuses a contributor added or removed by anyone but the namespace's
  owner, which `verify --smoke` asserts.
- **Each Profile's namespace policy also admits Kubeflow Pipelines' UI**
  (with the user's `kubeflow-userid`) and the notebook controller (for
  `*/api/kernels`). The first is how the Pipelines UI reaches a run's
  artifacts; notebooks are not installed, so the second names a service
  account that does not exist.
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
  GitOps profile, the files in order elsewhere), waits for the Profile
  controller (on a manual-sync profile whose Application is not synced yet,
  it says so and stops there) and for cert-manager to inject the webhook's
  CA (until then no pod can start in a Profile's namespace: the webhook
  fails closed). It applies the Profiles, taking back any field changed by
  hand, waits until each is in place as `verify` judges it (`lib.sh`), and
  puts Pod Security `baseline` back on a Profile namespace that lost it,
  and the NetworkPolicy `outside-the-mesh` on one without it.
- `drift.sh` (part of `hl diff`): a listed person's Profile missing, owned
  by someone else, or whose namespace is not theirs; one made from the list
  whose person left it; a Profile namespace below Pod Security `baseline`,
  or without the NetworkPolicy `outside-the-mesh` as `install.sh` makes it.
  It names Profiles, and a Profile's name is close to its owner's email:
  redact them from evidence taken on `platform` (section 6 puts `hl diff`
  output in PR descriptions).
- `verify.sh`:
  - the three Deployments rolled out and the CA injected;
  - each listed person has their Profile, namespace, binding and gateway
    policy, and every Profile's namespace enforces Pod Security `baseline`
    or stricter and carries the NetworkPolicy `outside-the-mesh`;
  - refused for each listed person (impersonated): changing their
    namespace (so its Pod Security label), making a Profile, pods in
    `kubeflow`;
  - through the gateway, a token reaches the dashboard as itself; calls
    outside the allow list are refused in any case, and nothing is made;
    `/kfam/` reaches the dashboard's pages, not KFAM;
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
    - another identity can neither add nor remove a contributor through the
      dashboard, and the owner can do both;
    - a pod in the namespace reaches neither the dashboard, KFAM nor the
      PodDefaults webhook directly.
- `uninstall.sh` is refused while any Profile exists, since deleting the
  CRD would delete them all with their namespaces, or while a later
  component's Application exists. It deletes the CRDs Argo CD keeps. It removes what the cluster made for it in
  `kubeflow`: the webhook's certificate Secret and the controller's Lease.

## What has gone wrong before

- **The upgrade to 26.10.0 (P4-10), dashboard 2.0.1:** the menu's stock
  entries changed (Workspaces replace Notebooks), so the render's pin did;
  and 2.0.1's viewer management (`/api/workgroup/add-viewer/`,
  `remove-viewer/`) is routed, KFAM checking the caller owns the namespace
  as for contributors. The smoke adds and removes a viewer as the owner
  (bound to `kubeflow-view`) and is refused as anyone else.

- **Anyone could make a Profile** (patch 1), found while reading the
  dashboard's server for this component: the `create` call worked with a
  service account token before the route refused it.
- **The independent review's findings (before merge).**
  - The first fix refused three calls by name, and `/api/namespaces` still
    gave anyone every owner's email; the API is now an allow list.
  - Deleting the Application by hand would have deleted every person's
    namespace (patch 5).
  - Any pod could ask the PodDefaults webhook for another namespace's
    PodDefaults (patch 4).
  - KFAM's owner check, the one thing between a token and someone else's
    namespace, was checked by hand only; `verify --smoke` asserts it now.
  - What taking someone off the list revokes was overstated (above).
  - `install.sh` could finish without making Profiles while the controller
    restarted, and did not check that each namespace went to its owner.
  - A namespace relaxed below `baseline` was neither put back nor reported.
  - There was no T5 case: `tests/negative.sh` has two now (`dashboard-owner`
    and `dashboard-pss`).
  - Smaller points: `verify` cleans up after a broken refusal, labels its
    smoke ServiceAccount, and fails rather than passes on an empty list.
- **Other components' checks assumed nothing routes `/`.** Once the
  dashboard does, every path is routed, so "RBAC: access denied" (the
  gateway's answer on an unrouted path without credentials) no longer comes
  back. kubeflow-roles' Ingress check now compares a token's answer before
  and after the Ingress. oauth2-proxy's identity check now waits for its own
  backend, not merely for something other than a 503.
