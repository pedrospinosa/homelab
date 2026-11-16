# components/kubeflow-roles

The ClusterRoles a Kubeflow Profile binds people to in their namespace, as the
Kubeflow Community Distribution ships them at `KUBEFLOW_DIST_VERSION` (26.03.1
when written), from `common/kubeflow-roles/base`, on the platform profiles
(spec P4-2). It goes after `dex` in `components/ORDER` and before the
dashboard and Profiles, which bind these roles.

| Role | Bound by a Profile to | What it is |
|---|---|---|
| `kubeflow-admin` | the namespace's owner | `kubeflow-edit`, plus managing Roles and RoleBindings in the namespace (adding contributors) |
| `kubeflow-edit` | contributors who edit, and the namespace's `default-editor` service account (what pipeline steps run as) | create and change pods, jobs, Deployments, Services, ConfigMaps, Secrets, NetworkPolicies and so on in the namespace |
| `kubeflow-view` | contributors who read, and `default-viewer` | read them, but not Secrets |

## How they fill in

The three roles above are **aggregated**: they have no rules of their own.
Kubernetes' aggregation controller fills them from every ClusterRole that
carries a label naming them:

- `kubeflow-kubernetes-admin`, `-edit` and `-view` (in this component) give
  Kubernetes' own resources;
- `kubeflow-istio-admin`, `-edit` and `-view` (components/istio) give read
  access to Istio's resources;
- each later Kubeflow application adds its own (Pipelines, for instance, adds
  pipeline runs), so the roles grow as components arrive.

A binding is always a RoleBinding in one namespace. Nothing here grants
anything cluster-wide.

## Nobody in a Profile writes Istio routes or policies

Not even `kubeflow-admin`: Istio's resources aggregate in read-only (26.03.1's
`kubeflow-istio-edit` grants get, list and watch, though upstream's README
example shows write verbs). This matters to the gateway. `/dex/` and
`/oauth2/` skip authentication only while nothing else answers there
(components/oauth2-proxy), and a VirtualService of a user's own on
`kubeflow-gateway` could answer them. `verify` asserts the refusal, against
the roles as aggregated and against a bound service account.

## Our patch (render.sh)

Nothing in git that a controller rewrites (C12): the three aggregated roles
carry no `rules`, which the aggregation controller fills in. It is the same
patch components/istio makes for its `kubeflow-istio-*` roles. It asserts the
six roles and which three are aggregated, so a change upstream fails the
render.

## Install, verify, uninstall

- `install.sh`: on a GitOps profile, the Application; elsewhere, one apply.
  No Secret.
- `verify.sh`: the six roles exist; the aggregated ones are filled in
  (Kubernetes' resources and Istio's); `kubeflow-view` only reads, and not
  Secrets; no role writes Istio routes, gateways or policies. `--smoke`
  binds an editor and a viewer service account in a throwaway namespace, as
  a Profile does, and asserts what each can and cannot do there and outside
  it (C7).
- `uninstall.sh` is refused while anything binds `kubeflow-admin`, `-edit` or
  `-view` (every Profile does: a binding to a missing role grants nothing,
  silently), or while a later component's Application exists.

## What has gone wrong before

- **The Istio rules are read-only.** The first `verify` expected
  `kubeflow-edit` to create VirtualServices, as upstream's README example
  shows. 26.03.1 grants only reads, which is the safer behaviour, so the
  check now asserts that instead.
