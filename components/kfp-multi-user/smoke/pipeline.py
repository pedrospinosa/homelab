"""The pipeline kfp-multi-user's `verify --smoke` runs as a throwaway Profile's owner.

One step writes an output artifact and the next reads it back, so a run
exercises the launcher, the workflow controller and the namespace's own store
credentials. Container components only, so nothing is installed at run time.
The image is the placeholder HL_SMOKE_IMAGE and the SDK's version
HL_KFP_VERSION, which verify.sh replaces with SMOKE_KUBECTL_IMAGE and
KFP_VERSION (versions.env), so no pin lives here (C3).

Regenerate pipeline.yaml with the kfp SDK at KFP_VERSION:
    python3 pipeline.py > pipeline.yaml
"""

import sys
import tempfile

from kfp import compiler, dsl

IMAGE = "HL_SMOKE_IMAGE"


@dsl.container_component
def write(out: dsl.Output[dsl.Artifact]):
    return dsl.ContainerSpec(image=IMAGE, command=["sh", "-c"],
                             args=['mkdir -p "$(dirname "$0")" && echo hl-smoke > "$0"', out.path])


@dsl.container_component
def read(inp: dsl.Input[dsl.Artifact]):
    return dsl.ContainerSpec(image=IMAGE, command=["sh", "-c"], args=['grep -qx hl-smoke "$0"', inp.path])


@dsl.pipeline(name="hl-smoke")
def smoke():
    # Not cached: each run must write under its own run id, and verify
    # deletes what it wrote, which a later cache hit would point at.
    w = write().set_caching_options(False)
    read(inp=w.outputs["out"]).set_caching_options(False)


if __name__ == "__main__":
    with tempfile.NamedTemporaryFile(suffix=".yaml") as f:
        compiler.Compiler().compile(smoke, f.name)
        import kfp
        sys.stdout.write(open(f.name).read().replace(f"kfp-{kfp.__version__}", "kfp-HL_KFP_VERSION"))
