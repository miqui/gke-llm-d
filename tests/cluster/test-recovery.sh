#!/usr/bin/env bash
# Failure handling and hardening: EXIT-trap recovery message, quota preflight,
# authorized-networks re-sync, pd-balanced pin, resume paths, probe failures.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

PROJ=k8s-dev-412419

echo "failed node-pool create: trap lists what may bill + exact recovery commands"
new_sandbox
ENVX=(STUB_FAIL_ON="node-pools create")
invoke cluster-up.sh --yes
assert_rc 1 "exit 1"
assert_out_has "cluster-up.sh FAILED (exit 1)" "says it failed"
assert_out_has "may now exist and be BILLING in project ${PROJ}" "says what may be billing"
assert_out_has "  - GKE cluster llm-d-lab" "lists the cluster"
assert_out_has "Cloud NAT llm-d-nat" "lists the NAT"
assert_out_has "node pool llm-d-pool" "lists the node pool attempt"
assert_out_has "./scripts/cluster-up.sh --yes" "recovery: re-run up"
assert_out_has "./scripts/cluster-down.sh --ignore-state --yes" "recovery: tear down (pinned)"
assert_out_has "gcloud container clusters list --project ${PROJ}" "how to check what exists"
assert_log_lacks "default-pool" "default pool untouched after the failure (cluster stays usable)"
echo "  ... and a plain re-run resumes"
ENVX=()
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "re-run succeeds"
assert_log_lacks "clusters create" "cluster not re-created"
assert_log_lacks "networks create" "VPC not re-created"
assert_log_order "pool created, then default pool dropped" \
  "gcloud container node-pools create llm-d-pool" \
  "gcloud container node-pools delete default-pool"
assert_out_lacks "BILLING in project" "no failure banner on success"
cleanup_sandbox

echo "recovery commands carry the overrides (otherwise they would retarget)"
new_sandbox
ENVX=(CLUSTER_NAME=mine STUB_FAIL_ON="node-pools create")
invoke cluster-up.sh --yes
assert_rc 1 "exit 1"
assert_out_has "CLUSTER_NAME=mine NETWORK=llm-d-vpc SUBNET=llm-d-subnet ROUTER_NAME=llm-d-router NAT_NAME=llm-d-nat NODE_POOL=llm-d-pool ./scripts/cluster-down.sh --ignore-state --yes" "down command pins CLUSTER_NAME=mine and every other key"
assert_out_has "CLUSTER_NAME=mine ./scripts/cluster-up.sh --yes" "up command includes CLUSTER_NAME=mine"
cleanup_sandbox

echo "no recovery banner when nothing billable was started"
new_sandbox
ENVX=(STUB_FAIL_ON="services enable")
invoke cluster-up.sh --yes
assert_rc 1 "exit 1"
assert_out_lacks "BILLING in project" "nothing created => no banner"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh
assert_rc 2 "refusal without --yes"
assert_out_lacks "BILLING in project" "refusal => no banner"
cleanup_sandbox
new_sandbox
ENVX=(STUB_FAIL_ON="clusters create")
invoke cluster-up.sh --dry-run
assert_rc 0 "dry-run ignores injected failures (nothing runs)"
assert_out_lacks "BILLING in project" "dry-run => no banner"
cleanup_sandbox

echo "failure after the NAT: banner lists NAT but not a cluster that was never attempted"
new_sandbox
ENVX=(STUB_CURL_OUTPUT=not-an-ip)
invoke cluster-up.sh --yes
assert_rc 1 "exit 1 on bad egress IP"
assert_out_has "Cloud NAT llm-d-nat" "NAT listed"
assert_out_lacks "  - GKE cluster llm-d-lab" "cluster not listed in the recovery banner"
cleanup_sandbox

echo "quota preflight (non-fatal)"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "default stub quota (96) passes"
assert_log_line_with "compute regions describe us-central1" "--project ${PROJ}" "probes the region quota with --project"
assert_log_order "preflight runs before the first create" \
  "gcloud compute regions describe" "gcloud compute networks create"
