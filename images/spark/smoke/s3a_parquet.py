"""The Spark image's self-test, run as a SparkApplication by verify.sh --smoke.

    s3a_parquet.py BUCKET RUN

Writes a small CSV to s3a://BUCKET/raw/hl-smoke-RUN/, reads it back as CSV,
writes it as parquet to s3a://BUCKET/hl-smoke/RUN/, and reads that back. It
passes when every row survives, microseconds included, and the parquet
footer stores the timestamps as microseconds (TIMESTAMP_MICROS, not Spark's
default INT96, which pandas and Feast read as nanoseconds). The S3 settings
(endpoint, path-style access, credentials) come from the SparkApplication,
as a real job's would.

Cleanup: both prefixes are deleted at the end, pass or fail. A run that is
killed first (verify.sh gave up, or was interrupted) cannot clean up, so each
run starts by deleting what earlier smoke runs left: every raw/hl-smoke-*
and all of hl-smoke/. Only one smoke job runs at a time (its name is fixed).
"""

import datetime as dt
import os
import sys
import tempfile

import pyarrow.parquet as pq
from pyspark.sql import SparkSession
from pyspark.sql.types import IntegerType, StringType, StructField, StructType, TimestampType


class SmokeFailed(Exception):
    pass


def check(ok, message):
    # Not assert: python -O would strip it and print a pass with nothing checked.
    if not ok:
        raise SmokeFailed(message)


bucket, run = sys.argv[1], sys.argv[2]
raw = f"s3a://{bucket}/raw/hl-smoke-{run}"
out = f"s3a://{bucket}/hl-smoke/{run}"
fmt = "yyyy-MM-dd'T'HH:mm:ss.SSSSSS"

schema = StructType(
    [
        StructField("id", IntegerType(), False),
        StructField("name", StringType(), False),
        StructField("ts", TimestampType(), False),
    ]
)
base = dt.datetime(2026, 11, 15, 12, 34, 56)
rows = [(i, f"row-{i}", base + dt.timedelta(seconds=i, microseconds=i * 1001 + 1)) for i in range(100)]

spark = SparkSession.builder.appName("hl-smoke-s3a-parquet").getOrCreate()
jvm = spark.sparkContext._jvm
conf = spark.sparkContext._jsc.hadoopConfiguration()
Path = jvm.org.apache.hadoop.fs.Path


def delete(uri):
    """Delete a tree; report a failure instead of raising, so one failed
    delete neither skips the others nor hides the test's own error."""
    try:
        path = Path(uri)
        path.getFileSystem(conf).delete(path, True)
    except Exception as e:  # noqa: BLE001 - cleanup is best effort, and says so
        print(f"HL-SMOKE cleanup: could not delete {uri}: {e}", flush=True)


def leftovers():
    path = Path(f"s3a://{bucket}/raw/hl-smoke-*")
    found = path.getFileSystem(conf).globStatus(path) or []
    return [s.getPath().toString() for s in found] + [f"s3a://{bucket}/hl-smoke"]


try:
    for uri in leftovers():
        delete(uri)

    df = spark.createDataFrame(rows, schema)
    df.write.mode("errorifexists").option("header", True).option("timestampFormat", fmt).csv(raw)

    from_csv = spark.read.option("header", True).option("timestampFormat", fmt).schema(schema).csv(raw)
    from_csv.write.mode("errorifexists").parquet(out)

    back = sorted(tuple(r) for r in spark.read.parquet(out).collect())
    check(back == rows, f"rows differ after CSV and parquet: {len(back)} read, first {back[:1]} vs {rows[:1]}")

    path = Path(out)
    fs = path.getFileSystem(conf)
    parts = [s.getPath() for s in fs.listStatus(path) if s.getPath().getName().endswith(".parquet")]
    check(parts, f"no parquet files under {out}")
    local = os.path.join(tempfile.mkdtemp(), "part.parquet")
    fs.copyToLocalFile(parts[0], Path(local))
    ts_type = pq.read_schema(local).field("ts").type
    check(getattr(ts_type, "unit", None) == "us", f"parquet stores ts as {ts_type}, not microseconds")

    print(f"HL-SMOKE OK: {len(back)} rows via {raw} (csv) and {out} (parquet), ts stored as {ts_type}", flush=True)
finally:
    delete(raw)
    delete(f"s3a://{bucket}/hl-smoke")
    spark.stop()
