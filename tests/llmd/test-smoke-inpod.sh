#!/usr/bin/env bash
# Exercises the script that runs INSIDE the smoke-test pod, on this machine,
# against a fake `curl` (tests/llmd/inpod-stubs/curl) that emulates the router
# and per-replica vLLM /metrics. Proves the parsing/arithmetic/exit logic; it
# does NOT prove the real vLLM metric names (that needs a live cluster).
# Needs jq (present in the real test pod image too); skipped otherwise.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# Resolve jq NOW, before the in-pod run clears the environment (`env -i`): jq
# may live outside the fixed system PATH given to the in-pod run (Homebrew:
# /opt/homebrew/bin, /usr/local/bin), where the prerequisite check finds it but
# the cleared PATH would not.
jq_bin="$(command -v jq 2>/dev/null || true)"
if [[ -z "${jq_bin}" ]]; then
  skip "jq not installed on this machine"
  finish
  exit
fi
case "${jq_bin}" in
/*) ;;
*) jq_bin="$(cd "$(dirname "${jq_bin}")" && pwd)/$(basename "${jq_bin}")" ;;
esac

# Pull the heredoc body out of smoke-test.sh (between <<'INPOD' and INPOD).
script_file="$(mktemp "${TMPDIR:-/tmp}/inpod.XXXXXX")"
# Private tool dir holding ONLY a jq symlink: exposes jq without exposing
# anything else that lives next to it (e.g. a real curl in /opt/homebrew/bin).
tool_dir="$(mktemp -d "${TMPDIR:-/tmp}/inpod-tools.XXXXXX")"
ln -s "${jq_bin}" "${tool_dir}/jq"
trap 'rm -rf "${script_file}" "${tool_dir}"; cleanup_sandbox' EXIT
sed -n "/<<'INPOD'/,/^INPOD\$/p" "${SMOKE_SRC:-${REPO_ROOT}/scripts/smoke-test.sh}" | sed '1d;$d' >"${script_file}"
[[ -s "${script_file}" ]] || {
  _bad "extracted the in-pod script"
  finish
  exit
}

# inpod [VAR=value ...] -> OUT, RC
# PATH: the curl stub first (must win over any real curl), then the private jq
# dir, then the system dirs. LLMD_INPOD_SYSTEM_PATH lets test-smoke-inpod-path.sh
# simulate a machine whose system dirs have no jq.
inpod() {
  new_sandbox
  OUT="$(env -i HOME="${SANDBOX}" TMPDIR="${SANDBOX}" \
    PATH="${LLMD_TESTS_DIR}/inpod-stubs:${tool_dir}:${LLMD_INPOD_SYSTEM_PATH:-/usr/bin:/bin}" \
    FAKE_DIR="${SANDBOX}/fake" \
    ROUTER=optimized-baseline-epp MODEL=Qwen/Qwen2.5-0.5B-Instruct \
    PODS="decode-a=10.0.0.1 decode-b=10.0.0.2 decode-c=10.0.0.3" \
    N=20 REQUIRE_SPREAD=false SETTLE=0 \
    "$@" bash "${script_file}" 2>&1)" && RC=0 || RC=$?
}

echo "in-pod script: healthy, spread across replicas"
inpod
assert_rc 0 "exit 0"
assert_out_has "OK: model list contains Qwen/Qwen2.5-0.5B-Instruct" "GET /v1/models checked"
assert_out_has "response text:  Paris." "completion text printed"
assert_out_has "latency 0.500s" "latency printed from curl (3 decimals)"
assert_out_has "requests OK: 20/20" "20 concurrent requests succeeded"
assert_out_has "decode-a" "per-replica table lists decode-a"
assert_out_has "SPREAD: OK" "spread detected across >=2 replicas"
assert_out_has "SMOKE_RESULT=PASS" "PASS marker"
# the three 'served' deltas must add up to the 20 requests (counter parsing)
total="$(printf '%s\n' "${OUT}" | awk '/^decode-[abc] / {s += $NF} END {print s + 0}')"
if [[ "${total}" == "20" ]]; then _ok "per-replica deltas sum to 20"; else _bad "per-replica deltas sum to 20 (got ${total})" "${OUT}"; fi
cleanup_sandbox

echo "in-pod script: all traffic on one replica"
inpod FAKE_ALL_TO=1
assert_rc 0 "only a WARN by default"
assert_out_has "SPREAD: WARN only 1 replica" "warning shown"
assert_out_has "SMOKE_RESULT=PASS" "still PASS"
cleanup_sandbox
inpod FAKE_ALL_TO=1 REQUIRE_SPREAD=true
assert_rc 1 "REQUIRE_SPREAD=true => failure"
assert_out_has "SMOKE_RESULT=FAIL" "FAIL marker"
cleanup_sandbox

echo "in-pod script: metrics unreadable"
inpod FAKE_NO_METRICS=1
assert_rc 0 "UNKNOWN spread is not a failure by default"
assert_out_has "SPREAD: UNKNOWN" "reports UNKNOWN instead of guessing"
cleanup_sandbox
inpod FAKE_NO_METRICS=1 REQUIRE_SPREAD=true
assert_rc 1 "UNKNOWN + REQUIRE_SPREAD => failure"
cleanup_sandbox

echo "in-pod script: curl time_total anomaly (curl 7.55 on emulated amd64 adds 2^32 us = 4294.967296 s)"
inpod FAKE_TIME_OFFSET=4294.967296
assert_rc 0 "request itself is fine => exit 0"
assert_out_lacks "4299" "bogus 4299 s never shown as latency"
assert_out_has 'curl reported "4295.467296"' "completion: wall clock used, curl's value disclosed"
assert_out_has 'curl reported "4294.979296"' "models: wall clock used, curl's value disclosed"
assert_out_has "SMOKE_RESULT=PASS" "anomalous timing does not fail the test"
cleanup_sandbox
inpod FAKE_TIME_OFFSET=4294.967296 UPTIME_FILE=/nonexistent
assert_out_lacks "4299" "date +%s fallback clock: bogus latency still never shown"
assert_out_has "wall clock; curl reported" "date +%s fallback clock used"
cleanup_sandbox
inpod FAKE_TIME_TOTAL=
assert_rc 0 "empty time_total => still exit 0"
assert_out_has '(wall clock; curl reported "")' "empty time_total falls back to wall clock"
cleanup_sandbox
inpod FAKE_TIME_TOTAL=4,297
assert_out_has 'curl reported "4,297"' "non-decimal time_total (locale comma) falls back to wall clock"
assert_out_lacks "latency 4,297" "garbage never printed as latency"
cleanup_sandbox

echo "in-pod script: failures"
inpod 'FAKE_MODELS_BODY={"data":[{"id":"other/model"}]}'
assert_rc 1 "model missing from /v1/models => exit 1"
assert_out_has "not listed" "reason printed"
cleanup_sandbox
inpod FAKE_HTTP_CODE=503
assert_rc 1 "HTTP 503 from completions => exit 1"
assert_out_has "SMOKE_RESULT=FAIL" "FAIL marker"
cleanup_sandbox

finish
