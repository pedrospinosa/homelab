# components/kafka

Apache Kafka for the platform's stream steps: Strimzi, `STRIMZI_VERSION` in
`versions.env` (1.3.1 when written), and one Kafka cluster it runs,
`KAFKA_VERSION` (4.3.2), both in namespace `kafka`. A step publishes events
to it, and a Flink job ([`components/flink-operator`](../flink-operator/README.md))
reads them.

What a client in a step names:

```
bootstrap.servers = homelab-kafka-bootstrap.kafka.svc.cluster.local:9092
```

Plain text, no authentication, from pods in `kubeflow` only (below). Any
client admitted may create a topic, with the admin API or by producing to a
topic that does not exist yet (`auto.create.topics.enable`, one partition).
Topics are the workflow's: this component makes none.

## Why Strimzi, and this version

Strimzi is the CNCF's Kafka operator, and it runs KRaft (no ZooKeeper) on one node: a `KafkaNodePool` whose single
pod is both controller and broker, as Strimzi's `kafka-single-node` example.
A plain StatefulSet of the Kafka image would also do for one broker, but it
would leave to this repository what Strimzi already does: formatting KRaft
storage, rolling a config change, and a NetworkPolicy per listener.

1.3.1 was the latest Strimzi release that was not brand new (2026-11-04;
1.4.0 had been out one day when this was pinned). From 1.0 Strimzi serves its
CRDs at `v1` only, and from 1.3 it needs Kubernetes 1.32 or later; the
clusters run 1.36. Kafka 4.3.2 is the newest it supports. The operator is
rendered from Strimzi's own Helm chart, a release asset checked by SHA-256;
Helm never touches a cluster (D2).

## Choices, and why

| Choice | Why |
|---|---|
| One node, controller and broker, every replication factor 1 | A lab's event stream: one broker is all the box needs, and there is nothing to fail over to. |
| A 10 Gi volume (kind's `local-path`), kept when the Kafka is deleted | Topics survive a restart and a reboot, so a replay need not be published again. `local-path` does not enforce the size; retention does: a week, and at most 1 GiB a partition. `uninstall.sh` deletes the volume. |
| Heap 512 MiB, container 1 GiB requested, 1.5 GiB limit, 250m CPU | Kafka leans on the page cache, not the heap; a demo's listens are a few MB. |
| Plain listener on 9092, no TLS, no authentication | As Redis: the NetworkPolicy is the access control. Strimzi makes it from the listener's `networkPolicyPeers`: 9092 from namespace `kubeflow` only; its other ports (controller, replication, the operator's) from `kafka`'s own pods only. `verify.sh` checks the policy's exact shape, and `--smoke` that a pod in `default` is refused. |
| No entity operator (Topic and User Operators) | Topics are made by the workflow's client, and there are no users. Two fewer pods. A `KafkaTopic` would need a step to be granted Strimzi's CRDs in `kafka`, which it is refused. |
| The namespace enforces Pod Security `restricted` | The operator's pod already meets it, and `STRIMZI_POD_SECURITY_PROVIDER_CLASS=restricted` makes the broker's meet it too. |
| Strimzi's images by tag | Strimzi picks the Kafka image from its own table (`STRIMZI_KAFKA_IMAGES`, `quay.io/strimzi/kafka:<strimzi>-kafka-<kafka>`), as the Spark Operator's chart does; `render.sh` checks the table has `KAFKA_VERSION` at that tag. |

## Files

| Path | What |
|---|---|
| `render.sh` | Fetches the chart (refused unless it matches `STRIMZI_CHART_SHA256`), checks what it relies on (the operator's image and security context, the Kafka version, the namespace it watches), renders it with `helm template`. Byte-identical when re-run. |
| `extra/kafka.yaml.tmpl` | The `KafkaNodePool` and the `Kafka`. |
| `manifests/01-namespace.yaml` … `04-cluster.yaml` | The exact YAML applied: the namespace, Strimzi's ten CRDs, the operator, the Kafka. |
| `install.sh` | Applies them in that order and waits for the CRDs, the operator, and the Kafka's `Ready` condition (up to 15 minutes: a first install pulls the image). No Secret to make: Strimzi makes its own CA Secrets in `kafka`. |
| `verify.sh` | Read-only: the CRDs, the operator at the pin, Pod Security, the Kafka `Ready` at `KAFKA_VERSION` with its one node, the bootstrap address, the NetworkPolicy, and ten refusals (C7). `--smoke`: below. |
| `uninstall.sh` | Removes the Kafka, its volume, the operator and the CRDs; asks first. |
| `smoke/pods.yaml.tmpl` | The two smoke pods. |

## The smoke test

`verify.sh --smoke` runs two pods on the broker's own image, for its tools:

- in `kubeflow`, like a step: creates a topic with the admin API, produces a
  message and consumes it back; produces to a topic nobody created and
  reads that back; deletes both topics;
- then in `default`, which must time out on 9092 (kindnet drops what a
  policy refuses; a broker that is down would answer at once).

## What a step may not do

A step's accounts (`pipeline-runner`, `workflow-runner`) reach Kafka over the
network and do nothing to it through the Kubernetes API: `verify.sh` asserts
they cannot change the `Kafka`, create a `KafkaTopic` or a `Kafka`, read the
Secrets in `kafka` (the cluster's CA keys) or exec into its pods.

## What has gone wrong before

Nothing yet.
