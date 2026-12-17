#!/usr/bin/env bash
# llm-d-up.sh — deploy the llm-d "Optimized Baseline" (standalone router) and
# 3 CPU vLLM replicas serving $MODEL onto the EXISTING GKE cluster.
#
# Steps (each is idempotent, so re-running is safe):
#   1. preflight        kubectl context (derived from the cluster state file if
#                       present) / GKE auth plugin / API reachable, selector,
#                       second-decode-Deployment and capacity checks
#   2. upstream clone   depth-1 fetch of llm-d at exactly $LLM_D_COMMIT
#   3. GAIE CRDs        Gateway API Inference Extension CRDs (InferencePool, ...)
#   4. namespace        $NAMESPACE
#   5. router           helm upgrade --install (standalone chart: EPP + Envoy)
#   6. model servers    kubectl apply of manifests/modelserver-qwen-cpu (via a render)
#   7. wait             until $MODEL_REPLICAS replicas are Ready
#
# Every kubectl/helm call is pinned to the kube-context shown in the banner.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-llmd.sh
# shellcheck source-path=SCRIPTDIR
. "${SCRIPT_DIR}/lib-llmd.sh"

# shellcheck disable=SC2329 # called from llmd_parse_args in lib-llmd.sh
usage() {
  cat <<'EOF'
Usage: scripts/llm-d-up.sh [-n|--dry-run] [-y|--yes] [-h|--help]

Deploy llm-d Optimized Baseline (standalone router) + CPU vLLM model servers.
Settings come from config.env (override by exporting the variable first; the
effective target and any deviation from the config.env defaults are printed).

  -n, --dry-run   print every command as "+ cmd"; execute nothing (no network)
  -y, --yes       required to actually change the cluster
  -h, --help      this text

Without --yes (and without --dry-run) the plan is printed and the exit code is 2.
EOF
}

llmd_parse_args "$@"
llmd_validate_config
llmd_require_yes
llmd_resolve_context

echo "llm-d layer plan: namespace=${NAMESPACE} release=${GUIDE_NAME} model=${MODEL} replicas=${MODEL_REPLICAS}"
echo "  upstream: ${LLM_D_REPO} @ ${LLM_D_COMMIT:0:12} (${LLM_D_REF})  router chart: ${ROUTER_STANDALONE_CHART}:${ROUTER_CHART_VERSION}"
llmd_banner

step "1/7 Preflight"
if is_dry_run; then
  note "would check: kubectl/helm/git on PATH, kubectl context == $(llmd_expected_context) (LLMD_EXPECT_CONTEXT=${LLMD_EXPECT_CONTEXT}), API reachable"
  note "would check: if the context starts with gke_, ${LLMD_AUTH_PLUGIN} is on PATH (else: install instructions) BEFORE the API-reachable check"
  note "would check: no existing ${LLMD_MODELSERVER_DEPLOY} with a different (immutable) selector -> else 'run llm-d-down.sh first'"
  note "would check: no OTHER Deployment in ${NAMESPACE} labelled llm-d.ai/role=decode (selector + anti-affinity would collide)"
  note "would check (warn only): >= ${MODEL_REPLICAS} Ready nodes labelled ${LLMD_NODE_SELECTOR}, each with $((LLMD_REPLICA_CPU_MILLI / 1000)) CPU unrequested (+$(llmd_fmt_cpu "${LLMD_ROUTER_CPU_MILLI}") for the router pod until it is installed)"
else
  llmd_preflight kubectl helm git
  llmd_check_existing_selector
  llmd_check_decode_collision
  llmd_check_capacity
fi

step "2/7 Pinned upstream llm-d checkout"
llmd_ensure_clone

step "3/7 Gateway API Inference Extension CRDs (${GAIE_VERSION})"
run kubectl --context "${LLMD_CTX}" apply -f "https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/${GAIE_VERSION}/v1-manifests.yaml"
# `apply` returns before the API server serves the new CRD; the router chart
# creates an InferencePool right away and would race it.
run kubectl --context "${LLMD_CTX}" wait --for condition=Established "crd/${LLMD_GAIE_CRD}" --timeout=120s

step "4/7 Namespace ${NAMESPACE}"
# create --dry-run=client renders the manifest locally; apply makes it idempotent.
run_pipe kubectl --context "${LLMD_CTX}" create namespace "${NAMESPACE}" --dry-run=client -o yaml '|' kubectl --context "${LLMD_CTX}" apply -f -

