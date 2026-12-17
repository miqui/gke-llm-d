#!/usr/bin/env bash
# lib-llmd.sh — helpers for the llm-d layer (llm-d-up.sh, llm-d-down.sh,
# smoke-test.sh). Sourced, never executed.
#
# Deliberately self-contained: it does NOT source scripts/lib.sh (owned by the
# cluster layer) so the two layers can evolve independently. The conventions are
# kept identical on purpose:
#   * `+ cmd` lines: stdout in --dry-run, stderr when really executing.
#   * --dry-run executes NOTHING (no probes, no network, no file writes).
#   * Mutating scripts need --yes, otherwise print the plan and exit 2.
# shellcheck shell=bash
# shellcheck disable=SC2034 # LLMD_* paths/vars are consumed by the sourcing scripts

LLMD_LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LLMD_ROOT="$(cd "${LLMD_LIB_DIR}/.." && pwd)"

# Which of the cluster-identity variables did the caller set explicitly?
# Captured BEFORE config.env fills in defaults: llmd_apply_state_target needs to
# tell "you exported CLUSTER_NAME" from "config.env's default CLUSTER_NAME".
LLMD_IDENTITY_KEYS="PROJECT_ID ZONE CLUSTER_NAME"
LLMD_EXPLICIT_KEYS=""
for _k in ${LLMD_IDENTITY_KEYS}; do
  if [[ -n "${!_k:-}" ]]; then LLMD_EXPLICIT_KEYS="${LLMD_EXPLICIT_KEYS} ${_k}"; fi
done
unset _k
LLMD_STATE_APPLIED_KEYS="" # keys whose value came from the cluster state file
LLMD_TARGET_NOTE=""        # where the expected kube-context came from

# config.env's CLUSTER_STATE_FILE default is <repo>/.cache/cluster-state.env (the
# cluster layer, scripts/lib.sh, resolves it the same way, so both layers agree
# on the file). Without this it would resolve relative to the caller's cwd.
: "${CLUSTER_STATE_FILE:=${LLMD_ROOT}/.cache/cluster-state.env}"

# config.env is the single source of truth; exported env vars override it.
# shellcheck source=../config.env
# shellcheck source-path=SCRIPTDIR
. "${LLMD_ROOT}/config.env"

# ── paths ────────────────────────────────────────────────────────────────────
# Upstream llm-d checkout (gitignored). The overlay in
# manifests/modelserver-qwen-cpu/kustomization.yaml refers to it through the
# relative path ../../.cache/llm-d, so this location is fixed on purpose.
#
# Why a pinned shallow clone (and not vendoring a copy, a git submodule or a
# `github.com/...?ref=` kustomize remote)?
#   * The upstream CPU recipe is a *kustomize base* spread over several
#     directories (guides/optimized-baseline/..., guides/recipes/modelserver/...)
#     that reference each other with relative `../../..` paths, and the router
#     values files live there too. A clone keeps that tree intact.
#   * Vendoring would fork ~30 upstream files into this repo and rot silently.
#   * A kustomize remote ref would make `kubectl kustomize` do hidden network
#     calls, and cannot verify the commit SHA; we verify it explicitly below.
#   * A directory resource outside the kustomization root is allowed by
#     kustomize (only loose *files* are restricted), so no
#     --load-restrictor=LoadRestrictionsNone is needed.
LLMD_CACHE_DIR="${LLMD_ROOT}/.cache"
LLMD_CLONE_DIR="${LLMD_CACHE_DIR}/llm-d"
# The generated render wrapper lives in a PRIVATE per-invocation directory
# ${LLMD_RENDER_PREFIX}.XXXXXX (see llmd_write_render_layer), never in one shared
# path: two deployments from the same checkout must not overwrite each other's
# wrapper. LLMD_RENDER_DIR is empty until the directory is created.
LLMD_RENDER_PREFIX="${LLMD_CACHE_DIR}/render"
LLMD_RENDER_DIR=""
LLMD_ROUTER_BASE_VALUES="${LLMD_CLONE_DIR}/guides/recipes/router/base.values.yaml"
LLMD_ROUTER_GUIDE_VALUES="${LLMD_CLONE_DIR}/guides/optimized-baseline/router/optimized-baseline.values.yaml"
# Ours: shrinks the router's CPU/memory requests to fit next to a 5-CPU replica.
LLMD_ROUTER_LAB_VALUES="${LLMD_ROOT}/manifests/router/cpu-lab.values.yaml"

# Upstream names the model-server Deployment <namePrefix>decode (see the base's
# kustomization.yaml). Exposed so up/down/smoke agree on one name.
LLMD_MODELSERVER_DEPLOY="optimized-baseline-cpu-vllm-decode"

# The one CRD in the GAIE v1-manifests.yaml release asset (checked for v1.6.2).
LLMD_GAIE_CRD="inferencepools.inference.networking.k8s.io"

# CPU one model-server replica requests, in millicores. MUST equal the cpu
# request in manifests/modelserver-qwen-cpu/patch-vllm.yaml (tests/llmd/test-render.sh
# asserts they agree); used only for the free-CPU preflight warning.
LLMD_REPLICA_CPU_MILLI=5000

