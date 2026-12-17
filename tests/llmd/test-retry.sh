#!/usr/bin/env bash
# The retry helper used for every network operation in the llmd tests (github.com
# fetch, ghcr.io chart pull), and its use by the pinned-upstream fetch:
#   * transient failure (fails twice, then works) => retried, succeeds;
#   * persistent failure => still fails after exactly RETRY_ATTEMPTS tries
#     (and under REQUIRE_TOOLS=1 the caller's skip() turns that into a FAILURE);
#   * the fetch is shared (one fetch per run) through UPSTREAM_CACHE.
# No network: git is the stub in tests/llmd/stubs.
# (The (...) subshells below isolate PATH/STUB_* on purpose.)
# shellcheck disable=SC2030,SC2031
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

export RETRY_DELAY=0 # no real sleeping in the tests

tmp="$(mktemp -d "${TMPDIR:-/tmp}/llmd-retry.XXXXXX")"
trap 'rm -rf "${tmp}"; cleanup_all' EXIT

# A command that fails its first $FAIL_FIRST calls, then succeeds; counts calls.
cat >"${tmp}/flaky" <<'EOF'
#!/usr/bin/env bash
n=0
[ ! -f "${FLAKY_COUNT}" ] || n="$(cat "${FLAKY_COUNT}")"
n=$((n + 1))
printf '%s' "${n}" >"${FLAKY_COUNT}"
if [ "${n}" -le "${FAIL_FIRST}" ]; then
  echo "flaky: failing call ${n}" >&2
  exit 7
fi
echo "flaky: ok on call ${n}"
EOF
chmod +x "${tmp}/flaky"
export FLAKY_COUNT="${tmp}/count"
calls() { cat "${FLAKY_COUNT}" 2>/dev/null || echo 0; }

echo "retry_net: fails twice, then succeeds"
rm -f "${FLAKY_COUNT}"
FAIL_FIRST=2 retry_net "flaky" "${tmp}/flaky" >"${tmp}/out" 2>"${tmp}/err" && RC=0 || RC=$?
OUT="$(cat "${tmp}/out" "${tmp}/err")"
assert_rc 0 "succeeds on the 3rd attempt"
if [[ "$(calls)" == "3" ]]; then _ok "exactly 3 calls"; else _bad "exactly 3 calls (got $(calls))"; fi
assert_out_has "flaky: ok on call 3" "stdout of the successful attempt passes through"
assert_out_has "retry: flaky failed (attempt 1/3, rc=7)" "first failure is announced"
assert_out_has "retry: flaky failed (attempt 2/3, rc=7)" "second failure is announced"

echo "retry_net: succeeds immediately => one call, no chatter"
rm -f "${FLAKY_COUNT}"
FAIL_FIRST=0 retry_net "flaky" "${tmp}/flaky" >"${tmp}/out" 2>"${tmp}/err" && RC=0 || RC=$?
OUT="$(cat "${tmp}/err")"
assert_rc 0 "ok"
if [[ "$(calls)" == "1" ]]; then _ok "exactly 1 call"; else _bad "exactly 1 call (got $(calls))"; fi
if [[ -z "${OUT}" ]]; then _ok "no retry messages"; else _bad "no retry messages" "${OUT}"; fi

echo "retry_net: persistent failure => gives up after 3 attempts with the last rc"
rm -f "${FLAKY_COUNT}"
FAIL_FIRST=99 retry_net "flaky" "${tmp}/flaky" >"${tmp}/out" 2>"${tmp}/err" && RC=0 || RC=$?
OUT="$(cat "${tmp}/err")"
assert_rc 7 "returns the command's own exit code"
if [[ "$(calls)" == "3" ]]; then _ok "exactly 3 calls (not more)"; else _bad "exactly 3 calls (got $(calls))"; fi
assert_out_has "failed after 3 attempt(s) (rc=7)" "final failure is announced"

echo "retry_net: RETRY_ATTEMPTS is honoured; backoff grows with the attempt number"
rm -f "${FLAKY_COUNT}"
RETRY_ATTEMPTS=5 FAIL_FIRST=99 retry_net "flaky" "${tmp}/flaky" >"${tmp}/out" 2>"${tmp}/err" && RC=0 || RC=$?
if [[ "$(calls)" == "5" ]]; then _ok "RETRY_ATTEMPTS=5 => 5 calls"; else _bad "RETRY_ATTEMPTS=5 => 5 calls (got $(calls))"; fi
rm -f "${FLAKY_COUNT}"
OUT="$(RETRY_DELAY=3 FAIL_FIRST=99 retry_net "flaky" "${tmp}/flaky" 2>&1 >/dev/null || true)"
assert_out_has "sleeping 3s" "first backoff = RETRY_DELAY"
assert_out_has "sleeping 6s" "second backoff = 2 x RETRY_DELAY"

