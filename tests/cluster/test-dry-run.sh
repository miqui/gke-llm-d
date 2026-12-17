#!/usr/bin/env bash
# --dry-run: zero gcloud/kubectl/curl calls, every expected command printed,
# placeholder (not a detected IP) for the master authorized networks.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

P="--project k8s-dev-412419"

echo "cluster-up.sh --dry-run"
new_sandbox
invoke cluster-up.sh --dry-run
assert_rc 0 "exits 0"
assert_log_empty "makes ZERO gcloud/kubectl/curl calls"
assert_out_has "+ gcloud services enable container.googleapis.com compute.googleapis.com ${P}" "enables both APIs"
assert_out_has "+ gcloud compute networks create llm-d-vpc ${P} --subnet-mode custom" "creates custom-mode VPC"
assert_out_has "--secondary-range llm-d-pods=10.20.0.0/16,llm-d-services=10.30.0.0/20 --enable-private-ip-google-access" "subnet has both secondary ranges + private google access"
assert_out_has "--range 10.10.0.0/20" "subnet primary range"
assert_out_has "+ gcloud compute routers create llm-d-router ${P} --network llm-d-vpc --region us-central1" "creates Cloud Router"
assert_out_has "+ gcloud compute routers nats create llm-d-nat ${P} --router llm-d-router --region us-central1 --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges" "creates Cloud NAT"
assert_out_has "+ gcloud container clusters create llm-d-lab ${P} --zone us-central1-a" "creates zonal cluster"
for flag in \
  "--enable-ip-alias" \
  "--cluster-secondary-range-name llm-d-pods" \
  "--services-secondary-range-name llm-d-services" \
  "--enable-private-nodes" \
  "--master-ipv4-cidr 172.16.0.0/28" \
  "--enable-master-authorized-networks" \
  "--enable-dataplane-v2" \
  "--workload-pool k8s-dev-412419.svc.id.goog" \
  "--release-channel regular" \
  "--enable-shielded-nodes" \
  "--shielded-secure-boot" \
  "--shielded-integrity-monitoring" \
  "--no-enable-legacy-authorization" \
  "--num-nodes 1"; do
  assert_out_has "${flag}" "cluster flag ${flag}"
done
assert_out_has "+ gcloud container node-pools create llm-d-pool ${P} --cluster llm-d-lab --zone us-central1-a --num-nodes 3" "node pool with exactly 3 nodes"
assert_out_has "--workload-metadata GKE_METADATA" "pool uses GKE_METADATA"
assert_out_has "--node-labels llm-d.ai/pool=model-server" "pool node label"
assert_out_has "--machine-type c3-standard-8" "cpu machine type by default"
assert_out_lacks "--accelerator" "no accelerator flag on cpu"
assert_out_lacks "--spot" "no --spot by default"
assert_out_has "+ gcloud container node-pools delete default-pool ${P} --cluster llm-d-lab --zone us-central1-a --quiet" "removes default pool"
assert_out_has "+ gcloud container clusters get-credentials llm-d-lab ${P} --zone us-central1-a" "fetches credentials"
assert_out_has "COST WARNING" "prints cost warning"
assert_out_has "cluster-down.sh" "mentions cluster-down.sh"
cleanup_sandbox

echo "cluster-up.sh --dry-run: master authorized networks (g)"
new_sandbox
invoke cluster-up.sh --dry-run
assert_out_has "--master-authorized-networks '<YOUR_EGRESS_IP>/32'" "placeholder used when unset"
assert_log_lacks "curl" "no curl call in dry-run"
cleanup_sandbox

new_sandbox
ENVX=(MASTER_AUTHORIZED_NETWORKS=198.51.100.0/24)
invoke cluster-up.sh --dry-run
assert_out_has "--master-authorized-networks 198.51.100.0/24" "explicit CIDR wins"
assert_out_lacks "YOUR_EGRESS_IP" "no placeholder when explicit"
assert_log_empty "still zero calls"
cleanup_sandbox

echo "cluster-up.sh --dry-run: overrides"
new_sandbox
ENVX=(ACCELERATOR=gpu USE_SPOT=true PROJECT_ID=other-proj)
invoke cluster-up.sh -n
assert_rc 0 "short flag -n works"
assert_out_has "gcloud services enable container.googleapis.com compute.googleapis.com --project other-proj" "PROJECT_ID override honored"
assert_out_lacks "k8s-dev-412419 --" "default project not used"
assert_log_empty "zero calls with overrides"
cleanup_sandbox

echo "cluster-down.sh --dry-run"
new_sandbox
invoke cluster-down.sh --dry-run
assert_rc 0 "exits 0"
assert_log_empty "makes ZERO calls"
assert_out_has "+ gcloud container clusters delete llm-d-lab ${P} --zone us-central1-a --quiet" "deletes cluster"
assert_out_has "+ gcloud compute routers nats delete llm-d-nat ${P} --router llm-d-router --region us-central1 --quiet" "deletes NAT"
assert_out_has "+ gcloud compute routers delete llm-d-router ${P} --region us-central1 --quiet" "deletes router"
assert_out_has "+ gcloud compute networks subnets delete llm-d-subnet ${P} --region us-central1 --quiet" "deletes subnet"
assert_out_has "+ gcloud compute networks delete llm-d-vpc ${P} --quiet" "deletes VPC"
cleanup_sandbox

echo "cluster-status.sh --dry-run"
new_sandbox
invoke cluster-status.sh --dry-run
assert_rc 0 "exits 0"
assert_log_empty "makes ZERO calls"
assert_out_has "+ gcloud container clusters describe llm-d-lab ${P} --zone us-central1-a" "describes cluster"
assert_out_has "+ gcloud container node-pools describe llm-d-pool ${P} --cluster llm-d-lab --zone us-central1-a" "describes node pool"
assert_out_has "+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab get nodes -o wide" "kubectl get nodes pinned to context"
cleanup_sandbox

finish
