"""The Profiles the list of who may log in asks for (spec P4-4).

    hl_users | python3 -I profiles.py

Reads the list's emails (one per line, as `hl_users` prints them) and prints
a JSON List of one Profile per person, for install.sh, drift.sh and
verify.sh, so all three mean the same thing. Each Profile:

  - is named `kubeflow-` and the email in lower case with every run of other
    characters than a-z and 0-9 made one `-`, as the distribution's own
    example (`kubeflow-user-example-com` for user@example.com). The name is
    also the namespace's;
  - is owned by the email exactly as listed: the Profile controller grants
    the namespace to `kubeflow-userid`, which is the email as Dex reports it;
  - carries the label LABEL, which marks the Profiles made from the list
    (drift.sh reports one whose person is no longer listed).

Exits 1, naming the entry by its place in the list and never printing an
email, when a name would be longer than a namespace may be (63) or two
emails give the same name.
"""

import json
import re
import sys

LABEL = "homelab.dagship.io/users-list"


def name(email: str) -> str:
    return "kubeflow-" + re.sub(r"[^a-z0-9]+", "-", email.lower()).strip("-")


def main() -> int:
    emails = [e.strip() for e in sys.stdin if e.strip()]
    seen: dict[str, int] = {}
    items = []
    for i, e in enumerate(emails, 1):
        n = name(e)
        if len(n) > 63:
            print(f"list entry {i}: its Profile name would be {len(n)} characters, longer than a namespace may be (63)", file=sys.stderr)
            return 1
        if n in seen:
            print(f"list entries {seen[n]} and {i} give the same Profile name, {n}", file=sys.stderr)
            return 1
        seen[n] = i
        items.append({
            "apiVersion": "kubeflow.org/v1",
            "kind": "Profile",
            "metadata": {"name": n, "labels": {LABEL: "true"}},
            "spec": {"owner": {"kind": "User", "name": e}},
        })
    json.dump({"apiVersion": "v1", "kind": "List", "items": items}, sys.stdout, indent=1)
    print()
    return 0


if __name__ == "__main__":
    sys.exit(main())
