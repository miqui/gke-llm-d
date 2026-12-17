#!/usr/bin/env bash
# llm-d-up.sh --yes against stub git/kubectl/helm: ordering, idempotency,
# context pinning, pin verification, preflight checks, timeout behaviour.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

K="kubectl --context ${CTX}"

echo "happy path: command order"
new_sandbox
ENVX=(STUB_KUSTOMIZE_SAVE="${SANDBOX}/kz")
invoke llm-d-up.sh --yes
assert_rc 0 "exit 0"
assert_log_order "ordering: context -> clone -> verify -> CRDs -> CRD wait -> namespace -> router -> overlay -> wait" \
  "kubectl config current-context" \
  "git init --quiet ${SBX_REPO}/.cache/llm-d" \
  "git -C ${SBX_REPO}/.cache/llm-d fetch --quiet --depth 1 origin ${PINNED_COMMIT}" \
  "checkout --quiet FETCH_HEAD" \
  "rev-parse HEAD" \
  "${K} apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml" \
  "${K} wait --for condition=Established crd/inferencepools.inference.networking.k8s.io" \
  "${K} create namespace llm-d --dry-run=client -o yaml" \
  "${K} apply -f -" \
  "helm --kube-context ${CTX} upgrade --install optimized-baseline" \
  "${K} kustomize ${SBX_REPO}/.cache/render." \
  "${K} apply --namespace llm-d -f -" \
  "${K} rollout status deployment/optimized-baseline-epp" \
  "${K} rollout status deployment/optimized-baseline-cpu-vllm-decode"
assert_log_lacks "git clone" "pinned by commit: no branch-tip 'git clone'"
assert_log_has "--version v1.0.0" "router chart version pinned"
assert_log_has "oci://ghcr.io/llm-d/charts/llm-d-router-standalone" "standalone chart"
assert_log_has "base.values.yaml -f ${SBX_REPO}/.cache/llm-d/guides/optimized-baseline/router/optimized-baseline.values.yaml -f ${SBX_REPO}/manifests/router/cpu-lab.values.yaml" \
  "values layered: upstream base -> upstream guide -> our lab sizing"
assert_log_has "router.modelServers.matchLabels.llm-d\\.ai/guide=optimized-baseline" "router selector tied to GUIDE_NAME"
assert_log_lacks "--create-namespace" "no helm --create-namespace (namespace made explicitly)"
assert_log_lacks "secret" "no secret handling anywhere (public model)"
assert_pinned_calls "EVERY kubectl/helm call is pinned to the kube-context"
# the wrapper lives in a private per-invocation dir that is gone after the run;
# the stub kubectl saved a copy of what `kustomize <dir>` was given
render="${SANDBOX}/kz/default.kustomization.yaml"
render_dir="$(cat "${SANDBOX}/kz/default.dir" 2>/dev/null)"
case "${render_dir}" in
"${SBX_REPO}/.cache/render."??????) _ok "kustomize is given a private mktemp dir ${render_dir#"${SBX_REPO}"/}" ;;
*) _bad "kustomize is given a private mktemp dir under .cache (got '${render_dir}')" ;;
esac
if [[ -e "${render_dir}" ]]; then _bad "render dir removed after the run"; else _ok "render dir removed after the run"; fi
assert_file_has "${render}" "count: 3" "generated render layer: replicas 3"
assert_file_has "${render}" 'value: "Qwen/Qwen2.5-0.5B-Instruct"' "generated render layer: model arg"
assert_file_has "${render}" "newTag: v0.31.0" "generated render layer: image tag from VLLM_CPU_TAG"
assert_file_has "${render}" "llm-d.ai/guide: optimized-baseline" "generated render layer: guide label"
assert_file_has "${render}" "includeSelectors: false" "generated render layer: labels never enter the immutable selector"
assert_file_has "${render}" 'value: "1"' "generated render layer: VLLM_CPU_NUM_OF_RESERVED_CPU from VLLM_CPU_RESERVED_CPUS"
# the apply is fed by the render, in this order, every time (the pipeline is run sequentially)
cleanup_sandbox

echo "target banner is printed even with --yes"
new_sandbox
invoke llm-d-up.sh --yes
assert_out_has "effective target:" "banner printed with --yes"
assert_out_has "kube-context : ${CTX}" "banner shows the kube-context"
assert_out_has "namespace    : llm-d" "banner shows the namespace"
assert_out_has "release      : optimized-baseline" "banner shows the release"
assert_out_has "model        : Qwen/Qwen2.5-0.5B-Instruct" "banner shows the model"
assert_out_has "replicas     : 3" "banner shows the replicas"
assert_out_lacks "differs from the config.env default" "no deviation warning with pristine defaults"
cleanup_sandbox

