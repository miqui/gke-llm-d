#!/usr/bin/env bash
# Printed recovery / teardown commands must target the resources of THIS run,
# not whatever an older state file records; NODE_POOL=default-pool is reserved.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

PROJ=k8s-dev-412419

# A state file + fake resources of an OLDER cluster named 'old'.
seed_old_cluster() {
  mkdir -p "${STUB_STATE}/container_clusters" "${STUB_STATE}/compute_networks" \
    "${STUB_STATE}/compute_networks_subnets" "${STUB_STATE}/compute_routers" \
    "${STUB_STATE}/compute_routers_nats"
  : >"${STUB_STATE}/container_clusters/old"
  : >"${STUB_STATE}/compute_networks/old-vpc"
  : >"${STUB_STATE}/compute_networks_subnets/old-subnet"
  : >"${STUB_STATE}/compute_routers/old-router"
  : >"${STUB_STATE}/compute_routers_nats/old-nat"
  cat >"${STATE_FILE}" <<EOT
PROJECT_ID=${PROJ}
REGION=us-central1
ZONE=us-central1-a
CLUSTER_NAME=old
NETWORK=old-vpc
SUBNET=old-subnet
ROUTER_NAME=old-router
NAT_NAME=old-nat
NODE_POOL=llm-d-pool
EOT
  chmod 600 "${STATE_FILE}"
}

PIN_DEFAULT="PROJECT_ID=${PROJ} REGION=us-central1 ZONE=us-central1-a CLUSTER_NAME=llm-d-lab NETWORK=llm-d-vpc SUBNET=llm-d-subnet ROUTER_NAME=llm-d-router NAT_NAME=llm-d-nat NODE_POOL=llm-d-pool"

echo "F1: failure banner with an OLDER state file (default names): teardown is pinned"
new_sandbox
seed_old_cluster
ENVX=(STUB_FAIL_ON="clusters create")
invoke cluster-up.sh --yes
assert_rc 1 "cluster create fails (exit 1)"
assert_out_has "!! Or tear everything down:" "banner offers a teardown command"
DOWN="$(printed_cmd "Or tear everything down")"
assert_out_has "${PIN_DEFAULT} ./scripts/cluster-down.sh --ignore-state --yes" "teardown carries EVERY state key explicitly + --ignore-state"
assert_out_lacks "tear everything down:                         ./scripts/cluster-down.sh --yes" "no bare cluster-down.sh --yes"
: >"${STUB_LOG}"
run_printed "${DOWN}"
assert_rc 0 "the printed command, pasted into a fresh shell, succeeds"
assert_log_has "routers nats delete llm-d-nat " "it deletes the failed run's NAT"
assert_log_has "routers delete llm-d-router " "and its router"
assert_log_lacks "old" "no call mentions the OLD cluster's resources"
if [[ -e "${STUB_STATE}/container_clusters/old" && -e "${STUB_STATE}/compute_networks/old-vpc" ]]; then
  _ok "the older cluster and its VPC still exist"
else _bad "the older cluster/VPC were deleted"; fi
cleanup_sandbox

echo "F1: non-default target + older state file: pinned command does not abort"
new_sandbox
seed_old_cluster
ENVX=(CLUSTER_NAME=mine NETWORK=mine-vpc SUBNET=mine-subnet ROUTER_NAME=mine-router NAT_NAME=mine-nat STUB_FAIL_ON="clusters create")
invoke cluster-up.sh --yes
assert_rc 1 "cluster create fails (exit 1)"
DOWN="$(printed_cmd "Or tear everything down")"
assert_out_has "CLUSTER_NAME=mine NETWORK=mine-vpc SUBNET=mine-subnet ROUTER_NAME=mine-router NAT_NAME=mine-nat NODE_POOL=llm-d-pool ./scripts/cluster-down.sh --ignore-state --yes" "teardown pins the non-default names"
: >"${STUB_LOG}"
run_printed "${DOWN}"
assert_rc 0 "pasted command does not abort on the state conflict"
assert_log_has "routers nats delete mine-nat " "deletes the failed run's NAT"
assert_log_lacks "old" "does not touch the old cluster's resources"
cleanup_sandbox

