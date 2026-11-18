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
ingress gateway's mesh identity (enforced by its sidecar, which `verify.sh`
checks is there), and its NetworkPolicy admits only the gateway's pods to
its port. `verify.sh --smoke` calls it directly from a pod in a Profile
namespace with a forged identity, in the mesh and out of it: refused.

### A pipeline step and the gateway

The Kubeflow distribution walls the gateway's listeners from the pod
network (`istio-system`'s NetworkPolicy `allow-gateway-listeners-from-outside`
admits every address but the pods'), so a step could not reach MLflow the
way a person does. MLflow cannot check a step's token itself instead: the
integration runs one mode per server, and trusting the gateway's identity
header is the mode a person in the browser needs. So this component adds
`allow-profile-pods-to-gateway` in `istio-system` (`manifests/04-gateway.yaml`):
pods of Profile namespaces, and only those, may reach the gateway's HTTP
listener. Every route behind it still needs a valid login or token, and those
pods already reach Pipelines' API directly. A deviation from the
distribution, in spec section 12.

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
   `mlflow.kubeflow.org`, in that namespace. Runs, experiments and artifact
   paths are scoped to the request's workspace by MLflow itself: an artifact
   path is always under `workspaces/<that namespace>/`, and one naming
   another workspace is refused.
4. The route drops `kubeflow-groups` on its way to MLflow. No group is bound
   to anything in MLflow, and a group name that a future login connector
   let through (`system:...`) would be believed by Kubernetes.

| Who | In their namespace | Anywhere else |
|---|---|---|
| Owner, edit contributor, `default-editor` (what a pipeline step runs as) | read, create, update and delete experiments, registered models, datasets; their runs and artifacts | nothing |
| View contributor | read them | nothing |
| Anyone | not: MLflow's AI gateway (its secrets are provider API keys), assistants, skills, MCP servers | |

Those come from `kubeflow-mlflow-edit` and `kubeflow-mlflow-view` (ours, in
`manifests/01-roles.yaml`), aggregated into `kubeflow-edit` and
`kubeflow-view` (`components/kubeflow-roles`), which a Profile binds in its
own namespace.

## Model versions

A model version's source must be MLflow's own (`models:`, `runs:` or
`mlflow-artifacts:`; `MLFLOW_CREATE_MODEL_VERSION_SOURCE_VALIDATION_REGEX`).
MLflow would otherwise accept a raw `s3://` source and read it with its own
store key, which reaches every namespace's artifacts: a person could
register a version pointing at another's run and download it (found by the
independent review, confirmed in MLflow 3.17's source). `verify.sh --smoke`
tries that and its variants.

## Artifacts

MLflow proxies every artifact to `s3://mlpipeline/mlflow-multi-user/` with
credentials of its own: the Secret `mlflow-multi-user-s3` (random, made by
`install.sh`, kept), and a SeaweedFS user `mlflow_multi_user` holding that
key alone, given that prefix alone. Its name has an underscore so that no
namespace can have it: the Pipelines profile controller gives each
namespace a store user of the namespace's name. The bucket's own policy,
which Pipelines sets for every key, also lets it list `artifacts/` and
`shared/`. Not `artifacts/` or `shared/`, which
every namespace's own store user may read: a person's own key would reach
every namespace's MLflow artifacts around MLflow. `verify.sh --smoke` reads
and lists the prefix with a person's key, and is refused.

The integration can give a namespace its own artifact root (the
MLflowConfig CRD and a Secret `mlflow-artifact-connection` in that
namespace). That is not installed here, and the server's ClusterRole is
trimmed to match: it reads no Secrets in other namespaces.

## What is accepted

- **Revocation takes up to five minutes.** MLflow caches each access
  decision for 300 s, so a removed contributor keeps access that long.
- **A namespace made again under a deleted one's name gets its MLflow
  data.** Its experiments and artifacts are keyed by the namespace's name.
  Deleting a Profile does not purge them.
- **Who has a Profile can be learned.** A workspace that is not a Profile
  namespace answers 404 before authorization, an existing one 403.
- **`uninstall.sh` deletes the artifacts with the database.** A new database
  numbers experiments from 1 again, so old artifacts would surface in the
  next install's experiments.
- Large artifacts are staged whole in the server's `/tmp`, 4 GiB. An
  artifact larger than that evicts the server; `verify.sh --smoke` sends
  200 MiB.
- The image's transitive dependencies (Flask, SQLAlchemy, the Kubernetes
  client) are resolved by pip at build time, as in `images/mlflow`.

## Files

| Path | What |
|---|---|
| `render.sh` | Regenerates `manifests/` from the integration's chart, checked against `MLFLOW_K8S_CHART_SHA256`. Asserts what it expects the chart to make, reads the server's arguments and environment whole, trims its ClusterRole, and writes our roles. |
| `manifests/01-roles.yaml` | Ours: `kubeflow-mlflow-edit` / `-view`. |
| `manifests/02-cluster.yaml` | The server's ClusterRole (namespaces, SubjectAccessReviews, the absent MLflowConfig CRD) and its binding. The chart's impersonation role is dropped: it serves name-scoped grants, and the roles here are workspace-wide. |
| `manifests/04-gateway.yaml` | Ours, in `istio-system`: pods of Profile namespaces may reach the gateway's listener. |
| `manifests/03-mlflow.yaml` | In `kubeflow`: the server (SQLite on its PVC, one replica), its Service and NetworkPolicy, its Istio route (`/mlflow/` on `kubeflow-gateway`), DestinationRule and AuthorizationPolicy. |
| `install.sh` | The Secret and the store user, then the Application (GitOps) or the files, then waits for the server. |
| `uninstall.sh` | Removes it, its database volume and its artifacts, the Secret and the store user. |
| `verify.sh` | Read-only, and `--smoke`. See its header. |
| `smoke/mlflow_smoke.py` | The smoke test's MLflow calls, through the gateway, with Python's standard library. |

## Tests that do not apply

- T8 (Argo CD heals a change by hand) is covered by every other GitOps
  component; the case here is T5 `mlflow-store-user`, which Argo CD cannot
  heal (the store user is not a Kubernetes object) and `up` does.
