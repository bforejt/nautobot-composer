#!/usr/bin/env bash
# ---------------------------------------------------------------------------
# Check that the Dockerfile installs the apps NAUTOBOT_APPS names, and that
# nautobot_config.py turns on exactly those.  Run it by hand after changing
# the "#@<name>" lines in requirements-*.x.txt, the Dockerfile's pip step or
# OPTIONAL_APPS:
#
#   ./tests/optional-apps.sh [IMAGE_TAG]      (default 3.3-py3.14; also try 2.4-py3.12)
#
# Needs docker and internet access.  It builds its own image, named $NAME,
# and removes it at the end; a running stack is not touched.
# ---------------------------------------------------------------------------
set -euo pipefail

TAG="${1:-3.3-py3.14}"
NAME="${NAME:-optional-apps-test}"
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
TMP="$(mktemp -d)"
FAILED=0
trap 'docker image rm -f "$NAME" >/dev/null 2>&1 || true; rm -rf "$TMP"' EXIT

cp "$ROOT/Dockerfile" "$ROOT/nautobot_config.py" "$TMP/"
# Only the optional apps: the others make each build minutes longer.  Without
# the NAPALM drivers: they are not apps, and some don't build on every Python.
grep '^#@' "$ROOT/requirements-${TAG%%.*}.x.txt" | grep -v '^#@napalm-' > "$TMP/requirements.txt"
KNOWN="$(sed -n 's/^#@\([a-z0-9-]*\) .*/\1/p' "$TMP/requirements.txt" | tr '\n' ',')"

build() { docker build -q -t "$NAME" --build-arg "NAUTOBOT_VERSION=$TAG" --build-arg "NAUTOBOT_APPS=$1" "$TMP"; }

# check LIST EXPECTED_MODULE...: PLUGINS holds these optional apps, in this order.
check() {
    local list="$1" want got; shift; want="$*"
    if ! build "$list" >/dev/null 2>"$TMP/log"; then
        echo "  FAIL  '$list' does not build:"; tail -5 "$TMP/log"; FAILED=1; return
    fi
    got="$(docker run --rm --memory 600m --entrypoint python "$NAME" -c '
import sys; sys.path.insert(0, "/opt/nautobot")
import nautobot.core.settings, nautobot_config as c
print(*[p for p in c.PLUGINS if p in c.OPTIONAL_APPS])')"
    if [[ "$got" == "$want" ]]; then echo "  ok    '$list' -> ${got:-none}"
    else echo "  FAIL  '$list': expected '${want:-none}', got '${got:-none}'"; FAILED=1; fi
}

echo "Nautobot $TAG:"
check ""
check "design-builder" nautobot_design_builder
check "secrets-aws" nautobot_secrets_providers
check "$KNOWN" nautobot_design_builder nautobot_secrets_providers
docker run --rm --memory 600m --entrypoint python "$NAME" -c 'import boto3' \
    && echo "  ok    secrets-aws brings boto3" || { echo "  FAIL  no boto3"; FAILED=1; }
for bad in bogus design 'a/b' '.*'; do
    if build "$bad" >/dev/null 2>"$TMP/log"; then echo "  FAIL  '$bad' was accepted"; FAILED=1
    elif grep -qF "which is not an optional app" "$TMP/log"; then echo "  ok    '$bad' is refused"
    else echo "  FAIL  '$bad': no clear message"; tail -5 "$TMP/log"; FAILED=1; fi
done

if [[ "$FAILED" == 0 ]]; then echo "All checks passed."; else exit 1; fi
