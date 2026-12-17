#!/usr/bin/env bash
# cluster-up.sh — create a private, zonal GKE Standard cluster for llm-d.
#
# Steps (each one is skipped when the resource already exists):
#   1. enable APIs  (+ non-fatal CPU quota preflight)  2. VPC  3. subnet
#   4. Cloud Router + NAT  5. GKE cluster  6. node pool (+ drop the throw-away
#   default pool)  7. kubectl credentials
#
# Every gcloud call passes --project explicitly, so the result never depends on
# whatever `gcloud config` happens to be active on this machine.
#
# If a step fails after something billable was created, an EXIT trap prints
# which resources may now be billing and the exact recovery commands.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source-path=SCRIPTDIR source=lib.sh
. "${SCRIPT_DIR}/lib.sh"

usage() {
  cat <<EOF
Usage: $(basename "$0") [--dry-run] [--yes] [--help]

Create VPC, subnet, Cloud Router/NAT, a private GKE Standard cluster and a
node pool, then fetch kubectl credentials. Safe to re-run: on a re-run the
master authorized networks are re-synced (your current egress IP is ADDED to
the cluster's existing list; set AUTHORIZED_NETWORKS_REPLACE=true to replace
the list, or MASTER_AUTHORIZED_NETWORKS=<cidrs> for an exact list).

  -n, --dry-run   print every command as '+ cmd'; execute nothing (no network)
  -y, --yes       required to actually create billable resources
  -h, --help      show this help

Settings come from config.env; override by exporting them first, e.g.
  ACCELERATOR=gpu USE_SPOT=true $(basename "$0") --yes
The effective target is always printed first, with a WARN for every value that
differs from the config.env default.
EOF
}

plan_text() {
  cat <<EOF
cluster-up.sh will create (skipping what already exists) in project ${PROJECT_ID}:
  - APIs:        container.googleapis.com, compute.googleapis.com
  - VPC:         ${NETWORK} (custom mode), subnet ${SUBNET} (${SUBNET_RANGE}, ${REGION})
  - Cloud NAT:   router ${ROUTER_NAME} + nat ${NAT_NAME}
  - GKE cluster: ${CLUSTER_NAME} (zonal, ${ZONE}, private nodes)
  - Node pool:   ${NODE_POOL}: ${NODE_COUNT} x $(machine_type) (accelerator=${ACCELERATOR}, spot=${USE_SPOT})
These cost real money: $(cost_text)
EOF
}

# Rough cost text. ESTIMATES ONLY (not verified against the price list): the
# CPU default is 3 x c3-standard-8 ~ $1.1-1.3/h for the nodes, plus boot disks,
# Cloud NAT (~$0.045/h + data) and possibly a $0.10/h cluster management fee
# when the one-free-zonal-cluster credit is already used => ~ $1.2-1.5/h, or
# ~ $29-36 per day left running. Other shapes: no figure, see the calculator.
cost_text() {
  if [[ "${ACCELERATOR}" == "cpu" && "$(machine_type)" == "c3-standard-8" && "${NODE_COUNT}" == "3" && "${USE_SPOT}" == "false" ]]; then
    # shellcheck disable=SC2016 # the $ are literal dollar signs
    printf 'approx $1.2-1.5/hour (~$29-36 per day) for 3 x c3-standard-8 + disks + NAT (+ possible $0.10/h cluster fee); approx, check cloud.google.com/products/calculator'
  else
    printf 'cost depends on %s x %s (accelerator=%s, spot=%s); no estimate for this shape, check cloud.google.com/products/calculator' \
      "${NODE_COUNT}" "$(machine_type)" "${ACCELERATOR}" "${USE_SPOT}"
  fi
}

# ── failure bookkeeping ──────────────────────────────────────────────────────
# Each create step records itself BEFORE running, so a create that fails half
# way (or is Ctrl-C'd) is still listed as possibly existing and billing. A
# resource found already existing is recorded the moment it is detected
# ("existing ..."), so a re-run that fails later (authorized-networks update,
# default-pool delete) still prints the billing / recovery banner.
TOUCHED=""
touched() { TOUCHED="${TOUCHED}  - $*"$'\n'; }