# CPU the router pod requests (EPP 250m + Envoy 250m in
# manifests/router/cpu-lab.values.yaml; tests/llmd/test-render.sh asserts they
# agree). The capacity preflight runs BEFORE the router is installed, so it adds
# this to the per-node need while the router Deployment does not exist yet.
LLMD_ROUTER_CPU_MILLI=500

# --request-timeout for every read-only kubectl probe. kubectl's default is "no
# timeout", so a half-dead API endpoint would hang a preflight forever.
LLMD_REQ_TIMEOUT="30s"

# The overlay's Deployment selector: stable on purpose (see patch-vllm.yaml). An
# existing Deployment with any other selector cannot be updated in place.
LLMD_EXPECTED_SELECTOR='{"llm-d.ai/role":"decode"}'

# Key variables echoed in the target banner; a value that differs from the
# literal config.env default triggers a WARN (ambient `export NAMESPACE=...`
# from a how-to must not silently retarget the run).
LLMD_BANNER_VARS=(PROJECT_ID ZONE CLUSTER_NAME NAMESPACE GUIDE_NAME MODEL MODEL_REPLICAS)

DRY_RUN=false
ASSUME_YES=false

# ── logging (stderr, so stdout stays clean for `+ cmd` lines) ────────────────
log() { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
warn() { printf '[%s] WARN: %s\n' "$(basename "$0")" "$*" >&2; }
die() {
  printf '[%s] ERROR: %s\n' "$(basename "$0")" "$*" >&2
  exit 1
}
die_usage() {
  printf '[%s] ERROR: %s\n' "$(basename "$0")" "$*" >&2
  exit 2
}

is_dry_run() { [[ "${DRY_RUN}" == "true" ]]; }

# step "title": section header. In dry-run it goes to stdout as a `# comment`
# so the whole output reads like a shell script.
step() {
  if is_dry_run; then
    printf '\n# %s\n' "$*"
  else
    printf '\n==> %s\n' "$*" >&2
  fi
}

# ── flag parsing ─────────────────────────────────────────────────────────────
# The calling script must define usage(). Unknown flags exit 2.
llmd_parse_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    -n | --dry-run) DRY_RUN=true ;;
    -y | --yes) ASSUME_YES=true ;;
    *)
      usage >&2
      die_usage "unknown argument: $1"
      ;;
    esac
    shift
  done
}

# Mutating scripts call this once after parsing. Without --yes (and without
# --dry-run) it switches to *plan mode*: the script continues in dry-run
# fashion (executing nothing), then llmd_finish_plan prints the refusal and
# exits 2. That way "print the plan" and "--dry-run" can never drift apart.
PLAN_ONLY=false
llmd_require_yes() {
  is_dry_run && return 0
  [[ "${ASSUME_YES}" == "true" ]] && return 0
  PLAN_ONLY=true
  DRY_RUN=true
}
llmd_finish_plan() {
  [[ "${PLAN_ONLY}" == "true" ]] || return 0
  printf '\nRefusing to continue without --yes (this was only the plan; use --dry-run to preview without the refusal).\n' >&2
  exit 2
}

# ── command execution ────────────────────────────────────────────────────────
# Quote one argument for display only (never fed back into a shell).
quote_arg() {
  local s="$1" sq="'"
  if [[ -n "${s}" && "${s}" =~ ^[A-Za-z0-9_@%+=:,./-]+$ ]]; then
    printf '%s' "${s}"
  else
    printf "'%s'" "${s//${sq}/${sq}\\${sq}${sq}}"
  fi
}

format_cmd() {
  local out="" a
  for a in "$@"; do
    out+="$(quote_arg "${a}") "
  done
  printf '%s' "${out% }"
}

# run CMD ARGS... : dry-run => print `+ cmd` on stdout and do nothing;
# otherwise echo `+ cmd` on stderr and execute.
run() {
  if is_dry_run; then
    printf '+ %s\n' "$(format_cmd "$@")"
  else
    printf '+ %s\n' "$(format_cmd "$@")" >&2
    "$@"
  fi
}

# run_pipe CMD1 ARGS... '|' CMD2 ARGS... : same as `run`, for one pipeline.
# Prints `+ cmd1 | cmd2`. It is DISPLAYED as a pipeline but EXECUTED as two
# sequential steps (CMD1's output is captured, then fed to CMD2): a real pipe
# starts both processes concurrently, which made their relative order — and so
# any call log — non-deterministic. Failure of either step fails the whole.
# (Plain arrays instead of namerefs: macOS ships bash 3.2.)
run_pipe() {
  local src=() dst=() seen_pipe=false a
  for a in "$@"; do
    if [[ "${seen_pipe}" == "false" && "${a}" == "|" ]]; then
      seen_pipe=true
    elif [[ "${seen_pipe}" == "true" ]]; then
      dst+=("${a}")
    else
      src+=("${a}")
    fi
  done
  local line data
  line="$(format_cmd "${src[@]}") | $(format_cmd "${dst[@]}")"
  if is_dry_run; then
    printf '+ %s\n' "${line}"
  else
    printf '+ %s\n' "${line}" >&2
    data="$("${src[@]}")" || return $?
    "${dst[@]}" <<<"${data}"
  fi
}

