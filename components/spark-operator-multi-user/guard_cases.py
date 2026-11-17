"""Write the guard's cases as manifests.

guard_cases.py CASES.yaml NAMESPACE OUTDIR writes, for every case and for
both kinds, OUTDIR/<n>.yaml, and prints one line per file:
<n> TAB <kind> TAB <case name> TAB <the refusal expected, or empty>.
"""
import copy
import sys

import yaml


def merge(into, more):
    for key, value in more.items():
        if isinstance(value, dict) and isinstance(into.get(key), dict):
            merge(into[key], value)
        else:
            into[key] = copy.deepcopy(value)


def main(cases_file, namespace, outdir):
    doc = yaml.safe_load(open(cases_file))
    names = [c["name"] for c in doc["cases"]]
    assert len(names) == doc["cases_count"], f"{len(names)} cases, the file says {doc['cases_count']}"
    assert len(names) == len(set(names)), "two cases share a name"
    n = 0
    for case in doc["cases"]:
        assert set(case) <= {"name", "spec", "drop", "refuse"}, f"{case['name']}: unknown key"
        spec = copy.deepcopy(doc["base"])
        merge(spec, case.get("spec", {}))
        for path in case.get("drop", []):
            at = spec
            for key in path[:-1]:
                at = at[key]
            del at[path[-1]]
        for kind, body in (("SparkApplication", spec),
                           ("ScheduledSparkApplication", {"schedule": "@every 1h", "template": spec})):
            n += 1
            manifest = {"apiVersion": "sparkoperator.k8s.io/v1beta2", "kind": kind,
                        "metadata": {"name": f"hl-guard-case-{n}", "namespace": namespace}, "spec": body}
            with open(f"{outdir}/{n}.yaml", "w") as f:
                yaml.safe_dump(manifest, f, sort_keys=False)
            refuse = case.get("refuse", "")
            assert "\t" not in refuse and "\n" not in refuse
            print(f"{n}\t{kind}\t{case['name']}\t{refuse}")


if __name__ == "__main__":
    main(*sys.argv[1:4])
