"""The pipeline kfp-multi-user's `verify --smoke` runs as a throwaway Profile's owner.

One step writes an output artifact and the next reads it back, so a run
exercises the launcher, the workflow controller and the namespace's own store
credentials. A third step, `flaky`, fails on its first attempt and passes on
its retry, so the run succeeds only if a step's retries retry its failures
(README patch 16). Container components only, so nothing is installed at run
time. The image is the placeholder HL_SMOKE_IMAGE and the SDK's version
HL_KFP_VERSION, which verify.sh replaces with SMOKE_KUBECTL_IMAGE and
KFP_VERSION (versions.env), so no pin lives here (C3).

Regenerate pipeline.yaml with the kfp SDK and kfp-kubernetes at KFP_VERSION:
    python3 pipeline.py > pipeline.yaml
"""

import sys
import tempfile

from kfp import compiler, dsl, kubernetes

IMAGE = "HL_SMOKE_IMAGE"
# Argo's name for the pod's node; an attempt's ends with its number, (0) first.
NODE = "metadata.annotations['workflows.argoproj.io/node-name']"


@dsl.container_component
def write(out: dsl.Output[dsl.Artifact]):
    return dsl.ContainerSpec(image=IMAGE, command=["sh", "-c"],
                             args=['mkdir -p "$(dirname "$0")" && echo hl-artifact-7f3a > "$0"', out.path])


@dsl.container_component
def read(inp: dsl.Input[dsl.Artifact]):
    return dsl.ContainerSpec(image=IMAGE, command=["sh", "-c"], args=['grep -qx hl-artifact-7f3a "$0"', inp.path])


@dsl.container_component
def flaky():
    return dsl.ContainerSpec(image=IMAGE, command=["sh", "-c"],
                             args=['case "$HL_NODE" in *"(0)") echo "first attempt: failing on purpose"; exit 1 ;; esac'])


@dsl.pipeline(name="hl-smoke")
def smoke():
    # Not cached: each run must write under its own run id, and verify
    # deletes what it wrote, which a later cache hit would point at.
    w = write().set_caching_options(False)
    read(inp=w.outputs["out"]).set_caching_options(False)
    f = flaky().set_caching_options(False).set_retry(num_retries=1, backoff_duration="0s")
    kubernetes.use_field_path_as_env(f, env_name="HL_NODE", field_path=NODE)


if __name__ == "__main__":
    with tempfile.NamedTemporaryFile(suffix=".yaml") as f:
        compiler.Compiler().compile(smoke, f.name)
        import kfp
        sys.stdout.write(open(f.name).read().replace(f"kfp-{kfp.__version__}", "kfp-HL_KFP_VERSION"))
