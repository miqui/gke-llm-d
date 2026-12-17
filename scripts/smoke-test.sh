#!/usr/bin/env bash
# smoke-test.sh — verify the llm-d deployment end to end from INSIDE the cluster.
#
# One throwaway pod ($CURL_TEST_IMAGE) is started in $NAMESPACE and talks to the
# router Service ${GUIDE_NAME}-epp:80 (Envoy -> EPP picks a replica -> vLLM):
#   1. GET  /v1/models        must list $MODEL
#   2. POST /v1/completions   prints the generated text and the latency
#   3. spread check           fires N requests with DIFFERENT prompts concurrently
#                             and shows which replica served how many, using the
#                             delta of each vLLM pod's `vllm:request_success_total`
#                             counter (scraped straight from pod IP:8000/metrics
#                             by the same in-cluster pod — no exec/port-forward).
#
# Spread-check status: UNVERIFIED against a live cluster (written offline).
# The metric name/labels are from vLLM docs; if a vLLM version renames it the
# check reports "UNKNOWN" instead of guessing.
#
# Exit status: 0 = all requests OK; 1 = a request/health check failed (or, with
# SMOKE_REQUIRE_SPREAD=true, fewer than 2 replicas served traffic).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# shellcheck source=lib-llmd.sh
# shellcheck source-path=SCRIPTDIR
. "${SCRIPT_DIR}/lib-llmd.sh"

# shellcheck disable=SC2329 # called from llmd_parse_args in lib-llmd.sh
usage() {
  cat <<'EOF'
Usage: scripts/smoke-test.sh [-n|--dry-run] [-y|--yes] [-h|--help]

Run an in-cluster smoke test against the llm-d router service.
Creates (and removes) one short-lived pod; changes nothing else, so --yes is
accepted for flag uniformity but not required.

  -n, --dry-run   print every command as "+ cmd"; execute nothing (no network)
  -y, --yes       accepted, no effect
  -h, --help      this text

Environment: SMOKE_SPREAD_REQUESTS (default 20), SMOKE_REQUIRE_SPREAD (false).
EOF
}

llmd_parse_args "$@"
llmd_validate_config
llmd_resolve_context

# ── the script that runs inside the pod (bash + curl + jq + awk available) ───
# Kept in a quoted heredoc so nothing is expanded on THIS machine; inputs arrive
# as env vars set with `kubectl run --env`. Do not use `case` here: its unbalanced
# `pattern)` closes the enclosing $( ... ) early under bash 3.2 (macOS); use if/[ ].
SMOKE_SCRIPT="$(
  cat <<'INPOD'
