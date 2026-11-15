# The Spark image for the platform's jobs (spec P3-2): the Spark the operator
# submits with, plus S3 through s3a, plus dagship and the MLflow client.
# build.sh passes the pins in from versions.env and puts every downloaded file
# in the build context, checked against its SHA-256; nothing here fetches.

ARG SPARK_IMAGE
FROM ${SPARK_IMAGE}

USER root

# s3a: hadoop-aws at the Hadoop version this Spark ships, and the AWS SDK v2
# bundle that Hadoop release builds against. verify.sh checks the first
# against the image's own hadoop-client-api jar.
COPY jars/ /opt/spark/jars/

# The base image's Python (Ubuntu's 3.10) and pip. dagship's s3 extra is
# boto3, for a step's Artifact Address; columnar is pyarrow, for parquet.
# Their dependencies are resolved by pip at build time, as in dagship-runner.
# The wheels are bind-mounted, so they leave no layer behind.
ARG DAGSHIP_WHEEL
ARG MLFLOW_SKINNY_WHEEL
RUN --mount=type=bind,source=wheels,target=/tmp/wheels \
    pip3 install --no-cache-dir \
      "/tmp/wheels/${DAGSHIP_WHEEL}[s3,columnar]" "/tmp/wheels/${MLFLOW_SKINNY_WHEEL}"

# The job verify.sh --smoke submits: the image tests itself, with nothing
# mounted into the driver.
COPY smoke/s3a_parquet.py /opt/homelab/smoke/s3a_parquet.py

ENV PYTHONUNBUFFERED=1
USER spark
