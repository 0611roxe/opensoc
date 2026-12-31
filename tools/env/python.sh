#!/usr/bin/env bash
# Select a Python interpreter for Make and standalone shell entry points.
if [[ -n ${PYTHON:-} ]]; then
  printf '%s\n' "$PYTHON"
  exit 0
fi
while IFS= read -r candidate; do
  if "$candidate" -c 'import sys, yaml; sys.exit(sys.version_info < (3, 10))' >/dev/null 2>&1; then
    printf '%s\n' "$candidate"
    exit 0
  fi
done < <(type -ap python3)
echo 'OpenSoC requires Python 3.10+ with PyYAML. See requirements.txt or set PYTHON.' >&2
exit 1