set -u
BASE="http://${ROUTER}:80"
fail=0
D="${TMPDIR:-/tmp}/spread"; mkdir -p "$D"; rm -f "$D"/*
echo "router: ${BASE}   model: ${MODEL}"

# Seconds from a clock that does not depend on curl: /proc/uptime (10 ms
# resolution), else whole epoch seconds. Used to sanity-check the curl timing:
# the pinned image curl 7.55 (2017), run as an emulated amd64 binary on an
# arm64 node, intermittently reports time_total + 2^32 microseconds (~4294.967 s),
# e.g. "4299.42" for a 4.4 s request.
now() {
  local up=""
  { read -r up _ <"${UPTIME_FILE:-/proc/uptime}"; } 2>/dev/null
  if [ -n "$up" ] && [ "${up#*[!0-9.]}" = "$up" ]; then
    printf '%s' "$up"
  else
    date +%s
  fi
}
# lat_text CURL_TIME WALL_SECONDS -> "0.500s"; if the curl number is not a plain
# decimal or exceeds the wall-clock elapsed time by >2 s, report the wall clock.
lat_text() {
  awk -v t="$1" -v w="$2" 'BEGIN {
    if (t ~ /^[0-9]+(\.[0-9]+)?$/ && t + 0 <= w + 2) printf "%.3fs", t
    else printf "%.2fs (wall clock; curl reported \"%s\")", w, t
  }'
}
# call MAX_SECONDS CURL_ARGS... -> sets code, body, lat. The body goes to a file
# (-o) and the -w line is the ONLY thing on stdout, so nothing is ever parsed out
# of a string that could have the response body glued to it.
call() {
  local maxt=$1 meta="" t0 t1 tt rest
  shift
  : >"$D/body"
  t0=$(now)
  meta=$(curl -sS -m "$maxt" -o "$D/body" -w '%{http_code} %{time_total}\n' "$@") || meta=""
  t1=$(now)
  body=$(cat "$D/body")
  meta=$(printf '%s\n' "$meta" | tail -n1 | tr -d '\r')
  code=${meta%% *}; rest=${meta#* }; tt=${rest%% *}
  if [ "${#code}" != 3 ] || [ "${code#*[!0-9]}" != "$code" ]; then code=000; fi
  lat=$(lat_text "$tt" "$(awk -v a="$t0" -v b="$t1" 'BEGIN {printf "%.2f", b - a}')")
}

echo; echo "== 1. GET /v1/models"
call 30 "${BASE}/v1/models"
echo "http ${code} in ${lat}"
if [ "$code" = 200 ] && printf '%s' "$body" | jq -e --arg m "$MODEL" '.data[] | select(.id == $m)' >/dev/null; then
  echo "OK: model list contains ${MODEL}"
else
  echo "FAIL: ${MODEL} not listed (body: ${body})"; fail=1
fi

echo; echo "== 2. POST /v1/completions"
req=$(jq -nc --arg m "$MODEL" '{model:$m, prompt:"The capital of France is", max_tokens:32, temperature:0}')
call 600 -H 'Content-Type: application/json' -d "$req" "${BASE}/v1/completions"
echo "http ${code} latency ${lat}"
text=$(printf '%s' "$body" | jq -r '.choices[0].text // empty')
if [ "$code" = 200 ] && [ -n "$text" ]; then
  echo "response text: ${text}"
else
  echo "FAIL: no completion (body: ${body})"; fail=1
fi

echo; echo "== 3. spread check (${N} concurrent requests, varied prompts)"
# Sum the request-success counter of one replica; NA if the metric is absent.
count() {
  curl -sS -m 15 "http://$1:8000/metrics" 2>/dev/null | awk \
    -v a='vllm:request_success_total' -v b='vllm:e2e_request_latency_seconds_count' \
    '$0 ~ "^" a "[{ ]" {s += $NF; f = 1}  $0 ~ "^" b "[{ ]" {t += $NF; g = 1}
     END {if (f) printf "%d", s; else if (g) printf "%d", t; else printf "NA"}'
}
names=""; ips=""
for kv in $PODS; do names="$names ${kv%%=*}"; ips="$ips ${kv#*=}"; done
before=""; for ip in $ips; do before="$before $(count "$ip")"; done

topics=(volcanoes jazz tax-law sourdough black-holes chess tide-pools Kubernetes origami monsoons
        typography glaciers bicycles cryptography honeybees Roman-roads espresso lighthouses fungi tango)
rm -f "$D"/*
i=0
while [ "$i" -lt "$N" ]; do
  topic=${topics[$((i % ${#topics[@]}))]}
  r=$(jq -nc --arg m "$MODEL" --arg p "Request $i: write one short sentence about ${topic}." \
        '{model:$m, prompt:$p, max_tokens:16, temperature:0}')
  curl -sS -m 600 -o "$D/$i.out" -w '%{http_code} %{time_total}\n' \
    -H 'Content-Type: application/json' -d "$r" "${BASE}/v1/completions" >"$D/$i.meta" 2>&1 &
  i=$((i + 1))
done
wait
ok=$(cat "$D"/*.meta | grep -c '^200 ' || true)
echo "requests OK: ${ok}/${N}"
[ "$ok" = "$N" ] || { echo "FAIL: not all spread requests succeeded"; fail=1; }

sleep "${SETTLE:-3}" # let the engines publish their final counter values
after=""; for ip in $ips; do after="$after $(count "$ip")"; done

set -- $before; b=("$@"); set -- $after; a=("$@"); set -- $names; n=("$@")
served=0; unknown=0
printf '%-48s %8s %8s %8s\n' replica before after served
j=0
while [ "$j" -lt "${#n[@]}" ]; do
  if [ "${b[$j]}" = NA ] || [ "${a[$j]}" = NA ]; then
    unknown=1; d="?"
  else
    d=$((a[j] - b[j])); [ "$d" -gt 0 ] && served=$((served + 1))
  fi
  printf '%-48s %8s %8s %8s\n' "${n[$j]}" "${b[$j]}" "${a[$j]}" "$d"
  j=$((j + 1))
done
if [ "$unknown" = 1 ]; then
  echo "SPREAD: UNKNOWN (replica metrics not readable; request path itself was checked above)"
  [ "$REQUIRE_SPREAD" = true ] && fail=1
elif [ "$served" -ge 2 ]; then
  echo "SPREAD: OK (${served} of ${#n[@]} replicas served traffic)"
else
  echo "SPREAD: WARN only ${served} replica(s) served the ${N} requests (prefix-affinity or timing; not necessarily a bug)"
  [ "$REQUIRE_SPREAD" = true ] && fail=1
fi

echo
if [ "$fail" = 0 ]; then echo "SMOKE_RESULT=PASS"; else echo "SMOKE_RESULT=FAIL"; fi
exit "$fail"
INPOD
)"

# ── driver (runs on this machine) ────────────────────────────────────────────
echo "smoke test: namespace=${NAMESPACE} service=${GUIDE_NAME}-epp:80 model=${MODEL}"
llmd_banner

step "Preflight"
if is_dry_run; then
  note "would check: kubectl on PATH, kubectl context == $(llmd_expected_context) (LLMD_EXPECT_CONTEXT=${LLMD_EXPECT_CONTEXT}), API reachable"
  note "would check: if the context starts with gke_, ${LLMD_AUTH_PLUGIN} is on PATH (else: install instructions) BEFORE the API-reachable check"
else
  llmd_preflight kubectl
fi

step "Find the model-server pods (name=podIP)"
pods_arg='<pod-name=pod-ip ...>'
get_pods=(kubectl --context "${LLMD_CTX}" get pods --namespace "${NAMESPACE}" --selector "$(llmd_pod_selector)"
  --field-selector status.phase=Running --request-timeout "${LLMD_REQ_TIMEOUT}"
  -o 'jsonpath={range .items[*]}{.metadata.name}={.status.podIP}{" "}{end}')
if is_dry_run; then
  printf '+ %s\n' "$(format_cmd "${get_pods[@]}")"
else
  printf '+ %s\n' "$(format_cmd "${get_pods[@]}")" >&2
  pods_arg="$("${get_pods[@]}")"
  [[ -n "${pods_arg// /}" ]] ||
    die "no Running model-server pods in ${NAMESPACE} (selector $(llmd_pod_selector)); is llm-d-up.sh finished?"
  log "replicas: ${pods_arg}"
fi

step "Run the in-cluster test pod"
pod_name="smoke-curl"
is_dry_run || pod_name="smoke-curl-$(date +%s)"
run_cmd=(kubectl --context "${LLMD_CTX}" run "${pod_name}" --namespace "${NAMESPACE}" --rm -i --quiet --restart=Never
  --pod-running-timeout=5m --image="${CURL_TEST_IMAGE}"
  --env="ROUTER=${GUIDE_NAME}-epp" --env="MODEL=${MODEL}" --env="PODS=${pods_arg}"
  --env="N=${SMOKE_SPREAD_REQUESTS}" --env="REQUIRE_SPREAD=${SMOKE_REQUIRE_SPREAD}"
  -- bash -c "${SMOKE_SCRIPT}")

# For display, replace the (long) in-pod script — the last argument — by a pointer.
show_cmd=("${run_cmd[@]}")
show_cmd[${#show_cmd[@]} - 1]='<in-pod script: SMOKE_SCRIPT in scripts/smoke-test.sh>'

if is_dry_run; then
  printf '+ %s\n' "$(format_cmd "${show_cmd[@]}")"
  exit 0
fi

printf '+ %s\n' "$(format_cmd "${show_cmd[@]}")" >&2
out_file="$(mktemp "${TMPDIR:-/tmp}/llmd-smoke.XXXXXX")"
# --rm removes the pod on normal exit; the trap covers Ctrl-C / failures.
# shellcheck disable=SC2329 # invoked via the EXIT trap
cleanup() {
  rm -f "${out_file}"
  kubectl --context "${LLMD_CTX}" delete pod "${pod_name}" --namespace "${NAMESPACE}" --ignore-not-found --wait=false >/dev/null 2>&1 || true
}
trap cleanup EXIT

rc=0
"${run_cmd[@]}" 2>&1 | tee "${out_file}" || rc=$?

# Don't trust kubectl's exit code alone (it differs across versions with
# `run --rm -i`): require the explicit PASS marker printed by the in-pod script.
if grep -q '^SMOKE_RESULT=PASS' "${out_file}"; then
  log "smoke test PASSED"
  exit 0
fi
log "smoke test FAILED (kubectl rc=${rc}; no SMOKE_RESULT=PASS line)"
exit 1
