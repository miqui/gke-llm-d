#!/usr/bin/env bash
# cluster-down.sh — delete everything cluster-up.sh created, in reverse order:
#   GKE cluster (and its node pools) -> Cloud NAT -> Cloud Router -> subnet -> VPC
# Resources that are already gone are skipped, so it is safe to re-run after a
# partial failure. APIs are left enabled (enabling is free).
#
# Names: explicit env > the state file written by cluster-up.sh > config.env
# defaults (see lib.sh) - but an explicit value that DIFFERS from the recorded
# one aborts (exit 2) unless --ignore-state, so a delete never runs against a
# hybrid of two sources. If NOTHING matches, this script says so loudly and
# lists the project's clusters instead of claiming success. If a delete after
# the cluster fails (typically the subnet / VPC), it prints commands to inspect
# what is left and exits 1.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--dry-run] [--yes] [--ignore-state] [--help]

Delete the GKE cluster, Cloud NAT, Cloud Router, subnet and VPC created by
cluster-up.sh. Destructive: requires --yes.

  -n, --dry-run   print every command as '+ cmd'; execute nothing (no network)
  -y, --yes       confirm the deletion
      --ignore-state
                  do not read the state file; target exactly the names from
                  the environment / config.env
  -h, --help      show this help

Names come from: exported env vars > ${CLUSTER_STATE_FILE} (written by
cluster-up.sh) > config.env defaults. An exported variable that DIFFERS from
the recorded name makes this script refuse (exit 2): unset it, or pass
--ignore-state. The effective target is always printed.
EOF
}

plan_text() {
  cat <<EOF
cluster-down.sh will DELETE (skipping what is already absent) in project ${PROJECT_ID}:
  1. GKE cluster   ${CLUSTER_NAME} (${ZONE}) including node pool ${NODE_POOL} and everything running in it
  2. Cloud NAT     ${NAT_NAME} (router ${ROUTER_NAME}, ${REGION})
  3. Cloud Router  ${ROUTER_NAME} (${REGION})
  4. Subnet        ${SUBNET} (${REGION})
  5. VPC           ${NETWORK}
Anything deployed on the cluster (llm-d, models) is lost.
EOF
}

# Number of resources this run counted as deleted. NOTE: --dry-run counts too
# (its `run` only prints and succeeds); main() checks is_dry_run before it
# looks at this number.
DELETED=0
# do_delete CMD... : run the delete and count it (only when it succeeded).
do_delete() {
  run "$@" || return $?
  DELETED=$((DELETED + 1))
}

# Commands that list what may still be attached to the VPC / cluster. Printed
# when a delete AFTER the cluster fails. Every flag was checked in the local
# `gcloud ... list --help` (tests/cluster/test-flags-help.sh re-checks them on
# each run). UNVERIFIED against the live API: that `network:NAME` matches the
# network URL of firewall rules / subnets / routes, and that GKE named the
# disks gke-<cluster>-...
print_leftover_commands() {
  printf '!!   %s\n' \
    "$(format_cmd gcloud compute firewall-rules list --project "${PROJECT_ID}" --filter "network:${NETWORK}")" \
    "$(format_cmd gcloud compute networks subnets list --project "${PROJECT_ID}" --filter "network:${NETWORK}")" \
    "$(format_cmd gcloud compute routes list --project "${PROJECT_ID}" --filter "network:${NETWORK}")" \
    "$(format_cmd gcloud compute disks list --project "${PROJECT_ID}" --filter "name~^gke-${CLUSTER_NAME}")" \
    "$(format_cmd gcloud compute forwarding-rules list --project "${PROJECT_ID}")"
}

# delete_or_report DESCRIPTION CMD... : a delete that runs after the cluster is
# gone. On failure, instead of leaving the user with one raw gcloud error, say
# that billing / blocking resources may remain and how to inspect them; exit 1.
delete_or_report() {
  local what="$1"
  shift
  do_delete "$@" && return 0
  {
    printf '\n!! cluster-down.sh: %s FAILED.\n' "${what}"
    printf '!! Billing resources may REMAIN in project %s (the cluster itself is already deleted).\n' "${PROJECT_ID}"
    printf '!! Something is probably still attached to VPC %s (GKE can leave firewall rules,\n' "${NETWORK}"
    printf '!! load-balancer forwarding rules, routes or disks behind). Inspect, delete what is\n'
    printf '!! left, then re-run this script (it skips what is already gone):\n'
    print_leftover_commands
    printf '!! Re-run:  %s./scripts/cluster-down.sh --yes\n' "$(override_env_prefix "${STATE_KEYS}")"
  } >&2
  exit 1
}

# Delete the cluster first: it holds the nodes, load balancers and firewall
# rules that depend on the network. --quiet skips gcloud's own y/N prompt (we
# already required --yes).
delete_cluster() {
  step "1/5 GKE cluster ${CLUSTER_NAME}"
  if resource_gone "${CLUSTER_NAME}" gcloud container clusters list \
    --project "${PROJECT_ID}" --zone "${ZONE}"; then
    log "cluster ${CLUSTER_NAME} absent; skipping"
    return 0
  fi
  do_delete gcloud container clusters delete "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}" \
    --quiet
}

