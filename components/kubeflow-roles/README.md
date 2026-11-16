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

A binding is always a RoleBinding in one namespace, and no rule here grants
anything cluster-wide. **That keeps someone inside their namespace only
with three things the cluster adds:**

- **Pod Security on every Profile's namespace, at least `baseline`.** An
  editor creates pods; without it, one privileged or hostPath pod is root on
  the node, and on kind that is the cluster. The Profiles component must
  label every Profile's namespace (upstream's `kubeflow-pss` overlay does
  `baseline`). `verify --smoke` labels its namespace the same way and
  asserts a privileged pod is refused.
- **No Service `externalIPs`** (CVE-2020-8554): the platform profiles' API
  server runs the `DenyServiceExternalIPs` admission plugin (docs/kind.md).
- **No Kubernetes Ingress on the gateway:** editors may create Ingresses,
  and Istio serves those of class `istio` on the gateway unless told not to;
  components/istio turns it off.

## Nobody in a Profile writes Istio routes or policies

Not even `kubeflow-admin`: Istio's resources aggregate in read-only (26.03.1's
`kubeflow-istio-edit` grants get, list and watch, though upstream's README
example shows write verbs). This matters to the gateway. `/dex/` and
`/oauth2/` skip authentication only while nothing else answers there
(components/oauth2-proxy), and a VirtualService of a user's own on
`kubeflow-gateway` could answer them. `verify` asserts the refusal, against
the roles as aggregated and against a bound service account.

## Our patches (render.sh)

1. **Nothing in git that a controller rewrites** (C12): the three aggregated
   roles carry no `rules`, which the aggregation controller fills in. It is
   the same patch components/istio makes for its `kubeflow-istio-*` roles.
2. **No writing Endpoints** (CVE-2021-25740). With `services/proxy`, which
   `kubeflow-edit` also grants, a selectorless Service whose hand-made
   Endpoints name another namespace's pod reaches that pod from the API
   server, past its NetworkPolicies. Kubernetes' own `edit` role dropped the
   write in 1.22. Reading Endpoints stays.

Both assert what upstream ships (the six roles, which three are aggregated,
the one rule that wrote Endpoints), so a change upstream fails the render.

## Install, verify, uninstall

- `install.sh`: on a GitOps profile, the Application; elsewhere, one apply.
  No Secret.
- `verify.sh`: the six roles exist; the aggregated ones are filled in
  (Kubernetes' resources and Istio's); `kubeflow-view` reads only, on
  Kubernetes' own groups, and never Secrets (later applications add verbs
  of their own to it); no role writes anything of Istio's. `--smoke` binds
  an editor and a viewer service account in a throwaway namespace labelled
  as a Profile's must be, and asserts what each can and cannot do there and
  outside it (C7), and that the cluster refuses the editor what the roles
  would allow: a privileged pod, a Service with `externalIPs`, an Ingress
  that routes the gateway, and writing Endpoints.
- `uninstall.sh` is refused while anything binds `kubeflow-admin`, `-edit` or
  `-view` (every Profile does: a binding to a missing role grants nothing,
  silently), or while a later component's Application exists.

## What has gone wrong before

- **The review's findings (before merge).** Three ways out of a namespace
  the roles allowed and nothing stopped: an Ingress the gateway would serve,
  hand-made Endpoints (CVE-2021-25740) and Service `externalIPs`
  (CVE-2020-8554); fixed in components/istio, here, and the platform kind
  config. And that the roles contain nobody without Pod Security on Profile
  namespaces, a requirement now on the Profiles component and asserted in
  `--smoke`. Also: the read-only check would have failed once Pipelines
  aggregates its own verbs, and two checks could pass on an API error.

- **The Istio rules are read-only.** The first `verify` expected
  `kubeflow-edit` to create VirtualServices, as upstream's README example
  shows. 26.03.1 grants only reads, which is the safer behaviour, so the
  check now asserts that instead.
