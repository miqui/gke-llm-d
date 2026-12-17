#!/usr/bin/env bash
# Safety rails: no --yes => exit 2 and zero calls; bad flags; bad config; --help.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

for script in cluster-up.sh cluster-down.sh; do
  echo "${script} without --yes"
  new_sandbox
  invoke "${script}"
  assert_rc 2 "exit 2 without --yes and without --dry-run"
  assert_log_empty "no gcloud/kubectl/curl calls"
  assert_out_has "--yes" "message mentions --yes"
  assert_out_has "llm-d-lab" "plan lists the cluster"
  cleanup_sandbox

  echo "${script} argument errors"
  new_sandbox
  invoke "${script}" --bogus
  assert_rc 2 "unknown flag exits 2"
  assert_log_empty "no calls on bad flag"
  invoke "${script}" --help
  assert_rc 0 "--help exits 0"
  assert_out_has "--dry-run" "help documents --dry-run"
  assert_log_empty "no calls for --help"
  cleanup_sandbox
done

echo "cluster-up.sh config validation (e)"
new_sandbox
ENVX=(ACCELERATOR=bogus)
invoke cluster-up.sh --yes
assert_rc 2 "ACCELERATOR=bogus exits 2"
assert_out_has "ACCELERATOR must be 'cpu' or 'gpu'" "clear message"
assert_log_empty "no calls"
ENVX=(ACCELERATOR=bogus)
invoke cluster-up.sh --dry-run
assert_rc 2 "ACCELERATOR=bogus fails in dry-run too"
ENVX=(USE_SPOT=maybe)
invoke cluster-up.sh --dry-run
assert_rc 2 "USE_SPOT=maybe exits 2"
ENVX=(NODE_COUNT=three)
invoke cluster-up.sh --dry-run
assert_rc 2 "NODE_COUNT=three exits 2"
assert_log_empty "still no calls"
cleanup_sandbox

echo "cluster-status.sh does not need --yes"
new_sandbox
invoke cluster-up.sh --yes # seed the stub state with a cluster
: >"${STUB_LOG}"
invoke cluster-status.sh
assert_rc 0 "runs read-only without --yes"
assert_log_has "gcloud container clusters describe llm-d-lab --project k8s-dev-412419 --zone us-central1-a" "describes cluster"
assert_log_has "kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab get nodes -o wide" "kubectl get nodes"
assert_log_lacks " create " "no create calls"
assert_log_lacks " delete " "no delete calls"
assert_out_has "stub-node-1" "prints kubectl output"
cleanup_sandbox

echo "cluster-status.sh with no cluster"
new_sandbox
invoke cluster-status.sh
assert_rc 1 "fails clearly when cluster absent"
assert_out_has "not found" "message says not found"
assert_log_lacks "describe" "does not describe a missing cluster"
cleanup_sandbox

finish
