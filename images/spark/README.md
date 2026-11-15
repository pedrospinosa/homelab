# images/spark

`localhost:5001/spark:<Spark version>`: the image the platform's Spark jobs
run on (spec P3-2). It is `SPARK_IMAGE` (`apache/spark` 4.0.4 when written,
the Spark the operator's controller submits with) plus:

- **s3a**: `hadoop-aws` at the Hadoop version this Spark ships (3.4.1, read
  from its `hadoop-client-api` jar) and the AWS SDK v2 `bundle` that Hadoop
  release's pom builds against (2.24.6). The two must move together, and
  with Spark: `verify.sh` fails if `hadoop-aws` stops matching the image's
  own Hadoop.
- **dagship** (`[s3,columnar]`: boto3 and pyarrow) and **mlflow-skinny**, at
  `DAGSHIP_VERSION` and `MLFLOW_SKINNY_VERSION`, in the base image's
  Python (Ubuntu 22.04's 3.10; dagship needs 3.10 or later).

## Why `apache/spark`, not `apache/spark-py`

The spec and the demo proposal name `apache/spark-py`. That repository
stopped at Spark 3.4; since 3.5 the official images are `apache/spark`, and
the plain `4.0.4` tag is the same image as `4.0.4-python3` (one digest), so
PySpark and a Python 3 are already in it.

## Files

| Path | What |
|---|---|
| `Dockerfile` | The base, the two jars, the two wheels, the smoke script. Fetches nothing. |
| `build.sh` | Downloads the jars from Maven Central and the wheels from PyPI, each refused unless it matches its SHA-256 in `versions.env` (C2), into a cache under `~/.cache/homelab` (the AWS bundle is 530 MB). Builds `linux/amd64` on the box and pushes, unless the registry's tag already carries the same source hash (C9). |
| `verify.sh` | Offline: the image is ours and amd64, the Python packages import at their pins, the jars match the Hadoop, and S3AFileSystem and the AWS SDK load in a local Spark. `--smoke` adds the cluster job below. |
| `smoke/s3a_parquet.py` | The job, baked into the image at `/opt/homelab/smoke/` so the driver needs nothing mounted. |
| `smoke/s3a-parquet.yaml.tmpl` | Its SparkApplication. Its `sparkConf` is the reference for any job on this image. |

## The smoke job

`verify.sh --smoke` submits it as `pipeline-runner`, the account a KFP step
has, and needs the `spark-operator` component. The job writes 100 rows as
CSV to `s3a://mlpipeline/raw/hl-smoke-<run>/`, reads them back as CSV,
writes them as parquet to `s3a://mlpipeline/hl-smoke/<run>/`, and reads that
back. It passes when every row survives, microseconds included, and the
parquet footer stores the timestamps as microseconds. With Spark's default
(INT96) the footer reads as nanoseconds and the job fails; that was tried.
Both prefixes are deleted at the end, pass or fail.

What a job needs to reach the platform's S3 (seaweedfs, KFP's store):

```yaml
sparkConf:
  spark.hadoop.fs.s3a.endpoint: http://seaweedfs.kubeflow:8333
  spark.hadoop.fs.s3a.endpoint.region: us-east-1
  spark.hadoop.fs.s3a.path.style.access: "true"
  spark.hadoop.fs.s3a.aws.credentials.provider: software.amazon.awssdk.auth.credentials.EnvironmentVariableCredentialsProvider
  spark.sql.parquet.outputTimestampType: TIMESTAMP_MICROS
```

with `AWS_ACCESS_KEY_ID` and `AWS_SECRET_ACCESS_KEY` from KFP's
`mlpipeline-minio-artifact` Secret on the driver and the executors.

## The tag does not change with every input

The tag is the Spark version (C9: a version from `versions.env`), so a
rebuild for a new dagship or MLflow pin keeps it, and a node that already
has the old image keeps running it under `IfNotPresent`. Pull it with
`imagePullPolicy: Always`, as the smoke job does, or by digest.
`registry-gc` keeps the tag because it is `SPARK_IMAGE`'s.

## What has gone wrong before

- **KFP 2.16's seaweedfs broke every Spark write.** seaweedfs 4.00 answers
  `HEAD dir` with 200 (`httpd/unix-directory`) once S3A has written the
  directory marker `dir/`, so Hadoop takes the directory for a file and the
  committer's rename of `_temporary/0/...` returns false. The same probe
  against a local seaweedfs 4.00 failed and against 4.51 passed. The KFP
  component now runs 4.51, the image KFP 2.18.0 ships; see
  `docs/kubeflow-pipelines.md`.
- **A local Spark with `--network none`** cannot resolve the container's
  random hostname and dies at startup; `verify.sh` sets `--hostname
  localhost`.
