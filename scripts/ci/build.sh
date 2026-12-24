#!/usr/bin/env bash
# Build Lead in CI (GitHub Actions with automatic Codemagic mac_mini_m2 fallback) and publish to Feather.
#
#   scripts/ci/build.sh <branch> ["<subtitle>" ["<notes>"]]
#   CI_BACKEND=codemagic scripts/ci/build.sh <branch> "<subtitle>" "<notes>"
#   PUBLISH=false scripts/ci/build.sh <branch> "<subtitle>" "<notes>"
#   DRY_RUN=1 scripts/ci/build.sh <branch>
#
# Run it in the background under a deadline, e.g. `timeout 2400 scripts/ci/build.sh <branch> "…" "…"`:
# on SIGTERM it cancels its own GitHub Actions or Codemagic run. See ci_build.py for all options.
set -euo pipefail
PY=/Library/Developer/CommandLineTools/usr/bin/python3
[ -x "$PY" ] || PY="$(command -v python3)"
exec "$PY" "$(cd "$(dirname "$0")" && pwd)/ci_build.py" "$@"
