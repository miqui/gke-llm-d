#!/usr/bin/env bash
# Flag-existence check against the REAL gcloud's LOCAL help text.
#
# The stub gcloud ignores flags, so a misspelled/removed flag would pass every
# other test. Here, for every distinct `gcloud <group> <sub> <verb>` the scripts
# emit (dry-run output for cpu AND gpu, plus the calls of full stub runs, which
# also cover probes, the quota preflight and the authorized-networks update),
# `gcloud <cmd> --help` is run and each --flag must appear in that help text.
# `--no-X` is accepted when `--no-X` or `--X` is documented.
#
# SAFETY: only `gcloud ... --help` is executed (local text, no API call). The
# real binary runs under `env -i` with a throw-away CLOUDSDK_CONFIG and a dead
# HTTPS proxy, so even an accidental network call could not reach GCP.
#
# If gcloud is not installed: loud SKIPPED, or FAIL with REQUIRE_TOOLS=1.
# Override the binary with REAL_GCLOUD=/path/to/gcloud (must not be the stub).
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

if [[ -z "${REAL_GCLOUD+x}" ]]; then
  REAL_GCLOUD="$(command -v gcloud || true)"
fi
if [[ -n "${REAL_GCLOUD}" && -e "${REAL_GCLOUD}" ]]; then
  case "$(cd "$(dirname "${REAL_GCLOUD}")" && pwd)" in
  "${STUBS_DIR}") REAL_GCLOUD="" ;; # never "verify" flags against our own stub
  esac
fi
if [[ -z "${REAL_GCLOUD}" || ! -x "${REAL_GCLOUD}" ]]; then
  skip_or_fail "gcloud flag-existence check" "real gcloud not found (REAL_GCLOUD='${REAL_GCLOUD}')"
  finish
  exit $?
fi

new_sandbox
HELP_DIR="${SANDBOX}/help"
CMDS="${SANDBOX}/cmds.txt"
mkdir -p "${HELP_DIR}"
: >"${CMDS}"

# real_gcloud ARGS... : the real binary, sandboxed (see SAFETY above).
real_gcloud() {
  env -i \
    PATH="$(dirname "${REAL_GCLOUD}"):/usr/bin:/bin" \
    HOME="${SANDBOX}" \
    CLOUDSDK_CONFIG="${SANDBOX}/gcloud-config" \
    CLOUDSDK_CORE_DISABLE_PROMPTS=1 \
    CLOUDSDK_CORE_DISABLE_USAGE_REPORTING=true \
    CLOUDSDK_COMPONENT_MANAGER_DISABLE_UPDATE_CHECK=1 \
    HTTP_PROXY=http://127.0.0.1:9 HTTPS_PROXY=http://127.0.0.1:9 \
    PAGER=cat \
    "${REAL_GCLOUD}" "$@"
}

# gcloud_help CMD-WORDS... -> writes help text to $HELP_DIR/<words>.txt
gcloud_help() {
  local key out
  local -a words
  key="$(printf '%s' "$*" | tr ' ' '_')"
  out="${HELP_DIR}/${key}.txt"
  [[ -s "${out}" ]] && return 0
  read -r -a words <<<"$*"
  real_gcloud "${words[@]}" --help >"${out}" 2>"${out}.err" || true
}

# flag_in_help HELPFILE FLAG
flag_in_help() {
  local file="$1" flag="$2" alt=""
  case "${flag}" in --no-*) alt="--${flag#--no-}" ;; esac
  if grep -qE -e "(^|[^A-Za-z0-9-])${flag}([^A-Za-z0-9-]|\$)" "${file}"; then return 0; fi
  [[ -n "${alt}" ]] && grep -qE -e "(^|[^A-Za-z0-9-])${alt}([^A-Za-z0-9-]|\$)" "${file}"
}

