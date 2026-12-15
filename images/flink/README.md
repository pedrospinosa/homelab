# images/flink

`localhost:5001/flink:<Flink>-kafka<connector>` (today
`2.3.1-kafka5.1.0-2.3`; `build.sh --print-image` prints it): the image the
platform's stream jobs run on. It is `FLINK_IMAGE` (the official `flink`
image, 2.3.1 on Java 17 and Ubuntu 24.04 when written) plus:

- **PyFlink** at the same version, in a virtual environment at `/opt/venv`
  on Ubuntu's Python 3.12, which is first on `PATH`. Ubuntu's Python
  refuses a system-wide `pip install` (PEP 668), hence the venv.
- **Flink's Kafka connector**, the SQL fat jar
  (`flink-sql-connector-kafka`, `FLINK_KAFKA_CONNECTOR_VERSION`: 5.1.0 built
  for Flink 2.3), in `/opt/flink/lib`, so every job has it on the classpath
  without naming it. It bundles kafka-clients 4.2, which talks to the 4.3
  broker of [`components/kafka`](../../components/kafka/README.md).

The JVM is the base image's (Temurin 17, at `/opt/java/openjdk`,
`JAVA_HOME`), which is what PyFlink's Python worker loads.

## Why Flink 2.3

2.3.1 was the latest patch of the newest Flink line when this was pinned
(2026-11-26). The Flink operator 1.16 runs it (`flinkVersion: v2_3`), and
the Kafka connector has a release built for it. PyFlink must be the same
version as the Flink it runs on, so a workflow's own PyFlink pin follows
this one.

## A workflow's job image

A workflow brings its job and its Python dependencies on top of this one:

```dockerfile
FROM localhost:5001/flink:2.3.1-kafka5.1.0-2.3
RUN pip install --no-cache-dir redis==...       # what the job imports, into /opt/venv
COPY job.py /opt/flink/usrlib/job.py
```

pushed to the registry as `localhost:5001/<name>:<tag>`, like any step's
image. Its `FlinkDeployment`, in `kubeflow`, follows the smoke job's
(`smoke/kafka-roundtrip.yaml.tmpl`):

```yaml
spec:
  image: localhost:5001/<name>:<tag>
  flinkVersion: v2_3
  serviceAccount: flink
  flinkConfiguration:
    python.executable: /opt/venv/bin/python
  job:
    jarURI: local:///opt/flink/opt/flink-python-2.3.1.jar
    entryClass: org.apache.flink.client.python.PythonDriver
    args: ["-pyclientexec", "/opt/venv/bin/python", "-py", "/opt/flink/usrlib/job.py", ...]
    upgradeMode: stateless
```

A Kafka source or sink in it names
`homelab-kafka-bootstrap.kafka.svc.cluster.local:9092`.

## Files

| Path | What |
|---|---|
| `Dockerfile` | The base, Python and its venv, the two PyFlink wheels, the connector, the smoke job. Fetches nothing but apt and pip. |
| `build.sh` | Downloads the connector from Maven Central and the wheels from PyPI, each refused unless it matches its SHA-256 in `versions.env` (C2), into the cache under `~/.cache/homelab` (`apache-flink-libraries` is 330 MB). Builds `linux/amd64` on the box and pushes, unless the registry's tag already carries the same source hash (C9). |
| `verify.sh` | Offline: the image is ours and amd64, PyFlink is Flink's version on Python 3.12 in the venv, the connector and the Python driver are where a job names them, and a Python function runs in a local PyFlink. `--smoke` adds the cluster job below. |
| `smoke/kafka_roundtrip.py` | The job, baked into the image at `/opt/homelab/smoke/`. |
| `smoke/kafka-roundtrip.yaml.tmpl` | Its `FlinkDeployment`: the reference for a PyFlink job on this image. |
| `smoke/feed-pod.yaml.tmpl`, `smoke/check-pod.yaml.tmpl` | The Kafka clients before and after it. |

## The smoke job

`verify.sh --smoke` needs the `kafka` and `flink-operator` components. A pod
in `kubeflow` creates two topics and writes three messages to the first.
The step's account (`pipeline-runner`, or `workflow-runner` without KFP)
creates the `FlinkDeployment`; its job reads every message the first topic
holds (a bounded Kafka source, so it finishes), passes each through a Python
function, which runs in the Python worker and not in the JVM, and writes the
result to the second. Once its job is `FINISHED`, a second pod reads the
three back, each marked by the function. The `FlinkDeployment` and the pods
are deleted at the end, and the topics are deleted in the broker's pod, as
an administrator, pass or fail; each run also deletes the topics an
interrupted one left.

The `FlinkDeployment` pulls with `imagePullPolicy: Always`: a Dockerfile
change rebuilds under the same tag (the source-hash label differs).

## Python dependencies are not hashed

The two PyFlink wheels and the jar are checked against `versions.env`; what
pip resolves for PyFlink (Apache Beam, pandas, pyarrow, and theirs) is not,
as for `images/spark`: neither project publishes a lock.

## What has gone wrong before

Nothing yet.
