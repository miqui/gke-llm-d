#!/usr/bin/env bash
# cluster-status.sh — read-only look at the cluster: control plane, node pool,
# and the nodes as kubectl sees them. Changes nothing; no --yes needed.
# Names: explicit env > state file written by cluster-up.sh > config.env.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--dry-run] [--ignore-state] [--help]

Show cluster ${CLUSTER_NAME} (control plane + node pool) and 'kubectl get nodes'.
Read-only.

  -n, --dry-run   print the commands as '+ cmd'; execute nothing (no network)
  -y, --yes       accepted for consistency; has no effect
      --ignore-state
                  do not read the state file (names from env / config.env only)
  -h, --help      show this help
EOF
}

main() {
  ACCEPT_IGNORE_STATE=true
  parse_common_args "$@"
  apply_state_file warn # read-only: a conflicting env => state file ignored, not fatal
  print_target_banner teardown
  if ! is_dry_run; then
    require_cmd gcloud
    require_cmd kubectl
    if auth_plugin_missing; then print_auth_plugin_warning; fi
    if ! resource_exists "${CLUSTER_NAME}" gcloud container clusters list \
      --project "${PROJECT_ID}" --zone "${ZONE}"; then
      die "cluster ${CLUSTER_NAME} not found in ${PROJECT_ID}/${ZONE} (run cluster-up.sh, or check the names: gcloud container clusters list --project ${PROJECT_ID})"
    fi
  fi

  step "control plane"
  run gcloud container clusters describe "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}" \
    --format "yaml(name,status,currentMasterVersion,releaseChannel.channel,privateClusterConfig,masterAuthorizedNetworksConfig,currentNodeCount)"

  step "node pool"
  run gcloud container node-pools describe "${NODE_POOL}" \
    --project "${PROJECT_ID}" \
    --cluster "${CLUSTER_NAME}" \
    --zone "${ZONE}" \
    --format "yaml(name,status,version,initialNodeCount,config.machineType,config.spot,config.labels)"

  # --context pins kubectl to this cluster even if another one is "current".
  step "nodes"
  # cluster-up.sh never reads the state file, so the command is printed with the
  # EFFECTIVE names (state file included) to hit the cluster checked above.
  if ! run kubectl --context "$(kube_context)" get nodes -o wide; then
    warn "kubectl failed. If it timed out, your egress IP probably changed and is no longer in the master authorized networks (see masterAuthorizedNetworksConfig above): re-run $(pinned_target_prefix)./scripts/cluster-up.sh --yes to add it, or set MASTER_AUTHORIZED_NETWORKS=<cidr>. If it reports an auth/exec-plugin error, install gke-gcloud-auth-plugin (see above). Otherwise refresh credentials: gcloud container clusters get-credentials ${CLUSTER_NAME} --project ${PROJECT_ID} --zone ${ZONE}"
    exit 1
  fi
}

main "$@"