# Split "gcloud <words> <verb> [NAME] --flag ..." into "<words> <verb>\t<flag>".
extract_pairs() { # CMDFILE
  awk '
    BEGIN { verbs = " create delete describe list update enable get-credentials " }
    $1 == "gcloud" {
      path = ""
      i = 2
      for (; i <= NF; i++) {
        if ($i ~ /^-/) break
        path = path (path == "" ? "" : " ") $i
        if (index(verbs, " " $i " ")) { i++; break }
      }
      print path "\t"
      for (; i <= NF; i++)
        if ($i ~ /^--?[A-Za-z]/) { f = $i; sub(/=.*/, "", f); print path "\t" f }
    }' "$1" | LC_ALL=C sort -u
}

CHECKED=0
MISSING=0
MISSING_LIST=""
# check_cmds CMDFILE: updates CHECKED / MISSING / MISSING_LIST.
check_cmds() {
  local pairs path flag key
  pairs="$(extract_pairs "$1")"
  CHECKED=0 MISSING=0 MISSING_LIST=""
  while IFS="$(printf '\t')" read -r path flag; do
    [[ -n "${path}" ]] || continue
    gcloud_help "${path}"
    key="$(printf '%s' "${path}" | tr ' ' '_')"
    if [[ ! -s "${HELP_DIR}/${key}.txt" ]]; then
      if [[ -z "${flag}" ]]; then # report each unknown command once
        MISSING=$((MISSING + 1))
        MISSING_LIST="${MISSING_LIST}  no help for 'gcloud ${path}' (see ${HELP_DIR}/${key}.txt.err)"$'\n'
      fi
      continue
    fi
    [[ -n "${flag}" ]] || continue
    CHECKED=$((CHECKED + 1))
    if ! flag_in_help "${HELP_DIR}/${key}.txt" "${flag}"; then
      MISSING=$((MISSING + 1))
      MISSING_LIST="${MISSING_LIST}  'gcloud ${path}' has no flag ${flag}"$'\n'
    fi
  done <<<"${pairs}"
}

collect_dry() { # SCRIPT [ARGS...] : dry-run output lines
  invoke "$@"
  printf '%s\n' "${OUT}" | grep '^+ gcloud ' | sed 's/^+ //' >>"${CMDS}" || true
}
collect_log() { grep '^gcloud ' "${STUB_LOG}" >>"${CMDS}" || true; }

echo "collecting every gcloud command the scripts emit"
collect_dry cluster-up.sh --dry-run
ENVX=(ACCELERATOR=gpu USE_SPOT=true)
collect_dry cluster-up.sh --dry-run
ENVX=()
collect_dry cluster-down.sh --dry-run
collect_dry cluster-status.sh --dry-run
DRY_COUNT="$(wc -l <"${CMDS}" | tr -d ' ')"
# Full stub runs: probes, quota preflight, node pools, authorized-networks update.
for acc in cpu gpu; do
  ENVX=(ACCELERATOR="${acc}")
  : >"${STUB_LOG}"
  rm -rf "${STUB_STATE}"
  invoke cluster-up.sh --yes
  collect_log
  if [[ "${acc}" == "cpu" ]]; then
    ENVX=(STUB_CURL_OUTPUT=198.51.100.9) # different IP => `clusters update`
    : >"${STUB_LOG}"
    invoke cluster-up.sh --yes
    collect_log
    ENVX=()
    : >"${STUB_LOG}"
    invoke cluster-status.sh
    collect_log
    : >"${STUB_LOG}"
    invoke cluster-down.sh --yes
    collect_log
  fi
done
ENVX=()
rm -rf "${STUB_STATE}"
ENVX=(CLUSTER_NAME=ghost)
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
ENVX=()
: >"${STUB_LOG}"
rm -f "${STATE_FILE}"
invoke cluster-down.sh --yes # nothing matches => the unfiltered `clusters list`
collect_log
# The leftover-inspection commands cluster-down.sh PRINTS (not runs) when a
# delete after the cluster fails: their flags must exist too.
rm -rf "${STUB_STATE}"
ENVX=()
: >"${STUB_LOG}"
invoke cluster-up.sh --yes
ENVX=(STUB_FAIL_ON="networks delete")
invoke cluster-down.sh --yes
printf '%s\n' "${OUT}" | grep '^!!   gcloud ' | sed 's/^!! *//' >>"${CMDS}" || true
ENVX=()
ALL_COUNT="$(wc -l <"${CMDS}" | tr -d ' ')"
echo "  collected ${DRY_COUNT} dry-run + $((ALL_COUNT - DRY_COUNT)) stub-run gcloud command lines"

