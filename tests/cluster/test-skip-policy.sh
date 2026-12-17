#!/usr/bin/env bash
# Skip policy: a test that cannot run because a tool is missing must be a loud
# SKIPPED locally and a FAILURE under REQUIRE_TOOLS=1 (so CI cannot go green
# with a check silently missing). Exercised through test-flags-help.sh with an
# unusable gcloud, plus the helper itself.
#
# HERMETIC: the child test runs with PATH = a private tool dir (helpers.sh
# TOOL_DIR) that contains no gcloud, and the "no gcloud" cases additionally pass
# REAL_GCLOUD= (set but empty: skips the `command -v gcloud` lookup, see
# test-flags-help.sh). A gcloud installed in /usr/bin (as on some CI images)
# therefore cannot change the outcome. A positive control shows that a gcloud
# that IS on PATH would be picked up, i.e. the isolation is what matters.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# run_flags_test [PATH_PREFIX=dir] [VAR=value]... : test-flags-help.sh with a
# hermetic PATH. TOOLS_SEARCH_PATH is forwarded so the child builds its own tool
# dir from the same place as this process.
run_flags_test() {
  local pathpfx=""
  if [[ "${1:-}" == PATH_PREFIX=* ]]; then
    pathpfx="${1#PATH_PREFIX=}:"
    shift
  fi
  OUT="$(env -i PATH="${pathpfx}${TOOL_DIR}" HOME="${TMPDIR:-/tmp}" \
    TOOLS_SEARCH_PATH="${TOOLS_SEARCH_PATH}" "$@" \
    bash "${HERE}/test-flags-help.sh" 2>&1)" && RC=0 || RC=$?
}

echo "the hermetic tool dir has no gcloud/kubectl/helm/curl/plugin"
leaked=""
for t in gcloud kubectl helm curl gke-gcloud-auth-plugin; do
  if [[ -e "${TOOL_DIR}/${t}" ]]; then leaked="${leaked} ${t}"; fi
done
if [[ -z "${leaked}" ]]; then _ok "TOOL_DIR contains none of them"; else _bad "TOOL_DIR leaks:${leaked}"; fi

echo "no gcloud, REQUIRE_TOOLS unset: loud SKIPPED, exit 0"
run_flags_test REAL_GCLOUD=/nonexistent/gcloud
assert_rc 0 "skip is not a failure by default"
assert_out_has "SKIPPED gcloud flag-existence check" "prints a SKIPPED line"
assert_out_has "NOT verified" "and says nothing was verified"
assert_out_has "1 skipped" "summary counts the skip"

echo "no gcloud, REQUIRE_TOOLS=1: FAIL"
run_flags_test REAL_GCLOUD=/nonexistent/gcloud REQUIRE_TOOLS=1
assert_rc 1 "skip becomes a failure"
assert_out_has "REQUIRE_TOOLS=1 and it cannot run" "says why"
assert_out_lacks "SKIPPED" "no SKIPPED line"

echo "REAL_GCLOUD set but empty (= no PATH lookup) behaves the same"
run_flags_test REAL_GCLOUD= REQUIRE_TOOLS=1
assert_rc 1 "REQUIRE_TOOLS=1 without gcloud fails"
run_flags_test REAL_GCLOUD=
assert_rc 0 "and is a skip without it"
assert_out_has "SKIPPED gcloud flag-existence check" "loud SKIPPED"

echo "gcloud not on the (hermetic) PATH at all behaves the same"
run_flags_test REQUIRE_TOOLS=1
assert_rc 1 "REQUIRE_TOOLS=1 with no gcloud on PATH fails"
run_flags_test
assert_rc 0 "and is a skip without it"

echo "the stub is never accepted as 'real gcloud'"
run_flags_test REAL_GCLOUD="${STUBS_DIR}/gcloud" REQUIRE_TOOLS=1
assert_rc 1 "pointing REAL_GCLOUD at the stub is refused"

echo "positive control: a gcloud that IS on PATH is picked up (so the isolation above matters)"
new_sandbox
mkdir -p "${SANDBOX}/fakebin"
printf '#!/usr/bin/env bash\nexit 0\n' >"${SANDBOX}/fakebin/gcloud"
chmod +x "${SANDBOX}/fakebin/gcloud"
run_flags_test PATH_PREFIX="${SANDBOX}/fakebin"
assert_out_lacks "SKIPPED gcloud flag-existence check" "a gcloud on PATH is used, not skipped"
cleanup_sandbox

echo "helper unit check"
SKIP=0
FAIL=0
REQUIRE_TOOLS=0 skip_or_fail "unit" "demo" >/dev/null
if [[ "${SKIP}" -eq 1 && "${FAIL}" -eq 0 ]]; then _ok "skip_or_fail counts a skip"; else _bad "skip_or_fail default"; fi
REQUIRE_TOOLS=1 skip_or_fail "unit" "demo" >/dev/null
if [[ "${FAIL}" -eq 1 ]]; then
  FAIL=0
  PASS=$((PASS + 1))
  printf '  ok   skip_or_fail fails under REQUIRE_TOOLS=1\n'
else
  _bad "skip_or_fail under REQUIRE_TOOLS=1 did not fail"
fi
SKIP=0 # the unit check's own skip is not a skipped test

finish
