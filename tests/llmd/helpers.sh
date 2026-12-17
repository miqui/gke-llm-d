#!/usr/bin/env bash
# Shared helpers for tests/llmd/test-*.sh. Sourced. Stdlib bash only.
#
# Isolation model:
#   * Each test gets a SANDBOX repo: scripts/, config.env, manifests/ are copied
#     in, so `.cache/` (clone + generated render) lands in the sandbox and never
#     in the real checkout.
#   * Scripts run under `env -i` with PATH = stub dirs + /usr/bin:/bin, so the
#     real kubectl/helm/git/curl (e.g. /opt/homebrew/bin) can never be reached,
#     and no developer env var (KUBECONFIG, MODEL, ...) leaks in.
#   * /bin/bash on macOS is 3.2, so these tests also prove bash-3.2 compatibility.
# shellcheck shell=bash
# shellcheck disable=SC2034 # ENVX/RC/OUT are consumed by the sourcing tests

LLMD_TESTS_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
TESTS_DIR="$(cd "${LLMD_TESTS_DIR}/.." && pwd)"
REPO_ROOT="$(cd "${TESTS_DIR}/.." && pwd)"
STUBS_PATH="${LLMD_TESTS_DIR}/stubs:${TESTS_DIR}/stubs"
PINNED_COMMIT="e7732dc910d4becb731f73c6a4ed6e4c582221db"
# kube-context the scripts expect (and pin every call to) with config.env defaults.
CTX="gke_k8s-dev-412419_us-central1-a_llm-d-lab"

PASS=0
FAIL=0
SANDBOX=""
SBX_REPO=""
STUB_LOG=""
STUB_STATE=""
OUT=""
RC=0
ENVX=()                                   # extra "VAR=value" pairs for the next invoke
INVOKE_PATH="${STUBS_PATH}:/usr/bin:/bin" # override to test "no tools installed"

new_sandbox() {
  SANDBOX="$(cd "$(mktemp -d "${TMPDIR:-/tmp}/llmd-test.XXXXXX")" && pwd)"
  SBX_REPO="${SANDBOX}/repo"
  STUB_LOG="${SANDBOX}/calls.log"
  STUB_STATE="${SANDBOX}/state"
  mkdir -p "${SBX_REPO}"
  cp -R "${REPO_ROOT}/scripts" "${REPO_ROOT}/manifests" "${REPO_ROOT}/config.env" "${SBX_REPO}/"
  : >"${STUB_LOG}"
  ENVX=()
  INVOKE_PATH="${STUBS_PATH}:/usr/bin:/bin"
}

cleanup_sandbox() {
  if [[ -n "${SANDBOX}" && -d "${SANDBOX}" ]]; then
    rm -rf "${SANDBOX}"
  fi
  SANDBOX=""
}
trap cleanup_sandbox EXIT