echo "every flag must exist in the real gcloud's --help ($("${REAL_GCLOUD}" --version 2>/dev/null | head -n 1))"
check_cmds "${CMDS}"
if [[ "${MISSING}" -eq 0 ]]; then
  _ok "all ${CHECKED} distinct (command, flag) pairs exist in local help"
else
  _bad "${MISSING} problem(s) among ${CHECKED} (command, flag) pairs" "${MISSING_LIST}"
fi

PATHS="$(extract_pairs "${CMDS}" | cut -f1 | LC_ALL=C sort -u)"
echo "distinct gcloud commands checked:"
printf '%s\n' "${PATHS}" | sed 's/^/    gcloud /'
for want in \
  "container clusters create" "container clusters update" "container clusters list" \
  "container clusters describe" "container clusters delete" "container clusters get-credentials" \
  "container node-pools create" "container node-pools delete" "container node-pools list" \
  "container node-pools describe" "compute networks create" "compute networks subnets create" \
  "compute routers create" "compute routers nats create" "compute routers nats list" \
  "compute regions describe" "compute project-info describe" "services enable" \
  "compute firewall-rules list" "compute networks subnets list" "compute routes list" \
  "compute disks list" "compute forwarding-rules list"; do
  if printf '%s\n' "${PATHS}" | grep -qxF -- "${want}"; then
    _ok "covered: gcloud ${want}"
  else
    _bad "not covered: gcloud ${want}" "${PATHS}"
  fi
done

echo "values parse: every dry-run command + --help must be accepted by the real gcloud"
echo "  (unknown flags are tolerated alongside --help, but bad enum/choice/type values are not)"
DRY="${SANDBOX}/dry.txt"
head -n "${DRY_COUNT}" "${CMDS}" | sed 's#<YOUR_EGRESS_IP>/32#203.0.113.7/32#' | LC_ALL=C sort -u >"${DRY}"
argv=()
VALUE_BAD=0
VALUE_N=0
while IFS= read -r line; do
  [[ -n "${line}" ]] || continue
  # `line` is the quoted output of our own script (format_cmd), so eval only
  # re-splits what quote_arg produced.
  eval "argv=(${line})"
  VALUE_N=$((VALUE_N + 1))
  if ! verr="$(real_gcloud "${argv[@]:1}" --help 2>&1 >/dev/null)"; then
    VALUE_BAD=$((VALUE_BAD + 1))
    _bad "gcloud rejects: ${line}" "${verr}"
  fi
done <"${DRY}"
if [[ "${VALUE_BAD}" -eq 0 && "${VALUE_N}" -gt 10 ]]; then
  _ok "all ${VALUE_N} distinct dry-run commands parse"
elif [[ "${VALUE_BAD}" -eq 0 ]]; then
  _bad "only ${VALUE_N} dry-run commands were collected"
fi

echo "the checker itself can fail (a bogus flag must be caught)"
BOGUS="${SANDBOX}/bogus.txt"
printf '%s\n' \
  "gcloud container clusters create x --project p --definitely-not-a-flag-xyz 1" \
  "gcloud container clusters create x --no-definitely-not-a-flag-xyz" \
  "gcloud container clusters create x --no-enable-legacy-authorization" \
  "gcloud container clusters nonexistent-verb --project p" >"${BOGUS}"
check_cmds "${BOGUS}"
if [[ "${MISSING}" -eq 3 ]]; then
  _ok "bogus flag, bogus --no- flag and bogus command all flagged; valid --no- flag accepted"
else
  _bad "checker flagged ${MISSING} (want 3)" "${MISSING_LIST}"
fi
if real_gcloud container node-pools create p --cluster c --workload-metadata BOGUS --help >/dev/null 2>&1; then
  _bad "value check is toothless: an invalid --workload-metadata choice was accepted"
else
  _ok "value check rejects an invalid choice (--workload-metadata BOGUS)"
fi

cleanup_sandbox
finish
