# The dagship runner image, built from the PyPI wheel (spec C10): the same
# recipe as dagship's docker/Dockerfile.runner, with every input pinned.
# build.sh passes the pins in from versions.env and puts the verified wheel
# in the build context; nothing here fetches dagship itself.

ARG PYTHON_BASE_IMAGE
FROM ${PYTHON_BASE_IMAGE}

ARG RUNNER_UV_VERSION
RUN pip install --no-cache-dir "uv==${RUNNER_UV_VERSION}"

WORKDIR /app

# The extras dagship's own image installs: s3 and gcs so a pod can publish to
# its Artifact Address, columnar for the parquet and arrow IO handlers,
# trainer for a Dispatch Step's Kubernetes client. Their dependencies are
# resolved by pip at build time; dagship publishes no lock to pin them with.
ARG DAGSHIP_WHEEL
COPY ${DAGSHIP_WHEEL} /tmp/
RUN pip install --no-cache-dir "/tmp/${DAGSHIP_WHEEL}[s3,gcs,columnar,trainer]" && rm "/tmp/${DAGSHIP_WHEEL}"

ENV PYTHONUNBUFFERED=1

CMD ["python", "-m", "dagship.runtime"]
