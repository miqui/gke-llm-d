#!/usr/bin/env bash
# Effective-target banner (always printed, also with --yes) and the WARN for
# every value that differs from the literal config.env default.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
# shellcheck disable=SC2034 # ENVX is consumed by invoke() in helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

echo "banner with defaults: printed, no OVERRIDE warning"
new_sandbox
invoke cluster-up.sh --dry-run
assert_out_has "EFFECTIVE TARGET" "dry-run prints the banner"
assert_out_has "project:      k8s-dev-412419" "banner has project"
assert_out_has "zone/region:  us-central1-a / us-central1" "banner has zone/region"
assert_out_has "cluster:      llm-d-lab" "banner has cluster"
assert_out_has "network:      llm-d-vpc" "banner has network"
assert_out_has "nodes:        3 x c3-standard-8" "banner has node count + machine type"
assert_out_has "disk=100GB pd-balanced" "banner has disk type"
assert_out_lacks "OVERRIDE" "no OVERRIDE warning when everything is default"
assert_log_empty "banner makes zero calls"
cleanup_sandbox

echo "banner with --yes (plan skipped) + overrides"
new_sandbox
ENVX=(PROJECT_ID=other-proj CLUSTER_NAME=mine NODE_COUNT=2)
invoke cluster-up.sh --yes
assert_rc 0 "run succeeds"
assert_out_has "EFFECTIVE TARGET" "banner shown although --yes skipped the plan"
assert_out_has "project:      other-proj" "banner shows the OVERRIDDEN project"
assert_out_has "cluster:      mine" "banner shows the overridden cluster"
assert_out_has "OVERRIDE PROJECT_ID='other-proj' differs from the config.env default 'k8s-dev-412419'" "warns about PROJECT_ID with the default"
assert_out_has "OVERRIDE CLUSTER_NAME='mine' differs from the config.env default 'llm-d-lab'" "warns about CLUSTER_NAME"
assert_out_has "OVERRIDE NODE_COUNT='2' differs from the config.env default '3'" "warns about NODE_COUNT"
assert_out_has "(source: environment)" "says the value came from the environment"
assert_out_count "OVERRIDE" 3 "exactly the three changed keys are warned about"
cleanup_sandbox

echo "an override equal to the default is not a difference"
new_sandbox
ENVX=(CLUSTER_NAME=llm-d-lab ZONE=us-central1-a)
invoke cluster-up.sh --dry-run
assert_out_lacks "OVERRIDE" "explicit but identical => no warning"
cleanup_sandbox

echo "the default is the literal config.env value, not the ambient env"
new_sandbox
ENVX=(ACCELERATOR=gpu USE_SPOT=true)
invoke cluster-up.sh --dry-run
assert_out_has "OVERRIDE ACCELERATOR='gpu' differs from the config.env default 'cpu'" "accelerator default is cpu"
assert_out_has "OVERRIDE USE_SPOT='true' differs from the config.env default 'false'" "spot default is false"
assert_out_has "nodes:        3 x g2-standard-4" "banner shows the gpu machine type"
cleanup_sandbox

echo "banner + warnings on cluster-down.sh and cluster-status.sh"
new_sandbox
ENVX=(CLUSTER_NAME=mine)
invoke cluster-down.sh --yes
assert_out_has "EFFECTIVE TARGET" "down prints the banner with --yes"
assert_out_has "cluster:      mine" "down banner shows the cluster"
assert_out_has "OVERRIDE CLUSTER_NAME='mine'" "down warns about the override"
invoke cluster-down.sh --dry-run
assert_out_has "# EFFECTIVE TARGET" "dry-run banner is a # comment (output stays a script)"
invoke cluster-status.sh --dry-run
assert_out_has "EFFECTIVE TARGET" "status prints the banner"
assert_out_has "OVERRIDE CLUSTER_NAME='mine'" "status warns about the override"
assert_out_lacks "nodes:" "status banner has no node-shape line"
assert_out_lacks "authorized:" "status banner has no authorized-networks line"
invoke cluster-down.sh --dry-run
assert_out_lacks "nodes:" "down banner has no node-shape line"
assert_out_lacks "authorized:" "down banner has no authorized-networks line"
assert_out_has "network:      llm-d-vpc (subnet llm-d-subnet, router llm-d-router, nat llm-d-nat)" "down banner keeps the names that matter"
ENVX=(CLUSTER_NAME=mine ACCELERATOR=gpu NODE_COUNT=5)
invoke cluster-down.sh --dry-run
assert_out_lacks "OVERRIDE ACCELERATOR" "node-shape overrides are irrelevant for teardown: not warned"
assert_out_lacks "OVERRIDE NODE_COUNT" "likewise"
assert_out_has "OVERRIDE CLUSTER_NAME='mine'" "but the cluster name is"
invoke cluster-up.sh --dry-run
assert_out_has "nodes:        5 x g2-standard-4" "up banner still shows the node shape"
assert_out_has "authorized:" "and the authorized networks"
assert_out_has "OVERRIDE ACCELERATOR='gpu'" "and warns about it"
cleanup_sandbox

echo "no --yes: banner AND plan are printed before refusing"
new_sandbox
ENVX=(PROJECT_ID=other-proj)
invoke cluster-down.sh
assert_rc 2 "still refuses without --yes"
assert_out_has "EFFECTIVE TARGET" "banner present"
assert_out_has "OVERRIDE PROJECT_ID='other-proj'" "override warned before the refusal"
assert_log_empty "no calls"
cleanup_sandbox

finish
