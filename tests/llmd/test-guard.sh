#!/usr/bin/env bash
# Safety rails: no --yes => exit 2 and zero calls; bad flags; bad config; --help.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

for script in llm-d-up.sh llm-d-down.sh; do
  echo "${script} without --yes"
  new_sandbox
  invoke "${script}"
  assert_rc 2 "exit 2 without --yes and without --dry-run"
  assert_log_empty "no kubectl/helm/git/curl calls"
  assert_out_has "--yes" "message mentions --yes"
  assert_out_has "namespace=llm-d" "plan is printed"
  assert_out_has "effective target:" "target banner is part of the plan"
  assert_out_has "kube-context : ${CTX}" "plan shows the kube-context"
  assert_out_has "+ helm" "plan lists the commands"

  echo "${script} argument errors"
  invoke "${script}" --bogus
  assert_rc 2 "unknown flag exits 2"
  assert_log_empty "no calls on bad flag"
  invoke "${script}" --help
  assert_rc 0 "--help exits 0"
  assert_out_has "--dry-run" "help documents --dry-run"
  assert_out_has "--yes" "help documents --yes"
  assert_log_empty "no calls for --help"
  cleanup_sandbox

  echo "${script} config validation"
  new_sandbox
  ENVX=(ACCELERATOR=gpu)
  invoke "${script}" --yes
  assert_rc 2 "ACCELERATOR=gpu is rejected (CPU overlay only)"
  assert_log_empty "no calls"
  ENVX=(MODEL_REPLICAS=three)
  invoke "${script}" --dry-run
  assert_rc 2 "non-numeric MODEL_REPLICAS rejected even in dry-run"
  ENVX=(NAMESPACE=kube-system)
  invoke "${script}" --yes
  assert_rc 2 "system namespace refused"
  assert_log_empty "no calls (system namespace)"
  ENVX=(LLMD_DELETE_TIMEOUT=0)
  invoke "${script}" --dry-run
  assert_rc 2 "LLMD_DELETE_TIMEOUT must be positive"
  ENVX=(VLLM_CPU_RESERVED_CPUS=-1)
  invoke "${script}" --dry-run
  assert_rc 2 "VLLM_CPU_RESERVED_CPUS must be a non-negative integer"
  cleanup_sandbox
done

echo "smoke-test.sh flags"
new_sandbox
invoke smoke-test.sh --bogus
assert_rc 2 "unknown flag exits 2"
invoke smoke-test.sh --help
assert_rc 0 "--help exits 0"
assert_log_empty "no calls for --help / bad flag"
cleanup_sandbox

finish
