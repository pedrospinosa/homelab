# components/kserve

KServe and its Models web application, as the Kubeflow Community
Distribution ships them at `KUBEFLOW_DIST_VERSION` (26.10.0 when written:
KServe 0.21.0, Models web application 1.1.0), from
`applications/kserve/kserve` and `kserve-ui`, in namespace `kserve`, on the
platform profiles (spec P5-1, P5-3, P5-4). It serves on Knative Serving
(components/knative-serving), so a model scales to zero when idle.

A Profile's people make InferenceServices in their own namespace. A model
answers at `<name>-<namespace>.SERVING_DOMAIN` on the gateway, where
oauth2-proxy authenticates every request, and the namespace's Istio policy
then admits its owner and contributors only. The web application is at
`PLATFORM_URL/kserve-endpoints/`.

## Models come from MLflow (D18, P5-3)

Models are written through MLflow (components/mlflow-multi-user), which
keeps them at `s3://mlpipeline/mlflow-multi-user/workspaces/<namespace>/`,
and KServe reads them straight from the store. For that, `install.sh` gives
each listed person's namespace a **model reader**:

- a store user `models_<namespace>` (an underscore: no namespace, and so no
  Pipelines store user, can have that name) allowed `Read` and `List` on
  that namespace's MLflow artifacts, and nothing else;
- its key, random, in the Secret `kserve-models-s3` in the namespace, with
  the annotations KServe's storage initializer reads (the store's in-cluster
  endpoint, plain HTTP);
- the ServiceAccount `kserve-models` carrying that Secret: an
  InferenceService run as it reads its model.

MLflow stays the only writer. A reader whose namespace is gone is deleted
by the next `up`, and each reader keeps one key, its Secret's.

## Who may do what

The distribution's `kubeflow-kserve-edit` and `-view` aggregate into
`kubeflow-edit`/`-view`: InferenceServices, InferenceGraphs, namespaced
ServingRuntimes, TrainedModels and the Knative services under them, in
one's own namespace. `render.sh` pins those grants exactly. A namespaced
ServingRuntime names any image, which `kubeflow-edit` could run as a pod
anyway; Pod Security `baseline` holds for it.

## Our patches (render.sh)

1. **Hosts under `SERVING_DOMAIN`** (`profiles/common.env`), with upstream's
   template `<name>-<namespace>`: one label under the domain, which P4-5's
   wildcard certificate covers.
2. **No two namespaces produce the same host.** With that template, a name
   in one namespace could spell another namespace's host
   (`a-kubeflow-bob…` against `a` in `kubeflow-bob…`) and take its route.
   Every Profile namespace begins with `kubeflow-`, so a
   ValidatingAdmissionPolicy (`kserve-name-guard`) refuses an
   InferenceService or InferenceGraph whose name contains `kubeflow`: a
   host's first `-kubeflow-` then always marks where the namespace begins.
3. **No LLMInferenceServices for people.** Serving here is CPU only (P5-5),
   and that controller makes Gateway API routes, which this platform does
   not use. The grant is taken out of `kubeflow-kserve-edit`/`-view`; the
   controller stays as upstream ships it, with nothing to serve.
4. **Nothing in git that a controller rewrites** (C12): the aggregated
   roles' empty rules. The webhook-certificate Secret stays, empty;
   cert-manager fills the webhooks' `caBundle` (`inject-ca-from`).
5. **Argo CD keeps the namespace and the CRDs** (`Delete=false`); the stock
   ClusterServingRuntimes come after the CRDs (a sync wave).

## Install, verify, uninstall

`up` installs it after `knative-serving` (`components/ORDER`). `verify.sh`
checks the controller and web application, the hosts, the name guard (a
server-side dry run), each listed person's `default-editor` both ways, and
each model reader exactly (its key, its actions, its ServiceAccount).
`--smoke` runs `smoke.sh` (P5-4). `uninstall.sh` deletes every
InferenceService first, then the component, then every reader with its
Secret and ServiceAccount.