assert_out_has "quota ok: C3_CPUS headroom 96 >= 24" "reports headroom"
cleanup_sandbox
new_sandbox
ENVX=(STUB_QUOTA_LIMIT=20 STUB_QUOTA_USAGE=4)
invoke cluster-up.sh --yes
assert_rc 0 "low quota only WARNS"
assert_out_has "QUOTA: C3_CPUS headroom in us-central1 is 16 vCPUs" "warns with the headroom"
assert_out_has "needs 24" "and the need (3 x 8)"
assert_log_has "node-pools create llm-d-pool" "creation still attempted"
cleanup_sandbox
new_sandbox
ENVX=(STUB_FAIL_ON="regions describe")
invoke cluster-up.sh --yes
assert_rc 0 "a failing quota probe warns, never aborts"
assert_out_has "quota probe failed" "says so"
assert_log_has "node-pools create llm-d-pool" "run continued"
cleanup_sandbox
new_sandbox
ENVX=(CPU_MACHINE_TYPE=n2-standard-8 STUB_QUOTA_LIMIT=1)
invoke cluster-up.sh --yes
assert_rc 0 "unknown metric warns"
assert_out_has "quota metric N2_CPUS not found" "says the metric is missing"
cleanup_sandbox
new_sandbox
ENVX=(ACCELERATOR=gpu STUB_QUOTA_LIMIT=8)
invoke cluster-up.sh --yes
assert_out_has "G2_CPUS headroom in us-central1 is 8 vCPUs" "gpu path checks G2_CPUS"
assert_out_has "needs 12" "3 x 4 vCPUs"
cleanup_sandbox
new_sandbox
ENVX=(SKIP_QUOTA_PREFLIGHT=true)
invoke cluster-up.sh --yes
assert_log_lacks "regions describe" "SKIP_QUOTA_PREFLIGHT=true skips the probe"
cleanup_sandbox
new_sandbox
ENVX=(USE_SPOT=true)
invoke cluster-up.sh --yes
assert_log_lacks "regions describe" "spot: no (wrong-metric) probe"
assert_out_has "spot VMs may be charged to different quota metrics" "says why"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --dry-run
assert_out_has "# would check C3_CPUS quota in us-central1 (need >= 24 vCPUs" "dry-run mentions the preflight as a comment"
assert_out_has "# would check the temporary e2-medium default pool: E2_CPUS (else CPUS) in us-central1, need >= 2 vCPUs" "dry-run mentions the default pool check"
assert_out_has "# would check CPUS_ALL_REGIONS (project-wide), need >= 26 vCPUs = 24 + 2 for the default pool" "dry-run mentions the global check (+2)"
assert_log_empty "and makes no call"
cleanup_sandbox

echo "quota preflight: global CPUS_ALL_REGIONS + temporary e2-medium default pool (+2 vCPU)"
new_sandbox
invoke cluster-up.sh --yes
assert_log_line_with "compute project-info describe --project ${PROJ}" "--flatten quotas[]" "probes the global quotas with --project"
assert_out_has "quota ok: CPUS_ALL_REGIONS headroom 500 >= 26 vCPUs (project-wide)" "global check needs 3 x 8 + 2"
assert_out_has "quota ok: CPUS headroom 1000 >= 2 vCPUs (us-central1)" "default pool checked against regional CPUS (no E2_CPUS row)"
assert_log_order "both probes run before the first create" \
  "gcloud compute project-info describe" "gcloud compute networks create"
cleanup_sandbox
new_sandbox
ENVX=(STUB_ALL_LIMIT=25 STUB_ALL_USAGE=0)
invoke cluster-up.sh --yes
assert_rc 0 "global shortfall only WARNS"
assert_out_has "QUOTA: CPUS_ALL_REGIONS headroom in project-wide is 25 vCPUs" "warns with the global headroom"
assert_out_has "needs 26" "need = 24 nodes + 2 default pool"
assert_out_has "temporary e2-medium default pool (2 vCPU)" "names the default pool"
assert_log_has "node-pools create llm-d-pool" "creation still attempted"
cleanup_sandbox
new_sandbox
ENVX=(STUB_ALL_LIMIT=24)
invoke cluster-up.sh --yes
assert_out_has "QUOTA: CPUS_ALL_REGIONS headroom in project-wide is 24 vCPUs" "exactly 24 (= the nodes alone) is not enough: the default pool counts"
cleanup_sandbox
new_sandbox
ENVX=(STUB_CPUS_LIMIT=1)
invoke cluster-up.sh --yes
assert_out_has "QUOTA: CPUS headroom in us-central1 is 1 vCPUs" "regional CPUS too small for the e2-medium pool"
assert_out_has "the temporary e2-medium default pool needs 2" "says what needs it"
cleanup_sandbox
new_sandbox
ENVX=(STUB_E2_LIMIT=1)
invoke cluster-up.sh --yes
assert_out_has "QUOTA: E2_CPUS headroom in us-central1 is 1 vCPUs" "uses E2_CPUS when the region reports it"
cleanup_sandbox
new_sandbox
ENVX=(CPU_MACHINE_TYPE=n1-standard-8 STUB_CPUS_LIMIT=25)
invoke cluster-up.sh --yes
assert_out_has "QUOTA: CPUS headroom in us-central1 is 25 vCPUs" "same metric for nodes and default pool => one combined check"
assert_out_has "needs 26" "3 x 8 + 2"
assert_out_lacks "the temporary e2-medium default pool needs" "no separate default-pool check then"
cleanup_sandbox
new_sandbox
ENVX=(STUB_FAIL_ON="project-info describe")
invoke cluster-up.sh --yes
assert_rc 0 "a failing global probe warns, never aborts"
assert_out_has "global quota probe failed" "says so"
assert_out_has "quota ok: C3_CPUS headroom 96 >= 24" "the regional checks still ran"
assert_log_has "node-pools create llm-d-pool" "run continued"
cleanup_sandbox
new_sandbox
ENVX=(SKIP_QUOTA_PREFLIGHT=true)
invoke cluster-up.sh --yes
assert_log_lacks "project-info describe" "SKIP_QUOTA_PREFLIGHT=true skips the global probe too"
cleanup_sandbox
new_sandbox
ENVX=(USE_SPOT=true)
invoke cluster-up.sh --yes
assert_log_lacks "project-info describe" "spot: no global probe either"
cleanup_sandbox

