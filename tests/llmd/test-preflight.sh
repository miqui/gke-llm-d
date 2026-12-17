#!/usr/bin/env bash
# llmd_preflight order and wording: context name -> (gke_* only) auth plugin on
# PATH -> API reachable. A missing plugin must be reported as a missing plugin,
# BEFORE (and instead of) the "API not reachable / authorized networks" hint.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

NO_PLUGIN="gke-gcloud-auth-plugin-not-installed-xyz"

for script in llm-d-up.sh llm-d-down.sh smoke-test.sh; do
  echo "${script}: plugin on PATH (stub), API fine"
  new_sandbox
  invoke "${script}" --yes
  assert_rc 0 "passes the preflight with the real plugin name on PATH"
  assert_log_has "get --raw=/readyz" "API probed"
  cleanup_sandbox

  echo "${script}: gke_ context, plugin missing => install instructions, no API probe"
  new_sandbox
  ENVX=(LLMD_AUTH_PLUGIN="${NO_PLUGIN}")
  invoke "${script}" --yes
  assert_rc 1 "fails"
  assert_out_has "is a GKE context, but ${NO_PLUGIN} is not on PATH" "says the plugin is missing"
  assert_out_has "gcloud components install gke-gcloud-auth-plugin" "gives the install command"
  assert_out_has "component manager is disabled for this installation" "covers package-manager installs of gcloud"
  assert_out_has "cluster-access-for-kubectl#install_plugin" "links the official instructions"
  assert_out_lacks "authorized networks" "does not blame authorized networks"
  assert_out_lacks "is not reachable" "never reached the API check"
  assert_log_lacks "get --raw" "the API was not probed at all"
  cleanup_sandbox

  echo "${script}: plugin missing AND API down => the plugin is still reported first"
  new_sandbox
  ENVX=(LLMD_AUTH_PLUGIN="${NO_PLUGIN}" STUB_RAW_FAIL=1)
  invoke "${script}" --yes
  assert_rc 1 "fails"
  assert_out_has "gcloud components install gke-gcloud-auth-plugin" "plugin hypothesis first"
  assert_out_lacks "authorized networks" "authorized-networks hint not shown"
  cleanup_sandbox

  echo "${script}: plugin present, API down => THEN the reachability hint (a separate hypothesis)"
  new_sandbox
  ENVX=(STUB_RAW_FAIL=1)
  invoke "${script}" --yes
  assert_rc 1 "fails"
  assert_out_has "is not reachable" "reachability error"
  assert_out_has "authorized networks" "authorized-networks hint shown"
  assert_out_has "an auth/credentials message" "tells to read kubectl's own error first"
  assert_out_lacks "gcloud components install" "no plugin advice when the plugin is there"
  cleanup_sandbox

  echo "${script}: non-gke context (kind) needs no plugin"
  new_sandbox
  ENVX=(LLMD_AUTH_PLUGIN="${NO_PLUGIN}" LLMD_EXPECT_CONTEXT=any STUB_KUBECTL_CONTEXT=kind-lab)
  invoke "${script}" --yes
  assert_rc 0 "kind-lab context passes without the plugin"
  cleanup_sandbox

  echo "${script}: --dry-run announces the check and executes nothing"
  new_sandbox
  ENVX=(LLMD_AUTH_PLUGIN="${NO_PLUGIN}")
  invoke "${script}" --dry-run
  assert_rc 0 "dry-run never fails on a missing plugin"
  assert_out_has "would check: if the context starts with gke_, ${NO_PLUGIN} is on PATH" "announced"
  assert_log_empty "no calls"
  cleanup_sandbox
done

finish
