#!/usr/bin/env bash
# lib.sh — shared helpers for the gke-llm-d scripts. Sourced, never executed.
#
# Provides: logging, the --dry-run / --yes flag handling, a `run` helper that
# either prints or executes a command, existence probes, config validation and
# egress-IP detection. Written for bash 3.2 (macOS default) and newer.
#
# The llm-d layer may source this file but must not edit it; put extra helpers
# in scripts/lib-llmd.sh instead.
# shellcheck shell=bash

# Resolve the repo root from this file's location (not from the caller's cwd).
LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "${LIB_DIR}/.." && pwd)"
export REPO_ROOT

# Variables the cluster scripts report in the target banner / warn about when
# they differ from the literal config.env default.
TARGET_KEYS="PROJECT_ID REGION ZONE CLUSTER_NAME NETWORK SUBNET SUBNET_RANGE \
PODS_RANGE_NAME PODS_RANGE SERVICES_RANGE_NAME SERVICES_RANGE MASTER_CIDR \
ROUTER_NAME NAT_NAME NODE_POOL NODE_COUNT RELEASE_CHANNEL ACCELERATOR \
CPU_MACHINE_TYPE GPU_MACHINE_TYPE GPU_TYPE GPU_COUNT NODE_DISK_SIZE_GB \
NODE_DISK_TYPE USE_SPOT MASTER_AUTHORIZED_NETWORKS"
# The subset that identifies WHICH resources exist; recorded in the state file.
STATE_KEYS="PROJECT_ID REGION ZONE CLUSTER_NAME NETWORK SUBNET ROUTER_NAME NAT_NAME NODE_POOL"

# Remember which keys the caller set explicitly (non-empty, same semantics as
# the `: "${VAR:=default}"` form) BEFORE config.env fills in defaults. Needed
# for the precedence rule in apply_state_file below.
EXPLICIT_KEYS=""
for _k in ${TARGET_KEYS}; do
  if [[ -n "${!_k:-}" ]]; then EXPLICIT_KEYS="${EXPLICIT_KEYS} ${_k}"; fi
done
unset _k
STATE_APPLIED_KEYS="" # keys whose value came from the state file

# config.env is the single source of truth; exported env vars override it.
# shellcheck source-path=SCRIPTDIR source=../config.env
. "${REPO_ROOT}/config.env"

DRY_RUN=false
ASSUME_YES=false
IGNORE_STATE=false # --ignore-state (down/status): do not read the state file

# ── logging (stderr, so stdout stays clean for `+ cmd` lines) ────────────────
log() { printf '[%s] %s\n' "$(basename "$0")" "$*" >&2; }
warn() { printf '[%s] WARN: %s\n' "$(basename "$0")" "$*" >&2; }
die() {
  printf '[%s] ERROR: %s\n' "$(basename "$0")" "$*" >&2
  exit 1
}
# Usage / bad-input errors exit 2, matching the "needs --yes" convention.
die_usage() {
  printf '[%s] ERROR: %s\n' "$(basename "$0")" "$*" >&2
  exit 2
}

# ── flag parsing ─────────────────────────────────────────────────────────────
# Handles the common flags; the calling script must define `usage()`.
parse_common_args() {
  while [[ $# -gt 0 ]]; do
    case "$1" in
    -h | --help)
      usage
      exit 0
      ;;
    -n | --dry-run) DRY_RUN=true ;;
    -y | --yes) ASSUME_YES=true ;;
    --ignore-state)
      # Only the scripts that read the state file (down, status) accept it.
      [[ "${ACCEPT_IGNORE_STATE:-false}" == "true" ]] || {
        usage >&2
        die_usage "unknown argument: $1"
      }
      IGNORE_STATE=true
      ;;
    *)
      usage >&2
      die_usage "unknown argument: $1"
      ;;
    esac
    shift
  done
}

is_dry_run() { [[ "${DRY_RUN}" == "true" ]]; }