echo "master authorized networks are re-synced on re-run: MERGE (default, auto-detected IP)"
new_sandbox
invoke cluster-up.sh --yes
assert_log_has "clusters create llm-d-lab" "first run creates"
ENVX=(STUB_CURL_OUTPUT=198.51.100.9)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "re-run with a new egress IP succeeds"
assert_log_line_with "clusters update llm-d-lab --project ${PROJ} --zone us-central1-a" "--enable-master-authorized-networks --master-authorized-networks 198.51.100.9/32,203.0.113.7/32" "new IP is ADDED, the old CIDR is kept"
assert_log_lacks "clusters create" "no re-create"
assert_out_has "adding 198.51.100.9/32 to the existing list (current: 203.0.113.7/32; new list: 198.51.100.9/32,203.0.113.7/32)" "explains the merge"
assert_out_has "AUTHORIZED_NETWORKS_REPLACE=true replaces the list instead" "and how to replace instead"
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_log_lacks "clusters update" "same IP again => no update (idempotent)"
assert_out_has "already 198.51.100.9/32,203.0.113.7/32; unchanged" "says the (merged) list is unchanged"
cleanup_sandbox

echo "merge keeps CIDRs that were set at create time (nothing silently dropped)"
new_sandbox
ENVX=("MASTER_AUTHORIZED_NETWORKS=10.0.0.0/8,192.0.2.0/24")
invoke cluster-up.sh --yes
ENVX=() # MASTER_AUTHORIZED_NETWORKS no longer exported: IP auto-detected => merge
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "re-run without MASTER_AUTHORIZED_NETWORKS succeeds"
assert_log_line_with "clusters update llm-d-lab" "--master-authorized-networks 10.0.0.0/8,192.0.2.0/24,203.0.113.7/32" "create-time CIDRs are kept and the egress /32 added"
cleanup_sandbox

echo "AUTHORIZED_NETWORKS_REPLACE=true replaces the list with the detected /32"
new_sandbox
ENVX=("MASTER_AUTHORIZED_NETWORKS=10.0.0.0/8,192.0.2.0/24")
invoke cluster-up.sh --yes
ENVX=(AUTHORIZED_NETWORKS_REPLACE=true)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "succeeds"
assert_log_line_with "clusters update llm-d-lab" "--master-authorized-networks 203.0.113.7/32" "only the detected /32 remains"
assert_log_count "--master-authorized-networks 203.0.113.7/32" 1 "exactly the replaced list (no merge)"
assert_out_has "differ (current: 10.0.0.0/8;192.0.2.0/24; wanted: 203.0.113.7/32); replacing the list" "says the list is replaced"
cleanup_sandbox
new_sandbox
ENVX=(AUTHORIZED_NETWORKS_REPLACE=maybe)
invoke cluster-up.sh --yes
assert_rc 2 "AUTHORIZED_NETWORKS_REPLACE must be true|false"
assert_log_empty "rejected before any call"
cleanup_sandbox

echo "explicit MASTER_AUTHORIZED_NETWORKS always REPLACES (documented)"
new_sandbox
ENVX=("MASTER_AUTHORIZED_NETWORKS=198.51.100.0/24,10.0.0.0/8")
invoke cluster-up.sh --yes
ENVX=("MASTER_AUTHORIZED_NETWORKS=10.0.0.0/8,198.51.100.0/24" "STUB_DESCRIBE_SEP=,")
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_log_lacks "clusters update" "order and separator differences do not trigger an update"
ENVX=(MASTER_AUTHORIZED_NETWORKS=198.51.100.0/24)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_log_line_with "clusters update llm-d-lab" "--master-authorized-networks 198.51.100.0/24" "explicit list replaces: the dropped CIDR is gone"
assert_log_lacks "10.0.0.0/8" "10.0.0.0/8 is not sent back"
assert_log_lacks "curl" "explicit CIDR: no egress lookup"
cleanup_sandbox