# NAT lives inside the router; deleting the router would remove it too, but we
# delete it explicitly so each step is visible.
delete_nat() {
  step "2/5 Cloud NAT ${NAT_NAME}"
  # Listing NATs needs the router to exist; no router => no NAT.
  if resource_gone "${ROUTER_NAME}" gcloud compute routers list \
    --project "${PROJECT_ID}" --regions "${REGION}"; then
    log "router ${ROUTER_NAME} absent, so NAT ${NAT_NAME} is absent; skipping"
    return 0
  fi
  if resource_gone_listed "${NAT_NAME}" gcloud compute routers nats list \
    --project "${PROJECT_ID}" --router "${ROUTER_NAME}" --region "${REGION}"; then
    log "NAT ${NAT_NAME} absent; skipping"
    return 0
  fi
  delete_or_report "deleting Cloud NAT ${NAT_NAME}" \
    gcloud compute routers nats delete "${NAT_NAME}" \
    --project "${PROJECT_ID}" \
    --router "${ROUTER_NAME}" \
    --region "${REGION}" \
    --quiet
}

delete_router() {
  step "3/5 Cloud Router ${ROUTER_NAME}"
  if resource_gone "${ROUTER_NAME}" gcloud compute routers list \
    --project "${PROJECT_ID}" --regions "${REGION}"; then
    log "router ${ROUTER_NAME} absent; skipping"
    return 0
  fi
  delete_or_report "deleting Cloud Router ${ROUTER_NAME}" \
    gcloud compute routers delete "${ROUTER_NAME}" \
    --project "${PROJECT_ID}" \
    --region "${REGION}" \
    --quiet
}

delete_subnet() {
  step "4/5 subnet ${SUBNET}"
  if resource_gone "${SUBNET}" gcloud compute networks subnets list \
    --project "${PROJECT_ID}" --regions "${REGION}"; then
    log "subnet ${SUBNET} absent; skipping"
    return 0
  fi
  delete_or_report "deleting subnet ${SUBNET}" \
    gcloud compute networks subnets delete "${SUBNET}" \
    --project "${PROJECT_ID}" \
    --region "${REGION}" \
    --quiet
}

delete_network() {
  step "5/5 VPC ${NETWORK}"
  if resource_gone "${NETWORK}" gcloud compute networks list \
    --project "${PROJECT_ID}"; then
    log "VPC ${NETWORK} absent; skipping"
    return 0
  fi
  delete_or_report "deleting VPC ${NETWORK}" \
    gcloud compute networks delete "${NETWORK}" \
    --project "${PROJECT_ID}" \
    --quiet
}

# Nothing matched the effective names. That is either "already clean" or "I am
# looking for the wrong names while a billing cluster lives on", and the script
# cannot tell which, so it shows everything it knows instead of saying "done".
report_nothing_deleted() {
  local pfx
  pfx="$(override_env_prefix "${STATE_KEYS}")"
  warn "NOTHING matched the effective names (project ${PROJECT_ID}, cluster ${CLUSTER_NAME}, zone ${ZONE}, network ${NETWORK}); nothing was deleted."
  warn "If a cluster was created with other names it is STILL BILLING."
  if [[ -r "${CLUSTER_STATE_FILE}" ]]; then
    warn "state file ${CLUSTER_STATE_FILE} records: $(state_file_values | tr '\n' ' ')"
    if ! state_matches_effective; then
      warn "those names differ from the effective ones (--ignore-state was used); re-run without it to target the recorded names"
    else
      warn "they match the effective names, so the resources were probably already deleted; remove the stale file: rm ${CLUSTER_STATE_FILE}"
    fi
  else
    warn "no state file at ${CLUSTER_STATE_FILE}; if you created the cluster with non-default names, re-run with the same variables (${pfx:-none set now})"
  fi
  warn "clusters that exist in project ${PROJECT_ID}:"
  if ! run gcloud container clusters list --project "${PROJECT_ID}" >&2; then
    warn "could not list clusters; check manually: gcloud container clusters list --project ${PROJECT_ID}"
  fi
}

main() {
  ACCEPT_IGNORE_STATE=true
  parse_common_args "$@"
  apply_state_file abort
  print_target_banner teardown
  require_yes "$(plan_text)"
  if ! is_dry_run; then
    require_cmd gcloud
  fi

  delete_cluster
  delete_nat
  delete_router
  delete_subnet
  delete_network

  if is_dry_run; then
    printf '\n# dry-run: nothing was executed. Re-run with --yes to delete.\n'
  elif [[ "${DELETED}" -eq 0 ]]; then
    report_nothing_deleted
  else
    log "done: deleted ${DELETED} resource(s); the rest of the five (cluster, NAT, router, subnet, VPC) were already absent"
    # The recorded target is gone now; drop it so it cannot mislead a later run.
    if state_matches_effective; then
      rm -f "${CLUSTER_STATE_FILE}"
      log "removed state file ${CLUSTER_STATE_FILE}"
    fi
  fi
}

main "$@"