echo "deviation from config.env defaults is warned about"
new_sandbox
ENVX=(NAMESPACE=lab MODEL=acme/Tiny-Model GUIDE_NAME=blue MODEL_REPLICAS=2 PROJECT_ID=other-proj ZONE=europe-west1-b CLUSTER_NAME=other LLMD_EXPECT_CONTEXT=any)
invoke llm-d-up.sh --yes
assert_out_has "WARN: NAMESPACE='lab' differs from the config.env default 'llm-d'" "NAMESPACE deviation"
assert_out_has "WARN: MODEL='acme/Tiny-Model' differs" "MODEL deviation"
assert_out_has "WARN: GUIDE_NAME='blue' differs" "GUIDE_NAME deviation"
assert_out_has "WARN: MODEL_REPLICAS='2' differs" "MODEL_REPLICAS deviation"
assert_out_has "WARN: PROJECT_ID='other-proj' differs" "PROJECT_ID deviation"
assert_out_has "WARN: ZONE='europe-west1-b' differs" "ZONE deviation"
assert_out_has "WARN: CLUSTER_NAME='other' differs" "CLUSTER_NAME deviation"
cleanup_sandbox

echo "idempotency: second run"
new_sandbox
invoke llm-d-up.sh --yes
invoke llm-d-up.sh --yes
assert_rc 0 "second run exits 0"
assert_log_count "git init" 1 "checkout happens once (existing checkout reused)"
assert_log_count "helm --kube-context ${CTX} upgrade --install optimized-baseline" 2 "helm upgrade --install is re-runnable"
assert_log_lacks "helm install" "never plain 'helm install'"
assert_log_count "create namespace llm-d --dry-run=client" 2 "namespace via create|apply, not bare create"
if grep -E '^kubectl .*(create|delete) ' "${STUB_LOG}" | grep -vqF -- '--dry-run=client'; then
  _bad "no bare 'kubectl create/delete' in up"
else
  _ok "no bare 'kubectl create/delete' in up"
fi
assert_out_has "reusing existing clone" "second run says it reuses the checkout"
cleanup_sandbox

echo "overrides flow into the render layer"
new_sandbox
ENVX=(STUB_KUSTOMIZE_SAVE="${SANDBOX}/kz" MODEL_REPLICAS=2 GUIDE_NAME=blue MODEL=acme/Tiny-Model VLLM_CPU_TAG=v9.9.9 VLLM_CPU_RESERVED_CPUS=2)
invoke llm-d-up.sh --yes
render="${SANDBOX}/kz/default.kustomization.yaml"
assert_rc 0 "exit 0 with overrides"
assert_file_has "${render}" "count: 2" "MODEL_REPLICAS override"
assert_file_has "${render}" 'value: "acme/Tiny-Model"' "MODEL override"
assert_file_has "${render}" "llm-d.ai/model: Tiny-Model" "model label from MODEL"
assert_file_has "${render}" "newTag: v9.9.9" "VLLM_CPU_TAG override"
assert_file_has "${render}" "llm-d.ai/guide: blue" "GUIDE_NAME override"
assert_file_has "${render}" 'value: "2"' "VLLM_CPU_RESERVED_CPUS override"
assert_log_has "helm --kube-context ${CTX} upgrade --install blue " "release named after GUIDE_NAME"
cleanup_sandbox

echo "pin verification (by commit, not branch tip)"
new_sandbox
ENVX=(STUB_GIT_HEAD=0123456789abcdef0123456789abcdef01234567)
invoke llm-d-up.sh --yes
assert_rc 1 "wrong upstream commit => exit 1"
assert_out_has "LLM_D_COMMIT" "message names LLM_D_COMMIT"
assert_log_lacks "helm " "nothing deployed after pin mismatch"
assert_log_lacks "kubectl --context ${CTX} apply" "no kubectl apply after pin mismatch"
cleanup_sandbox
new_sandbox
ENVX=(STUB_GIT_FETCH_SHA_FAIL=1)
invoke llm-d-up.sh --yes
assert_rc 0 "server refusing a bare SHA => falls back to a deeper branch fetch"
assert_log_has "fetch --quiet --depth 50 origin release-1.0" "fallback fetches the branch with more depth"
assert_log_has "checkout --quiet ${PINNED_COMMIT}" "fallback checks out the SHA itself"
assert_out_has "refused to fetch" "fallback is announced"
cleanup_sandbox
new_sandbox
ENVX=(STUB_GIT_FETCH_FAIL=1)
invoke llm-d-up.sh --yes
assert_rc 1 "offline => exit 1"
assert_out_has "could not fetch commit ${PINNED_COMMIT}" "clear message"
assert_log_lacks "helm " "nothing deployed when the fetch failed"
if [[ -e "${SBX_REPO}/.cache/llm-d" ]]; then _bad "no half-initialised checkout left behind"; else _ok "no half-initialised checkout left behind"; fi
cleanup_sandbox

