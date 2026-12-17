#!/usr/bin/env bash
# `helm template` of the PINNED router chart with the same values files
# llm-d-up.sh passes. Needs network (ghcr.io OCI pull + upstream fetch, both
# retried and done once per run) and helm;
# SKIPs when unavailable (a FAILURE under REQUIRE_TOOLS=1). Asserts the contract
# between router and model servers.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

if ! command -v helm >/dev/null 2>&1; then
  skip "helm not installed"
  finish
  exit
fi
# shellcheck disable=SC1091
. "${REPO_ROOT}/config.env"

# One shared upstream checkout (fetched once per run, with retries) and one chart
# pull from ghcr.io (retried): everything below is then local. If either cannot
# be had, SKIP (a FAILURE under REQUIRE_TOOLS=1).
if ! ensure_upstream; then
  skip "cannot fetch the pinned upstream commit (offline?)"
  finish
  exit
fi
if ! ensure_router_chart; then
  skip "cannot pull the router chart from ghcr.io after ${RETRY_ATTEMPTS:-3} attempts (offline?)"
  finish
  exit
fi

base="${UPSTREAM}/guides/recipes/router/base.values.yaml"
guide="${UPSTREAM}/guides/optimized-baseline/router/optimized-baseline.values.yaml"
lab="${REPO_ROOT}/manifests/router/cpu-lab.values.yaml"

# tmpl [extra helm args] -> OUT (renders the locally pulled chart, same version
# and values files as llm-d-up.sh)
tmpl() {
  OUT="$(helm template "${GUIDE_NAME}" "${ROUTER_CHART_DIR}" \
    --namespace "${NAMESPACE}" -f "${base}" -f "${guide}" -f "${lab}" "$@" 2>&1)" && RC=0 || RC=$?
}

echo "helm template (${ROUTER_STANDALONE_CHART} ${ROUTER_CHART_VERSION})"
tmpl --set-string "router.modelServers.matchLabels.llm-d\\.ai/guide=${GUIDE_NAME}"
assert_rc 0 "helm template succeeds"
assert_out_has "name: ${GUIDE_NAME}-epp" "router Service/Deployment named <GUIDE_NAME>-epp (smoke-test target)"
if printf '%s\n' "${OUT}" | awk '/kind: Service/ {s = 1} s && /name: http$/ {h = 1} h && /port: 80$/ {p = 1} h && p && /targetPort: 8081/ {print "yes"; exit}' | grep -q yes; then
  _ok "Service exposes port 80 -> Envoy 8081"
else
  _bad "Service exposes port 80 -> Envoy 8081" "${OUT}"
fi
assert_out_has "kind: InferencePool" "InferencePool rendered"
if printf '%s\n' "${OUT}" | awk '/kind: InferencePool/ {s = 1} s' | grep -q 'llm-d.ai/guide: "optimized-baseline"'; then
  _ok "InferencePool selects pods by llm-d.ai/guide=optimized-baseline"
else
  _bad "InferencePool selects pods by llm-d.ai/guide=optimized-baseline" "${OUT}"
fi
# The model-server Deployment selector no longer carries guide/model (immutable
# field), so discovery works ONLY because the router matches POD labels: its
# InferencePool must select on nothing but llm-d.ai/guide, which the overlay puts
# on the pod template (asserted in test-render.sh).
pool_keys="$(printf '%s\n' "${OUT}" | awk '/kind: InferencePool/ {s = 1} s && /^    matchLabels:/ {m = 1; next} m && /^      / {print $1; next} m {exit}')"
if [[ "${pool_keys}" == "llm-d.ai/guide:" ]]; then _ok "InferencePool selector keys == {llm-d.ai/guide} only"; else _bad "InferencePool selector keys == {llm-d.ai/guide} only" "${pool_keys}"; fi
if printf '%s\n' "${OUT}" | grep -A8 'name: optimized-baseline-epp-model-servers' | grep -q 'clusterIP: None'; then
  _ok "headless fallback Service present"
else
  _bad "headless fallback Service present"
fi
# Lab sizing applied: no 4-CPU requests (they would not fit a c3-standard-8 node).
assert_out_lacks 'cpu: "4"' "upstream 4-CPU router requests overridden"
assert_out_has "cpu: 250m" "lab sizing (250m per container) applied"
assert_out_has '- "2"' "envoy --concurrency lowered to 2"

echo "helm template with GUIDE_NAME=blue keeps the selector in sync"
OUT="$(helm template blue "${ROUTER_CHART_DIR}" --namespace "${NAMESPACE}" \
  -f "${base}" -f "${guide}" -f "${lab}" --set-string 'router.modelServers.matchLabels.llm-d\.ai/guide=blue' 2>&1)" && RC=0 || RC=$?
assert_rc 0 "helm template succeeds"
assert_out_has 'llm-d.ai/guide: "blue"' "InferencePool selector follows --set-string"
assert_out_lacks 'llm-d.ai/guide: "optimized-baseline"' "default selector fully replaced"
assert_out_has "name: blue-epp" "release name drives resource names"

finish
