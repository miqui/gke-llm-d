#!/usr/bin/env bash
# Real (stubbed) runs of cluster-up.sh: ordering, --project everywhere,
# idempotency, ACCELERATOR switch, spot, egress-IP detection, failure handling.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

PROJ=k8s-dev-412419

echo "full run (c)"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "exits 0"
assert_all_gcloud_have_project "${PROJ}" "every gcloud call has --project ${PROJ}"
assert_log_order "creates in the right order" \
  "gcloud services enable" \
  "gcloud compute networks create llm-d-vpc" \
  "gcloud compute networks subnets create llm-d-subnet" \
  "gcloud compute routers create llm-d-router" \
  "gcloud compute routers nats create llm-d-nat" \
  "gcloud container clusters create llm-d-lab" \
  "gcloud container node-pools create llm-d-pool" \
  "gcloud container node-pools delete default-pool" \
  "gcloud container clusters get-credentials llm-d-lab"
assert_log_has "--master-authorized-networks 203.0.113.7/32" "egress IP auto-detected via curl stub, as /32"
assert_log_count "curl " 1 "curl called exactly once"
assert_log_has "curl -fsS --max-time 10 https://api.ipify.org" "curl uses safe flags"
assert_log_lacks "kubectl" "up.sh never calls kubectl"
assert_out_has "COST WARNING" "prints cost warning"
assert_out_has "cluster-down.sh" "reminds to run cluster-down.sh"
assert_out_has "gke_${PROJ}_us-central1-a_llm-d-lab" "prints kubectl context"
assert_log_count "gcloud container node-pools create" 1 "one node pool create"
assert_log_has "--num-nodes 3" "3 nodes"

echo "second run is idempotent (d)"
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "exits 0"
assert_log_lacks " create " "no create calls"
assert_log_lacks " delete " "no delete calls"
assert_log_count "curl " 1 "egress IP looked up once on re-run (to re-sync authorized networks)"
assert_log_lacks "clusters update" "no authorized-networks update when the CIDR is unchanged"
assert_out_has "already 203.0.113.7/32; unchanged" "says the CIDR is unchanged"
assert_log_has "gcloud container clusters get-credentials llm-d-lab" "still refreshes credentials"
assert_all_gcloud_have_project "${PROJ}" "every gcloud call has --project"
assert_out_has "exists; skipping" "logs skips"
cleanup_sandbox

echo "partial state: only VPC exists"
new_sandbox
mkdir -p "${STUB_STATE}/compute_networks"
: >"${STUB_STATE}/compute_networks/llm-d-vpc"
invoke cluster-up.sh --yes
assert_rc 0 "exits 0"
assert_log_lacks "compute networks create" "VPC create skipped"
assert_log_has "compute networks subnets create" "subnet created"
assert_log_has "container clusters create" "cluster created"
cleanup_sandbox

echo "ACCELERATOR=cpu (default) vs gpu (e)"
new_sandbox
invoke cluster-up.sh --yes
assert_log_has "node-pools create llm-d-pool" "pool created"
assert_log_has "--machine-type c3-standard-8" "cpu machine type"
assert_log_lacks "--accelerator" "no accelerator on cpu"
assert_log_lacks "--spot" "no spot on cpu default"
cleanup_sandbox

new_sandbox
ENVX=(ACCELERATOR=gpu)
invoke cluster-up.sh --yes
assert_rc 0 "gpu exits 0"
assert_log_has "--machine-type g2-standard-4" "gpu machine type"
assert_log_has "--accelerator type=nvidia-l4,count=1,gpu-driver-version=default" "accelerator flag with driver install"
assert_log_lacks "--machine-type c3-standard-8 --accelerator" "cpu type not mixed into gpu pool"
cleanup_sandbox

new_sandbox
ENVX=(ACCELERATOR=gpu GPU_TYPE=nvidia-tesla-t4 GPU_COUNT=2 GPU_MACHINE_TYPE=n1-standard-8)
invoke cluster-up.sh --yes
assert_log_has "--machine-type n1-standard-8" "GPU_MACHINE_TYPE override"
assert_log_has "--accelerator type=nvidia-tesla-t4,count=2,gpu-driver-version=default" "GPU_TYPE/GPU_COUNT override"
cleanup_sandbox

new_sandbox
ENVX=(ACCELERATOR=bogus)
invoke cluster-up.sh --yes
assert_rc 2 "ACCELERATOR=bogus fails"
assert_log_empty "bogus accelerator makes no calls"
cleanup_sandbox

echo "USE_SPOT=true"
new_sandbox
ENVX=(USE_SPOT=true)
invoke cluster-up.sh --yes
assert_log_has "--spot" "spot flag added"
assert_log_count "--spot" 1 "only on the node-pool create"
cleanup_sandbox

echo "explicit MASTER_AUTHORIZED_NETWORKS"
new_sandbox
ENVX=(MASTER_AUTHORIZED_NETWORKS=198.51.100.0/24)
invoke cluster-up.sh --yes
assert_log_has "--master-authorized-networks 198.51.100.0/24" "explicit CIDR used"
assert_log_lacks "curl" "no curl when explicit"
cleanup_sandbox

echo "egress detection rejects garbage"
new_sandbox
ENVX=(STUB_CURL_OUTPUT=not-an-ip)
invoke cluster-up.sh --yes
assert_rc 1 "fails on non-IP response"
assert_out_has "MASTER_AUTHORIZED_NETWORKS" "tells the user how to fix it"
assert_log_lacks "clusters create" "cluster not created with a bad CIDR"
cleanup_sandbox

echo "a failing step stops the run"
new_sandbox
ENVX=(STUB_FAIL_ON="routers nats create")
invoke cluster-up.sh --yes
assert_rc 1 "non-zero exit"
assert_log_lacks "clusters create" "nothing after the failed step ran"
cleanup_sandbox

finish
