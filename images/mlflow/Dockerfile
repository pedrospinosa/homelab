# The MLflow tracking server (spec P3-4): MLflow plus boto3, which the server
# needs to proxy artifacts to S3 and which `mlflow` does not require. On the
# Python base dagship-runner uses. build.sh passes the pins in from
# versions.env and puts the three verified wheels in the build context;
# nothing here fetches them. Their dependencies are resolved by pip at build
# time, as in dagship-runner and spark: MLflow publishes no lock.

ARG PYTHON_BASE_IMAGE
FROM ${PYTHON_BASE_IMAGE}

ARG MLFLOW_WHEEL
ARG MLFLOW_SKINNY_WHEEL
ARG BOTO3_WHEEL
# The wheels are bind-mounted, so they leave no layer behind.
RUN --mount=type=bind,source=wheels,target=/tmp/wheels \
    pip install --no-cache-dir \
      "/tmp/wheels/${MLFLOW_WHEEL}" "/tmp/wheels/${MLFLOW_SKINNY_WHEEL}" "/tmp/wheels/${BOTO3_WHEEL}"

# Not root. The Deployment mounts the SQLite volume at /mlflow and runs as
# this uid.
RUN useradd --uid 1000 --user-group --create-home --home-dir /home/mlflow mlflow \
    && mkdir /mlflow && chown mlflow:mlflow /mlflow
USER 1000
WORKDIR /home/mlflow
ENV PYTHONUNBUFFERED=1

CMD ["mlflow", "--version"]
