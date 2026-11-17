# The platform profiles' MLflow server (spec P4-7): images/mlflow's MLflow
# and boto3, plus Kubeflow's MLflow integration (mlflow-kubernetes-plugins:
# an MLflow workspace is a Kubernetes namespace, and Kubernetes RBAC decides
# who may read or write in it). The integration needs Python 3.12, so the
# base is PYTHON312_BASE_IMAGE. build.sh passes the pins in from versions.env
# and puts the four verified wheels in the build context; nothing here
# fetches them. Their dependencies (the integration's kubernetes and
# graphql-core among them) are resolved by pip at build time, as in
# images/mlflow: MLflow publishes no lock.

ARG PYTHON312_BASE_IMAGE
FROM ${PYTHON312_BASE_IMAGE}

ARG MLFLOW_WHEEL
ARG MLFLOW_SKINNY_WHEEL
ARG BOTO3_WHEEL
ARG PLUGINS_WHEEL
# The wheels are bind-mounted, so they leave no layer behind.
RUN --mount=type=bind,source=wheels,target=/tmp/wheels \
    pip install --no-cache-dir \
      "/tmp/wheels/${MLFLOW_WHEEL}" "/tmp/wheels/${MLFLOW_SKINNY_WHEEL}" \
      "/tmp/wheels/${BOTO3_WHEEL}" "/tmp/wheels/${PLUGINS_WHEEL}"

# Not root. The Deployment mounts the SQLite volume at /mlflow and runs as
# this uid.
RUN useradd --uid 1000 --user-group --create-home --home-dir /home/mlflow mlflow \
    && mkdir /mlflow && chown mlflow:mlflow /mlflow
USER 1000
WORKDIR /home/mlflow
ENV PYTHONUNBUFFERED=1

CMD ["mlflow", "--version"]