echo "fetch_pinned_upstream: transient git failure (stub git fails the first 6 fetches = 2 whole attempts, fallback included) is retried"
new_sandbox
(
  export PATH="${STUBS_PATH}:${PATH}" STUB_LOG="${STUB_LOG}" STUB_STATE="${STUB_STATE}" STUB_GIT_FETCH_FAIL_COUNT=6
  fetch_pinned_upstream "${SANDBOX}/up" >"${SANDBOX}/o" 2>&1
) && RC=0 || RC=$?
OUT="$(cat "${SANDBOX}/o")"
assert_rc 0 "fetch succeeds on the 3rd attempt"
assert_log_count "fetch --quiet --depth 1 origin ${PINNED_COMMIT}" 3 "the SHA fetch ran once per attempt (3)"
assert_log_count "remote add origin" 3 "each attempt started from a clean directory (stub git rejects a second 'remote add')"
if [[ -d "${SANDBOX}/up/guides" ]]; then _ok "checkout present"; else _bad "checkout present"; fi
cleanup_sandbox

echo "fetch_pinned_upstream: persistent failure still fails (3 attempts)"
new_sandbox
(
  export PATH="${STUBS_PATH}:${PATH}" STUB_LOG="${STUB_LOG}" STUB_STATE="${STUB_STATE}" STUB_GIT_FETCH_FAIL=1
  fetch_pinned_upstream "${SANDBOX}/up" >"${SANDBOX}/o" 2>&1
) && RC=0 || RC=$?
OUT="$(cat "${SANDBOX}/o")"
if [[ "${RC}" -ne 0 ]]; then _ok "returns non-zero"; else _bad "returns non-zero"; fi
assert_log_count "fetch --quiet --depth 1 origin ${PINNED_COMMIT}" 3 "tried exactly 3 times"
assert_out_has "failed after 3 attempt(s)" "reported"
cleanup_sandbox

echo "ensure_upstream: one fetch per run, shared through UPSTREAM_CACHE"
new_sandbox
export UPSTREAM_CACHE="${SANDBOX}/shared"
mkdir -p "${UPSTREAM_CACHE}"
(
  export PATH="${STUBS_PATH}:${PATH}" STUB_LOG="${STUB_LOG}" STUB_STATE="${STUB_STATE}"
  ensure_upstream --no-local && first="${UPSTREAM}"
  ensure_upstream --no-local && second="${UPSTREAM}"
  [[ "${first}" == "${UPSTREAM_CACHE}/llm-d" && "${second}" == "${first}" ]]
) >"${SANDBOX}/o" 2>&1 && RC=0 || RC=$?
OUT="$(cat "${SANDBOX}/o")"
assert_rc 0 "both calls resolve to \${UPSTREAM_CACHE}/llm-d"
assert_log_count "fetch --quiet --depth 1 origin ${PINNED_COMMIT}" 1 "fetched exactly once for two requests"
unset UPSTREAM_CACHE
cleanup_sandbox

echo "ensure_upstream: no UPSTREAM_CACHE => a private temp cache, removed again by cleanup_all"
new_sandbox
(
  export PATH="${STUBS_PATH}:${PATH}" STUB_LOG="${STUB_LOG}" STUB_STATE="${STUB_STATE}"
  unset UPSTREAM_CACHE
  ensure_upstream --no-local || exit 1
  own="${UPSTREAM_OWN_CACHE}"
  [[ -d "${own}/llm-d/guides" ]] || exit 2
  cleanup_all
  [[ ! -e "${own}" ]] || exit 3
) >"${tmp}/o" 2>&1 && RC=0 || RC=$?
OUT="$(cat "${tmp}/o")"
assert_rc 0 "private cache created, used and removed"
cleanup_sandbox

echo "REQUIRE_TOOLS=1: a persistent network failure FAILS (skip() is a failure), a transient one does not"
out="$(REQUIRE_TOOLS=1 bash -c ". '${LLMD_TESTS_DIR}/helpers.sh'; skip 'cannot fetch (offline?)'; finish" 2>&1)" && RC=0 || RC=$?
OUT="${out}"
assert_rc 1 "skip() under REQUIRE_TOOLS=1 exits non-zero"
assert_out_has "required test skipped (REQUIRE_TOOLS=1): cannot fetch (offline?)" "reported as a failed test"
out="$(REQUIRE_TOOLS='' bash -c ". '${LLMD_TESTS_DIR}/helpers.sh'; skip 'cannot fetch (offline?)'; finish" 2>&1)" && RC=0 || RC=$?
OUT="${out}"
assert_rc 0 "without REQUIRE_TOOLS the same skip is only a SKIP line"
assert_out_has "SKIP cannot fetch" "printed as SKIP"

finish
