#!/usr/bin/env bash
# The render wrapper (kustomization.yaml generated from config.env values) must
# live in a PRIVATE per-invocation directory, never in one shared path:
# two deployments (different GUIDE_NAME/MODEL/NAMESPACE) started from the same
# checkout would otherwise overwrite each other's wrapper before it is read, so
# run A could apply run B's model/guide while A's router selects guide A.
#
# Everything runs against the stub kubectl/helm/git (no cluster, no network).
# The stub's STUB_KUSTOMIZE_BARRIER makes both runs write their wrapper BEFORE
# either reads it, so the race is forced on every run instead of left to timing.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

# render_dirs -> prints the private render dirs currently present in the sandbox
render_dirs() { find "${SBX_REPO}/.cache" -mindepth 1 -maxdepth 1 -name 'render*' 2>/dev/null; }

# bg_up TAG [VAR=value ...]: llm-d-up.sh --yes in the background, same env -i
# isolation as invoke(); output -> ${SANDBOX}/out.TAG, stub log -> calls.TAG.log
PIDS=()
bg_up() {
  local tag="$1"
  shift
  env -i HOME="${SANDBOX}" TMPDIR="${SANDBOX}" PATH="${INVOKE_PATH}" \
    STUB_LOG="${SANDBOX}/calls.${tag}.log" STUB_STATE="${STUB_STATE}" \
    STUB_TAG="${tag}" STUB_KUSTOMIZE_SAVE="${SANDBOX}/kz" STUB_APPLY_SAVE="${SANDBOX}/applied" \
    LLMD_POLL_INTERVAL=1 "$@" \
    bash "${SBX_REPO}/scripts/llm-d-up.sh" --yes >"${SANDBOX}/out.${tag}" 2>&1 &
  # shellcheck disable=SC2031 # $! of the job started just above
  bg_pid=$!
  PIDS+=("${bg_pid}")
}

echo "two concurrent deployments from ONE checkout keep their own model/guide"
new_sandbox
invoke llm-d-up.sh --yes # warm-up: creates the (stub) upstream checkout once, sequentially
assert_rc 0 "warm-up run exits 0"
rm -rf "${SBX_REPO}/.cache/render"
PIDS=()
bg_up alpha NAMESPACE=ns-a GUIDE_NAME=alpha MODEL=acme/Model-A MODEL_REPLICAS=2 LLMD_EXPECT_CONTEXT=any \
  STUB_KUSTOMIZE_BARRIER="${SANDBOX}/barrier"
bg_up beta NAMESPACE=ns-b GUIDE_NAME=beta MODEL=other/Model-B MODEL_REPLICAS=3 LLMD_EXPECT_CONTEXT=any \
  STUB_KUSTOMIZE_BARRIER="${SANDBOX}/barrier"
rcs=0
for pid in "${PIDS[@]}"; do wait "${pid}" || rcs=$((rcs + 1)); done
if [[ "${rcs}" -eq 0 ]]; then _ok "both runs exit 0"; else _bad "both runs exit 0 (${rcs} failed)" "$(cat "${SANDBOX}"/out.* 2>/dev/null)"; fi

for pair in "alpha:Model-A:2:acme/Model-A:ns-a" "beta:Model-B:3:other/Model-B:ns-b"; do
  IFS=: read -r tag label count model ns <<<"${pair}"
  for f in "kz/${tag}.kustomization.yaml" "applied/${tag}.applied.yaml"; do
    what="${f%%/*}"
    assert_file_has "${SANDBOX}/${f}" "llm-d.ai/guide: ${tag}" "${tag}: ${what} carries its own guide"
    assert_file_has "${SANDBOX}/${f}" "llm-d.ai/model: ${label}" "${tag}: ${what} carries its own model label"
    assert_file_has "${SANDBOX}/${f}" "value: \"${model}\"" "${tag}: ${what} carries its own model arg"
    assert_file_has "${SANDBOX}/${f}" "count: ${count}" "${tag}: ${what} carries its own replica count"
  done
  assert_file_has "${SANDBOX}/calls.${tag}.log" "apply --namespace ${ns} -f -" "${tag}: applied into its own namespace ${ns}"
done
if grep -qE "guide: alpha|Model-A" "${SANDBOX}/applied/beta.applied.yaml" 2>/dev/null || grep -qE "guide: beta|Model-B" "${SANDBOX}/applied/alpha.applied.yaml" 2>/dev/null; then
  _bad "no cross-contamination between the two applied manifests"
else
  _ok "no cross-contamination between the two applied manifests"
fi
dir_a="$(cat "${SANDBOX}/kz/alpha.dir" 2>/dev/null)"
dir_b="$(cat "${SANDBOX}/kz/beta.dir" 2>/dev/null)"
if [[ -n "${dir_a}" && -n "${dir_b}" && "${dir_a}" != "${dir_b}" ]]; then _ok "each run rendered from its own directory"; else _bad "each run rendered from its own directory (A='${dir_a}' B='${dir_b}')"; fi
case "${dir_a}" in
"${SBX_REPO}/.cache/"?*) _ok "private dir sits under .cache (relative overlay path stays valid)" ;;
*) _bad "private dir sits under .cache (got '${dir_a}')" ;;
esac
leftover="$(render_dirs)"
if [[ -z "${leftover}" ]]; then _ok "no render directory left behind"; else _bad "no render directory left behind" "${leftover}"; fi
cleanup_sandbox

