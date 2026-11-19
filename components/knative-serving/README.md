# components/knative-serving

Knative Serving with net-istio, as the Kubeflow Community Distribution ships
it at `KUBEFLOW_DIST_VERSION` (26.10.0 when written: Knative 1.24), from
`common/knative/knative-serving/overlays/gateways`, in namespace
`knative-serving`, on the platform profiles (spec P5-1). KServe
(`components/kserve`) serves models on it: an InferenceService is a Knative
service, which scales to zero when idle and back on the next request.

It routes on two gateways:
- the Kubeflow gateway (`kubeflow/kubeflow-gateway`, components/istio),
  where oauth2-proxy authenticates every request (a login or a token);
- the cluster-local gateway (components/istio, `cluster-local-gateway`):
  KServe's route from the Kubeflow gateway to a model passes through it.
  It wants a token for every call, a service account's or a Dex login's (the
  same issuers and audiences as the Kubeflow gateway), and writes its subject
  (an email for a login) as `kubeflow-userid`. Only Knative's and
  istio-system's own pods reach it directly (below).

## Who may do what

The distribution's `knative-serving-namespaced-edit` and `-view` aggregate
into `kubeflow-edit`/`-view` (components/kubeflow-roles), so a Profile's
owner, contributors and `default-editor` manage Knative services in their
own namespace, and nowhere else. `render.sh` pins those grants exactly.

A service's host is `<name>.<namespace>.SERVING_DOMAIN`: the namespace is
part of it, so one namespace cannot answer for another's service. A
DomainMapping (which those people may create) maps a host of one's choice
to a service, but Knative routes it only once a ClusterDomainClaim gives
the namespace that host, and nobody but the cluster's administrator makes
those: `autocreate-cluster-domain-claims` stays `false`, set explicitly and
checked against Knative's documented default.

## Our patches (render.sh)

1. **Hosts under `SERVING_DOMAIN`** (`profiles/common.env`, `models.homelab`
   until P4-5 names the domain), with the default domain template.
2. **No domain claimed by itself** (above).
3. **No HorizontalPodAutoscalers** (activator, webhook): kind has no metrics
   server, and an HPA without metrics fails Argo CD's first sync, as for
   components/istio.
4. **Nothing in git that a controller rewrites** (C12): the aggregated
   roles' empty rules, and the `rules` of the two resource webhooks
   (`webhook.serving.knative.dev`, `validation.webhook.serving.knative.dev`),
   which Knative's webhook reconciles into one rule per kind and version.
   Shipped, they were OutOfSync in Argo CD right after the first sync (seen
   on `platform-test`); `verify.sh` checks the webhook filled them in. The
   two webhook-certificate Secrets stay, empty, for the webhooks to fill.
5. **Argo CD keeps the namespace and the CRDs** (`Delete=false`) when the
   Application is deleted by hand: deleting a CRD deletes every person's
   services of that kind. `uninstall.sh` deletes them.

### Reaching a service in a Profile namespace (found on `platform-test`)

A request to a person's service crosses two hops after the Kubeflow
gateway: the cluster-local gateway, then Knative's activator (while the
service is scaled down, or below its burst capacity). Upstream left it
refused, even for the namespace's owner; its own KServe test opens the
predictor to everyone instead (`rules: [{}]`), which would let any person
call anyone's model. Three patches make it work under the namespace's own
policy:

6. **The activator sees every namespace** (a `Sidecar`,
   `activator-exception`, for that workload alone). The distribution's
   mesh-wide `Sidecar` lets a workload see its own namespace and Kubeflow's
   only, so the activator did not know a Profile namespace's services and
   its calls left without Istio's mTLS: they arrived with no identity
   (`rbac_access_denied_matched_policy[none]`). The distribution does the
   same for the Pipelines UI and the notebook controller.
7. **`mesh-compatibility-mode: enabled`**: the activator reaches a service
   through its Service (mTLS), not a pod's IP (passed through in plain
   text). Tried without it: refused again.
8. **The two hops trusted as the gateway is** (a MutatingAdmissionPolicy,
   `knative-gateway-principals`). A Profile namespace's Istio policies (the
   Profile controller's `ns-owner-access-istio`, and KFAM's one per
   contributor) admit a person's `kubeflow-userid` only from the Kubeflow
   gateway's identity. The policy adds the cluster-local gateway's and the
   activator's identities, under the same conditions, to each rule that
   admits the gateway, so owners and contributors keep exactly their
   access. They are as trustworthy: the cluster-local gateway takes
   `kubeflow-userid` from the token it verifies, and the activator is
   reachable from the two gateways alone (`allow-istio-gateways-to-activator`)
   and forwards their headers. The controllers rewrite their policies on
   each reconcile; the mutation gives the same result each time, so it does
   not loop (checked: the policy's `resourceVersion` stays put).

## Install, verify, uninstall

`up` installs it after `mlflow-multi-user` (`components/ORDER`); Argo CD
applies `manifests/`. `verify.sh` checks the six controllers, the hosts,
domain claims, that the webhook filled its rules, no HPAs, and each listed
person's `default-editor` both ways. The serving path end to end is
components/kserve's smoke. `uninstall.sh` refuses while KServe is
installed, and takes every Knative service with it.

## Accepted

- A login (a Dex token, a Profile owned by an email) is taken by the
  cluster-local gateway since its RequestAuthentication carries Dex's
  issuers. The smoke cannot log in (Dex here has only the GitHub connector),
  so that path rests on the rendered, asserted issuers; service-account
  tokens, the namespace's `default-editor` included, are smoke-tested.
- Both gateways forward the caller's token to the model's container
  (`forwardOriginalToken`, upstream's): a contributor calling the owner's
  model hands that container a token good for the contributor's own
  namespace.
- Each model also answers on Knative's own host,
  `<name>-predictor.<namespace>.SERVING_DOMAIN`, on the Kubeflow gateway,
  under the same namespace policy.
- Uninstalling Knative leaves the two hops in the namespaces' policies
  (harmless with nothing behind them; the next Profile reconcile removes them
  from the Profile controller's).
- A Profile's pods cannot reach the cluster-local gateway (istio-system's
  policies admit Knative and istio-system only), so a pipeline step calls a
  model through the Kubeflow gateway, not by its in-cluster name.
- Knative asks for about 1.45 CPU on its own (spec P5's risk).
- Its images are pulled from `gcr.io/knative-releases` by digest.
