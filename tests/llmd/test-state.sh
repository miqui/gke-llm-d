#!/usr/bin/env bash
# The llm-d scripts follow the cluster state file (.cache/cluster-state.env,
# written by scripts/cluster-up.sh) when the cluster was created with overridden
# names: expected kube-context derived from it, explicit contradicting values
# refused, never sourced, and the source is printed.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

MINE_CTX="gke_proj-mine_europe-west1-b_mine"

# write_state [LINE...]: a state file in the format scripts/lib.sh writes.
write_state() {
  mkdir -p "${SBX_REPO}/.cache"
  {
    printf '# written by cluster-up.sh on 2026-12-16T00:00:00Z: names used by cluster-up.sh (read by cluster-down/status)\n'
    printf '# precedence: explicit env > this file > config.env defaults\n'
    printf '%s\n' "$@"
  } >"${SBX_REPO}/.cache/cluster-state.env"
}
MINE=(PROJECT_ID=proj-mine REGION=europe-west1 ZONE=europe-west1-b CLUSTER_NAME=mine NETWORK=mine-vpc SUBNET=mine-subnet ROUTER_NAME=mine-router NAT_NAME=mine-nat NODE_POOL=mine-pool)

echo "no state file: config.env defaults, nothing printed about a state file"
new_sandbox
invoke llm-d-up.sh --yes
assert_rc 0 "up works as before"
assert_out_lacks "expected kube-context" "no 'derived from' line without a state file"
cleanup_sandbox

echo "state file + unset variables => the recorded cluster is the expected context"
new_sandbox
write_state "${MINE[@]}"
ENVX=(STUB_KUBECTL_CONTEXT="${MINE_CTX}")
invoke llm-d-up.sh --yes
assert_rc 0 "up targets the recorded cluster without any exports"
assert_out_has "expected kube-context ${MINE_CTX} from PROJECT_ID=proj-mine (state file), ZONE=europe-west1-b (state file), CLUSTER_NAME=mine (state file)" "prints which source was used"
assert_out_has "kube-context : ${MINE_CTX}" "banner shows the derived context"
assert_out_has "WARN: CLUSTER_NAME='mine' differs from the config.env default 'llm-d-lab' (taken from the cluster state file" "deviation warning names the state file"
assert_log_has "helm --kube-context ${MINE_CTX} upgrade --install" "helm pinned to the recorded cluster's context"
assert_pinned_calls "every call pinned"
cleanup_sandbox

echo "state file, but kubectl is on another context => refused, guidance is NOT 'any'"
new_sandbox
write_state "${MINE[@]}"
invoke llm-d-up.sh --yes
assert_rc 1 "wrong current context refused"
assert_out_has "expected '${MINE_CTX}' (from PROJECT_ID=proj-mine (state file)" "expected context comes from the state file"
assert_out_has "gcloud container clusters get-credentials mine --zone europe-west1-b --project proj-mine" "tells how to switch (with the recorded names)"
assert_out_has "export the SAME CLUSTER_NAME / ZONE / PROJECT_ID you gave" "says to use the same names as cluster-up.sh"
assert_out_lacks "export LLMD_EXPECT_CONTEXT=any" "does not suggest defeating the guard"
assert_log_lacks "helm " "nothing deployed"
cleanup_sandbox

echo "explicit value equal to the recorded one: fine; unset ones still come from the file"
new_sandbox
write_state "${MINE[@]}"
ENVX=(CLUSTER_NAME=mine STUB_KUBECTL_CONTEXT="${MINE_CTX}")
invoke llm-d-up.sh --yes
assert_rc 0 "equal explicit CLUSTER_NAME accepted"
assert_out_has "CLUSTER_NAME=mine (environment)" "source of the explicit key is 'environment'"
assert_out_has "ZONE=europe-west1-b (state file)" "the other keys still come from the state file"
cleanup_sandbox

echo "explicit value that DIFFERS from the recorded one => refused (exit 2), nothing touched"
new_sandbox
write_state "${MINE[@]}"
ENVX=(CLUSTER_NAME=other)
invoke llm-d-up.sh --yes
assert_rc 2 "contradicting CLUSTER_NAME refused"
assert_out_has "contradict the cluster that scripts/cluster-up.sh recorded" "clear reason"
assert_out_has "CLUSTER_NAME: you set 'other', the state file records 'mine'" "names the key and both values"
assert_out_has "LLMD_EXPECT_CONTEXT=<context>" "offers the explicit-context escape hatch"
assert_log_empty "no kubectl/helm/git call"
for script in llm-d-down.sh smoke-test.sh; do
  invoke "${script}" --dry-run
  assert_rc 2 "${script}: same refusal (also in --dry-run)"
done
ENVX=(ZONE=us-central1-a PROJECT_ID=other-proj)
invoke llm-d-up.sh --dry-run
assert_rc 2 "ZONE / PROJECT_ID contradictions are refused too"
assert_out_has "ZONE: you set 'us-central1-a', the state file records 'europe-west1-b'" "ZONE reported"
assert_out_has "PROJECT_ID: you set 'other-proj', the state file records 'proj-mine'" "PROJECT_ID reported"
cleanup_sandbox

echo "an explicit LLMD_EXPECT_CONTEXT bypasses the state file entirely"
new_sandbox
write_state "${MINE[@]}"
ENVX=(CLUSTER_NAME=other LLMD_EXPECT_CONTEXT=kind-lab STUB_KUBECTL_CONTEXT=kind-lab)
invoke llm-d-up.sh --yes
assert_rc 0 "literal LLMD_EXPECT_CONTEXT wins, no contradiction check"
assert_out_lacks "state file" "state file not consulted"
cleanup_sandbox

echo "dry-run and the other scripts read it too (the plan shows the right context)"
new_sandbox
write_state "${MINE[@]}"
for script in llm-d-up.sh llm-d-down.sh smoke-test.sh; do
  invoke "${script}" --dry-run
  assert_rc 0 "${script} --dry-run"
  assert_out_has "kube-context : ${MINE_CTX}" "${script}: plan shows the recorded cluster's context"
  assert_out_has "--context ${MINE_CTX}" "${script}: printed commands are pinned to it"
done
assert_log_empty "dry-run executed nothing"
cleanup_sandbox

echo "CLUSTER_STATE_FILE override"
new_sandbox
write_state "${MINE[@]}"
mv "${SBX_REPO}/.cache/cluster-state.env" "${SANDBOX}/elsewhere.env"
ENVX=(CLUSTER_STATE_FILE="${SANDBOX}/elsewhere.env" STUB_KUBECTL_CONTEXT="${MINE_CTX}")
invoke llm-d-up.sh --yes
assert_rc 0 "state file read from CLUSTER_STATE_FILE"
cleanup_sandbox

echo "the file is parsed, never sourced; unsafe/unknown content is ignored"
new_sandbox
# shellcheck disable=SC2016 # the $(...) is meant to stay literal in the file
write_state "${MINE[@]}" 'CLUSTER_NAME=$(touch '"${SANDBOX}"'/pwned)' 'PROJECT_ID=a;b' 'EVIL=1' "ZONE="
ENVX=()
invoke llm-d-up.sh --dry-run
assert_rc 0 "dry-run survives a hostile state file"
if [[ -e "${SANDBOX}/pwned" ]]; then _bad "state file content was executed"; else _ok "state file content never executed"; fi
assert_out_has "ignoring unsafe/empty value for CLUSTER_NAME" "unsafe CLUSTER_NAME ignored loudly"
assert_out_has "ignoring unsafe/empty value for PROJECT_ID" "unsafe PROJECT_ID ignored loudly"
cleanup_sandbox

finish