# invoke SCRIPT [ARGS...] -> sets OUT (stdout+stderr) and RC
invoke() {
  local script="$1"
  shift
  OUT="$(env -i \
    HOME="${SANDBOX}" \
    TMPDIR="${SANDBOX}" \
    PATH="${INVOKE_PATH}" \
    STUB_LOG="${STUB_LOG}" \
    STUB_STATE="${STUB_STATE}" \
    LLMD_POLL_INTERVAL=1 \
    ${ENVX[@]+"${ENVX[@]}"} \
    bash "${SBX_REPO}/scripts/${script}" "$@" 2>&1)" && RC=0 || RC=$?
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

assert_out_lacks() { # SUBSTRING NAME
  if [[ "${OUT}" != *"$1"* ]]; then _ok "$2"; else _bad "$2 (output has: $1)" "${OUT}"; fi
}

log_text() { cat "${STUB_LOG}"; }

assert_log_empty() { # NAME
  if [[ ! -s "${STUB_LOG}" ]]; then _ok "$1"; else _bad "$1 (a stub was called)" "$(log_text)"; fi
}

assert_log_has() { # SUBSTRING NAME
  if grep -qF -- "$1" "${STUB_LOG}"; then _ok "$2"; else _bad "$2 (log lacks: $1)" "$(log_text)"; fi
}

assert_log_lacks() { # SUBSTRING NAME
  if ! grep -qF -- "$1" "${STUB_LOG}"; then _ok "$2"; else _bad "$2 (log has: $1)" "$(log_text)"; fi
}

# Number of log lines containing the substring.
log_count() { grep -cF -- "$1" "${STUB_LOG}" || true; }

assert_log_count() { # SUBSTRING EXPECTED NAME
  local n
  n="$(log_count "$1")"
  if [[ "${n}" -eq "$2" ]]; then _ok "$3"; else _bad "$3 ('$1' x${n}, want $2)" "$(log_text)"; fi
}

# assert_log_order NAME PATTERN... : the first log line matching each pattern
# must appear in strictly increasing line order.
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

# assert_file_has FILE SUBSTRING NAME
assert_file_has() {
  if grep -qF -- "$2" "$1" 2>/dev/null; then _ok "$3"; else _bad "$3 ($1 lacks: $2)" "$(cat "$1" 2>/dev/null || echo '<missing file>')"; fi
}

skip() { # REASON
  # With REQUIRE_TOOLS=1 (CI) a test that cannot run because a tool or the
  # network is missing is a FAILURE, not a silent green skip.
  if [[ "${REQUIRE_TOOLS:-}" == "1" ]]; then
    _bad "required test skipped (REQUIRE_TOOLS=1): $1"
  else
    printf '  SKIP %s\n' "$1"
  fi
}

# ── network: retry + one shared upstream checkout per run ────────────────────
# retry_net DESC CMD [ARGS...]: run CMD up to $RETRY_ATTEMPTS (default 3) times,
# sleeping $RETRY_DELAY * attempt seconds (default 2 => 2 s, then 4 s) between
# tries. Succeeds as soon as one attempt does; otherwise returns the LAST rc.
# stdout of CMD passes through; the retry chatter goes to stderr. Use it for
# EVERY network operation in the tests (github.com fetch, ghcr.io chart pull):
# a transient blip retries, a persistent failure still fails (skip() => FAIL
# under REQUIRE_TOOLS=1).
retry_net() {
  local desc="$1" attempts="${RETRY_ATTEMPTS:-3}" delay="${RETRY_DELAY:-2}" n=1 rc=0
  shift
  while true; do
    "$@" && return 0
    rc=$?
    if [[ "${n}" -ge "${attempts}" ]]; then
      printf '  retry: %s failed after %d attempt(s) (rc=%d)\n' "${desc}" "${n}" "${rc}" >&2
      return "${rc}"
    fi
    printf '  retry: %s failed (attempt %d/%d, rc=%d); sleeping %ds\n' \
      "${desc}" "${n}" "${attempts}" "${rc}" $((delay * n)) >&2
    sleep $((delay * n))
    n=$((n + 1))
  done
}

# One attempt: a CLEAN depth-1 fetch of EXACTLY the pinned commit, through the
# same library function llm-d-up.sh uses (`git remote add` would fail on a
# half-initialised directory left by the previous attempt, hence the rm).
_fetch_pinned_once() { # DEST
  local out rc=0
  rm -rf "$1"
  out="$(
    (
      # shellcheck disable=SC1091
      . "${REPO_ROOT}/scripts/lib-llmd.sh"
      llmd_fetch_commit "$1"
    ) 2>&1
  )" || rc=$?
  if [[ "${rc}" -ne 0 ]]; then
    printf '%s\n' "${out}" | tail -n 3 | sed 's/^/    | /' >&2
  fi
  return "${rc}"
}

# fetch_pinned_upstream DEST : with retries (retry_net). Non-zero when offline.
fetch_pinned_upstream() {
  retry_net "fetch ${PINNED_COMMIT:0:12} from github.com" _fetch_pinned_once "$1"
}

