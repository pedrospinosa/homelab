# The Flink image for the platform's stream jobs: the official Flink image
# (FLINK_IMAGE: Flink, Java 17, Ubuntu 24.04, no Python) plus PyFlink at the
# same version and Flink's Kafka connector. build.sh passes the pins in from
# versions.env and puts every downloaded file in the build context, checked
# against its SHA-256; nothing here fetches but apt and pip.
#
# A workflow's own Flink job image starts FROM this one and adds its job
# file and its Python dependencies (images/flink/README.md).

ARG FLINK_IMAGE
FROM ${FLINK_IMAGE}

USER root

# Ubuntu's Python and venv. PyFlink goes in a virtual environment, since
# Ubuntu's Python refuses a system-wide pip install (PEP 668); its `python`
# is first on PATH, which is what Flink starts its Python workers with
# (python.executable defaults to `python`) and what -pyclientexec names.
RUN apt-get update \
 && apt-get install -y --no-install-recommends python3 python3-venv \
 && rm -rf /var/lib/apt/lists/* \
 && python3 -m venv /opt/venv \
 && chown -R flink:flink /opt/venv
ENV PATH=/opt/venv/bin:$PATH \
    PYTHONUNBUFFERED=1

# PyFlink and its jars, from the two wheels build.sh checked. Their
# dependencies (Beam, pandas, pyarrow) are resolved by pip at build time, as
# in images/spark. The wheels are bind-mounted, so they leave no layer.
USER flink
RUN --mount=type=bind,source=wheels,target=/tmp/wheels \
    pip install --no-cache-dir /tmp/wheels/*.whl

# The Kafka connector: in lib/, so every job, Java or Python, has it on the
# classpath without naming it.
USER root
COPY --chown=flink:flink jars/ /opt/flink/lib/

# The job verify.sh --smoke runs: the image tests itself, with nothing
# mounted into the Flink cluster.
COPY --chown=flink:flink smoke/kafka_roundtrip.py /opt/homelab/smoke/kafka_roundtrip.py

USER flink
