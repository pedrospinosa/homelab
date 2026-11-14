"""Split Trainer's rendered overlays/manager into JobSet and Trainer halves.

    python3 -I split-manager.py <manager.yaml> <out-dir> <header-line>

Upstream's overlays/manager bundles JobSet with Trainer. JobSet goes first
(01-jobset.yaml): Trainer's controller and webhooks expect its CRDs. A
document belongs to JobSet if it is the Namespace or its name says jobset.
Each output file starts with the header line render.sh passes in.
"""

import re
import sys

src, outdir, header = sys.argv[1], sys.argv[2], sys.argv[3]
jobset, trainer = [], []
for doc in re.split(r"(?m)^---\n", open(src).read()):
    if not doc.strip():
        continue
    kind = re.search(r"(?m)^kind: (\S+)", doc).group(1)
    name = re.search(r"(?m)^metadata:(?:\n(?:  .*))*?\n  name: (\S+)", doc).group(1)
    (jobset if kind == "Namespace" or "jobset" in name else trainer).append(doc)
for filename, docs in (("01-jobset.yaml", jobset), ("02-trainer.yaml", trainer)):
    with open(f"{outdir}/{filename}", "w") as f:
        f.write(header.rstrip("\n") + "\n---\n" + "---\n".join(docs))
print(f"jobset {len(jobset)} documents, trainer {len(trainer)}")