on_exit() {
  local rc=$?
  trap - EXIT
  if [[ "${rc}" -ne 0 && -n "${TOUCHED}" ]] && ! is_dry_run; then
    local pfx down
    pfx="$(override_env_prefix)"
    down="$(pinned_target_prefix)./scripts/cluster-down.sh --ignore-state --yes"
    {
      printf '\n!! cluster-up.sh FAILED (exit %s) while billable resources exist or were being created.\n' "${rc}"
      printf '!! These may now exist and be BILLING in project %s (created in this run or already there):\n%s' "${PROJECT_ID}" "${TOUCHED}"
      printf '!! Recover (idempotent, resumes where it stopped):  %s./scripts/cluster-up.sh --yes\n' "${pfx}"
      printf '!! Or tear everything down:                         %s\n' "${down}"
      printf '!!   (pinned to THIS run: every name explicit + --ignore-state, so an older state file cannot retarget it)\n'
      printf '!! Check what exists:  gcloud container clusters list --project %s\n' "${PROJECT_ID}"
    } >&2
  fi
  exit "${rc}"
}

# ── quota preflight (non-fatal) ──────────────────────────────────────────────
# vCPUs of the node machine type, from its trailing "-N" (c3-standard-8 -> 8).
machine_vcpus() {
  local mt
  mt="$(machine_type)"
  [[ "${mt##*-}" =~ ^[0-9]+$ ]] && printf '%s' "${mt##*-}"
}

# vCPUs of the temporary e2-medium default pool that `clusters create` always
# adds (1 node, step 5; step 6 deletes it). It counts against quota while it
# exists, on top of the real pool.
DEFAULT_POOL_VCPUS=2

# Regional quota metric that the node CPUs are charged to.
quota_metric() {
  case "$(machine_type)" in
  c3-*) printf 'C3_CPUS' ;;
  g2-*) printf 'G2_CPUS' ;;
  n2-*) printf 'N2_CPUS' ;;
  *) printf 'CPUS' ;;
  esac
}

# quota_row METRIC OUTPUT : prints "limit usage" for METRIC from the csv rows
# `metric,limit,usage` (nothing when the metric is absent).
quota_row() {
  printf '%s\n' "$2" | awk -F, -v m="$1" '$1 == m { print $2 " " $3; exit }'
}

# quota_check SCOPE OUTPUT METRIC NEED WHAT : one headroom check, warn-only.
quota_check() {
  local scope="$1" out="$2" metric="$3" need="$4" what="$5" row limit usage headroom
  row="$(quota_row "${metric}" "${out}")"
  if [[ -z "${row}" ]]; then
    warn "quota metric ${metric} not found in ${scope}; continuing without a quota check (parsing UNVERIFIED)"
    return 0
  fi
  limit="${row%% *}"
  usage="${row##* }"
  headroom="$(awk -v l="${limit}" -v u="${usage}" 'BEGIN { if (l ~ /^[0-9.]+$/ && u ~ /^[0-9.]+$/) printf "%d", l - u }')"
  if [[ -z "${headroom}" ]]; then
    warn "could not parse quota row '${row}'; continuing (parsing UNVERIFIED)"
  elif [[ "${headroom}" -lt "${need}" ]]; then
    warn "QUOTA: ${metric} headroom in ${scope} is ${headroom} vCPUs (limit ${limit}, used ${usage}); ${what} needs ${need}. Node pool creation will probably fail: request more quota first (on a re-run, nodes that already exist are inside 'used'). Continuing anyway."
  else
    log "quota ok: ${metric} headroom ${headroom} >= ${need} vCPUs (${scope})"
  fi
}