# Mutating scripts call this with a human-readable plan. In --dry-run it is a
# no-op; otherwise, without --yes, the plan is printed and we exit 2.
require_yes() {
  local plan="$1"
  is_dry_run && return 0
  [[ "${ASSUME_YES}" == "true" ]] && return 0
  {
    printf '%s\n\n' "${plan}"
    printf 'Refusing to continue without --yes (use --dry-run to preview commands).\n'
  } >&2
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
# otherwise echo `+ cmd` on stderr (so you can learn the exact commands) and run.
run() {
  if is_dry_run; then
    printf '+ %s\n' "$(format_cmd "$@")"
  else
    printf '+ %s\n' "$(format_cmd "$@")" >&2
    "$@"
  fi
}

# step "title": section header (stdout in dry-run so it reads as a script).
step() {
  if is_dry_run; then
    printf '\n# %s\n' "$*"
  else
    printf '\n==> %s\n' "$*" >&2
  fi
}

require_cmd() {
  command -v "$1" >/dev/null 2>&1 || die "required command not found on PATH: $1"
}

# ── existence probes ─────────────────────────────────────────────────────────
# resource_exists NAME LIST_CMD...   (LIST_CMD is a `gcloud ... list` prefix)
# Uses `list --filter name=NAME` rather than `describe`: an empty result means
# "absent", while an auth/network error makes the probe itself fail loudly. With
# `describe` both look like "non-zero exit", and a transient error could make
# cluster-down.sh think a billable resource is already gone.
# In --dry-run nothing is probed and every resource is treated as absent.
resource_exists() {
  local name="$1" out
  shift
  is_dry_run && return 1
  out="$("$@" --filter="name=${name}" --format="value(name)")" ||
    die "existence probe failed: $(format_cmd "$@")"
  [[ -n "${out}" ]]
}

# resource_gone NAME LIST_CMD... : the mirror image for delete scripts. A
# dry-run assumes the resource is present, so every delete command is printed.
resource_gone() {
  is_dry_run && return 1
  ! resource_exists "$@"
}

# Same probes for list commands that do NOT accept --filter. Known case:
# `gcloud compute routers nats list` (gcloud 586.0.0 answers "unrecognized
# arguments: --filter"). The names are listed and compared line by line.
resource_exists_listed() {
  local name="$1" out
  shift
  is_dry_run && return 1
  out="$("$@" --format="value(name)")" ||
    die "existence probe failed: $(format_cmd "$@")"
  grep -qxF -- "${name}" <<<"${out}"
}

resource_gone_listed() {
  is_dry_run && return 1
  ! resource_exists_listed "$@"
}

# ── config validation ────────────────────────────────────────────────────────
validate_accelerator() {
  case "${ACCELERATOR}" in
  cpu | gpu) ;;
  *) die_usage "ACCELERATOR must be 'cpu' or 'gpu' (got '${ACCELERATOR}')" ;;
  esac
}

validate_cluster_config() {
  validate_accelerator
  case "${USE_SPOT}" in
  true | false) ;;
  *) die_usage "USE_SPOT must be 'true' or 'false' (got '${USE_SPOT}')" ;;
  esac
  case "${AUTHORIZED_NETWORKS_REPLACE}" in
  true | false) ;;
  *) die_usage "AUTHORIZED_NETWORKS_REPLACE must be 'true' or 'false' (got '${AUTHORIZED_NETWORKS_REPLACE}')" ;;
  esac
  [[ "${NODE_COUNT}" =~ ^[1-9][0-9]*$ ]] ||
    die_usage "NODE_COUNT must be a positive integer (got '${NODE_COUNT}')"
  [[ "${NODE_DISK_SIZE_GB}" =~ ^[1-9][0-9]*$ ]] ||
    die_usage "NODE_DISK_SIZE_GB must be a positive integer (got '${NODE_DISK_SIZE_GB}')"
  [[ -n "${PROJECT_ID}" ]] || die_usage "PROJECT_ID is empty"
  # GKE always creates its initial pool as "default-pool" and step 6 of
  # cluster-up.sh deletes it. A model pool with that name would be mistaken for
  # it (existence check) and then deleted: success with zero worker nodes.
  [[ "${NODE_POOL}" != "default-pool" ]] ||
    die_usage "NODE_POOL must not be 'default-pool': it is the name of GKE's temporary initial pool, which cluster-up.sh deletes (use e.g. llm-d-pool)"
  [[ "${NODE_DISK_TYPE}" =~ ^[a-z][a-z0-9-]*$ ]] ||
    die_usage "NODE_DISK_TYPE must look like pd-balanced (got '${NODE_DISK_TYPE}')"
  # C3 does not support pd-standard boot disks.
  if [[ "${NODE_DISK_TYPE}" == "pd-standard" && "$(machine_type)" == c3-* ]]; then
    die_usage "NODE_DISK_TYPE=pd-standard is not supported on $(machine_type) (use pd-balanced)"
  fi
}

