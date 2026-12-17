#!/usr/bin/env bash
# Shared helpers for tests/cluster/test-*.sh. Sourced. Stdlib bash only.
#
# Every script under test runs inside `env -i` with a HERMETIC PATH: the stubs,
# then a private directory of symlinks to just the coreutils the scripts need
# (TOOL_DIR). Nothing else on the host - no real gcloud/kubectl/curl/
# gke-gcloud-auth-plugin, wherever they are installed (/usr/bin on a CI image,
# /opt/homebrew/bin on a Mac) - can ever be found, and no developer
# environment variable leaks into the config.
# shellcheck shell=bash

TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
STUBS_DIR="${TESTS_DIR}/stubs"
SCRIPTS_DIR="${REPO_ROOT}/scripts"

PASS=0
FAIL=0
SKIP=0
SANDBOX=""
STATE_FILE="" # per-sandbox CLUSTER_STATE_FILE: tests never touch the real .cache/
STUB_LOG=""
STUB_STATE=""
OUT=""
RC=0
ENVX=()                                                 # extra "VAR=value" pairs for the next invoke
PLUGIN_ON_PATH="1"                                      # "" => the stub gke-gcloud-auth-plugin is NOT on PATH
TOOL_DIR=""                                             # hermetic bin dir (see above), built once per test file
TOOLS_SEARCH_PATH="${TOOLS_SEARCH_PATH:-/usr/bin:/bin}" # where to look for the tools
# Tools the scripts under test (and the stubs) use. Deliberately NOT listed:
# gcloud, kubectl, helm, curl, gke-gcloud-auth-plugin - tests supply those.
TOOL_NAMES="awk basename bash cat chmod cp cut date dirname env grep head ln ls
  mkdir mktemp mv paste rm sed sh sleep sort stat tail tee touch tr uniq wc"