# Warns (never aborts) when the project lacks CPU-quota headroom for the nodes
# AND for the temporary e2-medium default pool (+2 vCPU). Checked:
#   1. the regional metric of the node machine type (C3_CPUS, G2_CPUS, ...);
#   2. the regional metric of the e2-medium default pool (E2_CPUS if the region
#      reports it, else CPUS) - folded into 1. when both are the same metric;
#   3. the GLOBAL CPUS_ALL_REGIONS (from `compute project-info describe`, whose
#      help says it holds the project's global quotas): nodes + default pool.
# A failing probe, an unknown metric or unparsable output only produces a
# warning: this check is a courtesy, not a gate.
# UNVERIFIED: the csv/flatten parsing, and that these metric names are what the
# live API returns (CPUS_ALL_REGIONS, E2_CPUS), were only exercised against the
# test stub, never against the real API.
quota_preflight() {
  local metric vcpus need need_all
  metric="$(quota_metric)"
  vcpus="$(machine_vcpus || true)"
  step "quota preflight (non-fatal): ${metric} in ${REGION}, CPUS_ALL_REGIONS"
  if [[ -z "${vcpus}" ]]; then
    warn "cannot derive vCPUs from machine type '$(machine_type)'; skipping quota preflight"
    return 0
  fi
  need=$((NODE_COUNT * vcpus))
  need_all=$((need + DEFAULT_POOL_VCPUS))
  if is_dry_run; then
    printf '# would check %s quota in %s (need >= %s vCPUs = %s x %s; real runs only, warns but never aborts)\n' \
      "${metric}" "${REGION}" "${need}" "${NODE_COUNT}" "${vcpus}"
    printf '# would check the temporary e2-medium default pool: E2_CPUS (else CPUS) in %s, need >= %s vCPUs\n' \
      "${REGION}" "${DEFAULT_POOL_VCPUS}"
    printf '# would check CPUS_ALL_REGIONS (project-wide), need >= %s vCPUs = %s + %s for the default pool\n' \
      "${need_all}" "${need}" "${DEFAULT_POOL_VCPUS}"
    return 0
  fi
  if [[ "${SKIP_QUOTA_PREFLIGHT}" == "true" ]]; then
    log "SKIP_QUOTA_PREFLIGHT=true; not checking ${metric} quota"
    return 0
  fi
  if [[ "${USE_SPOT}" == "true" ]]; then
    warn "USE_SPOT=true: spot VMs may be charged to different quota metrics; ${metric} preflight skipped"
    return 0
  fi
  local -a regional=(gcloud compute regions describe "${REGION}" --project "${PROJECT_ID}"
    --flatten 'quotas[]' --format 'csv[no-heading](quotas.metric,quotas.limit,quotas.usage)')
  local -a global=(gcloud compute project-info describe --project "${PROJECT_ID}"
    --flatten 'quotas[]' --format 'csv[no-heading](quotas.metric,quotas.limit,quotas.usage)')
  local out_r out_g dp_metric need_node="${need}"
  printf '+ %s\n' "$(format_cmd "${regional[@]}")" >&2
  if ! out_r="$("${regional[@]}")"; then
    warn "quota probe failed; continuing without a quota check (does ${metric} have >= ${need} free vCPUs in ${REGION}?)"
  else
    dp_metric=CPUS
    [[ -n "$(quota_row E2_CPUS "${out_r}")" ]] && dp_metric=E2_CPUS
    if [[ "${dp_metric}" == "${metric}" ]]; then
      need_node=$((need + DEFAULT_POOL_VCPUS))
      quota_check "${REGION}" "${out_r}" "${metric}" "${need_node}" "${NODE_COUNT} x $(machine_type) + the temporary e2-medium default pool (${DEFAULT_POOL_VCPUS} vCPU)"
    else
      quota_check "${REGION}" "${out_r}" "${metric}" "${need_node}" "${NODE_COUNT} x $(machine_type)"
      quota_check "${REGION}" "${out_r}" "${dp_metric}" "${DEFAULT_POOL_VCPUS}" "the temporary e2-medium default pool"
    fi
  fi
  printf '+ %s\n' "$(format_cmd "${global[@]}")" >&2
  if ! out_g="$("${global[@]}")"; then
    warn "global quota probe failed; continuing without a CPUS_ALL_REGIONS check (is it >= ${need_all} vCPUs free?)"
  else
    quota_check "project-wide" "${out_g}" CPUS_ALL_REGIONS "${need_all}" "${NODE_COUNT} x $(machine_type) + the temporary e2-medium default pool (${DEFAULT_POOL_VCPUS} vCPU)"
  fi
}

# ── step 1 ───────────────────────────────────────────────────────────────────
# `services enable` is natively idempotent (a no-op for enabled APIs), so no
# existence probe is needed here.
enable_apis() {
  step "1/7 enable APIs"
  run gcloud services enable \
    container.googleapis.com compute.googleapis.com \
    --project "${PROJECT_ID}"
}