# ── master authorized networks ───────────────────────────────────────────────
# Prints the CIDR list allowed to reach the (public) control-plane endpoint.
# MASTER_AUTHORIZED_NETWORKS wins; otherwise the caller's egress IP is
# detected with curl — at run time only. --dry-run never touches the network.
resolve_authorized_networks() {
  if [[ -n "${MASTER_AUTHORIZED_NETWORKS}" ]]; then
    printf '%s' "${MASTER_AUTHORIZED_NETWORKS}"
    return 0
  fi
  if is_dry_run; then
    printf '%s' '<YOUR_EGRESS_IP>/32'
    return 0
  fi
  require_cmd curl
  local ip
  ip="$(curl -fsS --max-time 10 https://api.ipify.org)" ||
    die "could not detect egress IP; set MASTER_AUTHORIZED_NETWORKS=<cidr>"
  ip="${ip//[[:space:]]/}"
  [[ "${ip}" =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] ||
    die "egress IP lookup returned '${ip}'; set MASTER_AUTHORIZED_NETWORKS=<cidr>"
  printf '%s/32' "${ip}"
}

# ── kubectl ──────────────────────────────────────────────────────────────────
# Context name that `gcloud container clusters get-credentials` creates.
kube_context() { printf 'gke_%s_%s_%s' "${PROJECT_ID}" "${ZONE}" "${CLUSTER_NAME}"; }

# ── effective target: banner, override warnings, state file ──────────────────
# Which machine type the node pool will use.
machine_type() {
  if [[ "${ACCELERATOR}" == "gpu" ]]; then
    printf '%s' "${GPU_MACHINE_TYPE}"
  else
    printf '%s' "${CPU_MACHINE_TYPE}"
  fi
}

# The literal config.env default of VAR, read in a CLEAN subshell (`env -i`) so
# neither the caller's environment nor the state file can leak into it.
# The values are read ONCE into _CONFIG_DEFAULTS by load_config_defaults, which
# must run in the main shell: an assignment made inside `$(...)` is lost, and
# every lookup would then fork a fresh bash. print_target_banner calls it up
# front; a later `$(config_default X)` only reads the inherited cache.
_CONFIG_DEFAULTS=""
load_config_defaults() {
  [[ -z "${_CONFIG_DEFAULTS}" ]] || return 0
  local -a keys
  local out
  read -r -a keys <<<"${TARGET_KEYS}"
  # shellcheck disable=SC2016 # the snippet is meant to expand in the child shell
  if ! out="$(env -i REPO_ROOT="${REPO_ROOT}" "${BASH:-/bin/bash}" -c \
    '. "$1"; shift; for k in "$@"; do printf "%s=%s\n" "$k" "${!k-}"; done' \
    _ "${REPO_ROOT}/config.env" "${keys[@]}")"; then
    return 1
  fi
  _CONFIG_DEFAULTS="${out}"
}

config_default() {
  local want="$1" line
  load_config_defaults || return 1
  while IFS= read -r line; do
    if [[ "${line%%=*}" == "${want}" ]]; then
      printf '%s' "${line#*=}"
      return 0
    fi
  done <<<"${_CONFIG_DEFAULTS}"
  return 1
}

# Where an effective value came from (for messages).
value_source() {
  case " ${STATE_APPLIED_KEYS} " in
  *" $1 "*)
    printf 'state file %s' "${CLUSTER_STATE_FILE}"
    return 0
    ;;
  esac
  case " ${EXPLICIT_KEYS} " in
  *" $1 "*) printf 'environment' ;;
  *) printf 'config.env' ;;
  esac
}

