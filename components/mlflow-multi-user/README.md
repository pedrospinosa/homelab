# components/mlflow-multi-user

MLflow for the platform profiles, with Kubeflow's integration
(`mlflow-kubernetes-plugins`): **an MLflow workspace is a Profile's
namespace, and Kubernetes RBAC decides who reads and writes in it** (spec
P4-7). The standalone profiles' MLflow is `components/mlflow`.

| | Version | Why that version |
|---|---|---|
| MLflow | `MLFLOW_SKINNY_VERSION`, 3.17.2 when written | The same as everywhere else in the homelab (`images/mlflow`, `images/spark`), and inside the integration's range. |
| The integration and its chart | `MLFLOW_K8S_PLUGINS_VERSION`, 2.1.1 | The latest (2026-10-30). The Kubeflow distribution (`KUBEFLOW_DIST_VERSION`) has no MLflow, so there is no distribution's version to follow. |

The server runs `images/mlflow-kubeflow` in `kubeflow`, from the
integration's own chart (`render.sh` says what it checks and changes).

| Who | Address |
|---|---|
| A person, in the browser | `$PLATFORM_URL/mlflow/`, after logging in |
| A pipeline step | `http://istio-ingressgateway.istio-system/mlflow`, with its service account's token (`Authorization: Bearer`) and `MLFLOW_WORKSPACE` set to its namespace |

There is no other way in: the server's AuthorizationPolicy admits only the
ingress gateway's mesh identity.

## How a request is decided

1. The gateway authenticates it (a person through Dex, a service account by
   its token) and writes `kubeflow-userid` and `kubeflow-groups` itself,
   replacing any the client sent (`components/oauth2-proxy` proves this).
2. MLflow reads the workspace from `X-MLFLOW-WORKSPACE` (the client's
   `MLFLOW_WORKSPACE` or `mlflow.set_workspace`). Only Profile namespaces
   are workspaces (`app.kubernetes.io/part-of=kubeflow-profile`), and a
   request without one is refused.
3. MLflow asks Kubernetes (a SubjectAccessReview) whether that user may do
   the request's verb on `experiments`, `registeredmodels` or `datasets` of
   `mlflow.kubeflow.org`, in that namespace. Artifact reads and writes
   through MLflow are decided as reads and writes of their experiment.

| Who | In their namespace | Anywhere else |
|---|---|---|
| Owner, edit contributor, `default-editor` (what a pipeline step runs as) | read, create, update and delete experiments, registered models, datasets; their runs and artifacts | nothing |
| View contributor | read them | nothing |
| Anyone | not: MLflow's AI gateway (its secrets are provider API keys), assistants, skills, MCP servers | |

Those come from `kubeflow-mlflow-edit` and `kubeflow-mlflow-view` (ours, in
`manifests/01-roles.yaml`), aggregated into `kubeflow-edit` and
`kubeflow-view` (`components/kubeflow-roles`), which a Profile binds in its
own namespace.

## Artifacts

MLflow proxies every artifact to `s3://mlpipeline/mlflow-multi-user/` with
credentials of its own: the Secret `mlflow-multi-user-s3` (random, made by
`install.sh`, kept), and a SeaweedFS user `mlflow-multi-user` holding that
key alone, allowed that prefix alone. Not `artifacts/` or `shared/`, which
every namespace's own store user may read: a person's own key would reach
every namespace's MLflow artifacts around MLflow. `verify.sh --smoke` reads
and lists the prefix with a person's key, and is refused.

The integration can give a namespace its own artifact root (the
MLflowConfig CRD and a Secret `mlflow-artifact-connection` in that
namespace). That is not installed here, and the server's ClusterRole is
trimmed to match: it reads no Secrets in other namespaces.

## Files

| Path | What |
|---|---|
| `render.sh` | Regenerates `manifests/` from the integration's chart, checked against `MLFLOW_K8S_CHART_SHA256`. Asserts what it expects the chart to make, reads the server's arguments and environment whole, trims its ClusterRole, and writes our roles. |
| `manifests/01-roles.yaml` | Ours: `kubeflow-mlflow-edit` / `-view`. |
| `manifests/02-cluster.yaml` | The server's ClusterRoles (namespaces, SubjectAccessReviews, rules reviews by constrained impersonation) and their bindings. |
| `manifests/03-mlflow.yaml` | In `kubeflow`: the server (SQLite on its PVC, one replica), its Service and NetworkPolicy, its Istio route (`/mlflow/` on `kubeflow-gateway`), DestinationRule and AuthorizationPolicy. |
| `install.sh` | The Secret and the store user, then the Application (GitOps) or the files, then waits for the server. |
| `uninstall.sh` | Removes it, its database volume, the Secret and the store user. The artifacts stay. |
| `verify.sh` | Read-only, and `--smoke`. See its header. |
| `smoke/mlflow_smoke.py` | The smoke test's MLflow calls, through the gateway, with Python's standard library. |

## Tests that do not apply

- T8 (Argo CD heals a change by hand) is covered by every other GitOps
  component; the case here is T5 `mlflow-store-user`, which Argo CD cannot
  heal (the store user is not a Kubernetes object) and `up` does.
