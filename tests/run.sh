#!/usr/bin/env bash
# Top-level test runner: tests/cluster/run.sh + tests/llmd/run.sh.
#
#   bash tests/run.sh                  run both suites (missing tools => loud SKIP)
#   bash tests/run.sh --require-tools  same, but a skipped test is a FAILURE
#
# CI=true (set by GitHub Actions) implies --require-tools, so the pipeline
# cannot go green because kubectl/helm/gcloud/network were missing.
# Never touches GCP: scripts run against stubs or --dry-run only.
set -uo pipefail

DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

usage() {
  cat <<'EOF'
Usage: tests/run.sh [--require-tools] [--help]

Runs tests/cluster/run.sh and tests/llmd/run.sh, prints a summary and exits
non-zero if either suite fails.

  --require-tools  export REQUIRE_TOOLS=1: a test that cannot run because
                   a tool (gcloud, kubectl, helm, git) or the network is
                   missing FAILS instead of printing SKIP.
                   Implied when CI=true.
  -h, --help       show this help

Environment:
  UPSTREAM_CACHE   directory for the once-per-run network fetches (pinned llm-d
                   checkout, router chart). Default: a temp dir created and
                   removed by this script.
  RETRY_ATTEMPTS   tries per network operation (default 3)
  RETRY_DELAY      base backoff in seconds (default 2: sleeps 2 s, then 4 s)
EOF
}

for arg in "$@"; do
  case "${arg}" in
  --require-tools) export REQUIRE_TOOLS=1 ;;
  -h | --help)
    usage
    exit 0
    ;;
  *)
    printf 'tests/run.sh: unknown argument: %s\n' "${arg}" >&2
    usage >&2
    exit 2
    ;;
  esac
done

if [[ "${CI:-}" == "true" ]]; then
  export REQUIRE_TOOLS=1
fi

if [[ "${REQUIRE_TOOLS:-}" == "1" ]]; then
  printf 'tests/run.sh: REQUIRE_TOOLS=1 (a skipped test counts as a failure)\n'
else
  printf 'tests/run.sh: REQUIRE_TOOLS unset (tests needing missing tools print SKIP)\n'
fi

# One shared cache for the network-fetched test inputs (the pinned upstream llm-d
# checkout, the router chart): the first llmd test that needs them fetches (with
# retries, see retry_net in tests/llmd/helpers.sh), the rest reuse it. A caller-
# provided UPSTREAM_CACHE is used as is and never deleted.
OWN_CACHE=""
if [[ -z "${UPSTREAM_CACHE:-}" ]]; then
  OWN_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/llmd-run-cache.XXXXXX")"
  export UPSTREAM_CACHE="${OWN_CACHE}"
fi
trap '[[ -z "${OWN_CACHE}" ]] || rm -rf "${OWN_CACHE}"' EXIT

names=()
results=()
failed=0

run_suite() { # NAME SCRIPT
  local name="$1" script="$2" rc=0
  printf '\n######## suite: %s ########\n' "${name}"
  bash "${script}" || rc=$?
  names+=("${name}")
  if [[ "${rc}" -eq 0 ]]; then
    results+=("PASS")
  else
    results+=("FAIL (exit ${rc})")
    failed=$((failed + 1))
  fi
}

run_suite "cluster" "${DIR}/cluster/run.sh"
run_suite "llmd" "${DIR}/llmd/run.sh"

printf '\n======== summary ========\n'
i=0
while [[ "${i}" -lt "${#names[@]}" ]]; do
  printf '  %-8s %s\n' "${names[${i}]}" "${results[${i}]}"
  i=$((i + 1))
done

if [[ "${failed}" -gt 0 ]]; then
  printf '%d of %d suites FAILED\n' "${failed}" "${#names[@]}"
  exit 1
fi
printf 'all %d suites passed\n' "${#names[@]}"
