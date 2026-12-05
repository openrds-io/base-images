#!/usr/bin/env bash
# Static checks for the build scripts: bash -n always, shellcheck when it is installed.
set -euo pipefail
cd "$(dirname "$0")"
rc=0
files=(./*.sh files/openrds-clients.sh files/openrds-image-trim)
for f in "${files[@]}"; do
  [ -e "$f" ] || continue
  if bash -n "$f"; then echo "ok   bash -n $f"; else echo "FAIL bash -n $f"; rc=1; fi
done
if command -v shellcheck >/dev/null; then
  if shellcheck -x "${files[@]}"; then echo "ok   shellcheck"; else echo "FAIL shellcheck"; rc=1; fi
else
  echo "skip shellcheck (not installed)"
fi
exit $rc
