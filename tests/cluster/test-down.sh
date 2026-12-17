#!/usr/bin/env bash
# cluster-down.sh with the stub: reverse order, skip-when-absent, --project.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

PROJ=k8s-dev-412419

echo "down after up (f)"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "up seeds state"
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 0 "exits 0"
assert_all_gcloud_have_project "${PROJ}" "every gcloud call has --project"
assert_log_order "deletes in reverse order" \
  "gcloud container clusters delete llm-d-lab" \
  "gcloud compute routers nats delete llm-d-nat" \
  "gcloud compute routers delete llm-d-router" \
  "gcloud compute networks subnets delete llm-d-subnet" \
  "gcloud compute networks delete llm-d-vpc"
assert_log_lacks "gcloud container clusters create" "no creates"
assert_log_lacks "kubectl" "down.sh never calls kubectl"
assert_log_lacks "curl" "down.sh never calls curl"
assert_log_count " delete " 5 "exactly five deletes"
assert_log_count "--quiet" 5 "every delete passes --quiet (no interactive prompt)"
cleanup_sandbox

echo "down twice: second run skips everything (f)"
new_sandbox
invoke cluster-up.sh --yes
invoke cluster-down.sh --yes
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 0 "exits 0"
assert_log_lacks " delete " "no delete calls when everything is absent"
assert_out_has "absent; skipping" "logs skips"
cleanup_sandbox

echo "down with nothing at all"
new_sandbox
invoke cluster-down.sh --yes
assert_rc 0 "exits 0"
assert_log_lacks " delete " "no delete calls"
assert_log_lacks "nats list" "does not list NATs of a missing router"
cleanup_sandbox

echo "partial state: only VPC + subnet"
new_sandbox
mkdir -p "${STUB_STATE}/compute_networks" "${STUB_STATE}/compute_networks_subnets"
: >"${STUB_STATE}/compute_networks/llm-d-vpc"
: >"${STUB_STATE}/compute_networks_subnets/llm-d-subnet"
invoke cluster-down.sh --yes
assert_rc 0 "exits 0"
assert_log_count " delete " 2 "only subnet and VPC deleted"
assert_log_order "subnet before VPC" "subnets delete llm-d-subnet" "networks delete llm-d-vpc"
cleanup_sandbox

echo "partial state: router without NAT"
new_sandbox
mkdir -p "${STUB_STATE}/compute_routers"
: >"${STUB_STATE}/compute_routers/llm-d-router"
invoke cluster-down.sh --yes
assert_log_lacks "nats delete" "NAT delete skipped when NAT absent"
assert_log_has "routers delete llm-d-router" "router deleted"
cleanup_sandbox

echo "SF6: a failing subnet/VPC delete prints leftover-inspection commands and exits 1"
new_sandbox
ENVX=(CLUSTER_NAME=mine)
invoke cluster-up.sh --yes
: >"${STUB_LOG}"
ENVX=(CLUSTER_NAME=mine STUB_FAIL_ON="networks delete")
invoke cluster-down.sh --yes
assert_rc 1 "non-zero exit when the VPC delete fails"
assert_out_has "deleting VPC llm-d-vpc FAILED" "names the failed step"
assert_out_has "Billing resources may REMAIN in project ${PROJ}" "says billing resources may remain"
assert_out_has "!!   gcloud compute firewall-rules list --project ${PROJ} --filter network:llm-d-vpc" "firewall-rules list command"
assert_out_has "!!   gcloud compute networks subnets list --project ${PROJ} --filter network:llm-d-vpc" "subnets list command"
assert_out_has "!!   gcloud compute routes list --project ${PROJ} --filter network:llm-d-vpc" "routes list command"
assert_out_has "!!   gcloud compute disks list --project ${PROJ} --filter 'name~^gke-mine'" "disks list command (filtered by the cluster name)"
assert_out_has "!!   gcloud compute forwarding-rules list --project ${PROJ}" "forwarding-rules list command"
assert_out_has "CLUSTER_NAME=mine ./scripts/cluster-down.sh --yes" "re-run command carries the overrides"
assert_out_lacks "done:" "no success message"
assert_log_has "clusters delete mine" "the cluster, NAT, router and subnet were deleted before"
assert_log_has "subnets delete llm-d-subnet" "subnet deleted"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=mine" "state file kept (the VPC still exists)"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --yes
: >"${STUB_LOG}"
ENVX=(STUB_FAIL_ON="networks subnets delete")
invoke cluster-down.sh --yes
assert_rc 1 "non-zero exit when the subnet delete fails"
assert_out_has "deleting subnet llm-d-subnet FAILED" "names the failed step"
assert_out_has "!!   gcloud compute firewall-rules list --project ${PROJ} --filter network:llm-d-vpc" "same inspection commands"
assert_log_lacks "networks delete llm-d-vpc" "the VPC delete is not attempted after the subnet failed"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --yes
ENVX=(STUB_FAIL_ON="routers delete")
invoke cluster-down.sh --yes
assert_rc 1 "a failing router delete is reported the same way"
assert_out_has "deleting Cloud Router llm-d-router FAILED" "names the router step"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --yes
ENVX=(STUB_FAIL_ON="clusters delete")
invoke cluster-down.sh --yes
assert_rc 1 "a failing CLUSTER delete keeps the raw error"
assert_out_lacks "Billing resources may REMAIN" "no leftover report: nothing but the cluster is involved"
cleanup_sandbox
new_sandbox
invoke cluster-down.sh --dry-run
assert_out_lacks "may REMAIN" "dry-run never reports leftovers"
cleanup_sandbox

echo "a failing delete stops the run"
new_sandbox
invoke cluster-up.sh --yes
: >"${STUB_LOG}"
ENVX=(STUB_FAIL_ON="clusters delete")
invoke cluster-down.sh --yes
assert_rc 1 "non-zero exit"
assert_log_lacks "networks delete" "network not deleted after cluster delete failed"
cleanup_sandbox

finish
