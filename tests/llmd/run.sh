#!/usr/bin/env bash
# Run every tests/llmd/test-*.sh; exit non-zero if any fails.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
failed=()
count=0

# One shared cache for the network-fetched inputs (pinned upstream checkout,
# router chart) so the tests fetch them once per run. tests/run.sh normally
# provides UPSTREAM_CACHE; when this runner is used directly it makes its own.
OWN_CACHE=""
if [[ -z "${UPSTREAM_CACHE:-}" ]]; then
  OWN_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/llmd-run-cache.XXXXXX")"
  export UPSTREAM_CACHE="${OWN_CACHE}"
fi
trap '[[ -z "${OWN_CACHE}" ]] || rm -rf "${OWN_CACHE}"' EXIT

for t in "${DIR}"/test-*.sh; do
  count=$((count + 1))
  printf '\n===== %s =====\n' "$(basename "${t}")"
  if ! bash "${t}"; then
    failed+=("$(basename "${t}")")
  fi
done

printf '\n'
if [[ ${#failed[@]} -gt 0 ]]; then
  printf 'llmd tests: %d of %d files FAILED: %s\n' "${#failed[@]}" "${count}" "${failed[*]}"
  exit 1
fi
printf 'llmd tests: all %d files passed\n' "${count}"