echo "context safety"
new_sandbox
ENVX=(STUB_KUBECTL_CONTEXT=gke_other-project_europe-west1-b_prod)
invoke llm-d-up.sh --yes
assert_rc 1 "unexpected context refused"
assert_out_has "expected 'gke_k8s-dev-412419_us-central1-a_llm-d-lab'" "message shows the expected context"
assert_log_lacks "kubectl --context" "no pinned kubectl call (nothing touched) on wrong context"
assert_log_lacks "helm " "no helm on wrong context"
ENVX=(STUB_KUBECTL_CONTEXT=gke_other-project_europe-west1-b_prod LLMD_EXPECT_CONTEXT=any)
invoke llm-d-up.sh --yes
assert_rc 0 "LLMD_EXPECT_CONTEXT=any overrides the check"
assert_log_has "helm --kube-context gke_other-project_europe-west1-b_prod upgrade" "...and pins to the context that was current"
assert_pinned_calls "every call pinned to that context"
cleanup_sandbox
new_sandbox
ENVX=(STUB_KUBECTL_CONTEXT=NONE)
invoke llm-d-up.sh --yes
assert_rc 1 "no current context => exit 1"
assert_log_lacks "helm " "no helm without a context"
cleanup_sandbox

echo "existing Deployment with an incompatible (immutable) selector"
new_sandbox
ENVX=("STUB_DEPLOY_SELECTOR={\"llm-d.ai/guide\":\"optimized-baseline\",\"llm-d.ai/model\":\"Qwen2.5-0.5B-Instruct\",\"llm-d.ai/role\":\"decode\"}")
invoke llm-d-up.sh --yes
assert_rc 1 "old-style selector => refuse before touching anything"
assert_out_has "llm-d-down.sh --yes first" "tells the user to run llm-d-down.sh first"
assert_out_has "immutable" "explains why"
assert_log_lacks "helm " "no helm upgrade"
assert_log_lacks "${K} apply" "no kubectl apply"
cleanup_sandbox
new_sandbox
ENVX=("STUB_DEPLOY_SELECTOR={\"llm-d.ai/role\":\"decode\"}" STUB_DEPLOY_GUIDE=optimized-baseline)
invoke llm-d-up.sh --yes
assert_rc 0 "selector already stable => proceeds (re-run with a changed MODEL works)"
cleanup_sandbox
new_sandbox
ENVX=("STUB_DEPLOY_SELECTOR={\"llm-d.ai/role\":\"decode\"}" STUB_DEPLOY_GUIDE=optimized-baseline GUIDE_NAME=blue)
invoke llm-d-up.sh --yes
assert_rc 1 "a different GUIDE_NAME than the installed release => refuse before helm"
assert_out_has "already runs llm-d release 'optimized-baseline'" "names the installed release"
assert_log_lacks "helm " "no helm call"
cleanup_sandbox

