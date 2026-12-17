#!/usr/bin/env bash
# smoke-test.sh driver (host side) against stub kubectl: what it runs, in what
# order, and how it maps results to exit codes. The in-pod logic is covered by
# test-smoke-inpod.sh.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

K="kubectl --context ${CTX}"
IMAGE="cfmanteiga/alpine-bash-curl-jq@sha256:e09a3d5d52abb27830b44a2c279d09be66fad5bf476b3d02fb4a4a6125e377fc"

echo "happy path (--yes not needed: smoke test is non-mutating)"
if /bin/bash -n "${REPO_ROOT}/scripts/smoke-test.sh" 2>/dev/null; then _ok "parses under /bin/bash (3.2 on macOS)"; else _bad "parses under /bin/bash (3.2 on macOS)"; fi
new_sandbox
invoke smoke-test.sh
assert_rc 0 "exit 0 when the pod prints SMOKE_RESULT=PASS"
assert_log_order "ordering: context -> pod IPs -> run" \
  "kubectl config current-context" \
  "${K} get pods --namespace llm-d --selector llm-d.ai/guide=optimized-baseline,llm-d.ai/role=decode" \
  "${K} run smoke-curl-"
assert_log_has "--image=${IMAGE}" "uses CURL_TEST_IMAGE (pinned by digest, no :latest)"
assert_log_lacks ":latest" "no floating tag"
assert_log_has "--env=ROUTER=optimized-baseline-epp" "targets the router service optimized-baseline-epp"
assert_log_has "--env=MODEL=Qwen/Qwen2.5-0.5B-Instruct" "sends MODEL"
assert_log_has "--env=PODS=decode-a=10.0.0.1 decode-b=10.0.0.2 decode-c=10.0.0.3" "passes replica pod IPs to the in-pod script"
assert_log_has "--env=N=20" "20 spread requests by default"
assert_log_has "${K} delete pod smoke-curl-" "cleanup trap deletes the pod"
assert_pinned_calls "EVERY kubectl call is pinned to the kube-context"
assert_out_has "effective target:" "banner printed"
if grep -q '^curl ' "${STUB_LOG}"; then _bad "never curls from the host"; else _ok "never curls from the host"; fi
assert_log_lacks "git " "no git involved in the smoke test"
cleanup_sandbox

echo "failure mapping"
new_sandbox
ENVX=(STUB_RUN_OUTPUT=SMOKE_RESULT=FAIL)
invoke smoke-test.sh
assert_rc 1 "SMOKE_RESULT=FAIL => exit 1"
cleanup_sandbox
new_sandbox
ENVX=(STUB_RUN_OUTPUT=boom STUB_RUN_RC=1)
invoke smoke-test.sh
assert_rc 1 "kubectl failure without PASS marker => exit 1"
cleanup_sandbox
new_sandbox
ENVX=(STUB_RUN_OUTPUT=boom STUB_RUN_RC=0)
invoke smoke-test.sh
assert_rc 1 "exit 0 from kubectl but no PASS marker => still exit 1"
cleanup_sandbox
new_sandbox
ENVX=("STUB_PODS=")
invoke smoke-test.sh
assert_rc 1 "no Running replicas => exit 1"
assert_out_has "no Running model-server pods" "clear message"
assert_log_lacks "${K} run" "does not start the test pod"
cleanup_sandbox
new_sandbox
ENVX=(STUB_KUBECTL_CONTEXT=gke_other-project_europe-west1-b_prod)
invoke smoke-test.sh
assert_rc 1 "wrong context refused"
assert_log_lacks " run " "no pod started on wrong context"
cleanup_sandbox

echo "overrides"
new_sandbox
ENVX=(SMOKE_SPREAD_REQUESTS=6 SMOKE_REQUIRE_SPREAD=true NAMESPACE=lab GUIDE_NAME=blue)
invoke smoke-test.sh
assert_rc 0 "exit 0"
assert_log_has "--env=N=6" "SMOKE_SPREAD_REQUESTS"
assert_log_has "--env=REQUIRE_SPREAD=true" "SMOKE_REQUIRE_SPREAD"
assert_log_has "--env=ROUTER=blue-epp" "GUIDE_NAME"
assert_log_has "--namespace lab" "NAMESPACE"
assert_out_has "WARN: NAMESPACE='lab' differs" "deviation warned"
assert_pinned_calls "pinned with overrides too"
cleanup_sandbox

finish
