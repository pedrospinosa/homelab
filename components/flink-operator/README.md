# components/flink-operator

The Flink Kubernetes Operator, `FLINK_OPERATOR_VERSION` in `versions.env`
(1.16.1 when written), in namespace `flink-operator`, watching `kubeflow` for
`FlinkDeployment`s. A step creates one there to run a Flink job, in
application mode, on an image from the local registry; its jobs read the
events [`components/kafka`](../kafka/README.md) holds. The image the
platform's stream jobs run on is [`images/flink`](../../images/flink/README.md).

## Why this version

1.16.1 was the latest release when this was pinned (2026-09-17). It runs
Flink 1.13 to 2.4, so `FLINK_IMAGE`'s Flink (2.3) is in range. It is
rendered from the Helm chart Apache publishes beside the release, checked by
SHA-256 (Apache publishes a SHA-512; the pin is the SHA-256 of the file that
matched it). The chart names its image by a commit tag (`1c895a3`, the same
digest as `1.16.1`); `FLINK_OPERATOR_IMAGE` pins it by that digest.

## Its webhook, and cert-manager

The operator runs a validating and mutating webhook beside it, in the same
pod, which refuses a bad `FlinkDeployment` when it is created, so a step gets
an error from `kubectl create` instead of a resource that fails later. Its
certificate comes from cert-manager (a namespaced self-signed `Issuer` and a
`Certificate` with a PKCS#12 keystore), so this component needs
[`cert-manager`](../cert-manager/README.md), which KServe already brings
(`requires`). Without the webhook the operator would need no cert-manager,
and would accept anything; the webhook was kept.

The keystore's password is a Secret. Upstream ships it with a public
default (`password1234`); `render.sh` leaves that Secret out and
`install.sh` makes it with a random password (D5), before cert-manager can
write the keystore. A password made again (the Secret deleted) has
`install.sh` delete the keystore, so cert-manager writes it again, and
restart the pod, which reads the password when it starts. `drift.sh`
reports a missing Secret or one whose password `install.sh` did not make.

## Choices, and why

| Choice | Why |
|---|---|
| Watches `kubeflow` only | Where steps run, so where a `FlinkDeployment` is made. The chart then makes Roles, not ClusterRoles: the operator's in `kubeflow` and `flink-operator`, and the `flink` ServiceAccount and Role in `kubeflow` a Flink cluster runs as. Its webhooks match `kubeflow` only. |
| The image by digest | The chart's tag is a commit's, not a release's. |
| Both containers meet `restricted`, the namespace enforces it | The chart sets no security context beyond the user; `render.sh` adds `runAsNonRoot`, seccomp, no privilege escalation, no capabilities. |
| Requests and limits | The chart sets none. The operator: 100m and 512 MiB, 1 GiB limit; the webhook: 50m and 256 MiB, 512 MiB limit (both JVMs). |

## What a step may do

`manifests/04-submitter.yaml`: `pipeline-runner` (a Kubeflow Pipelines step)
and `workflow-runner` (an Argo Workflows step) may create, get, list, watch,
patch (so `kubectl apply` works) and delete `FlinkDeployment`s in `kubeflow`,
read their status, and read pods and their logs. They may not replace one
(`update`), write its status (which would let a step fake `RUNNING`), or use
`FlinkSessionJob`s, `FlinkStateSnapshot`s or `FlinkBlueGreenDeployment`s.
`verify.sh` asserts each grant and each refusal.

A `FlinkDeployment` names `serviceAccount: flink`, the account its
JobManager uses to start TaskManagers. KFP's own `pipeline-runner` Role
already grants Deployments and pods in `kubeflow`, so a step can also make
the plain objects beside a Flink job (a poller's Deployment); that is KFP's
grant, not this component's.

## Files

| Path | What |
|---|---|
| `render.sh` | Fetches the chart (refused unless it matches `FLINK_OPERATOR_CHART_SHA256`), checks what it expects of it, applies the changes above, renders it with `helm template`. Byte-identical when re-run. |
| `extra/flinkdeployment-submitter.yaml.tmpl` | Our one addition: what a step may do with `FlinkDeployment`s. |
| `manifests/01-namespace.yaml` … `04-submitter.yaml` | The exact YAML applied: the namespace, four CRDs, the operator, the submitter Role. |
| `lib.sh` | The keystore password's name and shape, and the Flink version a `FlinkDeployment` names, for the scripts below. |
| `install.sh` | The password Secret, the CRDs, the operator (applied until cert-manager's webhook admits its `Certificate`), its rollout, its own webhook admitting a `FlinkDeployment` (a server-side dry run), the Role. |
| `drift.sh` | The password Secret is there, of the shape `install.sh` makes. |
| `verify.sh` | Read-only: four CRDs, the rollout at the pinned image, Pod Security, the `caBundle` cainjector wrote, the password, the watched namespace, the `flink` account, 7 grants and 7 refusals. `--smoke` runs Flink's own `WordCount` as a `FlinkDeployment`, created, watched to `FINISHED` and deleted as the step's account. |
| `uninstall.sh` | Removes it; every `FlinkDeployment` goes with the CRDs, so it asks first. |
| `smoke/wordcount.yaml.tmpl` | The smoke's `FlinkDeployment`, on `FLINK_IMAGE` alone. |

## What has gone wrong before

Nothing yet.
