#!/usr/bin/env bash
# llm-d-down.sh --yes against stub kubectl/helm: order, idempotency, safety.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

K="kubectl --context ${CTX}"
H="helm --kube-context ${CTX}"

echo "down after up: order"
new_sandbox
invoke llm-d-up.sh --yes
: >"${STUB_LOG}" # only look at what `down` does
invoke llm-d-down.sh --yes
assert_rc 0 "exit 0"
assert_log_order "ordering: helm uninstall -> delete model servers -> delete namespace" \
  "${H} status optimized-baseline" \
  "${H} uninstall optimized-baseline --namespace llm-d" \
  "${K} delete deployment,serviceaccount --namespace llm-d --selector llm-d.ai/guide=optimized-baseline" \
  "${K} delete namespace llm-d"
assert_log_has "--ignore-not-found" "deletes tolerate absence"
assert_log_has "delete namespace llm-d --ignore-not-found --wait=true --timeout=600s" "namespace delete has a --timeout"
assert_log_has "--timeout 600s" "helm uninstall has a --timeout"
assert_log_lacks "kubectl delete -f" "does not need the upstream clone"
assert_log_lacks "gateway-api-inference-extension" "CRDs are left in place"
assert_log_lacks "git " "no git involved in teardown"
assert_pinned_calls "EVERY kubectl/helm call is pinned to the kube-context"
assert_out_has "effective target:" "banner printed with --yes"
assert_out_has "kube-context : ${CTX}" "banner shows the kube-context"
assert_out_has "namespace    : llm-d" "banner shows the namespace"

echo "down again: idempotent (release already gone)"
: >"${STUB_LOG}"
invoke llm-d-down.sh --yes
assert_rc 0 "second down exits 0"
assert_log_lacks "${H} uninstall" "uninstall skipped when release is absent"
assert_log_has "${K} delete namespace llm-d --ignore-not-found" "namespace delete still tolerant"
assert_out_has "not found" "skip is reported"
assert_pinned_calls "pinned on the skip path too"
cleanup_sandbox

echo "down on a fresh cluster (nothing ever installed)"
new_sandbox
invoke llm-d-down.sh --yes
assert_rc 0 "exit 0 with nothing to delete"
assert_log_lacks "uninstall" "no uninstall"
cleanup_sandbox

echo "a REAL helm error is not 'release not found'"
new_sandbox
ENVX=(STUB_HELM_FAIL=1)
invoke llm-d-down.sh --yes
assert_rc 1 "helm status failing for another reason => exit 1"
assert_out_has "NOT continuing to delete the namespace" "says why it stopped"
assert_out_has "helm-stub: injected failure" "shows helm's own error"
assert_log_lacks "uninstall" "no uninstall attempted"
assert_log_lacks "${K} delete" "namespace and deployments untouched"
cleanup_sandbox

echo "overrides"
new_sandbox
ENVX=(NAMESPACE=lab GUIDE_NAME=blue LLMD_DELETE_TIMEOUT=90)
invoke llm-d-down.sh --yes
assert_rc 0 "exit 0"
assert_log_has "delete namespace lab --ignore-not-found --wait=true --timeout=90s" "LLMD_DELETE_TIMEOUT and NAMESPACE honoured"
assert_out_has "WARN: NAMESPACE='lab' differs from the config.env default 'llm-d'" "deviation warned"
assert_out_has "WARN: GUIDE_NAME='blue' differs" "deviation warned (release)"
cleanup_sandbox

echo "context safety"
new_sandbox
ENVX=(STUB_KUBECTL_CONTEXT=gke_other-project_europe-west1-b_prod)
invoke llm-d-down.sh --yes
assert_rc 1 "unexpected context refused"
assert_log_lacks "delete" "nothing deleted on wrong context"
assert_log_lacks "uninstall" "no uninstall on wrong context"
cleanup_sandbox

finish