# ── step 2 ───────────────────────────────────────────────────────────────────
# Custom-mode VPC: we choose the subnets, instead of auto-creating one subnet in
# every region as the default "auto" mode does.
create_network() {
  step "2/7 VPC ${NETWORK}"
  if resource_exists "${NETWORK}" gcloud compute networks list --project "${PROJECT_ID}"; then
    log "VPC ${NETWORK} exists; skipping"
    touched "existing VPC ${NETWORK} (free)"
    return 0
  fi
  touched "VPC ${NETWORK} (free)"
  run gcloud compute networks create "${NETWORK}" \
    --project "${PROJECT_ID}" \
    --subnet-mode custom
}

# ── step 3 ───────────────────────────────────────────────────────────────────
# A VPC-native cluster needs two *secondary* ranges on the subnet: one for Pod
# IPs and one for Service (ClusterIP) IPs. Private Google access lets nodes
# without external IPs reach Google APIs (Artifact Registry, GCS, ...).
create_subnet() {
  step "3/7 subnet ${SUBNET}"
  # `--regions` (plural) is a valid filter flag of `compute ... list`; it is
  # NOT deprecated (only --regexp and the NAME positional are). Checked in
  # `gcloud compute networks subnets list --help` (gcloud 586.0.0).
  if resource_exists "${SUBNET}" gcloud compute networks subnets list \
    --project "${PROJECT_ID}" --regions "${REGION}"; then
    log "subnet ${SUBNET} exists; skipping"
    touched "existing subnet ${SUBNET} (free)"
    return 0
  fi
  touched "subnet ${SUBNET} (free)"
  run gcloud compute networks subnets create "${SUBNET}" \
    --project "${PROJECT_ID}" \
    --network "${NETWORK}" \
    --region "${REGION}" \
    --range "${SUBNET_RANGE}" \
    --secondary-range "${PODS_RANGE_NAME}=${PODS_RANGE},${SERVICES_RANGE_NAME}=${SERVICES_RANGE}" \
    --enable-private-ip-google-access
}

# ── step 4 ───────────────────────────────────────────────────────────────────
# Private nodes have no public IP, so they need Cloud NAT to reach the internet
# (Hugging Face for model weights, ghcr.io / docker.io for images).
create_nat() {
  step "4/7 Cloud Router ${ROUTER_NAME} + Cloud NAT ${NAT_NAME}"
  if resource_exists "${ROUTER_NAME}" gcloud compute routers list \
    --project "${PROJECT_ID}" --regions "${REGION}"; then
    log "router ${ROUTER_NAME} exists; skipping"
    touched "existing Cloud Router ${ROUTER_NAME} (free)"
  else
    touched "Cloud Router ${ROUTER_NAME} (free)"
    run gcloud compute routers create "${ROUTER_NAME}" \
      --project "${PROJECT_ID}" \
      --network "${NETWORK}" \
      --region "${REGION}"
  fi
  # In --dry-run the router is "absent" and every command is printed. In a real
  # run the router exists by now (found, or just created), so listing NATs on
  # it is valid.
  if resource_exists_listed "${NAT_NAME}" gcloud compute routers nats list \
    --project "${PROJECT_ID}" --router "${ROUTER_NAME}" --region "${REGION}"; then
    log "NAT ${NAT_NAME} exists; skipping"
    touched "existing Cloud NAT ${NAT_NAME} (~\$0.045/h + data, BILLING)"
    return 0
  fi
  touched "Cloud NAT ${NAT_NAME} (~\$0.045/h + data, BILLING)"
  run gcloud compute routers nats create "${NAT_NAME}" \
    --project "${PROJECT_ID}" \
    --router "${ROUTER_NAME}" \
    --region "${REGION}" \
    --auto-allocate-nat-external-ips \
    --nat-all-subnet-ip-ranges
}