# note "text": a `# ...` line shown in dry-run output only (explains a step that
# has no literal command, e.g. a generated file).
note() {
  if is_dry_run; then printf '# %s\n' "$*"; else log "$*"; fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found on PATH: $1"
}

# ── validation ───────────────────────────────────────────────────────────────
# Cheap, offline checks that are safe in --dry-run too.
llmd_validate_config() {
  case "${ACCELERATOR}" in
  cpu) ;;
  gpu) die_usage "ACCELERATOR=gpu is not implemented in the llm-d layer yet (only the CPU overlay manifests/modelserver-qwen-cpu exists)" ;;
  *) die_usage "ACCELERATOR must be 'cpu' (got '${ACCELERATOR}')" ;;
  esac
  [[ "${MODEL_REPLICAS}" =~ ^[1-9][0-9]*$ ]] ||
    die_usage "MODEL_REPLICAS must be a positive integer (got '${MODEL_REPLICAS}')"
  [[ "${LLMD_READY_TIMEOUT}" =~ ^[0-9]+$ ]] ||
    die_usage "LLMD_READY_TIMEOUT must be an integer number of seconds (got '${LLMD_READY_TIMEOUT}')"
  [[ "${LLMD_DELETE_TIMEOUT}" =~ ^[1-9][0-9]*$ ]] ||
    die_usage "LLMD_DELETE_TIMEOUT must be a positive integer number of seconds (got '${LLMD_DELETE_TIMEOUT}')"
  [[ "${VLLM_CPU_RESERVED_CPUS}" =~ ^[0-9]+$ ]] ||
    die_usage "VLLM_CPU_RESERVED_CPUS must be a non-negative integer (got '${VLLM_CPU_RESERVED_CPUS}')"
  [[ -n "${NAMESPACE}" && -n "${GUIDE_NAME}" && -n "${MODEL}" ]] ||
    die_usage "NAMESPACE, GUIDE_NAME and MODEL must not be empty"
  case "${NAMESPACE}" in
  default | kube-system | kube-public | kube-node-lease)
    die_usage "refusing to use system namespace '${NAMESPACE}' (down would delete it)"
    ;;
  esac
}

# ── kubectl context safety ───────────────────────────────────────────────────
# Context name that `gcloud container clusters get-credentials` creates.
llmd_expected_context() {
  if [[ -n "${LLMD_EXPECT_CONTEXT}" && "${LLMD_EXPECT_CONTEXT}" != "auto" ]]; then
    printf '%s' "${LLMD_EXPECT_CONTEXT}"
  else
    printf 'gke_%s_%s_%s' "${PROJECT_ID}" "${ZONE}" "${CLUSTER_NAME}"
  fi
}

# Cluster identity (PROJECT_ID / ZONE / CLUSTER_NAME) decides the expected
# kube-context. scripts/cluster-up.sh records the names it really used in
# $CLUSTER_STATE_FILE (KEY=VALUE lines, written by scripts/lib.sh), so after a
# cluster-up with overridden names the llm-d scripts find the right context
# without the user re-exporting anything. Rules (per key):
#   * the file is only PARSED against a whitelist, never sourced;
#   * a key the caller did NOT set explicitly takes the recorded value;
#   * an explicit value that DIFFERS from the recorded one => refuse (exit 2):
#     which cluster is meant is ambiguous and this layer deletes a namespace;
#   * LLMD_EXPECT_CONTEXT set to a literal context (or "any") skips the file.
# Reading a local file is safe in --dry-run too (it only changes what is printed).
llmd_apply_state_target() {
  LLMD_STATE_APPLIED_KEYS=""
  LLMD_TARGET_NOTE=""
  if [[ -n "${LLMD_EXPECT_CONTEXT}" && "${LLMD_EXPECT_CONTEXT}" != "auto" ]]; then
    return 0
  fi
  local f="${CLUSTER_STATE_FILE}" line k v conflicts="" origin=""
  [[ -r "${f}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" == *"="* && "${line}" != "#"* ]] || continue
    k="${line%%=*}"
    v="${line#*=}"
    case " ${LLMD_IDENTITY_KEYS} " in
    *" ${k} "*) ;;
    *) continue ;;
    esac
    if [[ ! "${v}" =~ ^[A-Za-z0-9._:/@+-]+$ ]]; then
      warn "ignoring unsafe/empty value for ${k} in ${f}"
      continue
    fi
    [[ "${!k}" == "${v}" ]] && continue
    case " ${LLMD_EXPLICIT_KEYS} " in
    *" ${k} "*)
      conflicts="${conflicts}
         ${k}: you set '${!k}', the state file records '${v}'"
      ;;
    *)
      printf -v "${k}" '%s' "${v}"
      LLMD_STATE_APPLIED_KEYS="${LLMD_STATE_APPLIED_KEYS} ${k}"
      ;;
    esac
  done <"${f}"
  if [[ -n "${conflicts}" ]]; then
    die_usage "your explicit settings contradict the cluster that scripts/cluster-up.sh recorded in ${f}:${conflicts}
       Refusing to guess which cluster you mean (this layer deploys into / deletes a namespace of it).
       Either unset those variables (the recorded values are then used), or export exactly the
       names cluster-up.sh was run with, or name the kube-context yourself with
       LLMD_EXPECT_CONTEXT=<context> (skips this check), or delete the state file."
  fi
  for k in ${LLMD_IDENTITY_KEYS}; do
    case " ${LLMD_STATE_APPLIED_KEYS} " in
    *" ${k} "*) v="state file" ;;
    *)
      case " ${LLMD_EXPLICIT_KEYS} " in
      *" ${k} "*) v="environment" ;;
      *) v="config.env default" ;;
      esac
      ;;
    esac
    origin="${origin}${origin:+, }${k}=${!k} (${v})"
  done
  LLMD_TARGET_NOTE="${origin}"
  log "expected kube-context $(llmd_expected_context) from ${origin}; state file ${f}"
}

