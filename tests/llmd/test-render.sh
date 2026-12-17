#!/usr/bin/env bash
# Renders the REAL model-server overlay (real `kubectl kustomize`, real upstream
# checkout) and asserts the contract from docs/DESIGN.md. Offline except for the
# one-time clone of the pinned upstream ref (skipped if it cannot be fetched).
#
# Runs in a sandbox copy of the repo so .cache/render.* never lands in the checkout;
# the upstream clone is shared through a symlink (or cloned fresh into the sandbox).
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

if ! command -v kubectl >/dev/null 2>&1; then
  skip "kubectl not installed (needed for 'kubectl kustomize')"
  finish
  exit
fi

# Where the upstream checkout comes from (ensure_upstream in helpers.sh): the
# run-wide UPSTREAM_CACHE (fetched once, with retries), else the real repo's
# .cache/llm-d when it is at the pinned commit, else a private fetch; if it
# cannot be had, SKIP (a FAILURE under REQUIRE_TOOLS=1).
if ! ensure_upstream; then
  skip "cannot fetch the pinned upstream commit (offline?)"
  finish
  exit
fi

head_sha="$(git -C "${UPSTREAM}" rev-parse HEAD)"
if [[ "${head_sha}" == "${PINNED_COMMIT}" ]]; then _ok "upstream checkout is the pinned commit"; else _bad "upstream checkout is the pinned commit (got ${head_sha})"; fi

# render [VAR=value ...] -> OUT: render through the same lib function llm-d-up.sh uses.
render() {
  new_sandbox
  mkdir -p "${SBX_REPO}/.cache"
  ln -s "${UPSTREAM}" "${SBX_REPO}/.cache/llm-d"
  OUT="$(env -i HOME="${SANDBOX}" TMPDIR="${SANDBOX}" PATH="$(dirname "$(command -v kubectl)"):/usr/bin:/bin" \
    "$@" bash -c ". '${SBX_REPO}/scripts/lib-llmd.sh' && llmd_render_modelserver" 2>&1)" && RC=0 || RC=$?
}

