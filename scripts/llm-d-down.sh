#!/usr/bin/env bash
# llm-d-down.sh — remove everything llm-d-up.sh created in the cluster:
#   1. helm release (router: EPP, Envoy, InferencePool, RBAC incl. cluster-scoped)
#   2. model-server Deployment + ServiceAccount (selected by label)
#   3. namespace $NAMESPACE
# The Gateway API Inference Extension CRDs are cluster-wide and are LEFT in
# place (other releases may use them; they vanish with the cluster).
# Idempotent: pieces that are already gone are skipped. Needs only kubectl and
# helm (no upstream checkout, no git). Every call is pinned to the kube-context
# shown in the banner.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-llmd.sh
# shellcheck source-path=SCRIPTDIR
. "${SCRIPT_DIR}/lib-llmd.sh"

# shellcheck disable=SC2329 # called from llmd_parse_args in lib-llmd.sh
usage() {
  cat <<'EOF'
Usage: scripts/llm-d-down.sh [-n|--dry-run] [-y|--yes] [-h|--help]

Uninstall the llm-d router, delete the model servers and the namespace.
(This does NOT delete the GKE cluster: use scripts/cluster-down.sh for that.)

  -n, --dry-run   print every command as "+ cmd"; execute nothing (no network)
  -y, --yes       required to actually delete
  -h, --help      this text

Without --yes (and without --dry-run) the plan is printed and the exit code is 2.
EOF
}

llmd_parse_args "$@"
llmd_validate_config
llmd_require_yes
llmd_resolve_context

echo "llm-d teardown plan: namespace=${NAMESPACE} release=${GUIDE_NAME} (CRDs are kept)"
llmd_banner

step "1/4 Preflight"
if is_dry_run; then
  note "would check: kubectl/helm on PATH, kubectl context == $(llmd_expected_context) (LLMD_EXPECT_CONTEXT=${LLMD_EXPECT_CONTEXT}), API reachable"
  note "would check: if the context starts with gke_, ${LLMD_AUTH_PLUGIN} is on PATH (else: install instructions) BEFORE the API-reachable check"
else
  llmd_preflight kubectl helm
fi

step "2/4 Uninstall router release ${GUIDE_NAME}"
# `helm status` succeeds only if the release exists. Only "release: not found"
# means "already gone"; any other failure (auth, network, API error) must stop
# here — carrying on to delete the namespace could orphan the release's
# cluster-scoped objects (ClusterRole/Binding).
if is_dry_run; then
  run helm --kube-context "${LLMD_CTX}" uninstall "${GUIDE_NAME}" --namespace "${NAMESPACE}" --wait --timeout "${LLMD_DELETE_TIMEOUT}s"
else
  status_rc=0
  status_out="$(helm --kube-context "${LLMD_CTX}" status "${GUIDE_NAME}" --namespace "${NAMESPACE}" 2>&1)" || status_rc=$?
  if ((status_rc == 0)); then
    run helm --kube-context "${LLMD_CTX}" uninstall "${GUIDE_NAME}" --namespace "${NAMESPACE}" --wait --timeout "${LLMD_DELETE_TIMEOUT}s"
  elif [[ "${status_out}" == *"release: not found"* ]]; then
    log "helm release ${GUIDE_NAME} not found in ${NAMESPACE}; skipping"
  else
    die "helm status ${GUIDE_NAME} failed (not a plain 'release not found'); NOT continuing to delete the namespace:
       ${status_out}"
  fi
fi

step "3/4 Delete model servers"
# Label-based (not a re-render of the overlay) so teardown works without the
# upstream clone and also cleans up after a changed MODEL_REPLICAS/MODEL.
# --ignore-not-found makes it a no-op when the namespace is already gone.
run kubectl --context "${LLMD_CTX}" delete deployment,serviceaccount --namespace "${NAMESPACE}" \
  --selector "llm-d.ai/guide=${GUIDE_NAME}" --ignore-not-found --wait=true --timeout="${LLMD_DELETE_TIMEOUT}s"

step "4/4 Delete namespace ${NAMESPACE}"
run kubectl --context "${LLMD_CTX}" delete namespace "${NAMESPACE}" --ignore-not-found --wait=true --timeout="${LLMD_DELETE_TIMEOUT}s"

llmd_finish_plan

step "Done"
is_dry_run || log "llm-d removed. The cluster itself is still running (and billing): scripts/cluster-down.sh"