# ── step 5 ───────────────────────────────────────────────────────────────────
# Flag by flag:
#   --zone                 zonal cluster: one control plane, nodes in one zone.
#   --enable-ip-alias +    VPC-native: Pods/Services get real VPC IPs taken
#   --*-secondary-range-*  from the subnet's secondary ranges (step 3).
#   --enable-private-nodes nodes get no public IPs (egress goes via Cloud NAT).
#   --master-ipv4-cidr     /28 for Google's peered control-plane network.
#   --enable-master-authorized-networks / --master-authorized-networks
#                          the control plane keeps a public endpoint, but only
#                          these CIDRs may reach it (default: your egress IP).
#   --enable-dataplane-v2  Cilium/eBPF networking, NetworkPolicy built in.
#   --workload-pool        Workload Identity: Pods get Google identities
#                          without node-wide service-account keys.
#   --release-channel      Google picks and auto-upgrades the version.
#   --enable-shielded-nodes, --shielded-secure-boot,
#   --shielded-integrity-monitoring
#                          verified boot chain + runtime integrity checks.
#   --no-enable-legacy-authorization
#                          RBAC only (no legacy ABAC). Valid in gcloud 586.0.0
#                          (`clusters create --help` documents it), though
#                          redundant on current GKE where ABAC is off by
#                          default; kept as an explicit, harmless pin. Basic
#                          auth / client certs are already off by default.
#   --num-nodes 1 ...      the installed gcloud has no flag to name or skip the
#                          initial pool (no --node-pool-name; the pool is always
#                          "default-pool"), so the cluster is born with a small
#                          1-node e2-medium pool that step 6 deletes once the
#                          real pool exists. Kept deliberately instead of
#                          creating the c3 pool inside `clusters create`: a
#                          quota/stock-out failure then happens at the pool step
#                          and leaves a healthy cluster that a plain re-run
#                          resumes, rather than a half-built cluster in ERROR.
#   --disk-type pd-balanced
#                          pinned on the temporary pool too (e2 supports it).
create_cluster() {
  step "5/7 GKE cluster ${CLUSTER_NAME}"
  if resource_exists "${CLUSTER_NAME}" gcloud container clusters list \
    --project "${PROJECT_ID}" --zone "${ZONE}"; then
    log "cluster ${CLUSTER_NAME} exists; skipping create"
    touched "existing cluster ${CLUSTER_NAME} (BILLING; control plane may incur \$0.10/h)"
    sync_authorized_networks
    return 0
  fi
  local authorized
  authorized="$(resolve_authorized_networks)"
  [[ -n "${authorized}" ]] || die "master authorized networks resolved to empty"

  touched "GKE cluster ${CLUSTER_NAME} + 1 x e2-medium default-pool node (BILLING; control plane may incur \$0.10/h)"
  run gcloud container clusters create "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}" \
    --network "${NETWORK}" \
    --subnetwork "${SUBNET}" \
    --enable-ip-alias \
    --cluster-secondary-range-name "${PODS_RANGE_NAME}" \
    --services-secondary-range-name "${SERVICES_RANGE_NAME}" \
    --enable-private-nodes \
    --master-ipv4-cidr "${MASTER_CIDR}" \
    --enable-master-authorized-networks \
    --master-authorized-networks "${authorized}" \
    --enable-dataplane-v2 \
    --workload-pool "${PROJECT_ID}.svc.id.goog" \
    --release-channel "${RELEASE_CHANNEL}" \
    --enable-shielded-nodes \
    --shielded-secure-boot \
    --shielded-integrity-monitoring \
    --no-enable-legacy-authorization \
    --num-nodes 1 \
    --machine-type e2-medium \
    --disk-size 30 \
    --disk-type pd-balanced
}

