# components/spark-operator

The Kubeflow Spark Operator, version `SPARK_OPERATOR_VERSION` in
`versions.env` (2.5.2 when written), in namespace `spark-operator`, watching
`kubeflow` for SparkApplications. It is what the ML platform demo's feature
step runs on (demo step 2). Spec: P3-1.

## Why this version

2.5.2 is the Spark Operator in Kubeflow's 26.10 distribution, which P4 will
build on. 2.6.0 had been out four days when this was pinned. Its controller
image is built on `apache/spark:4.0.4`, so `spark-submit` inside it is Spark
4.0.4. Jobs use that same image (`SPARK_IMAGE`, pinned by the digest the
operator's own Dockerfile uses), so the driver and the submitter agree.

## Files

| Path | What |
|---|---|
| `render.sh` | Fetches the chart from the release, checks `SPARK_OPERATOR_CHART_SHA256`, and renders it with `helm template` (D2: helm never touches a cluster). Byte-identical when re-run. |
| `extra/pipeline-runner-rbac.yaml.tmpl` | Our one addition: what a step may do with SparkApplications, with either host. |
| `manifests/01-namespace.yaml` … `04-submitter.yaml` | The exact YAML applied: the namespace, the CRDs, the operator, and the submitter Role. |
| `install.sh` | Applies them in that order, waiting for the CRDs and both Deployments. |
| `verify.sh` | The three CRDs, controller, webhook, the `spark-driver` account; pipeline-runner's 7 grants and 5 refusals. `--smoke` runs spark-pi's whole lifecycle as pipeline-runner: create, wait for COMPLETED, read the driver's log, delete. |
| `uninstall.sh` | Removes it all; deleting the CRDs deletes every SparkApplication, so it asks first. |
| `smoke/spark-pi.yaml.tmpl` | The operator's own spark-pi example, with our account and image. |

## What it changes beyond its namespace

- **ServiceAccount `spark-driver` in `kubeflow`**, with the chart's Role for
  drivers. A SparkApplication names it as `driver.serviceAccount`.
- **Role and RoleBinding `spark-application-submitter` in `kubeflow`**: `pipeline-runner`
  (a Kubeflow Pipelines step) and `workflow-runner` (an Argo Workflows step)
  may create, get, list, watch, patch (so `kubectl apply` works) and delete
  SparkApplications, read their status, and read pods and their logs. It may
  not replace them (`update`), write their status (which would let a step fake
  COMPLETED), use ScheduledSparkApplications or SparkConnects, or read the
  operator's Secrets.

- **Two webhooks with `failurePolicy: Fail`.** They match only CREATE and
  UPDATE of SparkApplications (and their scheduled and Connect kinds) in
  `kubeflow`, and pods there that carry
  `sparkoperator.k8s.io/launched-by-spark-operator`. With the webhook scaled
  to 0, a plain pod in `kubeflow` is still admitted and only a labelled one is
  refused, so KFP's own pods do not depend on it. SparkApplications carry no
  finalizer, so deleting one, or uninstalling, does not hang while it is down.

### What a KFP step can already do, from KFP and not from here

KFP's own `pipeline-runner` Role grants `pods`, `pods/exec` and `services`
with every verb in `kubeflow`. So a step can create a pod in `kubeflow` that
runs as any ServiceAccount there, `spark-driver` included, and act with that
account's rights; it can also name any of them as a SparkApplication's
`driver.serviceAccount`. This component adds neither right, and narrowing
KFP's Role would be a change to KFP, not to this component. It is a
single-tenant lab's trade-off: P4's multi-user Kubeflow gives each user's
steps their own namespace and account instead.

## What has gone wrong before

- **The chart's checksum.** The digest in the chart repository's `index.yaml`
  (`1bb6f438…`) does not match the `spark-operator-2.5.2.tgz` it points at;
  GitHub's own checksum of that release asset (`762be5b8…`) does. C2's
  refusal is what surfaced it. The asset's checksum is the one pinned.
- **Objects in the wrong namespace.** `helm template` leaves
  `metadata.namespace` off some of the chart's objects (here three of 22: the
  webhook Service and both Deployments), because `helm install` fills it in.
  Applied by kubectl, the controller and webhook landed in `default`.
  `render.sh` now sets it on every namespaced object, and `tests/lint.sh`
  fails on any rendered object that lacks one.
