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
- the cluster-local gateway (components/istio,
  `cluster-local-gateway`), which a pod reaches by a service's in-cluster
  name, and which wants a service account's token for every call, its
  subject becoming `kubeflow-userid` as on the Kubeflow gateway.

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

## Install, verify, uninstall

`up` installs it after `mlflow-multi-user` (`components/ORDER`); Argo CD
applies `manifests/`. `verify.sh` checks the six controllers, the hosts,
domain claims, that the webhook filled its rules, no HPAs, and each listed
person's `default-editor` both ways. The serving path end to end is
components/kserve's smoke. `uninstall.sh` refuses while KServe is
installed, and takes every Knative service with it.

## Accepted

- Knative asks for about 1.45 CPU on its own (spec P5's risk); idle cost is
  in the README's table.
- Its images are pulled from `gcr.io/knative-releases` by digest.
