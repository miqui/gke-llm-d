#!/usr/bin/env bash
# State file (.cache/cluster-state.env): written by up after the cluster
# exists, mode 600; precedence explicit env > state file > config.env; down
# never says a bare "done" when it found nothing.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

echo "up writes the state file (mode 600) after the cluster exists"
new_sandbox
invoke cluster-up.sh --yes
assert_rc 0 "up succeeds"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=llm-d-lab" "records the cluster name"
assert_file_has "${STATE_FILE}" "PROJECT_ID=k8s-dev-412419" "records the project"
assert_file_has "${STATE_FILE}" "NETWORK=llm-d-vpc" "records the network"
assert_file_has "${STATE_FILE}" "ZONE=us-central1-a" "records the zone"
assert_file_mode "${STATE_FILE}" 600 "state file is mode 600"
assert_out_has "recorded effective names" "tells the user"
cleanup_sandbox

echo "state file is not written when the cluster create fails, but is when the pool create fails"
new_sandbox
ENVX=(STUB_FAIL_ON="clusters create")
invoke cluster-up.sh --yes
assert_rc 1 "cluster create failure => rc 1"
assert_no_file "${STATE_FILE}" "no state file without a cluster"
cleanup_sandbox
new_sandbox
ENVX=(STUB_FAIL_ON="node-pools create")
invoke cluster-up.sh --yes
assert_rc 1 "pool create failure => rc 1"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=llm-d-lab" "cluster exists => names recorded for down"
cleanup_sandbox

echo "dry-run never writes it and says where it would"
new_sandbox
ENVX=(CLUSTER_STATE_FILE=)
invoke cluster-up.sh --dry-run
assert_out_has "/.cache/cluster-state.env (mode 600)" "default path is <repo>/.cache/cluster-state.env"
assert_no_file "${STATE_FILE}" "sandbox state file untouched"
cleanup_sandbox
new_sandbox
invoke cluster-up.sh --dry-run
assert_no_file "${STATE_FILE}" "dry-run writes nothing"
cleanup_sandbox

echo "precedence: state file is used when env is absent (down/status)"
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
assert_rc 0 "up with overridden names"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=mine" "state has the overridden cluster"
ENVX=()
: >"${STUB_LOG}"
invoke cluster-status.sh --yes
assert_rc 0 "status finds the cluster from the state file alone"
assert_log_has "clusters describe mine" "status targets the recorded cluster"
assert_out_has "OVERRIDE CLUSTER_NAME='mine'" "state-file value differing from default is warned about"
assert_out_has "(source: state file" "and its source is named"
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 0 "down uses the recorded names"
assert_log_has "clusters delete mine" "deletes the recorded cluster"
assert_log_has "networks delete my-vpc" "deletes the recorded network"
assert_out_lacks "NOTHING matched" "no spurious warning"
assert_no_file "${STATE_FILE}" "state file removed after a successful teardown"
cleanup_sandbox

echo "SF1: an explicit value that DIFFERS from the recorded one aborts down (no hybrid target)"
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
ENVX=(CLUSTER_NAME=explicit)
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 2 "down refuses (exit 2)"
assert_log_empty "and touches nothing (not even a probe)"
assert_out_has "refusing to continue: the environment names a DIFFERENT target" "says why"
assert_out_has "CLUSTER_NAME: environment 'explicit'  vs  recorded 'mine'" "lists the difference"
assert_out_has "--ignore-state" "names the way out"
assert_out_has "unset the variables above" "and the other way out"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=mine" "state file untouched"
invoke cluster-down.sh --dry-run
assert_rc 2 "dry-run refuses too (a preview must not show a hybrid plan)"
assert_out_lacks "+ gcloud" "and prints no commands"
cleanup_sandbox

echo "SF1: --ignore-state targets exactly the explicit/config.env names"
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
ENVX=(CLUSTER_NAME=explicit)
: >"${STUB_LOG}"
invoke cluster-down.sh --yes --ignore-state
assert_rc 0 "runs"
assert_out_has "--ignore-state: state file" "says the state file is not used"
assert_log_has "clusters list --project k8s-dev-412419 --zone us-central1-a --filter=name=explicit" "probes the EXPLICIT name"
assert_log_lacks "clusters delete" "does not delete the recorded cluster behind the user's back"
assert_log_lacks "networks delete my-vpc" "nor its network"
assert_out_has "NOTHING matched" "warns"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=mine" "state file kept (it still describes a live cluster)"
assert_out_has "CLUSTER_NAME=mine" "shows the recorded name"
assert_out_has "--ignore-state was used" "explains why the names differ"
cleanup_sandbox
echo "SF1: --ignore-state is only accepted by down and status"
new_sandbox
invoke cluster-up.sh --dry-run --ignore-state
assert_rc 2 "up rejects it"
assert_out_has "unknown argument: --ignore-state" "as an unknown argument"
cleanup_sandbox

