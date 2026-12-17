#!/usr/bin/env bash
# Run every tests/cluster/test-*.sh; exit non-zero if any fails.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
failed=()
count=0

for t in "${DIR}"/test-*.sh; do
  count=$((count + 1))
  printf '\n===== %s =====\n' "$(basename "${t}")"
  if ! bash "${t}"; then
    failed+=("$(basename "${t}")")
  fi
done

printf '\n'
if [[ ${#failed[@]} -gt 0 ]]; then
  printf 'cluster tests: %d of %d files FAILED: %s\n' "${#failed[@]}" "${count}" "${failed[*]}"
  exit 1
fi
printf 'cluster tests: all %d files passed\n' "${count}"