echo "a failing run leaves no render directory either"
new_sandbox
invoke llm-d-up.sh --yes
ENVX=(STUB_KUSTOMIZE_FAIL=1)
invoke llm-d-up.sh --yes
assert_rc 1 "kustomize failure => exit 1"
assert_log_has "kustomize ${SBX_REPO}/.cache/render" "the render step was reached (dir existed)"
leftover="$(render_dirs)"
if [[ -z "${leftover}" ]]; then _ok "no render directory left behind after the failure"; else _bad "no render directory left behind after the failure" "${leftover}"; fi
cleanup_sandbox

echo "dry-run executes nothing and creates nothing"
new_sandbox
invoke llm-d-up.sh --dry-run
assert_rc 0 "dry-run exits 0"
assert_out_has ".cache/render.XXXXXX/kustomization.yaml" "dry-run names the (would-be) private render dir"
if [[ -e "${SBX_REPO}/.cache" ]]; then _bad "dry-run creates no .cache"; else _ok "dry-run creates no .cache"; fi
cleanup_sandbox

echo "cleanup on signals; pre-existing traps are kept (composed), not clobbered"
new_sandbox
mkdir -p "${SBX_REPO}/.cache/llm-d/guides"
# lib_sh BODY -> OUT/RC: run BODY after sourcing the lib, in a fresh bash (3.2 on
# macOS). BODY is deliberately single-quoted at the call sites: it expands in the
# inner shell, which sees $CACHE (the sandbox .cache dir).
lib_sh() {
  # shellcheck disable=SC2016 # the -c script is meant to expand in the inner shell
  OUT="$(env -i HOME="${SANDBOX}" TMPDIR="${SANDBOX}" PATH="${INVOKE_PATH}" STUB_LOG="${STUB_LOG}" \
    CACHE="${SBX_REPO}/.cache" LIB="${SBX_REPO}/scripts/lib-llmd.sh" BODY="$1" \
    bash -c '. "${LIB}"; eval "${BODY}"' 2>&1)" && RC=0 || RC=$?
}
# shellcheck disable=SC2016
lib_sh 'llmd_write_render_layer; echo "DIR=${LLMD_RENDER_DIR}"; [[ -f "${LLMD_RENDER_DIR}/kustomization.yaml" ]] || echo NOFILE; kill -TERM $$; sleep 5'
assert_rc 143 "SIGTERM => exit 143"
assert_out_lacks "NOFILE" "wrapper was written into the private dir"
leftover="$(render_dirs)"
if [[ -z "${leftover}" ]]; then _ok "SIGTERM: render dir removed"; else _bad "SIGTERM: render dir removed" "${leftover}"; fi
lib_sh 'llmd_write_render_layer; kill -INT $$; sleep 5'
assert_rc 130 "SIGINT => exit 130"
leftover="$(render_dirs)"
if [[ -z "${leftover}" ]]; then _ok "SIGINT: render dir removed"; else _bad "SIGINT: render dir removed" "${leftover}"; fi
lib_sh "trap 'echo PREV_EXIT_TRAP' EXIT; trap 'echo PREV_TERM_TRAP' TERM; llmd_write_render_layer; llmd_write_render_layer; echo \"EXIT_TRAP_COUNT=\$(trap -p EXIT | grep -c PREV_EXIT_TRAP)\"; kill -TERM \$\$; sleep 5"
assert_out_has "EXIT_TRAP_COUNT=1" "calling the write twice does not stack the trap"
assert_out_has "PREV_EXIT_TRAP" "an EXIT trap set before is still run"
assert_out_has "PREV_TERM_TRAP" "a TERM trap set before is still run"
leftover="$(render_dirs)"
if [[ -z "${leftover}" ]]; then _ok "composed traps: render dir removed"; else _bad "composed traps: render dir removed" "${leftover}"; fi
# shellcheck disable=SC2016
lib_sh 'llmd_write_render_layer; first="${LLMD_RENDER_DIR}"; llmd_write_render_layer; [[ "${first}" == "${LLMD_RENDER_DIR}" ]] && echo SAME_DIR; echo "RENDER_DIRS=$(find "${CACHE}" -mindepth 1 -maxdepth 1 -name "render*" | wc -l | tr -d " ")"'
assert_out_has "SAME_DIR" "one directory per invocation (a second write reuses it)"
assert_out_has "RENDER_DIRS=1" "exactly one render dir while the invocation runs"
leftover="$(render_dirs)"
if [[ -z "${leftover}" ]]; then _ok "normal exit: render dir removed"; else _bad "normal exit: render dir removed" "${leftover}"; fi
cleanup_sandbox

finish