# Re-run path: bring the master authorized networks in line with the CURRENT
# egress IP / MASTER_AUTHORIZED_NETWORKS. A changed home IP otherwise makes
# kubectl time out with no explanation. The update is idempotent.
#
# Which list ends up on the cluster:
#   - MASTER_AUTHORIZED_NETWORKS set (explicit)  => REPLACE: exactly that list.
#   - empty, egress IP auto-detected             => MERGE: the cluster's current
#     list (already probed below) PLUS the detected /32, so CIDRs added at
#     create time or by hand are never silently dropped. Old home IPs therefore
#     accumulate; AUTHORIZED_NETWORKS_REPLACE=true makes this case replace
#     (current list := detected /32) to prune them.
# If the current list cannot be read, merge mode does NOT update (a blind
# update could drop CIDRs); replace mode updates unconditionally (idempotent).
#
# UNVERIFIED: the exact output format of
#   --format "value(masterAuthorizedNetworksConfig.cidrBlocks[].cidrBlock)"
# was not checked against the real API; separators ';' ',' and whitespace are
# all accepted and the comparison is order-insensitive.
sync_authorized_networks() {
  local want ip="" current norm_want norm_current merge=false
  if [[ -n "${MASTER_AUTHORIZED_NETWORKS}" ]]; then
    want="${MASTER_AUTHORIZED_NETWORKS}"
  else
    if ! want="$(resolve_authorized_networks)" || [[ -z "${want}" ]]; then
      warn "could not determine the CIDR to authorize; leaving master authorized networks unchanged (if kubectl times out: set MASTER_AUTHORIZED_NETWORKS=<your-cidr> and re-run)"
      return 0
    fi
    ip="${want}"
    [[ "${AUTHORIZED_NETWORKS_REPLACE}" == "true" ]] || merge=true
  fi
  if current="$(gcloud container clusters describe "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" --zone "${ZONE}" \
    --format 'value(masterAuthorizedNetworksConfig.cidrBlocks[].cidrBlock)')"; then
    norm_current="$(normalize_cidrs "${current}")"
    if [[ "${merge}" == "true" ]]; then
      want="$(normalize_cidrs "${current}" "${ip}" | join_lines)"
    fi
    norm_want="$(normalize_cidrs "${want}")"
    if [[ "${norm_want}" == "${norm_current}" ]]; then
      log "master authorized networks already ${want}; unchanged"
      return 0
    fi
    if [[ "${merge}" == "true" ]]; then
      log "master authorized networks: adding ${ip} to the existing list (current: ${current:-<none>}; new list: ${want}); other CIDRs are kept (AUTHORIZED_NETWORKS_REPLACE=true replaces the list instead)"
    else
      log "master authorized networks differ (current: ${current:-<none>}; wanted: ${want}); replacing the list"
    fi
  elif [[ "${merge}" == "true" ]]; then
    warn "could not read the current master authorized networks; NOT updating them (a blind update could drop CIDRs). If kubectl times out: set MASTER_AUTHORIZED_NETWORKS=<full-list> (replaces) or AUTHORIZED_NETWORKS_REPLACE=true, and re-run"
    return 0
  else
    warn "could not read current master authorized networks; updating unconditionally (idempotent)"
  fi
  run gcloud container clusters update "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}" \
    --enable-master-authorized-networks \
    --master-authorized-networks "${want}" ||
    die "updating master authorized networks failed. If kubectl cannot reach the cluster after your IP changed, retry, or set MASTER_AUTHORIZED_NETWORKS=<cidr> and re-run $(basename "$0") --yes"
}

# ── step 6 ───────────────────────────────────────────────────────────────────
# --num-nodes is PER ZONE; the cluster is zonal, so it is the total (3).
# --workload-metadata GKE_METADATA turns on the Workload Identity metadata
# server on each node. --node-labels lets manifests target these nodes.
# --disk-type: pinned (default pd-balanced); C3 does not support pd-standard.
# GPU: gpu-driver-version=default makes GKE install the NVIDIA driver.
# Spot VMs are ~60-90% cheaper but can be reclaimed at any time.
create_node_pool() {
  step "6/7 node pool ${NODE_POOL} (${ACCELERATOR})"
  if resource_exists "${NODE_POOL}" gcloud container node-pools list \
    --project "${PROJECT_ID}" --cluster "${CLUSTER_NAME}" --zone "${ZONE}"; then
    log "node pool ${NODE_POOL} exists; skipping (delete it to change machine type)"
    touched "existing node pool ${NODE_POOL} (${NODE_COUNT} VMs BILLING)"
  else
    # `extra` may hold zero or more flags; the ${extra[@]+...} expansion below
    # stays safe under `set -u` on bash 3.2 even when it is empty.
    local -a extra=()
    if [[ "${ACCELERATOR}" == "gpu" ]]; then
      extra+=(--machine-type "${GPU_MACHINE_TYPE}"
        --accelerator "type=${GPU_TYPE},count=${GPU_COUNT},gpu-driver-version=default")
    else
      extra+=(--machine-type "${CPU_MACHINE_TYPE}")
    fi
    if [[ "${USE_SPOT}" == "true" ]]; then
      extra+=(--spot)
    fi

    touched "node pool ${NODE_POOL}: ${NODE_COUNT} x $(machine_type) (the main cost: ${NODE_COUNT} VMs BILLING)"
    run gcloud container node-pools create "${NODE_POOL}" \
      --project "${PROJECT_ID}" \
      --cluster "${CLUSTER_NAME}" \
      --zone "${ZONE}" \
      --num-nodes "${NODE_COUNT}" \
      --disk-size "${NODE_DISK_SIZE_GB}" \
      --disk-type "${NODE_DISK_TYPE}" \
      --workload-metadata GKE_METADATA \
      --shielded-secure-boot \
      --shielded-integrity-monitoring \
      --enable-autorepair \
      --node-labels "llm-d.ai/pool=model-server" \
      ${extra[@]+"${extra[@]}"}
  fi

  # Drop the default pool only now, so the cluster never has zero nodes.
  # (resource_gone assumes "present" in --dry-run so the delete is printed.)
  if resource_gone default-pool gcloud container node-pools list \
    --project "${PROJECT_ID}" --cluster "${CLUSTER_NAME}" --zone "${ZONE}"; then
    log "default-pool already removed; skipping"
  else
    run gcloud container node-pools delete default-pool \
      --project "${PROJECT_ID}" \
      --cluster "${CLUSTER_NAME}" \
      --zone "${ZONE}" \
      --quiet
  fi
}

