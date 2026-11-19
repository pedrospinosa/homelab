# components/spark-operator-multi-user

The Kubeflow Spark Operator for the platform profiles, in `kubeflow`
(`components/istio`'s namespace): a Profile's people run SparkApplications in
their own namespace, behind a guard that keeps a SparkApplication from
steering the operator's own `spark-submit`. Spec: P4-7. The standalone
profiles' operator is `components/spark-operator`.

| | Version | Why that version |
|---|---|---|
| Spark Operator | `KUBEFLOW_DIST_SPARK_OPERATOR_VERSION`, 2.5.0 when written | Not chosen here: what the Kubeflow distribution at `KUBEFLOW_DIST_VERSION` installs (D15, P4-2). `render.sh` refuses if a distribution bump moves it. |

This is behind `components/spark-operator` (`SPARK_OPERATOR_VERSION`, the
standalone profiles'); the Spark image a job runs (`SPARK_IMAGE`) is pinned
there and in `images/spark`, not here.

The operator watches every namespace (`--namespaces=""`) from one Deployment
in `kubeflow`. It is not one operator per namespace: a SparkApplication in
any Profile namespace is picked up by the single controller.

## Who may do what

Nothing of this component names a person. The distribution's
`kubeflow-spark-edit` and `kubeflow-spark-view` aggregate into
`kubeflow-edit` and `kubeflow-view` (`components/kubeflow-roles`), which a
Profile binds its owner, its contributors and its `default-editor` service
account to, in that Profile's namespace only.

| Who | In their namespace | Anywhere else |
|---|---|---|
| Owner, edit contributor, `default-editor` (what a pipeline step runs as) | create, patch, watch and delete SparkApplications and ScheduledSparkApplications; read their status; the pods, services and configmaps their driver needs | nothing |
| View contributor | read SparkApplications and their status | nothing |
| Anyone | not: writing a status (the operator's, a faked `COMPLETED`); not: SparkConnects (a long-lived server the guard does not check: 26.10 grants them through `kubeflow-spark-edit`/`-view`, and `render.sh` takes that out again) | not: a SparkApplication in another namespace |

The `default-editor` is the service account a SparkApplication's driver runs
as (`spec.driver.serviceAccount: default-editor`), and the account a
pipeline step submits one as. The driver, running as `default-editor`,
creates the executor pods, their service and config map in its own namespace
— nothing of this is cluster-wide.

## The guard

The operator runs `spark-submit` **inside its own pod**, as its own service
account, which can make pods, services and config maps in **every**
namespace. It hands `spark-submit` the person's settings, and some of them
decide what that cluster-wide identity does. Read from the operator's source
(v2.5.0) and Spark's (4.0.x), a SparkApplication a person writes could
otherwise:

- **start its driver in another namespace, as any service account there** —
  `spark.kubernetes.namespace` in `sparkConf` (it is appended *after* the
  operator's own, so the person's wins), or a driver/executor pod template
  that names a namespace;
- **have a file of the operator's, its token included, copied into a Secret
  in the person's namespace** —
  `spark.kubernetes.authenticate.driver.oauthTokenFile` / `…clientKeyFile` /
  `…caCertFile`, `spark.kerberos.keytab`,
  `spark.kubernetes.kerberos.krb5.path`;
- **run `spark-submit` in client mode, the driver inside the operator** —
  `mode: client`;
- **put jars from any Maven repository on `spark-submit`'s own classpath** —
  `deps.packages` with `deps.repositories`;
- **make `spark-submit` open a path itself** — a dependency without a scheme,
  or with one other than `local`, `http`, `https`.

Upstream's own validating webhook refuses none of this. So `render.sh`
generates, in `manifests/02-guard.yaml`, two `ValidatingAdmissionPolicy`
objects (one for `SparkApplication`, one for `ScheduledSparkApplication`'s
template) that **allow a known-safe set and refuse the rest**, for everyone,
before any SparkApplication is accepted:

- `mode` must be `cluster`. The operator's webhook writes it into a
  SparkApplication that leaves it out, but not into a ScheduledSparkApplication's
  template, so a schedule must spell it out;
- `mainClass`, when given, must be one Java class name outside Spark's own
  launcher-facing packages (`org.apache.spark.repl`, `.deploy`, `.launcher`,
  `.sql.hive.thriftserver`, `.sql.connect`, `.sql.application`). For Spark's
  shells and servers, the launcher reads the person's `arguments` as
  spark-submit options, inside the operator (found by the independent
  review). Spark's examples (`org.apache.spark.examples.*`) stay allowed;
- `mainApplicationFile` must be a URL the driver fetches (`local://` for a
  path in the image, or `s3a://`, `https://`…), not a path read from the
  operator's disk;
- `deps.{jars,files,pyFiles,archives}` entries must each be one `local://`,
  `http://` or `https://` URL; `deps.{packages,excludePackages,repositories}`
  and `proxyUser` are refused;
- `sparkConf` keys must be on an allow-list of the settings only a person's
  own pods read (whole families like `spark.sql.*`, `spark.hadoop.*`,
  `spark.executor.*`, and the few `spark.kubernetes.*` that size the
  person's own driver and executors). The list is in `render.sh`; the
  refusal names the keys that are not on it. Of the `spark.driver.*` family,
  the keys Spark's launcher reads for spark-submit's own JVM are refused even
  in cluster mode: `extraClassPath`, `defaultExtraClassPath`,
  `extraLibraryPath`, `extraJavaOptions`, `defaultJavaOptions` (use the
  `driver.javaOptions` field);
- a driver/executor pod template must not name a namespace;
- the driver and the executors must carry `sidecar.istio.io/inject: "false"`
  (see below).

An allow-list, not a deny-list, because Spark keeps old aliases for its
settings (`spark.yarn.keytab` for `spark.kerberos.keytab`), and a new one
should fail closed. What the policies allow and refuse is a table,
`guard-cases.yaml`; `verify.sh` sends every case to the API server as a
server-side dry run (nothing is created) and checks the answer, so the guard
is tested on the real cluster, not only reasoned about.

The policies run on `sync-wave: "-1"`, before the CRDs and the operator, and
fail closed (`failurePolicy: Fail`): if the policy is missing or its
expressions do not compile, a SparkApplication is refused, not waved through.
A policy only re-checks a SparkApplication whose `spec` changes, so the
operator's own updates (a finalizer, a status) are not re-validated.

`render.sh` also fails if upstream changes what the guard was written
against: any field of the spec, of `driver` or of `executor`; the
controller's and the webhook's arguments (a new flag, such as an ingress URL
format or a batch scheduler, would turn an unchecked field into objects the
operator makes); and the roles (no wildcard, no other API group, no resource
beyond SparkApplications, ScheduledSparkApplications and their status, and
only reads of a status).

What the guard leaves to another component: a pod template or `volumes` can
still ask for a host path, a privileged container or the host network.
Those are refused by Pod Security `baseline`, which `components/dashboard`
enforces on every Profile namespace; a person with `kubeflow-edit` can make
such a pod directly anyway, so the operator adds nothing there.

## SparkApplication pods are outside the mesh

A Profile namespace injects Istio's sidecar into every pod. Spark's driver
and executors talk to each other on ports no Service declares, which the
namespace's Istio policy refuses between sidecars (the same reason Trainer's
ranks are put outside the mesh — `components/trainer-multi-user`). So the
guard requires `sidecar.istio.io/inject: "false"` on the driver and the
executors, and `components/dashboard`'s NetworkPolicy `outside-the-mesh`
walls those pods to their own namespace. Upstream's own example
(`applications/spark/sparkapplication_example.yaml`) labels them the same way
(its executor label has a typo, `sidecar.istio.io.inject`, which the guard's
exact-match requirement rejects).

## Files

| Path | What |
|---|---|
| `render.sh` | Regenerates `manifests/` from the distribution's `applications/spark/spark-operator/overlays/kubeflow`, and generates the guard. Asserts what it expects upstream to ship. |
| `manifests/01-crds.yaml` | The operator's three CRDs (`Delete=false`). |
| `manifests/02-guard.yaml` | Ours: the two admission policies and their bindings. |
| `manifests/03-cluster.yaml` | The ClusterRoles, their bindings, the webhook configurations. |
| `manifests/04-operator.yaml` | In `kubeflow`: the controller and the webhook. |
| `install.sh` | GitOps: the Application, then waits for Argo CD; else the files in order (guard first). Then checks the webhook's certificate and the guard are in place. |
| `uninstall.sh` | Turns off the Application's automated sync (GitOps), deletes the SparkApplications and waits for their driver and executor pods to be gone, stops the operator, then removes it, its CRDs, and the guard last. Lists what will be deleted and asks, unless told otherwise. |
| `verify.sh` | Read-only, and `--smoke`. See its header. |
| `guard-cases.yaml` | What the guard allows and refuses, one row per case. |
| `guard_cases.py` | Renders the cases as manifests for `verify.sh`'s dry runs. |
| `smoke/spark-pi.yaml.tmpl` | The smoke SparkApplication (the operator's own `spark-pi`), run in a Profile namespace as its `default-editor`. |

## The upgrade to 26.10.0 (P4-10)

Spark Operator 2.5.2. Three things changed, each read:
- the person-facing roles grant SparkConnects (above): taken out again;
- the controller and the webhook take `--kube-api-qps`/`--kube-api-burst`
  and a submit-latency metric: no object they make, so pinned as they are;
- the operator's own rights shrank (no PVCs, nodes or `deletecollection`),
  and the webhooks declare `sideEffects: None` (was `NoneOnDryRun`: the
  guard's server-side dry runs reached them either way).

## Tests that do not apply

- T5 (a break `verify` reports and `up` repairs): everything this component
  makes is an object Argo CD applies and self-heals, faster than a check can
  see it gone. A deleted guard binding came back in about 5 s on
  `platform-test` (T8, in the clean-clone run). install.sh makes nothing
  outside the manifests, so there is nothing for `up` alone to repair.

- The guard's live-cluster proof of the escape itself (submitting a
  SparkApplication that steers the operator with the guard removed) is not in
  `verify.sh`: it would need the guard's bindings deleted on a running
  cluster. The guard's behaviour is covered instead by every case of
  `guard-cases.yaml` run as a dry run against the real API server, with and
  without each refusal.