# "VAR=value " for every key whose effective value differs from the default, so
# recovery hints can be pasted verbatim (an override missing from the next
# command would silently retarget it).
# Optional argument: the space-separated key list to consider (default: all).
override_env_prefix() {
  local k v d out="" klist="${1:-${TARGET_KEYS}}"
  for k in ${klist}; do
    v="${!k:-}"
    d="$(config_default "${k}" || true)"
    if [[ "${v}" != "${d}" ]]; then out+="${k}=$(quote_arg "${v}") "; fi
  done
  printf '%s' "${out}"
}

# "KEY=value " for EVERY state key, with its EFFECTIVE value (explicit env, else
# state file, else config.env), shell-quoted. Used by printed commands that must
# hit exactly THIS target when pasted into any shell: unlike override_env_prefix
# it does not drop values that equal the config.env default, because a default
# left out would be filled in from an older state file by cluster-down.sh.
pinned_target_prefix() {
  local k out=""
  for k in ${STATE_KEYS}; do
    out+="${k}=$(quote_arg "${!k:-}") "
  done
  printf '%s' "${out}"
}

# ALWAYS shown (also with --yes, which skips the plan): what is being targeted.
# Dry-run prints it as `#` comments on stdout so the output stays a valid
# script; real runs print to stderr. Every key that differs from config.env is
# additionally reported as a WARN line on stderr.
# Argument: "full" (default; cluster-up: node shape + authorized networks) or
# "teardown" (down/status: only the names that identify existing resources,
# and only those keys are checked for overrides).
print_target_banner() {
  local mode="${1:-full}" text keys authz
  load_config_defaults || true # main shell, so the cache persists (see above)
  if [[ "${mode}" == "teardown" ]]; then
    keys="${STATE_KEYS}"
    text="$(
      cat <<EOF
EFFECTIVE TARGET
  project:      ${PROJECT_ID}
  zone/region:  ${ZONE} / ${REGION}
  cluster:      ${CLUSTER_NAME} (node pool ${NODE_POOL})
  network:      ${NETWORK} (subnet ${SUBNET}, router ${ROUTER_NAME}, nat ${NAT_NAME})
EOF
    )"
  else
    keys="${TARGET_KEYS}"
    authz="${MASTER_AUTHORIZED_NETWORKS:-<auto-detected egress IP>/32 at run time}"
    text="$(
      cat <<EOF
EFFECTIVE TARGET
  project:      ${PROJECT_ID}
  zone/region:  ${ZONE} / ${REGION}
  cluster:      ${CLUSTER_NAME}
  network:      ${NETWORK} (subnet ${SUBNET}, router ${ROUTER_NAME}, nat ${NAT_NAME})
  nodes:        ${NODE_COUNT} x $(machine_type) in pool ${NODE_POOL} (accelerator=${ACCELERATOR}, spot=${USE_SPOT}, disk=${NODE_DISK_SIZE_GB}GB ${NODE_DISK_TYPE})
  authorized:   ${authz}
EOF
    )"
  fi
  if is_dry_run; then
    printf '%s\n' "${text}" | sed 's/^/# /'
  else
    printf '%s\n' "${text}" >&2
  fi
  local k v d
  for k in ${keys}; do
    v="${!k:-}"
    d="$(config_default "${k}" || true)"
    if [[ "${v}" != "${d}" ]]; then
      warn "OVERRIDE ${k}='${v}' differs from the config.env default '${d}' (source: $(value_source "${k}"))"
    fi
  done
}

