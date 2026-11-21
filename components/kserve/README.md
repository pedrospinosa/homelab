# components/kserve

KServe and its Models web application, as the Kubeflow Community
Distribution ships them at `KUBEFLOW_DIST_VERSION` (26.10.0 when written:
KServe 0.21.0, Models web application 1.1.0), from
`applications/kserve/kserve` and `kserve-ui`, in namespace `kserve`, on the
platform profiles (spec P5-1, P5-3, P5-4). It serves on Knative Serving
(components/knative-serving), so a model scales to zero when idle.

A Profile's people make InferenceServices in their own namespace. A model
answers at `<name>.<namespace>.SERVING_DOMAIN` on the gateway, where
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

1. **Hosts under `SERVING_DOMAIN`** (`profiles/common.env`), on the host
   alone: `<name>.<namespace>.SERVING_DOMAIN`, what KServe 0.21 routes
   (Knative's template; its own `<name>-<namespace>` template goes unused).
   The namespace follows a dot, so no name in one namespace spells another
   namespace's host. Upstream also routes a model by path on the bare
   domain (`pathTemplate`, and then reports that as its URL); turned off:
   a second way in, on a host P4-5's wildcard would not cover.
   **Open for P4-5:** a single wildcard (`*.SERVING_DOMAIN`) does not cover
   two labels; either a wildcard per namespace, or a flat template, with a
   guard against names that spell another namespace's host.
2. **No LLMInferenceServices for people.** Serving here is CPU only (P5-5),
   and that controller makes Gateway API routes, which this platform does
   not use. The grant is taken out of `kubeflow-kserve-edit`/`-view`; the
   controller stays as upstream ships it, with nothing to serve.
3. **Nothing in git that a controller rewrites** (C12): the aggregated
   roles' empty rules. The webhook-certificate Secret stays, empty;
   cert-manager fills the webhooks' `caBundle` (`inject-ca-from`).
4. **Argo CD keeps the namespace and the CRDs** (`Delete=false`); the stock
   ClusterServingRuntimes come after the CRDs (a sync wave).

5. **MLServer is Ready only once its model is loaded.** Upstream's
   `kserve-mlserver` runtime has no readiness probe, so Knative probes the
   open port, which MLServer opens before it loads the model. On
   `platform-test` (2026-11-20) the InferenceService was Ready, and a pod
   woken from zero took traffic, while every request got `400 Model ... is
   not ready yet`; earlier runs passed only because the model loaded before
   the first request. The runtime now gets a readiness probe on MLServer's
   `/v2/health/ready`, which answers 200 once its models are loaded.
   MLServer is the only stock CPU runtime that listens before it loads:
   KServe's own servers (sklearn, xgboost, lightgbm and the rest) load the
   model before they start serving, so the port is an honest signal for
   them, and the vLLM and multinode Hugging Face runtimes ship probes.

## Serving is CPU only (P5-5)

No GPU here: the stock runtimes that want one (vLLM, SGLang, Triton,
Hugging Face's GPU image) are installed as upstream ships them and never
scheduled, and LLMInferenceServices are not given to anyone. Measured on
`platform-test` (2026-11-19, three kind nodes, by `tests/idle-resources.sh`
and the smoke):

| | |
|---|---|
| Idle, nothing served | Knative Serving 43 millicores and 365 MiB, KServe 13 millicores and 363 MiB, the cluster-local gateway about 75 MiB |
| Requested | Knative 650 millicores and 420 MiB, KServe 300 millicores and 700 MiB, the cluster-local gateway 100 millicores and 128 MiB: about 1.05 CPU |
| Cold start, from zero to the first answer | **21 to 23 s** (two runs), for the smoke's model, with MLServer's image already on the node |
| MLServer's image (`kserve-mlserver`, the MLflow runtime) | **16.2 GB**: its first pull on a node takes many minutes on this box's network, and a model's first start waits for it |

### What a model needs to be served

- **Logged with cloudpickle and scikit-learn `KSERVE_MLSERVER_SKLEARN_VERSION`**
  (1.7.0): MLServer 1.7.1 carries MLflow 2.22.1, which cannot read MLflow
  3's default scikit-learn format (skops: "Unrecognized serialization
  format"). `mlflow.sklearn.log_model(m, ..., serialization_format="cloudpickle")`.
- **`minReplicas: 0`** to scale to zero: KServe keeps one replica otherwise.
- **`serviceAccountName: kserve-models`**, and `storageUri` the model's
  `s3://` location: MLflow reports `mlflow-artifacts:/X`, which is
  `s3://mlpipeline/mlflow-multi-user/X`.
- **A model without a signature** is asked with the request-level
  parameter `"content_type": "np"` (Open Inference Protocol v2).

## Install, verify, uninstall

`up` installs it after `knative-serving` (`components/ORDER`). `verify.sh`
checks the controller and web application, the hosts, each listed
person's `default-editor` both ways, and
each model reader exactly (its key, its actions, its ServiceAccount).
`--smoke` runs `smoke.sh` (P5-4). `uninstall.sh` deletes every
InferenceService first, then the component, then every reader with its
Secret and ServiceAccount.
