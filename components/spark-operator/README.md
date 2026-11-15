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
| `extra/pipeline-runner-rbac.yaml` | Our one addition: what a KFP step may do with SparkApplications. |
| `manifests/01-namespace.yaml` … `04-submitter.yaml` | The exact YAML applied: the namespace, the CRDs, the operator, and the submitter Role. |
| `install.sh` | Applies them in that order, waiting for the CRDs and both Deployments. |
| `verify.sh` | CRDs, controller, webhook, the `spark-driver` account; pipeline-runner's 6 grants and 5 refusals. `--smoke` submits spark-pi as pipeline-runner and waits for COMPLETED. |
| `uninstall.sh` | Removes it all; deleting the CRDs deletes every SparkApplication, so it asks first. |
| `smoke/spark-pi.yaml.tmpl` | The operator's own spark-pi example, with our account and image. |

## What it changes beyond its namespace

- **ServiceAccount `spark-driver` in `kubeflow`**, with the chart's Role for
  drivers. A SparkApplication names it as `driver.serviceAccount`.
- **Role and RoleBinding `spark-application-submitter` in `kubeflow`**: `pipeline-runner`
  may create, get, list, watch and delete SparkApplications, read their
  status, and read pods and their logs. It may not update or patch them, use
  ScheduledSparkApplications, or do anything outside `kubeflow`. It has no
  write access to pods: the operator creates the driver, not the step.
- **Two webhooks with `failurePolicy: Fail`.** They match only
  SparkApplications (and their scheduled and Connect kinds) in `kubeflow`, and
  pods there that carry `sparkoperator.k8s.io/launched-by-spark-operator`.
  KFP's own pods are not affected by them, even if the webhook is down.

## What has gone wrong before

- **The chart's checksum.** The digest in the chart repository's `index.yaml`
  (`1bb6f438…`) does not match the `spark-operator-2.5.2.tgz` it points at;
  GitHub's own checksum of that release asset (`762be5b8…`) does. C2's
  refusal is what surfaced it. The asset's checksum is the one pinned.
- **Objects in the wrong namespace.** `helm template` leaves
  `metadata.namespace` off most of the chart's objects, because `helm install`
  fills it in. Applied by kubectl, the controller and webhook landed in
  `default`. `render.sh` now sets it on every namespaced object, and
  `tests/lint.sh` fails on any rendered object that lacks one.