# ensure_upstream [--no-local]: set UPSTREAM to a checkout of the pinned commit.
# The fetch happens ONCE per run: tests/run.sh exports UPSTREAM_CACHE (a temp
# dir) and the first test that needs the upstream fills ${UPSTREAM_CACHE}/llm-d;
# the others reuse it. Without UPSTREAM_CACHE (a test run on its own) a private
# temp cache is created and removed again by cleanup_all. Unless --no-local, the
# checkout in the real repo's .cache/llm-d is used when it is at the pinned
# commit. Returns 1 when the commit could not be obtained.
UPSTREAM=""
UPSTREAM_OWN_CACHE=""
_ensure_cache_dir() {
  if [[ -z "${UPSTREAM_CACHE:-}" ]]; then
    UPSTREAM_OWN_CACHE="$(mktemp -d "${TMPDIR:-/tmp}/llmd-upstream.XXXXXX")"
    UPSTREAM_CACHE="${UPSTREAM_OWN_CACHE}"
  fi
}
_is_pinned_checkout() { # DIR
  [[ -d "$1/guides" ]] && [[ "$(git -C "$1" rev-parse HEAD 2>/dev/null)" == "${PINNED_COMMIT}" ]]
}
ensure_upstream() {
  local allow_local=true cache
  [[ "${1:-}" == "--no-local" ]] && allow_local=false
  _ensure_cache_dir
  cache="${UPSTREAM_CACHE}/llm-d"
  if _is_pinned_checkout "${cache}"; then
    UPSTREAM="${cache}"
    return 0
  fi
  if [[ "${allow_local}" == "true" ]] && _is_pinned_checkout "${REPO_ROOT}/.cache/llm-d"; then
    UPSTREAM="${REPO_ROOT}/.cache/llm-d"
    return 0
  fi
  # Fetch beside the final name, then rename: a killed run never leaves a
  # half-filled directory that later tests would trust.
  if fetch_pinned_upstream "${cache}.part" && mv "${cache}.part" "${cache}"; then
    UPSTREAM="${cache}"
    return 0
  fi
  rm -rf "${cache}.part"
  return 1
}

# ensure_router_chart: pull the pinned router chart from ghcr.io ONCE (retried)
# into ${UPSTREAM_CACHE}/chart and set ROUTER_CHART_DIR to the chart directory,
# so the `helm template` calls are local. Needs helm and ROUTER_STANDALONE_CHART
# / ROUTER_CHART_VERSION (config.env) in the caller's scope. Returns 1 on failure.
ROUTER_CHART_DIR=""
_pull_chart_once() { # DIR
  rm -rf "$1"
  mkdir -p "$1"
  helm pull "${ROUTER_STANDALONE_CHART}" --version "${ROUTER_CHART_VERSION}" --untar --untardir "$1" >/dev/null
}
ensure_router_chart() {
  local dest chart
  _ensure_cache_dir
  dest="${UPSTREAM_CACHE}/chart"
  if ! retry_net "pull ${ROUTER_STANDALONE_CHART} ${ROUTER_CHART_VERSION} from ghcr.io" _pull_chart_once "${dest}.part"; then
    rm -rf "${dest}.part"
    return 1
  fi
  rm -rf "${dest}"
  mv "${dest}.part" "${dest}"
  chart="$(find "${dest}" -mindepth 1 -maxdepth 1 -type d | head -n 1)"
  [[ -n "${chart}" ]] || return 1
  ROUTER_CHART_DIR="${chart}"
}

cleanup_all() {
  cleanup_sandbox
  if [[ -n "${UPSTREAM_OWN_CACHE}" && -d "${UPSTREAM_OWN_CACHE}" ]]; then
    rm -rf "${UPSTREAM_OWN_CACHE}"
  fi
  UPSTREAM_OWN_CACHE=""
}
trap cleanup_all EXIT

# assert_pinned_calls NAME : EVERY kubectl/helm call in the stub log carries the
# kube-context pin; the only exception is `kubectl config current-context`, the
# call that learns the context.
assert_pinned_calls() {
  local bad
  bad="$(grep -E '^(kubectl|helm) ' "${STUB_LOG}" | grep -v '^kubectl config current-context' |
    grep -vE '^kubectl --context [^ ]+ |^helm --kube-context [^ ]+ ' || true)"
  if [[ -z "${bad}" ]] && grep -qE '^(kubectl|helm) ' "${STUB_LOG}"; then
    _ok "$1"
  else
    _bad "$1 (unpinned or no calls)" "${bad:-<no kubectl/helm calls logged>}"
  fi
}

finish() { # prints summary, exits non-zero on failure
  printf '%s: %d passed, %d failed\n' "$(basename "$0")" "${PASS}" "${FAIL}"
  [[ "${FAIL}" -eq 0 ]]
}