# LLMD_CTX is the kube-context EVERY kubectl/helm call of the llm-d scripts is
# pinned to (`kubectl --context "$LLMD_CTX"`, `helm --kube-context "$LLMD_CTX"`),
# so a `kubectl config use-context` in another terminal while a script runs
# cannot redirect a helm upgrade or a namespace delete to another cluster.
# Only `kubectl config current-context` (to learn it) is unpinned in the scripts;
# lib's llmd_render_modelserver (used standalone by tests) is pure local rendering.
#   * real run : the current context, read once (validated by llmd_preflight)
#   * dry-run  : never asks kubectl; the expected context (or a placeholder when
#                LLMD_EXPECT_CONTEXT=any), so the printed commands show the pin.
LLMD_CTX=""
llmd_resolve_context() {
  llmd_apply_state_target
  if is_dry_run; then
    if [[ "${LLMD_EXPECT_CONTEXT}" == "any" ]]; then
      LLMD_CTX="<current-context>"
    else
      LLMD_CTX="$(llmd_expected_context)"
    fi
    return 0
  fi
  command -v kubectl >/dev/null 2>&1 || return 0 # llmd_preflight reports it
  LLMD_CTX="$(kubectl config current-context 2>/dev/null || true)"
}

# Always printed (also with --yes and --dry-run): WHAT this run will touch.
# Then one WARN per key variable whose effective value differs from the literal
# config.env default, computed in a clean `env -i` shell so ambient exports
# cannot hide themselves. (The upstream guide tells users to `export NAMESPACE=...
# MODEL=... GUIDE_NAME=...`, which would silently retarget these scripts.)
llmd_banner() {
  {
    printf 'effective target:\n'
    printf '  kube-context : %s\n' "${LLMD_CTX:-<none>}"
    printf '  gcp          : project %s, zone %s, cluster %s\n' "${PROJECT_ID}" "${ZONE}" "${CLUSTER_NAME}"
    printf '  namespace    : %s\n' "${NAMESPACE}"
    printf '  release      : %s\n' "${GUIDE_NAME}"
    printf '  model        : %s\n' "${MODEL}"
    printf '  replicas     : %s\n' "${MODEL_REPLICAS}"
  } >&2
  local defaults line key def
  # shellcheck disable=SC2016 # the single-quoted program is meant for the child shell
  if ! defaults="$(env -i "${BASH}" -c '. "$1"; shift; for v; do printf "%s=%s\n" "$v" "${!v}"; done' \
    _ "${LLMD_ROOT}/config.env" "${LLMD_BANNER_VARS[@]}")"; then
    warn "could not read the config.env defaults to compare against"
    return 0
  fi
  while IFS= read -r line; do
    key="${line%%=*}"
    def="${line#*=}"
    if [[ "${!key-}" != "${def}" ]]; then
      case " ${LLMD_STATE_APPLIED_KEYS} " in
      *" ${key} "*) warn "${key}='${!key-}' differs from the config.env default '${def}' (taken from the cluster state file ${CLUSTER_STATE_FILE})" ;;
      *) warn "${key}='${!key-}' differs from the config.env default '${def}' (exported in your shell or an inline override?)" ;;
      esac
    fi
  done <<<"${defaults}"
}