echo "unreadable current list: merge mode does NOT update blindly; replace modes do"
new_sandbox
invoke cluster-up.sh --yes
ENVX=(STUB_FAIL_ON="clusters describe")
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "unreadable current value is not fatal"
assert_out_has "NOT updating them (a blind update could drop CIDRs)" "merge mode refuses a blind update"
assert_log_lacks "clusters update" "no update issued"
ENVX=(STUB_FAIL_ON="clusters describe" AUTHORIZED_NETWORKS_REPLACE=true)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_out_has "updating unconditionally" "replace mode falls back to the idempotent update"
assert_log_has "clusters update llm-d-lab" "update issued"
ENVX=(STUB_FAIL_ON="clusters describe" MASTER_AUTHORIZED_NETWORKS=198.51.100.0/24)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_log_has "clusters update llm-d-lab" "explicit list: update issued too"
ENVX=(STUB_FAIL_ON="clusters update" STUB_CURL_OUTPUT=198.51.100.9)
invoke cluster-up.sh --yes
assert_rc 1 "a failing update is fatal"
assert_out_has "set MASTER_AUTHORIZED_NETWORKS=<cidr>" "error carries the changed-IP hint"
ENVX=(STUB_CURL_OUTPUT=garbage)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "egress lookup failing on a re-run only warns"
assert_out_has "leaving master authorized networks unchanged" "says so"
assert_log_lacks "clusters update" "and does not touch the cluster"
cleanup_sandbox

echo "re-run where EVERYTHING already exists: a failure still prints the billing/recovery banner"
new_sandbox
invoke cluster-up.sh --yes
ENVX=(STUB_FAIL_ON="clusters update" STUB_CURL_OUTPUT=198.51.100.9)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 1 "authorized-networks update fails"
assert_log_lacks " create " "nothing was created in this run"
assert_out_has "cluster-up.sh FAILED (exit 1)" "banner printed although nothing was created"
assert_out_has "may now exist and be BILLING in project ${PROJ}" "says what may be billing"
assert_out_has "  - existing cluster llm-d-lab (BILLING" "lists the existing cluster as billing"
assert_out_has "  - existing Cloud NAT llm-d-nat" "lists the existing NAT"
assert_out_has "./scripts/cluster-down.sh --ignore-state --yes" "recovery: tear down (pinned)"
cleanup_sandbox
new_sandbox
mkdir -p "${STUB_STATE}/container_clusters" "${STUB_STATE}/container_node-pools"
: >"${STUB_STATE}/container_clusters/llm-d-lab"
: >"${STUB_STATE}/container_node-pools/llm-d-pool"
: >"${STUB_STATE}/container_node-pools/default-pool"
ENVX=(STUB_FAIL_ON="node-pools delete")
invoke cluster-up.sh --yes
assert_rc 1 "default-pool delete fails on a resumed run"
assert_log_lacks "node-pools create" "pool was not created in this run"
assert_out_has "  - existing cluster llm-d-lab (BILLING" "cluster listed"
assert_out_has "  - existing node pool llm-d-pool (3 VMs BILLING)" "node pool listed"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --yes
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
assert_rc 0 "a fully successful re-run"
assert_out_lacks "BILLING in project" "prints no failure banner"
cleanup_sandbox

echo "boot disk type is pinned (C3 has no pd-standard)"
new_sandbox
invoke cluster-up.sh --yes
assert_log_line_with "node-pools create llm-d-pool" "--disk-type pd-balanced" "node pool pins pd-balanced"
assert_log_line_with "clusters create llm-d-lab" "--disk-type pd-balanced" "temporary default pool pins pd-balanced"
assert_log_count "--disk-type pd-balanced" 2 "exactly those two"
cleanup_sandbox
new_sandbox
ENVX=(NODE_DISK_TYPE=pd-ssd)
invoke cluster-up.sh --yes
assert_log_line_with "node-pools create llm-d-pool" "--disk-type pd-ssd" "NODE_DISK_TYPE override reaches the pool"
assert_log_line_with "clusters create llm-d-lab" "--disk-type pd-balanced" "temporary pool stays pd-balanced"
cleanup_sandbox
new_sandbox
ENVX=(NODE_DISK_TYPE=pd-standard)
invoke cluster-up.sh --yes
assert_rc 2 "pd-standard on c3 is refused"
assert_out_has "not supported on c3-standard-8" "says why"
assert_log_empty "before any call"
cleanup_sandbox