step "5/7 llm-d router (helm release ${GUIDE_NAME})"
# Values are layered left to right (later wins):
#   upstream base  -> upstream optimized-baseline  -> our lab sizing
# --set-string keeps the router's selector in sync with the pod labels even if
# GUIDE_NAME is overridden (the `\.` escapes the dot inside the label key).
run helm --kube-context "${LLMD_CTX}" upgrade --install "${GUIDE_NAME}" "${ROUTER_STANDALONE_CHART}" \
  --version "${ROUTER_CHART_VERSION}" \
  --namespace "${NAMESPACE}" \
  -f "${LLMD_ROUTER_BASE_VALUES}" \
  -f "${LLMD_ROUTER_GUIDE_VALUES}" \
  -f "${LLMD_ROUTER_LAB_VALUES}" \
  --set-string "router.modelServers.matchLabels.llm-d\\.ai/guide=${GUIDE_NAME}"

step "6/7 Model servers (${MODEL_REPLICAS} x vLLM CPU, one per node)"
# A private directory per invocation (two deployments from one checkout must
# not share a wrapper); dry-run only prints the would-be path, creates nothing.
render_dir="${LLMD_RENDER_PREFIX}.XXXXXX"
note "generate ${render_dir#"${LLMD_ROOT}"/}/kustomization.yaml (config.env values layered over manifests/modelserver-qwen-cpu)"
if ! is_dry_run; then
  llmd_write_render_layer
  render_dir="${LLMD_RENDER_DIR}"
fi
run_pipe kubectl --context "${LLMD_CTX}" kustomize "${render_dir}" '|' kubectl --context "${LLMD_CTX}" apply --namespace "${NAMESPACE}" -f -

step "7/7 Wait for readiness (timeout ${LLMD_READY_TIMEOUT}s)"
cat >&2 <<EOF
First start is slow: each node pulls the vLLM CPU image (several GB) and then
downloads ${MODEL} from huggingface.co through Cloud NAT. Watch it in another
terminal:   kubectl --context ${LLMD_CTX} get pods -n ${NAMESPACE} -o wide -w
            kubectl --context ${LLMD_CTX} logs -n ${NAMESPACE} -l $(llmd_pod_selector) -f --tail=20
EOF
if is_dry_run; then
  run kubectl --context "${LLMD_CTX}" rollout status "deployment/${GUIDE_NAME}-epp" --namespace "${NAMESPACE}" --timeout "${LLMD_READY_TIMEOUT}s"
  run kubectl --context "${LLMD_CTX}" rollout status "deployment/${LLMD_MODELSERVER_DEPLOY}" --namespace "${NAMESPACE}" --timeout "${LLMD_READY_TIMEOUT}s"
else
  # `rollout status` blocks until the Deployment is fully available. We call it
  # in slices of LLMD_POLL_INTERVAL so a progress table is printed regularly,
  # until LLMD_READY_TIMEOUT is exhausted.
  wait_ready() {
    local deploy="$1" started now elapsed slice
    started="$(date +%s)"
    while true; do
      now="$(date +%s)"
      elapsed=$((now - started))
      if ((elapsed >= LLMD_READY_TIMEOUT)); then
        warn "timed out after ${elapsed}s waiting for ${deploy}"
        kubectl --context "${LLMD_CTX}" get pods --namespace "${NAMESPACE}" -o wide >&2 || true
        warn "diagnose: kubectl --context ${LLMD_CTX} describe pods -n ${NAMESPACE} -l $(llmd_pod_selector) | tail -40"
        warn "  Pending + 'didn't match pod anti-affinity' => fewer nodes than replicas"
        warn "  Pending + 'Insufficient cpu'               => nodes too small / other pods in the way"
        return 1
      fi
      slice="${LLMD_POLL_INTERVAL}"
      ((slice > LLMD_READY_TIMEOUT - elapsed)) && slice=$((LLMD_READY_TIMEOUT - elapsed))
      ((slice < 1)) && slice=1
      if kubectl --context "${LLMD_CTX}" rollout status "deployment/${deploy}" --namespace "${NAMESPACE}" --timeout "${slice}s" >&2; then
        return 0
      fi
      log "still waiting for ${deploy} (${elapsed}s elapsed):"
      kubectl --context "${LLMD_CTX}" get pods --namespace "${NAMESPACE}" -o wide --no-headers >&2 || true
      # rollout status normally blocks for the whole slice; if it failed fast
      # (e.g. object not created yet) don't hammer the API server.
      sleep 2
    done
  }
  wait_ready "${GUIDE_NAME}-epp"
  wait_ready "${LLMD_MODELSERVER_DEPLOY}"
fi

llmd_finish_plan

step "Done"
is_dry_run || log "llm-d is up. Next: scripts/smoke-test.sh"