# State file: records the names cluster-up.sh actually used, so cluster-down.sh
# and cluster-status.sh can find a cluster that was created with overridden
# names, even from a shell where those overrides are no longer exported.
# Plain KEY=VALUE lines, mode 600, never sourced (parsed against a whitelist).
#
# PRECEDENCE (for down/status; up never reads it):
#   explicit environment variable  >  state file  >  config.env default
# with ONE safety rule: every name a delete step uses must come from one
# coherent source. So the state file is applied key by key, except that an
# explicit value that DIFFERS from the recorded one is a conflict:
#   - an explicit value EQUAL to the recorded one is harmless: the recorded
#     values are used (e.g. `export REGION=us-central1` does not hide a
#     recorded CLUSTER_NAME=mine);
#   - any DIFFERING explicit value => WARN listing the differences, and
#       mode "abort" (cluster-down.sh): exit 2, nothing is touched;
#       mode "warn"  (cluster-status.sh, read-only): the state file is ignored
#                    entirely, so the target is the explicit/config.env names.
#   - `--ignore-state` skips the file explicitly (no conflict check at all).
# Mixing (an explicit CLUSTER_NAME with the recorded NETWORK) could point a
# delete at a hybrid target nobody created, hence no per-key mixing on conflict.
# Path: $CLUSTER_STATE_FILE (default <repo>/.cache/cluster-state.env).
apply_state_file() {
  local mode="${1:-abort}" f="${CLUSTER_STATE_FILE}" line k v rec="" diffs=""
  STATE_APPLIED_KEYS=""
  [[ -r "${f}" ]] || return 0
  if [[ "${IGNORE_STATE}" == "true" ]]; then
    warn "--ignore-state: state file ${f} is NOT used; the target comes from the environment and config.env only"
    return 0
  fi
  # Pass 1: valid recorded entries (whitelisted key, safe value).
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ -z "${line}" || "${line}" == "#"* || "${line}" != *"="* ]] && continue
    k="${line%%=*}"
    v="${line#*=}"
    case " ${STATE_KEYS} " in
    *" ${k} "*) ;;
    *) continue ;; # unknown key
    esac
    if [[ ! "${v}" =~ ^[A-Za-z0-9._:/@+-]+$ ]]; then
      warn "ignoring unsafe/empty value for ${k} in ${f}"
      continue
    fi
    rec="${rec}${k}=${v}"$'\n'
  done <"${f}"
  # Pass 2: conflicts = explicit AND different.
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    k="${line%%=*}"
    v="${line#*=}"
    case " ${EXPLICIT_KEYS} " in
    *" ${k} "*)
      if [[ "${!k}" != "${v}" ]]; then
        diffs="${diffs}    ${k}: environment '${!k}'  vs  recorded '${v}'"$'\n'
      fi
      ;;
    esac
  done <<<"${rec}"
  if [[ -n "${diffs}" ]]; then
    if [[ "${mode}" == "abort" ]]; then
      die_usage "refusing to continue: the environment names a DIFFERENT target than the state file ${f} records:
${diffs}  A destructive run must not mix two sources (a hybrid target nobody created). Choose one:
    - unset the variables above to use the recorded names, or
    - pass --ignore-state to target exactly the environment/config.env names
      (the recorded cluster is then NOT touched and keeps billing)."
    fi
    warn "state file ${f} ignored: the environment names a DIFFERENT target than it records:"
    printf '%s' "${diffs}" >&2
    return 0
  fi
  # Pass 3: apply the recorded values for keys that are not set explicitly.
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    k="${line%%=*}"
    v="${line#*=}"
    case " ${EXPLICIT_KEYS} " in *" ${k} "*) continue ;; esac
    if [[ "${!k}" != "${v}" ]]; then
      printf -v "${k}" '%s' "${v}"
      STATE_APPLIED_KEYS="${STATE_APPLIED_KEYS} ${k}"
    fi
  done <<<"${rec}"
}

