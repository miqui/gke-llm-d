#!/usr/bin/env bash
# gke-gcloud-auth-plugin: a missing plugin is a LOUD, explicit warning with the
# install command, from cluster-up.sh (start + summary) and cluster-status.sh
# (real runs only). The test PATH is hermetic (helpers.sh), so whether the host
# has the plugin installed does not matter; PLUGIN_ON_PATH controls it.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX / PLUGIN_ON_PATH are consumed by helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

echo "up, plugin missing: loud warning at the start AND in the summary"
new_sandbox
PLUGIN_ON_PATH=""
invoke cluster-up.sh --yes
assert_rc 0 "up still succeeds (it needs gcloud only)"
assert_out_has "ACTION REQUIRED: gke-gcloud-auth-plugin was NOT found on PATH" "says it is missing"
assert_out_has "gcloud components install gke-gcloud-auth-plugin" "gives the install command"
assert_out_has "cluster-access-for-kubectl#install_plugin" "points at Google's instructions"
assert_out_has "may be disabled" "hedges for package-manager installs"
assert_out_has "gke-gcloud-auth-plugin --version" "says how to verify"
assert_out_count "ACTION REQUIRED: gke-gcloud-auth-plugin" 2 "shown twice: before the work and again at the end"
cleanup_sandbox

echo "up, plugin present: silent"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "up succeeds"
assert_out_lacks "gke-gcloud-auth-plugin" "no mention at all"
cleanup_sandbox

echo "up --dry-run never checks (nothing is executed)"
new_sandbox
PLUGIN_ON_PATH=""
invoke cluster-up.sh --dry-run
assert_out_lacks "ACTION REQUIRED" "no warning in dry-run"
cleanup_sandbox

echo "status, plugin missing: warning before kubectl is used"
new_sandbox
invoke cluster-up.sh --yes
PLUGIN_ON_PATH=""
invoke cluster-status.sh
assert_rc 0 "status still runs"
assert_out_has "ACTION REQUIRED: gke-gcloud-auth-plugin was NOT found on PATH" "warns"
assert_out_has "gcloud components install gke-gcloud-auth-plugin" "with the install command"
assert_out_count "ACTION REQUIRED: gke-gcloud-auth-plugin" 1 "once"
cleanup_sandbox

echo "status, plugin present / dry-run: silent"
new_sandbox
invoke cluster-up.sh --yes
invoke cluster-status.sh
assert_out_lacks "ACTION REQUIRED" "present => no warning"
PLUGIN_ON_PATH=""
invoke cluster-status.sh --dry-run
assert_out_lacks "ACTION REQUIRED" "dry-run => no check"
cleanup_sandbox

echo "status, plugin missing and kubectl fails: the hint names the plugin"
new_sandbox
invoke cluster-up.sh --yes
PLUGIN_ON_PATH=""
ENVX=(STUB_KUBECTL_FAIL=1)
invoke cluster-status.sh
assert_rc 1 "exit 1"
assert_out_has "install gke-gcloud-auth-plugin (see above)" "kubectl-failure hint mentions the plugin"
cleanup_sandbox

finish