echo "F1: the up-recovery command is unchanged in meaning (overrides only)"
new_sandbox
ENVX=(CLUSTER_NAME=mine STUB_FAIL_ON="node-pools create")
invoke cluster-up.sh --yes
assert_out_has "CLUSTER_NAME=mine ./scripts/cluster-up.sh --yes" "up command still carries the override"
assert_out_has "CLUSTER_NAME=mine NETWORK=llm-d-vpc" "down command lists every key, defaults included"
assert_out_has "--ignore-state --yes" "down command has --ignore-state"
cleanup_sandbox

echo "F1: success summary when the state file could NOT be written: teardown is pinned"
new_sandbox
seed_old_cluster
mkdir -p "${SANDBOX}/ro"
mv "${STATE_FILE}" "${SANDBOX}/ro/cluster-state.env"
chmod 555 "${SANDBOX}/ro"
if [[ -w "${SANDBOX}/ro" ]]; then
  skip_or_fail "unwritable state dir" "running with privileges that ignore directory permissions (root?)"
else
  ENVX=(CLUSTER_STATE_FILE="${SANDBOX}/ro/cluster-state.env")
  invoke cluster-up.sh --yes
  assert_rc 0 "up succeeds although the state file cannot be written"
  assert_out_has "cannot write state file" "says the state was not recorded"
  assert_out_has "Run ${PIN_DEFAULT} ./scripts/cluster-down.sh --ignore-state --yes when you are done." "summary pins the teardown command"
  assert_out_lacks "Run ./scripts/cluster-down.sh --yes" "summary has no bare teardown"
fi
chmod 755 "${SANDBOX}/ro"
cleanup_sandbox

echo "F1: success summary when the state file WAS written: the short form stays"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "up succeeds"
assert_out_has "Run ./scripts/cluster-down.sh --yes when you are done." "summary keeps the short command (state matches)"
cleanup_sandbox

echo "F2: NODE_POOL=default-pool is reserved"
new_sandbox
ENVX=(NODE_POOL=default-pool)
invoke cluster-up.sh --yes
assert_rc 2 "--yes: exit 2"
assert_out_has "NODE_POOL must not be 'default-pool'" "clear message"
assert_log_empty "no gcloud call: rejected before any provisioning"
invoke cluster-up.sh --dry-run
assert_rc 2 "--dry-run: exit 2 as well"
assert_out_has "NODE_POOL must not be 'default-pool'" "same message in dry-run"
assert_log_empty "dry-run: no calls"
invoke cluster-up.sh
assert_rc 2 "no flags: exit 2"
assert_out_lacks "Refusing to continue without --yes" "rejected as a bad value, not as a missing --yes"
cleanup_sandbox
new_sandbox
ENVX=(NODE_POOL=default-pool2)
invoke cluster-up.sh --dry-run
assert_rc 0 "a different name that merely starts with default-pool is fine"
cleanup_sandbox

echo "F3: status recovery command carries the effective (state-file) target"
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
assert_rc 0 "up with overridden names"
ENVX=(STUB_KUBECTL_FAIL=1)
invoke cluster-status.sh
assert_rc 1 "status: kubectl fails"
assert_out_has "OVERRIDE CLUSTER_NAME='mine'" "status checked the recorded cluster"
UP="$(printf '%s\n' "${OUT}" | sed -n 's/.*re-run \(.*\.\/scripts\/cluster-up\.sh --yes\) to add it.*/\1/p' | head -n 1)"
assert_out_has "re-run PROJECT_ID=${PROJ} REGION=us-central1 ZONE=us-central1-a CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat NODE_POOL=llm-d-pool ./scripts/cluster-up.sh --yes to add it" "recovery command pins every state key"
: >"${STUB_LOG}"
run_printed "${UP}"
assert_rc 0 "the printed command, pasted into a fresh shell, succeeds"
assert_log_lacks "clusters create" "it does NOT create a second (default-named) cluster"
assert_log_has "clusters describe mine " "it re-syncs the recorded cluster"
assert_log_lacks "llm-d-lab" "nothing targets the default cluster name"
cleanup_sandbox

finish