echo "overlay render with config.env defaults"
render
assert_rc 0 "kubectl kustomize succeeds"
assert_out_has "kind: Deployment" "renders a Deployment"
assert_out_has "name: optimized-baseline-cpu-vllm-decode" "Deployment name (upstream prefix kept)"
assert_out_has "  replicas: 3" "replicas: 3"
assert_out_has "        - Qwen/Qwen2.5-0.5B-Instruct" "serves the Qwen model (first vLLM arg)"
assert_out_has "- --max_model_len=4096" "max_model_len 4096"
assert_out_lacks "Llama" "no leftover Llama reference"
assert_out_lacks "HF_TOKEN" "no HF_TOKEN env var"
assert_out_lacks "secretKeyRef" "no secretKeyRef"
assert_out_lacks "llm-d-hf-token" "no HF token Secret name"
assert_out_has "requiredDuringSchedulingIgnoredDuringExecution" "REQUIRED pod anti-affinity"
assert_out_lacks "preferredDuringSchedulingIgnoredDuringExecution" "not merely preferred"
assert_out_has "topologyKey: kubernetes.io/hostname" "anti-affinity topology = node"
assert_out_has "image: docker.io/vllm/vllm-openai-cpu:v0.31.0" "image pinned to VLLM_CPU_TAG"
assert_out_lacks ":latest" "no floating tags"
assert_out_has "llm-d.ai/guide: optimized-baseline" "guide label (router selector contract)"
assert_out_has "llm-d.ai/model: Qwen2.5-0.5B-Instruct" "model label"
assert_out_has "llm-d.ai/role: decode" "role label retained from upstream"
assert_out_has "VLLM_CPU_KVCACHE_SPACE" "KV cache env present"
# multi-line assertions on a few fields
if printf '%s\n' "${OUT}" | grep -A1 'name: VLLM_CPU_KVCACHE_SPACE' | grep -q 'value: "4"'; then _ok "VLLM_CPU_KVCACHE_SPACE=4"; else _bad "VLLM_CPU_KVCACHE_SPACE=4" "${OUT}"; fi
if printf '%s\n' "${OUT}" | grep -A1 'name: VLLM_CPU_NUM_OF_RESERVED_CPU' | grep -q 'value: "1"'; then _ok "VLLM_CPU_NUM_OF_RESERVED_CPU=1"; else _bad "VLLM_CPU_NUM_OF_RESERVED_CPU=1" "${OUT}"; fi
if printf '%s\n' "${OUT}" | grep -A7 '^        resources:' | grep -c 'cpu: "5"' | grep -qx 2; then _ok "CPU request == limit == 5"; else _bad "CPU request == limit == 5" "${OUT}"; fi
if printf '%s\n' "${OUT}" | grep -A7 '^        resources:' | grep -c 'memory: 12Gi' | grep -qx 2; then _ok "memory request == limit == 12Gi"; else _bad "memory request == limit == 12Gi" "${OUT}"; fi
if printf '%s\n' "${OUT}" | grep -A4 'startupProbe:' | grep -q 'failureThreshold: 120'; then _ok "generous startupProbe (120 x 30s)"; else _bad "generous startupProbe" "${OUT}"; fi
assert_out_has "sizeLimit: 1Gi" "smaller /dev/shm"
assert_out_lacks "cpu: \"64\"" "upstream 64-vCPU sizing is gone"
# lib-llmd.sh's free-CPU preflight number must match the manifest it warns about.
lib_milli="$(bash -c ". '${REPO_ROOT}/scripts/lib-llmd.sh' && echo \"\${LLMD_REPLICA_CPU_MILLI}\"")"
if [[ "${lib_milli}" == "5000" ]]; then _ok "LLMD_REPLICA_CPU_MILLI (5000) matches the cpu request of 5"; else _bad "LLMD_REPLICA_CPU_MILLI matches the manifest (got ${lib_milli})"; fi
# ...and so must the router number it adds while the router is not installed yet:
# the sum of the cpu requests in manifests/router/cpu-lab.values.yaml.
router_milli="$(bash -c ". '${REPO_ROOT}/scripts/lib-llmd.sh' && awk '/^ *cpu: / {print \$2}' '${REPO_ROOT}/manifests/router/cpu-lab.values.yaml' | llmd_cpu_milli_sum")"
lib_router_milli="$(bash -c ". '${REPO_ROOT}/scripts/lib-llmd.sh' && echo \"\${LLMD_ROUTER_CPU_MILLI}\"")"
if [[ "${router_milli}" == "${lib_router_milli}" && "${router_milli}" != "0" ]]; then _ok "LLMD_ROUTER_CPU_MILLI (${lib_router_milli}) matches the router requests in cpu-lab.values.yaml"; else _bad "LLMD_ROUTER_CPU_MILLI matches cpu-lab.values.yaml (lib ${lib_router_milli}, values ${router_milli})"; fi

# Rollout strategy: fixed capacity (3 replicas, 1 per node, 5 CPU each) must not
# surge a 4th, unschedulable pod when the pod template changes.
strategy="$(printf '%s\n' "${OUT}" | awk '/^  strategy:/ {s = 1; print; next} s && /^    / {print; next} s {exit}')"
case "${strategy}" in
*"maxSurge: 0"*"maxUnavailable: 1"*"type: RollingUpdate"*) _ok "strategy: RollingUpdate maxSurge 0 / maxUnavailable 1" ;;
*) _bad "strategy: RollingUpdate maxSurge 0 / maxUnavailable 1" "${strategy:-<no strategy block>}" ;;
esac