make_tool_dir() {
  local n p
  TOOL_DIR="$(mktemp -d "${TMPDIR:-/tmp}/cluster-tools.XXXXXX")"
  for n in ${TOOL_NAMES}; do
    p="$(PATH="${TOOLS_SEARCH_PATH}:${PATH}" command -v "${n}" 2>/dev/null)" || continue
    [[ "${p}" == /* ]] || continue # builtins print a bare name; scripts use the builtin
    ln -s "${p}" "${TOOL_DIR}/${n}"
  done
}
make_tool_dir

new_sandbox() {
  SANDBOX="$(mktemp -d "${TMPDIR:-/tmp}/cluster-test.XXXXXX")"
  STUB_LOG="${SANDBOX}/calls.log"
  STUB_STATE="${SANDBOX}/state"
  STATE_FILE="${SANDBOX}/cluster-state.env"
  : >"${STUB_LOG}"
  ENVX=()
  PLUGIN_ON_PATH="1"
  # A harmless stand-in for gke-gcloud-auth-plugin (only on PATH when asked).
  mkdir -p "${SANDBOX}/plugin-bin"
  printf '#!/usr/bin/env bash\necho "gke-gcloud-auth-plugin stub"\n' >"${SANDBOX}/plugin-bin/gke-gcloud-auth-plugin"
  chmod +x "${SANDBOX}/plugin-bin/gke-gcloud-auth-plugin"
}

cleanup_sandbox() {
  if [[ -n "${SANDBOX}" && -d "${SANDBOX}" ]]; then
    rm -rf "${SANDBOX}"
  fi
  SANDBOX=""
}
cleanup_all() {
  cleanup_sandbox
  if [[ -n "${TOOL_DIR}" && -d "${TOOL_DIR}" ]]; then rm -rf "${TOOL_DIR}"; fi
}
trap cleanup_all EXIT

# invoke SCRIPT [ARGS...] -> sets OUT (stdout+stderr) and RC
invoke() {
  local script="$1"
  shift
  OUT="$(env -i \
    HOME="${SANDBOX}" \
    PATH="${STUBS_DIR}:${TOOL_DIR}${PLUGIN_ON_PATH:+:${SANDBOX}/plugin-bin}" \
    STUB_LOG="${STUB_LOG}" \
    STUB_STATE="${STUB_STATE}" \
    CLUSTER_STATE_FILE="${STATE_FILE}" \
    ${ENVX[@]+"${ENVX[@]}"} \
    bash "${SCRIPTS_DIR}/${script}" "$@" 2>&1)" && RC=0 || RC=$?
}

# run_printed CMDLINE -> sets OUT and RC. Runs a command line that a script
# PRINTED for the user, the way a user would paste it: a fresh shell at the repo
# root where NOTHING from the failed run is exported (no ENVX), same hermetic
# PATH and stubs. The state file path is kept so the sandbox state is visible.
run_printed() {
  OUT="$(cd "${REPO_ROOT}" && env -i \
    HOME="${SANDBOX}" \
    PATH="${STUBS_DIR}:${TOOL_DIR}${PLUGIN_ON_PATH:+:${SANDBOX}/plugin-bin}" \
    STUB_LOG="${STUB_LOG}" \
    STUB_STATE="${STUB_STATE}" \
    CLUSTER_STATE_FILE="${STATE_FILE}" \
    bash -c "$1" 2>&1)" && RC=0 || RC=$?
}

# printed_cmd LABEL : the command text after "LABEL:" on the first output line
# that starts with "!! LABEL:" (leading padding removed).
printed_cmd() {
  printf '%s\n' "${OUT}" | sed -n "s/^!! $1: *//p" | head -n 1
}

# ── assertions ───────────────────────────────────────────────────────────────
_ok() {
  PASS=$((PASS + 1))
  printf '  ok   %s\n' "$1"
}
_bad() {
  FAIL=$((FAIL + 1))
  printf '  FAIL %s\n' "$1"
  if [[ -n "${2:-}" ]]; then
    printf '%s\n' "$2" | sed 's/^/       | /'
  fi
}

assert_rc() { # EXPECTED NAME
  if [[ "${RC}" -eq "$1" ]]; then _ok "$2"; else _bad "$2 (exit ${RC}, want $1)" "${OUT}"; fi
}

assert_out_has() { # SUBSTRING NAME
  if [[ "${OUT}" == *"$1"* ]]; then _ok "$2"; else _bad "$2 (output lacks: $1)" "${OUT}"; fi
}

assert_out_lacks() {
  if [[ "${OUT}" != *"$1"* ]]; then _ok "$2"; else _bad "$2 (output has: $1)" "${OUT}"; fi
}

log_text() { cat "${STUB_LOG}"; }

assert_log_empty() { # NAME
  if [[ ! -s "${STUB_LOG}" ]]; then _ok "$1"; else _bad "$1 (stub was called)" "$(log_text)"; fi
}

assert_log_has() { # SUBSTRING NAME
  if grep -qF -- "$1" "${STUB_LOG}"; then _ok "$2"; else _bad "$2 (log lacks: $1)" "$(log_text)"; fi
}

assert_log_lacks() {
  if ! grep -qF -- "$1" "${STUB_LOG}"; then _ok "$2"; else _bad "$2 (log has: $1)" "$(log_text)"; fi
}

# Number of log lines containing the substring.
log_count() { grep -cF -- "$1" "${STUB_LOG}" || true; }

assert_log_count() { # SUBSTRING EXPECTED NAME
  local n
  n="$(log_count "$1")"
  if [[ "${n}" -eq "$2" ]]; then _ok "$3"; else _bad "$3 ('$1' x${n}, want $2)" "$(log_text)"; fi
}

# Some single log line must contain BOTH substrings.
assert_log_line_with() { # SUBSTRING1 SUBSTRING2 NAME
  if grep -F -- "$1" "${STUB_LOG}" | grep -qF -- "$2"; then
    _ok "$3"
  else
    _bad "$3 (no single log line has both '$1' and '$2')" "$(log_text)"
  fi
}

# Some log line must equal the text exactly.
assert_log_line() { # LINE NAME
  if grep -qxF -- "$1" "${STUB_LOG}"; then _ok "$2"; else _bad "$2 (no log line equals: $1)" "$(log_text)"; fi
}

# assert_log_order NAME PATTERN... : first line matching each pattern must
# appear in strictly increasing line order.
assert_log_order() {
  local name="$1" prev=0 pat n
  shift
  for pat in "$@"; do
    n="$(grep -nF -- "${pat}" "${STUB_LOG}" | head -n 1 | cut -d: -f1)"
    if [[ -z "${n}" ]]; then
      _bad "${name} (missing: ${pat})" "$(log_text)"
      return
    fi
    if [[ "${n}" -le "${prev}" ]]; then
      _bad "${name} (out of order at: ${pat})" "$(log_text)"
      return
    fi
    prev="${n}"
  done
  _ok "${name}"
}

# Every gcloud call must carry an explicit --project <PROJECT>.
assert_all_gcloud_have_project() { # PROJECT NAME
  local bad
  bad="$(grep '^gcloud ' "${STUB_LOG}" | grep -vF -- "--project $1" || true)"
  if [[ -z "${bad}" ]] && grep -q '^gcloud ' "${STUB_LOG}"; then
    _ok "$2"
  else
    _bad "$2 (calls without --project $1, or no calls)" "${bad:-$(log_text)}"
  fi
}

# Number of output lines containing the substring.
assert_out_count() { # SUBSTRING EXPECTED NAME
  local n
  n="$(printf '%s\n' "${OUT}" | grep -cF -- "$1" || true)"
  if [[ "${n}" -eq "$2" ]]; then _ok "$3"; else _bad "$3 ('$1' on ${n} lines, want $2)" "${OUT}"; fi
}

assert_file_has() { # FILE SUBSTRING NAME
  if [[ -f "$1" ]] && grep -qF -- "$2" "$1"; then
    _ok "$3"
  else
    _bad "$3 (file $1 lacks: $2)" "$(cat "$1" 2>/dev/null || echo '<no such file>')"
  fi
}

assert_no_file() { # FILE NAME
  if [[ ! -e "$1" ]]; then _ok "$2"; else _bad "$2 (exists: $1)"; fi
}

# Octal permission bits of a file (GNU stat, then BSD stat).
file_mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }

assert_file_mode() { # FILE MODE NAME
  local m
  m="$(file_mode "$1" 2>/dev/null || echo missing)"
  if [[ "${m}" == "$2" ]]; then _ok "$3"; else _bad "$3 (mode ${m}, want $2)"; fi
}

# ── skip policy ──────────────────────────────────────────────────────────────
# A test that needs a tool which is not installed calls skip_or_fail. Locally
# that is a loud SKIPPED line; with REQUIRE_TOOLS=1 (CI) it is a FAILURE, so a
# check can never vanish silently.
skip_or_fail() { # NAME REASON
  if [[ "${REQUIRE_TOOLS:-0}" == "1" ]]; then
    _bad "$1 (REQUIRE_TOOLS=1 and it cannot run: $2)"
  else
    SKIP=$((SKIP + 1))
    printf '  SKIPPED %s (%s) -- NOT verified; set REQUIRE_TOOLS=1 to make this a failure\n' "$1" "$2"
  fi
}

finish() { # prints summary, exits non-zero on failure
  printf '%s: %d passed, %d failed, %d skipped\n' "$(basename "$0")" "${PASS}" "${FAIL}" "${SKIP}"
  [[ "${FAIL}" -eq 0 ]]
}
