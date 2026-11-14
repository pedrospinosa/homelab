#!/usr/bin/env bash
#
# render.sh — regenerate the e2e test's workflow project, tests/e2e/iris/:
#
#   iris_example.py   dagship's examples/iris_example.py from the sdist of
#                     DAGSHIP_VERSION on PyPI, checked against
#                     DAGSHIP_SDIST_SHA256; only a header line is added
#   pyproject.toml    from pyproject.toml.tmpl
#   uv.lock           `uv lock`: kept as it is while it still satisfies
#                     pyproject.toml, so a re-run changes nothing
#
# Never touches a cluster. Needs network.

set -euo pipefail
# shellcheck source=lib/common.sh
source "$(dirname "$0")/../../lib/common.sh"
hl_load_versions
hl_require curl jq tar envsubst uv
here="$HL_ROOT/tests/e2e/iris"
have_uv="$(uv --version | awk '{print $2}')"
[[ "$have_uv" == "$UV_VERSION" ]] || info "e2e: uv here is $have_uv, the pin is $UV_VERSION; if uv.lock changes, check it is not only uv's format"
sdist="dagship-${DAGSHIP_VERSION}.tar.gz"

tmp="$(mktemp -d)"
trap 'rm -rf "$tmp"' EXIT
url="$(curl -fsSL --retry 3 "https://pypi.org/pypi/dagship/${DAGSHIP_VERSION}/json" \
  | jq -r --arg f "$sdist" '.urls[] | select(.filename == $f) | .url')"
[[ -n "$url" ]] || die "e2e: no $sdist on PyPI"
curl -fsSL --retry 3 -o "$tmp/$sdist" "$url"
echo "$DAGSHIP_SDIST_SHA256  $tmp/$sdist" | sha256sum -c --quiet - >/dev/null 2>&1 \
  || die "e2e: $sdist does not match DAGSHIP_SDIST_SHA256"
tar -xzf "$tmp/$sdist" -C "$tmp" "dagship-${DAGSHIP_VERSION}/examples/iris_example.py"
{ hl_rendered_header tests/e2e/render.sh "$sdist examples/iris_example.py"
  cat "$tmp/dagship-${DAGSHIP_VERSION}/examples/iris_example.py"; } > "$here/iris_example.py"
ok "e2e: rendered iris/iris_example.py"

# The baked image runs the runner's Python, so the lock resolves for it.
RUNNER_PYTHON_MINOR="$(sed -E 's/^python:([0-9]+\.[0-9]+).*/\1/' <<<"$PYTHON_BASE_IMAGE")"
export RUNNER_PYTHON_MINOR
# shellcheck disable=SC2016   # the literal variable name envsubst replaces
envsubst '${RUNNER_PYTHON_MINOR}' < "$here/pyproject.toml.tmpl" \
  | sed '1,2s/^# Template: .*/# Rendered by tests\/e2e\/render.sh from pyproject.toml.tmpl. Do not edit./' > "$here/pyproject.toml"
uv lock --quiet --project "$here"
ok "e2e: rendered iris/pyproject.toml and iris/uv.lock (Python $RUNNER_PYTHON_MINOR)"