echo "resume: pool exists but default-pool is still there (crash between the steps)"
new_sandbox
mkdir -p "${STUB_STATE}/container_clusters" "${STUB_STATE}/container_node-pools"
: >"${STUB_STATE}/container_clusters/llm-d-lab"
: >"${STUB_STATE}/container_node-pools/llm-d-pool"
: >"${STUB_STATE}/container_node-pools/default-pool"
invoke cluster-up.sh --yes
assert_rc 0 "exits 0"
assert_log_lacks "node-pools create" "pool is not re-created"
assert_log_has "node-pools delete default-pool" "the leftover default pool is dropped"
cleanup_sandbox
new_sandbox
mkdir -p "${STUB_STATE}/container_clusters" "${STUB_STATE}/container_node-pools"
: >"${STUB_STATE}/container_clusters/llm-d-lab"
: >"${STUB_STATE}/container_node-pools/default-pool"
invoke cluster-up.sh --yes
assert_rc 0 "exits 0 (cluster + default-pool only)"
assert_log_order "pool created before default-pool is dropped" \
  "node-pools create llm-d-pool" "node-pools delete default-pool"
cleanup_sandbox

echo "cluster-down: a failing existence probe aborts with zero deletes"
new_sandbox
invoke cluster-up.sh --yes
: >"${STUB_LOG}"
ENVX=(STUB_FAIL_ON="clusters list")
invoke cluster-down.sh --yes
assert_rc 1 "exit 1"
assert_out_has "existence probe failed" "says the probe failed"
assert_log_lacks " delete " "ZERO deletes"
assert_out_lacks "done:" "no success message"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --yes
: >"${STUB_LOG}"
ENVX=(STUB_FAIL_ON="nats list")
invoke cluster-down.sh --yes
assert_rc 1 "a later probe failure also aborts"
assert_log_count " delete " 1 "only the cluster delete that preceded it"
assert_log_lacks "networks delete" "nothing after the failure ran"
cleanup_sandbox

echo "cluster-status: kubectl failure points at the authorized-networks cause"
new_sandbox
invoke cluster-up.sh --yes
ENVX=(STUB_KUBECTL_FAIL=1)
invoke cluster-status.sh
assert_rc 1 "exit 1"
assert_out_has "egress IP probably changed" "hint: IP change"
assert_out_has "cluster-up.sh --yes" "hint: how to fix it"
cleanup_sandbox

echo "NAT probe: 'nats list' has no --filter in the real gcloud; names are compared exactly"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "up works with the filter-less NAT probe (the stub rejects --filter like gcloud 586.0.0)"
if grep -F "nats list" "${STUB_LOG}" | grep -qF -- "--filter"; then
  _bad "nats list must not carry --filter" "$(log_text)"
else _ok "nats list is called without --filter"; fi
assert_log_line_with "nats list" "--format=value(name)" "nats list asks for names only"
cleanup_sandbox
new_sandbox
mkdir -p "${STUB_STATE}/compute_routers" "${STUB_STATE}/compute_routers_nats"
: >"${STUB_STATE}/compute_routers/llm-d-router"
: >"${STUB_STATE}/compute_routers_nats/llm-d-nat-old"
invoke cluster-up.sh --yes
assert_log_has "routers nats create llm-d-nat " "a NAT whose name merely CONTAINS ours does not count as existing"
cleanup_sandbox
new_sandbox
mkdir -p "${STUB_STATE}/compute_routers" "${STUB_STATE}/compute_routers_nats"
: >"${STUB_STATE}/compute_routers/llm-d-router"
: >"${STUB_STATE}/compute_routers_nats/llm-d-nat"
invoke cluster-up.sh --yes
assert_log_lacks "routers nats create" "exact match => skipped"
invoke cluster-down.sh --yes
assert_log_has "routers nats delete llm-d-nat " "down finds and deletes it"
cleanup_sandbox

echo "cost wording"
new_sandbox
invoke cluster-up.sh --dry-run
assert_out_has "approx \$1.2-1.5/hour (~\$29-36 per day)" "hourly and per-day estimate"
assert_out_has "check cloud.google.com/products/calculator" "points at the calculator"
cleanup_sandbox
new_sandbox
ENVX=(ACCELERATOR=gpu)
invoke cluster-up.sh --dry-run
assert_out_has "no estimate for this shape" "no invented price for other shapes"
cleanup_sandbox

finish
