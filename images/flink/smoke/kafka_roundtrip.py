"""The smoke job of images/flink: Kafka to PyFlink to Kafka.

verify.sh --smoke runs it as a FlinkDeployment in application mode. It reads
every message of the topic --source holds when it starts (a bounded Kafka
source, so the job finishes), passes each through a Python function, which
runs in the image's Python worker and not in the JVM, and writes the result to
the topic --sink. verify.sh puts the messages in and reads them back out.

It is baked into the image at /opt/homelab/smoke/, so the Flink cluster needs
nothing mounted. Its own copy of the input is not checked here: what reached
--sink is the proof, read by a client outside Flink.
"""

import argparse

from pyflink.table import DataTypes, EnvironmentSettings, TableEnvironment
from pyflink.table.udf import udf


@udf(result_type=DataTypes.STRING())
def mark(value: str) -> str:
    return "flink:" + value


def main() -> None:
    p = argparse.ArgumentParser()
    p.add_argument("--bootstrap", required=True)
    p.add_argument("--source", required=True)
    p.add_argument("--sink", required=True)
    a = p.parse_args()

    t = TableEnvironment.create(EnvironmentSettings.in_streaming_mode())
    t.get_config().set("parallelism.default", "1")
    t.create_temporary_function("mark", mark)
    kafka = f"'connector' = 'kafka', 'properties.bootstrap.servers' = '{a.bootstrap}', 'format' = 'raw'"
    t.execute_sql(
        f"CREATE TABLE src (v STRING) WITH ({kafka}, 'topic' = '{a.source}', "
        "'properties.group.id' = 'hl-smoke', 'scan.startup.mode' = 'earliest-offset', "
        "'scan.bounded.mode' = 'latest-offset')"
    )
    t.execute_sql(f"CREATE TABLE dst (v STRING) WITH ({kafka}, 'topic' = '{a.sink}')")
    t.execute_sql("INSERT INTO dst SELECT mark(v) FROM src").wait()
    print(f"HL-SMOKE OK: {a.source} -> mark() -> {a.sink}", flush=True)


if __name__ == "__main__":
    main()