# Refuse to touch a cluster other than the lab cluster by accident (we are about
# to create ~20 vCPU of workloads and delete a namespace). Skipped when
# LLMD_EXPECT_CONTEXT=any (e.g. a local kind cluster). Never runs in dry-run.
# Order matters: context name -> (GKE only) auth plugin -> API reachable, so a
# missing plugin is reported as such and not as a networking problem.
# Usage: llmd_preflight CMD...  (commands that must be on PATH)
llmd_preflight() {
  is_dry_run && return 0
  local cmd want
  for cmd in "$@"; do require_cmd "${cmd}"; done
  [[ -n "${LLMD_CTX}" ]] ||
    die "kubectl has no current context. Run scripts/cluster-up.sh (or gcloud container clusters get-credentials) first."
  want="$(llmd_expected_context)"
  if [[ "${LLMD_EXPECT_CONTEXT}" != "any" && "${LLMD_CTX}" != "${want}" ]]; then
    die "kubectl context is '${LLMD_CTX}', expected '${want}'${LLMD_TARGET_NOTE:+ (from ${LLMD_TARGET_NOTE})}.
       Switch to it:  gcloud container clusters get-credentials ${CLUSTER_NAME} --zone ${ZONE} --project ${PROJECT_ID}
       If the cluster was created with other names, export the SAME CLUSTER_NAME / ZONE / PROJECT_ID you gave
       scripts/cluster-up.sh (or unset them: the names recorded in ${CLUSTER_STATE_FILE} are used then).
       Only for a non-GKE context (e.g. kind) set LLMD_EXPECT_CONTEXT=<that exact context>;
       LLMD_EXPECT_CONTEXT=any disables this safety check altogether."
  fi
  log "kubectl context: ${LLMD_CTX} (all kubectl/helm calls are pinned to it)"
  if [[ "${LLMD_CTX}" == gke_* ]] && ! command -v "${LLMD_AUTH_PLUGIN}" >/dev/null 2>&1; then
    die "'${LLMD_CTX}' is a GKE context, but ${LLMD_AUTH_PLUGIN} is not on PATH, so kubectl cannot authenticate to it.
       Install it:  gcloud components install gke-gcloud-auth-plugin
       (if gcloud answers that its component manager is disabled for this installation, it was installed by a
        package manager: gcloud then prints the equivalent package-manager command; or follow
        https://cloud.google.com/kubernetes-engine/docs/how-to/cluster-access-for-kubectl#install_plugin )
       Then check:  command -v gke-gcloud-auth-plugin   (open a new shell if PATH changed)."
  fi
  kubectl --context "${LLMD_CTX}" get --raw=/readyz --request-timeout=20s >/dev/null ||
    die "cluster API at context '${LLMD_CTX}' is not reachable. Read kubectl's error above: an auth/credentials message
       is not a network problem. If it is a timeout on a cluster with a restricted public endpoint, a likely cause is that your
       current public IP is not in the master authorized networks (re-run scripts/cluster-up.sh to re-sync it)."
}

# spec.selector of a Deployment cannot change. If a model-server Deployment from
# an older version of this repo (selector with llm-d.ai/guide + llm-d.ai/model)
# exists, `kubectl apply` would fail late with "field is immutable" after the
# router was already upgraded; say so up front. Real runs only.
llmd_check_existing_selector() {
  is_dry_run && return 0
  local sel
  sel="$(kubectl --context "${LLMD_CTX}" get deployment "${LLMD_MODELSERVER_DEPLOY}" \
    --namespace "${NAMESPACE}" --ignore-not-found --request-timeout "${LLMD_REQ_TIMEOUT}" -o 'jsonpath={.spec.selector.matchLabels}')" ||
    die "could not read deployment ${LLMD_MODELSERVER_DEPLOY} in ${NAMESPACE}"
  if [[ -n "${sel}" && "${sel}" != "${LLMD_EXPECTED_SELECTOR}" ]]; then
    die "deployment ${NAMESPACE}/${LLMD_MODELSERVER_DEPLOY} has selector ${sel}, this repo's overlay needs ${LLMD_EXPECTED_SELECTOR}
       and a Deployment's selector is immutable. Run scripts/llm-d-down.sh --yes first (deletes namespace ${NAMESPACE}), then re-run llm-d-up.sh."
  fi
  # The router chart creates fixed-name objects (e.g. ConfigMap "envoy"), so a
  # second release cannot live in the same namespace: a different GUIDE_NAME than
  # the installed one fails at helm with an ownership error. Say so up front.
  local guide
  guide="$(kubectl --context "${LLMD_CTX}" get deployment "${LLMD_MODELSERVER_DEPLOY}" \
    --namespace "${NAMESPACE}" --ignore-not-found --request-timeout "${LLMD_REQ_TIMEOUT}" -o 'jsonpath={.metadata.labels.llm-d\.ai/guide}')" ||
    die "could not read deployment ${LLMD_MODELSERVER_DEPLOY} in ${NAMESPACE}"
  if [[ -n "${guide}" && "${guide}" != "${GUIDE_NAME}" ]]; then
    die "namespace ${NAMESPACE} already runs llm-d release '${guide}'; GUIDE_NAME='${GUIDE_NAME}' would install a second router there and helm refuses (fixed-name objects).
       Run scripts/llm-d-down.sh --yes with GUIDE_NAME=${guide} first, or use another NAMESPACE."
  fi
}

# The model-server Deployment's selector is only `llm-d.ai/role: decode` and its
# required pod anti-affinity matches the same label (see
# manifests/modelserver-qwen-cpu/patch-vllm.yaml). Any OTHER Deployment in the
# namespace whose pods carry llm-d.ai/role=decode would (a) be counted by that
# anti-affinity, so the two could never share a node, and (b) have its pods
# adopted/fought over by selectors that overlap. Refuse up front instead of
# leaving Pending pods or a tug-of-war. Real runs only.
llmd_check_decode_collision() {
  is_dry_run && return 0
  local rows name role others=""
  rows="$(kubectl --context "${LLMD_CTX}" get deployments --namespace "${NAMESPACE}" \
    --request-timeout "${LLMD_REQ_TIMEOUT}" \
    -o 'jsonpath={range .items[*]}{.metadata.name}{" "}{.spec.template.metadata.labels.llm-d\.ai/role}{"\n"}{end}')" ||
    die "could not list deployments in ${NAMESPACE}"
  while read -r name role; do
    if [[ "${role}" == "decode" && "${name}" != "${LLMD_MODELSERVER_DEPLOY}" ]]; then
      others="${others} ${name}"
    fi
  done <<<"${rows}"
  if [[ -n "${others}" ]]; then
    die "namespace ${NAMESPACE} has other Deployment(s) whose pods are labelled llm-d.ai/role=decode:${others}
       This repo's model-server Deployment selects pods by that label alone and uses it for its required
       pod anti-affinity, so a second decode Deployment would collide with it. Use another NAMESPACE, or remove
       the other Deployment(s)."
  fi
}

# Sum Kubernetes CPU quantities ("250m", "2", "7910m", "1.5"), one per line on
# stdin, and print the total in millicores.
llmd_cpu_milli_sum() {
  awk '/m$/ { sub(/m$/, ""); s += $0; next } NF { s += $0 * 1000 } END { printf "%d", s + 0 }'
}

llmd_fmt_cpu() { awk -v m="$1" 'BEGIN { printf "%.1f", m / 1000 }'; }

# Non-fatal capacity preflight (real runs only): are there enough schedulable
# model-server nodes, and does each have enough unrequested CPU for one replica?
# Only nodes labelled $LLMD_NODE_SELECTOR (set by cluster-up.sh on the llm-d
# pool) count, so a leftover default-pool is ignored; with no labelled node at
# all (e.g. kind) it falls back to every node and says so. Pods of the decode
# role are excluded from "requested": a re-run replaces them in place.
llmd_check_capacity() {
  is_dry_run && return 0
  local nodes name status rest ready=() n alloc raw req free need router_note=""
  # The router is not installed yet on a first run, but its pod (0.5 CPU) will
  # land on SOME node, so every node must be able to hold replica + router.
  # Once the router Deployment exists its requests are in "requested" already.
  need="${LLMD_REPLICA_CPU_MILLI}"
  if [[ -z "$(kubectl --context "${LLMD_CTX}" get deployment "${GUIDE_NAME}-epp" --namespace "${NAMESPACE}" \
    --ignore-not-found --request-timeout "${LLMD_REQ_TIMEOUT}" -o name 2>/dev/null || true)" ]]; then
    need=$((need + LLMD_ROUTER_CPU_MILLI))
    router_note=" = $(llmd_fmt_cpu "${LLMD_REPLICA_CPU_MILLI}") per replica + $(llmd_fmt_cpu "${LLMD_ROUTER_CPU_MILLI}") for the router pod, which is not installed yet and may land on any node"
  fi
  nodes="$(kubectl --context "${LLMD_CTX}" get nodes --selector "${LLMD_NODE_SELECTOR}" --no-headers --request-timeout "${LLMD_REQ_TIMEOUT}" 2>/dev/null || true)"
  if [[ -z "${nodes}" ]]; then
    warn "no nodes labelled ${LLMD_NODE_SELECTOR}; counting ALL nodes (expected on kind; on GKE this would include a leftover default-pool)"
    nodes="$(kubectl --context "${LLMD_CTX}" get nodes --no-headers --request-timeout "${LLMD_REQ_TIMEOUT}" 2>/dev/null || true)"
  fi
  while read -r name status rest; do
    if [[ "${status}" == "Ready" ]]; then ready+=("${name}"); fi
  done <<<"${nodes}"
  # Required anti-affinity => one replica per node. Fewer schedulable nodes than
  # replicas means the extra pods stay Pending forever; say so up front.
  if ((${#ready[@]} < MODEL_REPLICAS)); then
    warn "only ${#ready[@]} Ready schedulable model-server node(s) for ${MODEL_REPLICAS} replicas; replicas beyond ${#ready[@]} will stay Pending (one per node)"
  fi
  for n in ${ready[@]+"${ready[@]}"}; do
    raw="$(kubectl --context "${LLMD_CTX}" get node "${n}" --request-timeout "${LLMD_REQ_TIMEOUT}" -o 'jsonpath={.status.allocatable.cpu}' 2>/dev/null)" || {
      warn "cannot read allocatable CPU of node ${n}; skipping its CPU check"
      continue
    }
    alloc="$(printf '%s\n' "${raw}" | llmd_cpu_milli_sum)"
    if ! raw="$(kubectl --context "${LLMD_CTX}" get pods --all-namespaces \
      --field-selector "spec.nodeName=${n},status.phase!=Succeeded,status.phase!=Failed" \
      --selector 'llm-d.ai/role!=decode' --request-timeout "${LLMD_REQ_TIMEOUT}" \
      -o 'jsonpath={range .items[*]}{range .spec.containers[*]}{.resources.requests.cpu}{"\n"}{end}{end}' 2>/dev/null)"; then
      warn "cannot list pods on node ${n}; skipping its CPU check"
      continue
    fi
    req="$(printf '%s\n' "${raw}" | llmd_cpu_milli_sum)"
    free=$((alloc - req))
    if ((free < need)); then
      warn "node ${n}: ~$(llmd_fmt_cpu "${free}") CPU free (allocatable $(llmd_fmt_cpu "${alloc}") - requested $(llmd_fmt_cpu "${req}") by other pods) < $(llmd_fmt_cpu "${need}") needed${router_note}; its pod may stay Pending ('Insufficient cpu')"
    else
      log "node ${n}: ~$(llmd_fmt_cpu "${free}") CPU free (need $(llmd_fmt_cpu "${need}"))"
    fi
  done
}

# ── upstream clone ───────────────────────────────────────────────────────────
# Prints the commit of the clone, or nothing when absent/unusable.
llmd_clone_head() {
  [[ -d "${LLMD_CLONE_DIR}/.git" ]] || return 0
  git -C "${LLMD_CLONE_DIR}" rev-parse HEAD 2>/dev/null || true
}

# llmd_fetch_commit DIR [REPO COMMIT REF]: make DIR a depth-1 checkout of exactly
# COMMIT (defaults: LLM_D_REPO / LLM_D_COMMIT / LLM_D_REF). DIR must not exist.
#
# Why not `git clone --branch $LLM_D_REF`? That fetches the branch TIP, and the
# tip moves on every upstream backport, so a pin that is "verified after the
# clone" breaks the first time upstream merges anything. Fetching the SHA itself
# is stable: GitHub serves any reachable commit (uploadpack.allowReachableSHA1InWant).
# Fallback for servers that refuse that: fetch the branch with growing depth
# until the SHA is in it (fails if the commit is older than the deepest fetch).
llmd_fetch_commit() {
  local dir="$1" repo="${2:-${LLM_D_REPO}}" commit="${3:-${LLM_D_COMMIT}}" ref="${4:-${LLM_D_REF}}"
  local depth target="FETCH_HEAD" found=false
  run git init --quiet "${dir}" || return 1
  run git -C "${dir}" remote add origin "${repo}" || return 1
  if ! run git -C "${dir}" fetch --quiet --depth 1 origin "${commit}"; then
    warn "server refused to fetch ${commit:0:12} directly; fetching ${ref} with more history instead"
    target="${commit}"
    for depth in 50 500; do
      run git -C "${dir}" fetch --quiet --depth "${depth}" origin "${ref}" || continue
      if git -C "${dir}" cat-file -e "${commit}^{commit}" 2>/dev/null; then
        found=true
        break
      fi
    done
    [[ "${found}" == "true" ]] || return 1
  fi
  run git -C "${dir}" -c advice.detachedHead=false checkout --quiet "${target}"
}

# Ensure .cache/llm-d is a shallow checkout of exactly $LLM_D_COMMIT.
# Fails loudly on any mismatch — a different commit must be a conscious bump of
# LLM_D_COMMIT in config.env, not a silent upgrade.
llmd_ensure_clone() {
  if is_dry_run; then
    note "skip if ${LLMD_CLONE_DIR#"${LLMD_ROOT}"/} already exists at ${LLM_D_COMMIT:0:12}"
    run git init --quiet "${LLMD_CLONE_DIR}"
    run git -C "${LLMD_CLONE_DIR}" remote add origin "${LLM_D_REPO}"
    run git -C "${LLMD_CLONE_DIR}" fetch --quiet --depth 1 origin "${LLM_D_COMMIT}"
    note "fallback if the server refuses a bare SHA: fetch ${LLM_D_REF} with --depth 50/500, then checkout ${LLM_D_COMMIT:0:12}"
    run git -C "${LLMD_CLONE_DIR}" -c advice.detachedHead=false checkout --quiet FETCH_HEAD
    run git -C "${LLMD_CLONE_DIR}" rev-parse HEAD
    note "must equal LLM_D_COMMIT=${LLM_D_COMMIT} (else abort)"
    return 0
  fi
  local head
  head="$(llmd_clone_head)"
  if [[ -z "${head}" ]]; then
    # Absent or half-initialised (an earlier fetch died): start clean. The path
    # is a fixed child of the repo's .cache, never user input.
    [[ "${LLMD_CLONE_DIR}" == "${LLMD_CACHE_DIR}/"* ]] || die "refusing to touch ${LLMD_CLONE_DIR}"
    rm -rf "${LLMD_CLONE_DIR}"
    mkdir -p "${LLMD_CACHE_DIR}"
    if ! llmd_fetch_commit "${LLMD_CLONE_DIR}"; then
      rm -rf "${LLMD_CLONE_DIR}"
      die "could not fetch commit ${LLM_D_COMMIT} of ${LLM_D_REPO} (network? wrong LLM_D_COMMIT?)"
    fi
    head="$(llmd_clone_head)"
  else
    log "reusing existing clone ${LLMD_CLONE_DIR} (${head:0:12})"
  fi
  if [[ "${head}" != "${LLM_D_COMMIT}" ]]; then
    die "upstream clone is at ${head:-<none>} but LLM_D_COMMIT=${LLM_D_COMMIT}.
       The cache is stale (LLM_D_COMMIT was bumped?): rm -rf ${LLMD_CLONE_DIR} and re-run."
  fi
  log "upstream llm-d pinned: ${LLM_D_REF} @ ${head:0:12}"
}

# ── overlay rendering ────────────────────────────────────────────────────────
# manifests/modelserver-qwen-cpu is renderable on its own (with config.env
# defaults baked in). To honour exported overrides (MODEL_REPLICAS, MODEL,
# GUIDE_NAME, VLLM_CPU_IMAGE/TAG, VLLM_CPU_RESERVED_CPUS) without editing
# committed files, we generate a tiny wrapper kustomization in a private
# directory .cache/render.XXXXXX (mktemp -d, one per invocation, removed on
# exit/INT/TERM) that layers those values on top.
# (The resource path must be RELATIVE: kustomize rejects absolute roots. The
# private directory sits directly under .cache, at the same depth as the old
# shared .cache/render, so ../../manifests/... stays correct.)

# _llmd_trap_add SIGNAL COMMAND: run COMMAND on SIGNAL in addition to whatever
# trap the sourcing script already set (`trap -p` prints `trap -- 'cmd' SIG`).
_llmd_trap_add() {
  local sig="$1" cmd="$2" prev
  prev="$(trap -p "${sig}")"
  if [[ -n "${prev}" ]]; then
    eval "set -- ${prev}"
    cmd="$3; ${cmd}"
  fi
  # shellcheck disable=SC2064 # expanded now on purpose: cmd is fixed text
  trap "${cmd}" "${sig}"
}

# Removes this invocation's render directory (idempotent; safe in a trap).
llmd_cleanup_render_dir() {
  if [[ -n "${LLMD_RENDER_DIR}" ]]; then
    rm -rf "${LLMD_RENDER_DIR}"
    LLMD_RENDER_DIR=""
  fi
}

# Creates (once per invocation) the private render directory and arranges for it
# to be removed on exit, Ctrl-C and TERM. Existing traps are kept: ours runs
# after them. INT/TERM end the script via `exit`, so the EXIT trap fires too.
# NOT called in dry-run (which must create nothing).
llmd_make_render_dir() {
  [[ -z "${LLMD_RENDER_DIR}" ]] || return 0
  mkdir -p "${LLMD_CACHE_DIR}"
  LLMD_RENDER_DIR="$(mktemp -d "${LLMD_RENDER_PREFIX}.XXXXXX")" ||
    die "cannot create a private render directory under ${LLMD_CACHE_DIR}"
  _llmd_trap_add EXIT 'llmd_cleanup_render_dir'
  _llmd_trap_add INT 'llmd_cleanup_render_dir; exit 130'
  _llmd_trap_add TERM 'llmd_cleanup_render_dir; exit 143'
}

# The labels are applied with includeSelectors: false — the Deployment selector
# is pinned by the overlay and must never depend on MODEL/GUIDE_NAME.
llmd_write_render_layer() {
  local model_label="${MODEL##*/}"
  llmd_make_render_dir
  cat >"${LLMD_RENDER_DIR}/kustomization.yaml" <<EOF
# GENERATED by scripts/lib-llmd.sh from config.env — do not edit, do not commit.
apiVersion: kustomize.config.k8s.io/v1beta1
kind: Kustomization
resources:
  - ../../manifests/modelserver-qwen-cpu
replicas:
  - name: ${LLMD_MODELSERVER_DEPLOY}
    count: ${MODEL_REPLICAS}
images:
  - name: docker.io/vllm/vllm-openai-cpu
    newName: ${VLLM_CPU_IMAGE}
    newTag: ${VLLM_CPU_TAG}
labels:
  - pairs:
      llm-d.ai/guide: ${GUIDE_NAME}
      llm-d.ai/model: ${model_label}
    includeSelectors: false
    includeTemplates: true
patches:
  - target:
      kind: Deployment
      name: ${LLMD_MODELSERVER_DEPLOY}
    patch: |-
      - op: replace
        path: /spec/template/spec/containers/0/args/0
        value: "${MODEL}"
  - target:
      kind: Deployment
      name: ${LLMD_MODELSERVER_DEPLOY}
    patch: |-
      apiVersion: apps/v1
      kind: Deployment
      metadata:
        name: ${LLMD_MODELSERVER_DEPLOY}
      spec:
        template:
          spec:
            containers:
              - name: modelserver
                env:
                  - name: VLLM_CPU_NUM_OF_RESERVED_CPU
                    value: "${VLLM_CPU_RESERVED_CPUS}"
EOF
}

# Prints the final model-server manifests to stdout (offline; needs the clone).
llmd_render_modelserver() {
  [[ -d "${LLMD_CLONE_DIR}/guides" ]] ||
    die "upstream clone missing at ${LLMD_CLONE_DIR}; run scripts/llm-d-up.sh first"
  llmd_write_render_layer
  kubectl kustomize "${LLMD_RENDER_DIR}"
}

# Label selector that matches the model-server pods (router contract).
llmd_pod_selector() { printf 'llm-d.ai/guide=%s,llm-d.ai/role=decode' "${GUIDE_NAME}"; }
