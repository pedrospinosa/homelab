"""The Spark image's self-test, run as a SparkApplication by verify.sh --smoke.

    s3a_parquet.py BUCKET RUN

Writes a small CSV to s3a://BUCKET/raw/hl-smoke-RUN/, reads it back as CSV,
writes it as parquet to s3a://BUCKET/hl-smoke/RUN/, and reads that back. It
passes when every row survives, microseconds included, and the parquet
footer stores the timestamps as microseconds (TIMESTAMP_MICROS, not Spark's
default INT96, which pandas and Feast read as nanoseconds). Both prefixes are
deleted at the end, pass or fail. The S3 settings (endpoint, path-style
access, credentials) come from the SparkApplication, as a real job's would.
"""

import datetime as dt
import os
import sys
import tempfile

import pyarrow.parquet as pq
from pyspark.sql import SparkSession
from pyspark.sql.types import IntegerType, StringType, StructField, StructType, TimestampType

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


def fs_of(uri):
    path = jvm.org.apache.hadoop.fs.Path(uri)
    return path, path.getFileSystem(conf)


try:
    df = spark.createDataFrame(rows, schema)
    df.write.mode("errorifexists").option("header", True).option("timestampFormat", fmt).csv(raw)

    from_csv = spark.read.option("header", True).option("timestampFormat", fmt).schema(schema).csv(raw)
    from_csv.write.mode("errorifexists").parquet(out)

    back = sorted(tuple(r) for r in spark.read.parquet(out).collect())
    assert back == rows, f"rows differ after CSV and parquet: {len(back)} read, first {back[:1]} vs {rows[:1]}"

    path, fs = fs_of(out)
    parts = [s.getPath() for s in fs.listStatus(path) if s.getPath().getName().endswith(".parquet")]
    assert parts, f"no parquet files under {out}"
    local = os.path.join(tempfile.mkdtemp(), "part.parquet")
    fs.copyToLocalFile(parts[0], jvm.org.apache.hadoop.fs.Path(local))
    ts_type = pq.read_schema(local).field("ts").type
    assert getattr(ts_type, "unit", None) == "us", f"parquet stores ts as {ts_type}, not microseconds"

    print(f"HL-SMOKE OK: {len(back)} rows via {raw} (csv) and {out} (parquet), ts stored as {ts_type}", flush=True)
finally:
    for uri in (raw, out):
        path, fs = fs_of(uri)
        fs.delete(path, True)
    spark.stop()
