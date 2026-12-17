#!/usr/bin/env bash
# --dry-run: exit 0, print `+ cmd` lines, and execute NOTHING (zero kubectl /
# helm / git / curl calls, no .cache created, works even with no tools on PATH).
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

for script in llm-d-up.sh llm-d-down.sh smoke-test.sh; do
  for flag in --dry-run -n; do
    echo "${script} ${flag}"
    new_sandbox
    invoke "${script}" "${flag}"
    assert_rc 0 "exit 0"
    assert_log_empty "zero kubectl/helm/git/curl invocations"
    assert_out_has "+ kubectl" "prints '+ kubectl ...' lines"
    if [[ -e "${SBX_REPO}/.cache" ]]; then _bad "no .cache created in dry-run"; else _ok "no .cache created in dry-run"; fi
    cleanup_sandbox
  done

  echo "${script} --dry-run with NO tools on PATH"
  new_sandbox
  INVOKE_PATH="/usr/bin:/bin"
  invoke "${script}" --dry-run
  assert_rc 0 "dry-run needs none of kubectl/helm/git installed"
  cleanup_sandbox
done

echo "llm-d-up.sh --dry-run content"
new_sandbox
ENVX=(NAMESPACE=lab MODEL_REPLICAS=2 GUIDE_NAME=blue)
invoke llm-d-up.sh --dry-run
assert_out_has "+ git init --quiet ${SBX_REPO}/.cache/llm-d" "checkout is created with git init (not a branch-tip clone)"
assert_out_has "fetch --quiet --depth 1 origin e7732dc910d4becb731f73c6a4ed6e4c582221db" "fetches exactly LLM_D_COMMIT at depth 1"
assert_out_lacks "git clone" "no 'git clone --branch' (branch tips move)"
assert_out_has "gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml" "GAIE CRDs from GAIE_VERSION"
assert_out_has "wait --for condition=Established crd/inferencepools.inference.networking.k8s.io" "waits for the CRD to be Established"
assert_out_has "helm --kube-context ${CTX} upgrade --install blue oci://ghcr.io/llm-d/charts/llm-d-router-standalone --version v1.0.0 --namespace lab" "helm release/namespace honour overrides, context pinned"
assert_out_has "kubectl --context ${CTX} apply --namespace lab -f -" "overlay applied into the namespace"
assert_out_has "deployment/blue-epp" "waits for the router"
assert_out_lacks "--yes" "dry-run does not nag about --yes"
assert_out_has "effective target:" "banner printed in dry-run"
assert_out_has "WARN: NAMESPACE='lab' differs from the config.env default 'llm-d'" "deviation warned in dry-run"
assert_out_has "would check (warn only)" "capacity preflight announced, not executed"
if printf '%s\n' "${OUT}" | grep -E '^\+ (kubectl|helm) ' | grep -vE '^\+ kubectl --context [^ ]+ |^\+ helm --kube-context [^ ]+ ' | grep -q .; then
  _bad "every printed kubectl/helm command is context-pinned" "${OUT}"
else
  _ok "every printed kubectl/helm command is context-pinned"
fi
cleanup_sandbox

echo "llm-d-up.sh --dry-run with LLMD_EXPECT_CONTEXT=any"
new_sandbox
ENVX=(LLMD_EXPECT_CONTEXT=any)
invoke llm-d-up.sh --dry-run
assert_out_has "--context '<current-context>'" "placeholder context shown (dry-run never asks kubectl)"
assert_log_empty "still zero calls"
cleanup_sandbox

echo "llm-d-down.sh --dry-run content"
new_sandbox
invoke llm-d-down.sh --dry-run
assert_out_has "+ helm --kube-context ${CTX} uninstall optimized-baseline --namespace llm-d" "uninstall printed (no probe in dry-run)"
assert_out_has "+ kubectl --context ${CTX} delete namespace llm-d" "namespace delete printed"
assert_out_has "--timeout=600s" "deletes are bounded by a timeout"
cleanup_sandbox

finish