echo "SF1 hazard: explicit value EQUAL to the recorded one must not hide the recorded names"
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
ENVX=(REGION=us-central1 ZONE=us-central1-a PROJECT_ID=k8s-dev-412419) # same as recorded
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 0 "down succeeds"
assert_log_has "clusters delete mine" "still deletes the RECORDED cluster 'mine'"
assert_log_has "routers nats delete my-nat" "the recorded NAT"
assert_log_has "networks delete my-vpc" "the recorded network"
assert_log_lacks "clusters delete llm-d-lab" "never the default name"
assert_out_lacks "NOTHING matched" "no false 'nothing matched'"
assert_out_lacks "refusing to continue" "equal values are not a conflict"
assert_no_file "${STATE_FILE}" "state file removed after the teardown"
cleanup_sandbox
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
ENVX=(REGION=us-central1) # the exact hazard from the review
: >"${STUB_LOG}"
invoke cluster-status.sh
assert_rc 0 "status too"
assert_log_has "clusters describe mine" "status targets the recorded cluster"
ENVX=(REGION=us-central1 CLUSTER_NAME=mine) # equal for a recorded key as well
: >"${STUB_LOG}"
invoke cluster-down.sh --dry-run
assert_rc 0 "an explicit key equal to its recorded value is fine"
assert_out_has "+ gcloud compute networks delete my-vpc" "unset keys still come from the state file"
cleanup_sandbox

echo "SF1: status (read-only) ignores a conflicting state file with a WARN instead of aborting"
new_sandbox
ENVX=(CLUSTER_NAME=mine NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
ENVX=(CLUSTER_NAME=mine NETWORK=other-vpc)
: >"${STUB_LOG}"
invoke cluster-status.sh --dry-run
assert_rc 0 "status does not abort"
assert_out_has "state file ${STATE_FILE} ignored: the environment names a DIFFERENT target" "WARNs loudly"
assert_out_has "NETWORK: environment 'other-vpc'  vs  recorded 'my-vpc'" "lists the difference"
assert_out_has "OVERRIDE NETWORK='other-vpc'" "and shows the effective (explicit) names"
assert_out_lacks "(source: state file" "no value silently comes from the state file in that case"
cleanup_sandbox

echo "no env, no state file: config.env defaults"
new_sandbox
invoke cluster-down.sh --dry-run
assert_out_has "+ gcloud container clusters delete llm-d-lab" "defaults used"
cleanup_sandbox

echo "an unsafe state file is ignored, not executed"
new_sandbox
printf 'CLUSTER_NAME=a b;touch %s/pwned\nZONE=\nBOGUS=1\nPROJECT_ID=from-state\n' "${SANDBOX}" >"${STATE_FILE}"
invoke cluster-down.sh --dry-run
assert_out_has "ignoring unsafe/empty value for CLUSTER_NAME" "rejects the unsafe value"
assert_out_has "clusters delete llm-d-lab" "falls back to the default name"
assert_out_has "--project from-state" "valid lines are still honoured"
assert_no_file "${SANDBOX}/pwned" "nothing was executed"
cleanup_sandbox

echo "down with NOTHING to delete: warns, shows state, lists clusters (no bare 'done')"
new_sandbox
ENVX=(CLUSTER_NAME=ghost NETWORK=my-vpc SUBNET=my-subnet ROUTER_NAME=my-router NAT_NAME=my-nat)
invoke cluster-up.sh --yes
rm -f "${STATE_FILE}" # e.g. a different checkout / lost state
ENVX=()
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 0 "still exits 0 (idempotent)"
assert_out_has "NOTHING matched the effective names" "says nothing matched"
assert_out_has "STILL BILLING" "warns that a differently named cluster keeps billing"
assert_out_lacks "done:" "no bare 'done'"
assert_log_line "gcloud container clusters list --project k8s-dev-412419" "lists the project's clusters (unfiltered)"
assert_out_has "ghost" "the mis-named leftover cluster is visible"
assert_out_has "no state file" "says there is no state file"
assert_log_lacks " delete " "deleted nothing"
cleanup_sandbox

echo "down twice: second run warns too (not a silent 'done')"
new_sandbox
invoke cluster-up.sh --yes
invoke cluster-down.sh --yes
assert_out_has "done: deleted 5 resource(s)" "first run reports what it deleted"
: >"${STUB_LOG}"
invoke cluster-down.sh --yes
assert_rc 0 "exit 0"
assert_out_has "NOTHING matched" "second run warns"
assert_out_lacks "done:" "no 'done'"
assert_log_line "gcloud container clusters list --project k8s-dev-412419" "second run lists clusters"
cleanup_sandbox

echo "nothing to delete + stale state file that matches"
new_sandbox
invoke cluster-up.sh --yes
rm -rf "${STUB_STATE}" # resources vanished out of band
invoke cluster-down.sh --yes
assert_out_has "NOTHING matched" "warns"
assert_out_has "probably already deleted" "recognises a stale state file"
assert_file_has "${STATE_FILE}" "CLUSTER_NAME=llm-d-lab" "leaves the file for the user to remove"
cleanup_sandbox

echo "listing failure while reporting is itself only a warning"
new_sandbox
# Only the unfiltered `clusters list` (the report) fails; the probes pass.
ENVX=(STUB_FAIL_EXACT="container clusters list --project k8s-dev-412419")
invoke cluster-down.sh --yes
assert_rc 0 "report-listing failure does not change the exit code"
assert_out_has "NOTHING matched" "still warns"
assert_out_has "could not list clusters" "and tells the user to check manually"
cleanup_sandbox

echo "dry-run down does not list clusters"
new_sandbox
invoke cluster-down.sh --dry-run
assert_log_empty "zero calls"
assert_out_lacks "NOTHING matched" "no nothing-found report in dry-run"
cleanup_sandbox

finish