# Print "KEY=value" for each state key recorded in the file (nothing if no file).
state_file_values() {
  local f="${CLUSTER_STATE_FILE}" line k
  [[ -r "${f}" ]] || return 0
  while IFS= read -r line || [[ -n "${line}" ]]; do
    [[ "${line}" == *"="* && "${line}" != "#"* ]] || continue
    k="${line%%=*}"
    case " ${STATE_KEYS} " in *" ${k} "*) printf '%s\n' "${line}" ;; esac
  done <"${f}"
}

# 0 when the file records names and every one equals the effective value.
state_matches_effective() {
  local line k v any=1
  while IFS= read -r line; do
    [[ -n "${line}" ]] || continue
    any=0
    k="${line%%=*}"
    v="${line#*=}"
    [[ "${!k}" == "${v}" ]] || return 1
  done < <(state_file_values)
  return "${any}"
}

# Write the effective names (mode 600, atomically). Never fatal.
write_state_file() {
  local f="${CLUSTER_STATE_FILE}" tmp k
  mkdir -p "$(dirname "${f}")" 2>/dev/null || {
    warn "cannot create $(dirname "${f}"); state file not written"
    return 0
  }
  tmp="$(umask 077 && mktemp "${f}.XXXXXX")" || {
    warn "cannot write state file ${f}"
    return 0
  }
  {
    printf '# written by %s on %s: names used by cluster-up.sh (read by cluster-down/status)\n' \
      "$(basename "$0")" "$(date -u +%Y-%m-%dT%H:%M:%SZ)"
    printf '# precedence: explicit env > this file > config.env defaults\n'
    for k in ${STATE_KEYS}; do printf '%s=%s\n' "${k}" "${!k}"; done
  } >"${tmp}"
  if chmod 600 "${tmp}" && mv -f "${tmp}" "${f}"; then
    log "recorded effective names in ${f} (mode 600)"
  else
    warn "cannot finalize state file ${f}"
    rm -f "${tmp}"
  fi
}

# ── CIDR lists ───────────────────────────────────────────────────────────────
# normalize_cidrs LIST... : one CIDR per line, de-duplicated and sorted. Accepts
# ',' ';' and whitespace as separators (gcloud prints ';' for value() lists).
normalize_cidrs() {
  printf '%s\n' "$@" | tr ',; \t' '\n' | sed '/^$/d' | LC_ALL=C sort -u
}

# join_lines : stdin lines -> "a,b,c" (what --master-authorized-networks takes).
join_lines() { paste -sd, -; }

# ── gke-gcloud-auth-plugin ───────────────────────────────────────────────────
# kubectl authenticates to GKE through this binary; without it every kubectl
# call against the cluster fails with an auth error that does not name it.
auth_plugin_missing() { ! command -v gke-gcloud-auth-plugin >/dev/null 2>&1; }

# Loud, multi-line, always the same text (stderr). Sources, checked locally in
# the installed Cloud SDK: `gcloud components install --help` (the command) and
# the hint gcloud itself prints (the URL; lib/googlecloudsdk/api_lib/container/
# kubeconfig.py). Whether `gcloud components` is usable depends on how the SDK
# was installed; that part is a hedge, not a verified fact.
print_auth_plugin_warning() {
  cat >&2 <<'EOT'

!! ACTION REQUIRED: gke-gcloud-auth-plugin was NOT found on PATH.
!! kubectl cannot authenticate to GKE without it, so cluster-status.sh,
!! llm-d-up.sh and smoke-test.sh will fail until it is installed.
!!   install:  gcloud components install gke-gcloud-auth-plugin
!!             (if your gcloud came from a package manager, 'gcloud components'
!!              may be disabled: install the plugin through that package manager)
!!   docs:     https://cloud.google.com/kubernetes-engine/docs/how-to/cluster-access-for-kubectl#install_plugin
!!   verify:   gke-gcloud-auth-plugin --version
EOT
}