echo "capacity preflight (non-fatal)"
new_sandbox
invoke llm-d-up.sh --yes
assert_rc 0 "ok"
assert_log_has "${K} get nodes --selector llm-d.ai/pool=model-server --no-headers" "counts only nodes labelled llm-d.ai/pool=model-server"
assert_log_has "spec.nodeName=stub-node-1" "asks what each node already has requested"
assert_log_has "--selector llm-d.ai/role!=decode" "replicas about to be replaced are not counted"
assert_out_lacks "CPU free (allocatable" "no CPU warning on a roomy node"
cleanup_sandbox
new_sandbox
ENVX=(STUB_NODE_REQUESTS=4)
invoke llm-d-up.sh --yes
assert_rc 0 "low free CPU is only a warning"
assert_out_has "WARN: node stub-node-1: ~3.9 CPU free (allocatable 7.9 - requested 4.0 by other pods) < 5.5 needed = 5.0 per replica + 0.5 for the router pod, which is not installed yet and may land on any node" "warns with the numbers (router not installed yet => +0.5)"
assert_log_has "helm " "still deploys"
cleanup_sandbox
new_sandbox
ENVX=(STUB_NODE_REQUESTS=4 STUB_ROUTER_PRESENT=1)
invoke llm-d-up.sh --yes
assert_rc 0 "low free CPU with the router already installed: warning"
assert_out_has "WARN: node stub-node-1: ~3.9 CPU free (allocatable 7.9 - requested 4.0 by other pods) < 5.0 needed; its pod may stay Pending" "router already counted in 'requested' => need is just the replica's 5.0"
assert_out_lacks "router pod, which is not installed yet" "no router surcharge when the router exists"
cleanup_sandbox
# 7.91 allocatable - 2.6 requested = 5.31 free: enough for a replica (5.0) but
# NOT for replica + the router pod landing on the same node (5.5).
new_sandbox
ENVX=(STUB_NODE_REQUESTS=2600m)
invoke llm-d-up.sh --yes
assert_rc 0 "5.31 CPU free before the router lands"
assert_out_has "WARN: node stub-node-1: ~5.3 CPU free" "first install: free CPU between 5.0 and 5.5 is flagged (the router's 0.5 CPU has not landed yet)"
assert_log_has "get deployment optimized-baseline-epp --namespace llm-d --ignore-not-found" "asks whether the router Deployment exists"
cleanup_sandbox
new_sandbox
ENVX=(STUB_NODE_REQUESTS=2600m STUB_ROUTER_PRESENT=1)
invoke llm-d-up.sh --yes
assert_rc 0 "same node load, router already installed"
assert_out_lacks "WARN: node stub-node-1" "no warning once the router's CPU is part of 'requested'"
assert_out_has "node stub-node-1: ~5.3 CPU free (need 5.0)" "reports the 5.0 need"
cleanup_sandbox
new_sandbox
ENVX=(STUB_NODE_COUNT=2)
invoke llm-d-up.sh --yes
assert_rc 0 "fewer nodes than replicas is only a warning"
assert_out_has "only 2 Ready schedulable model-server node(s) for 3 replicas" "warns about too few nodes"
cleanup_sandbox
new_sandbox
ENVX=(STUB_NO_POOL_NODES=1)
invoke llm-d-up.sh --yes
assert_rc 0 "no labelled nodes (kind) => falls back to all nodes"
assert_out_has "no nodes labelled llm-d.ai/pool=model-server; counting ALL nodes" "fallback is announced"
assert_log_has "${K} get nodes --no-headers" "falls back to the unfiltered list"
cleanup_sandbox

echo "a second decode Deployment in the namespace collides with the selector/anti-affinity"
new_sandbox
ENVX=("STUB_DEPLOYMENTS=other-vllm decode\\nunrelated-app \\nnoodles decoder")
invoke llm-d-up.sh --yes
assert_rc 1 "another Deployment with pods labelled llm-d.ai/role=decode => refuse before deploying"
assert_out_has "other Deployment(s) whose pods are labelled llm-d.ai/role=decode: other-vllm" "names the colliding Deployment only"
assert_out_lacks "unrelated-app" "unrelated Deployments are not blamed"
assert_out_lacks "noodles" "only the exact role value decode counts"
assert_out_has "Use another NAMESPACE" "tells what to do"
assert_log_lacks "helm " "no helm"
assert_log_lacks "${K} apply" "no apply"
assert_log_has "${K} get deployments --namespace llm-d" "the namespace's Deployments were listed"
cleanup_sandbox
new_sandbox
ENVX=("STUB_DEPLOYMENTS=optimized-baseline-cpu-vllm-decode decode\\nsome-app ")
invoke llm-d-up.sh --yes
assert_rc 0 "our own decode Deployment (re-run) is not a collision"
cleanup_sandbox
new_sandbox
invoke llm-d-up.sh --dry-run
assert_out_has "would check: no OTHER Deployment in llm-d labelled llm-d.ai/role=decode" "dry-run announces the guard"
assert_log_empty "and calls nothing"
cleanup_sandbox

echo "read-only probes carry a --request-timeout (kubectl's default is: wait forever)"
new_sandbox
invoke llm-d-up.sh --yes
assert_rc 0 "ok"
probes="$(grep -E '^kubectl --context [^ ]+ get (nodes|node|pods|deployment|deployments) ' "${STUB_LOG}" || true)"
missing="$(printf '%s\n' "${probes}" | grep -v -- '--request-timeout 30s' | grep -v '^$' || true)"
if [[ -n "${probes}" && -z "${missing}" ]]; then _ok "every get probe has --request-timeout 30s"; else _bad "every get probe has --request-timeout 30s" "${missing:-<no probes logged>}"; fi
cleanup_sandbox

echo "wait timeout"
new_sandbox
ENVX=(STUB_ROLLOUT_RC=1 LLMD_READY_TIMEOUT=3)
invoke llm-d-up.sh --yes
assert_rc 1 "never-ready deployment => exit 1 after LLMD_READY_TIMEOUT"
assert_out_has "timed out" "timeout reported"
assert_out_has "anti-affinity" "diagnostic hint mentions anti-affinity"
assert_pinned_calls "calls pinned on the failure path too"
cleanup_sandbox

finish