# The Deployment selector is IMMUTABLE: it must hold only the stable role key, so
# changing MODEL/GUIDE_NAME later is accepted by the API server. The router
# finds pods by their llm-d.ai/guide POD label, so the template must carry it.
selector="$(printf '%s\n' "${OUT}" | awk '/^  selector:/ {s = 1; print; next} s && /^    / {print; next} s {exit}')"
DEFAULT_SELECTOR="${selector}"
if [[ "${selector}" == $'  selector:\n    matchLabels:\n      llm-d.ai/role: decode' ]]; then _ok "spec.selector is exactly {llm-d.ai/role: decode}"; else _bad "spec.selector is exactly {llm-d.ai/role: decode}" "${selector}"; fi
case "${selector}" in
*"llm-d.ai/guide"* | *"llm-d.ai/model"*) _bad "selector free of llm-d.ai/guide and llm-d.ai/model" "${selector}" ;;
*) _ok "selector free of llm-d.ai/guide and llm-d.ai/model" ;;
esac
tmpl_labels="$(printf '%s\n' "${OUT}" | awk '/^  template:/ {t = 1} t && /^      labels:/ {l = 1; next} l && /^        / {print; next} l {exit}')"
case "${tmpl_labels}" in
*"llm-d.ai/guide: optimized-baseline"*"llm-d.ai/model: Qwen2.5-0.5B-Instruct"*"llm-d.ai/role: decode"*) _ok "pod template carries llm-d.ai/guide + model + role (what the router matches)" ;;
*) _bad "pod template carries llm-d.ai/guide + model + role" "${tmpl_labels}" ;;
esac
affinity_sel="$(printf '%s\n' "${OUT}" | grep -A3 'labelSelector:')"
case "${affinity_sel}" in
*"llm-d.ai/role: decode"*) _ok "anti-affinity selects on llm-d.ai/role only" ;;
*) _bad "anti-affinity selects on llm-d.ai/role" "${affinity_sel}" ;;
esac
case "${affinity_sel}" in
*"llm-d.ai/guide"* | *"llm-d.ai/model"*) _bad "anti-affinity free of guide/model labels (survives a rollout with changed labels)" "${affinity_sel}" ;;
*) _ok "anti-affinity free of guide/model labels (survives a rollout with changed labels)" ;;
esac
cleanup_sandbox

echo "overlay render with overrides (MODEL_REPLICAS, MODEL, GUIDE_NAME, VLLM_CPU_TAG, VLLM_CPU_RESERVED_CPUS)"
render MODEL_REPLICAS=2 MODEL=acme/Tiny-Model GUIDE_NAME=blue VLLM_CPU_TAG=v9.9.9 VLLM_CPU_RESERVED_CPUS=2
assert_rc 0 "render succeeds"
assert_out_has "  replicas: 2" "replicas override"
assert_out_has "        - acme/Tiny-Model" "model override"
assert_out_lacks "Qwen/Qwen2.5-0.5B-Instruct" "old model gone"
assert_out_has "image: docker.io/vllm/vllm-openai-cpu:v9.9.9" "tag override"
assert_out_has "llm-d.ai/guide: blue" "guide label override"
assert_out_lacks "llm-d.ai/guide: optimized-baseline" "old guide label gone"
assert_out_has "llm-d.ai/model: Tiny-Model" "model label override"
if printf '%s\n' "${OUT}" | grep -A1 'name: VLLM_CPU_NUM_OF_RESERVED_CPU' | grep -q 'value: "2"'; then _ok "VLLM_CPU_RESERVED_CPUS=2 reaches the container env"; else _bad "VLLM_CPU_RESERVED_CPUS=2 reaches the container env" "${OUT}"; fi
if [[ "$(printf '%s\n' "${OUT}" | grep -c 'name: VLLM_CPU_NUM_OF_RESERVED_CPU')" == "1" ]]; then _ok "the reserved-CPU env var is not duplicated"; else _bad "the reserved-CPU env var is not duplicated"; fi
selector="$(printf '%s\n' "${OUT}" | awk '/^  selector:/ {s = 1; print; next} s && /^    / {print; next} s {exit}')"
if [[ "${selector}" == "${DEFAULT_SELECTOR}" ]]; then _ok "spec.selector IDENTICAL after changing MODEL and GUIDE_NAME (live Deployment can be updated)"; else _bad "spec.selector identical after changing MODEL and GUIDE_NAME" "${selector}"; fi
strategy="$(printf '%s\n' "${OUT}" | awk '/^  strategy:/ {s = 1; print; next} s && /^    / {print; next} s {exit}')"
case "${strategy}" in
*"maxSurge: 0"*) _ok "strategy survives overrides" ;;
*) _bad "strategy survives overrides" "${strategy}" ;;
esac
cleanup_sandbox

echo "overlay alone (no wrapper) is renderable and matches defaults"
new_sandbox
mkdir -p "${SBX_REPO}/.cache"
ln -s "${UPSTREAM}" "${SBX_REPO}/.cache/llm-d"
OUT="$(kubectl kustomize "${SBX_REPO}/manifests/modelserver-qwen-cpu" 2>&1)" && RC=0 || RC=$?
assert_rc 0 "kubectl kustomize manifests/modelserver-qwen-cpu"
assert_out_has "  replicas: 3" "replicas: 3 straight from the committed overlay"
cleanup_sandbox

finish