# ── step 7 ───────────────────────────────────────────────────────────────────
get_credentials() {
  step "7/7 kubectl credentials"
  run gcloud container clusters get-credentials "${CLUSTER_NAME}" \
    --project "${PROJECT_ID}" \
    --zone "${ZONE}"
}

# Record the names after the cluster exists (see lib.sh for the precedence).
record_state() {
  if is_dry_run; then
    printf '\n# would write the effective names to %s (mode 600) once the cluster exists\n' "${CLUSTER_STATE_FILE}"
    return 0
  fi
  if [[ -r "${CLUSTER_STATE_FILE}" ]] && ! state_matches_effective; then
    warn "overwriting ${CLUSTER_STATE_FILE}; it described a DIFFERENT target: $(state_file_values | tr '\n' ' ')"
    warn "that earlier cluster is NOT deleted; remove it with its own names (see 'gcloud container clusters list --project ${PROJECT_ID}')"
  fi
  write_state_file
}

summary() {
  # The short command is only right when the state file records THIS target
  # (it is read by cluster-down.sh). If it could not be written, an older file
  # may still describe another cluster: pin the names and skip the file.
  local down="./scripts/cluster-down.sh --yes"
  if ! state_matches_effective; then
    down="$(pinned_target_prefix)./scripts/cluster-down.sh --ignore-state --yes"
  fi
  cat <<EOF >&2

Cluster '${CLUSTER_NAME}' is ready in ${PROJECT_ID}/${ZONE}.
  kubectl context: $(kube_context)
  next:            kubectl --context $(kube_context) get nodes -o wide

COST WARNING: $(cost_text)
Spot=${USE_SPOT}. Run ${down} when you are done.
If kubectl later times out, your egress IP probably changed: re-run
cluster-up.sh --yes (re-syncs the master authorized networks: your new egress IP
is ADDED to the existing list; AUTHORIZED_NETWORKS_REPLACE=true replaces it).
EOF
  # Last thing on screen, because kubectl is useless without it.
  if auth_plugin_missing; then print_auth_plugin_warning; fi
}

main() {
  parse_common_args "$@"
  validate_cluster_config
  print_target_banner
  require_yes "$(plan_text)"
  if ! is_dry_run; then
    require_cmd gcloud
    auth_plugin_missing && print_auth_plugin_warning
    # Ctrl-C / TERM go through `exit`, so the EXIT trap reports what may bill.
    trap on_exit EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM
  fi

  enable_apis
  quota_preflight
  create_network
  create_subnet
  create_nat
  create_cluster
  record_state
  create_node_pool
  get_credentials

  if is_dry_run; then
    printf '\n# dry-run: nothing was executed. Re-run with --yes to create.\n'
    printf '# COST WARNING: %s\n' "$(cost_text)"
    printf '# Run ./scripts/cluster-down.sh --yes when done.\n'
  else
    summary
  fi
}

main "$@"
