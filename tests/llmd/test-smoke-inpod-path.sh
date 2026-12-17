#!/usr/bin/env bash
# Regression test: test-smoke-inpod.sh must work when jq is installed ONLY
# outside the system dirs (macOS/Homebrew: /opt/homebrew/bin, /usr/local/bin).
# The in-pod run is `env -i` with a fixed PATH, which used to hide such a jq
# (the prerequisite check passed, the extracted smoke script then failed).
#
# Simulated here: a "system" dir that holds symlinks to every tool in
# /usr/bin and /bin EXCEPT jq (LLMD_INPOD_SYSTEM_PATH points the inner test at
# it), and a separate dir with the only jq plus a booby-trapped `curl` (as in
# /opt/homebrew/bin, which has its own curl). The inner test must still pass,
# the curl STUB must win over both the booby trap and the system curl, and the
# private tool dir it creates must be gone afterwards.
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

jq_real="$(command -v jq 2>/dev/null || true)"
if [[ -z "${jq_real}" ]]; then
  skip "jq not installed on this machine"
  finish
  exit
fi

work="$(mktemp -d "${TMPDIR:-/tmp}/llmd-jqpath.XXXXXX")"
trap 'rm -rf "${work}"; cleanup_all' EXIT
sysbin="${work}/sysbin"
jqdir="${work}/opt-bin"
mkdir -p "${sysbin}" "${jqdir}" "${work}/tmp"
for f in /usr/bin/* /bin/*; do
  [[ "${f##*/}" != "jq" ]] || continue
  [[ -e "${sysbin}/${f##*/}" ]] || ln -s "${f}" "${sysbin}/${f##*/}"
done
ln -s "${jq_real}" "${jqdir}/jq"
cat >"${jqdir}/curl" <<EOF
#!/bin/sh
echo REAL_CURL_MARKER >"${work}/real-curl-called"
exit 99
EOF
chmod +x "${jqdir}/curl"

echo "precondition: jq is reachable only through the non-system dir"
if PATH="${sysbin}" command -v jq >/dev/null 2>&1; then _bad "jq must NOT be in the simulated system dir"; else _ok "jq absent from the simulated system dir"; fi
if PATH="${jqdir}:${sysbin}" command -v jq >/dev/null 2>&1; then _ok "jq found through the non-system dir"; else _bad "jq found through the non-system dir"; fi

echo "test-smoke-inpod.sh with jq outside the system PATH"
OUT="$(env -i HOME="${work}" TMPDIR="${work}/tmp" PATH="${jqdir}:${sysbin}" \
  LLMD_INPOD_SYSTEM_PATH="${sysbin}" \
  /bin/bash "${LLMD_TESTS_DIR}/test-smoke-inpod.sh" 2>&1)" && RC=0 || RC=$?
assert_rc 0 "inner test passes although jq lives outside the in-pod system PATH"
assert_out_lacks "SKIP" "inner test was not skipped"
assert_out_has "ok   PASS marker" "in-pod script reached its PASS marker (it needs jq to get there)"
case "${OUT}" in
*" 0 failed"*) _ok "inner test reports 0 failed" ;;
*) _bad "inner test reports 0 failed" "${OUT}" ;;
esac
if [[ -e "${work}/real-curl-called" ]]; then _bad "curl stub takes precedence over any real curl"; else _ok "curl stub takes precedence over any real curl"; fi
left="$(find "${work}/tmp" -mindepth 1 2>/dev/null)"
if [[ -z "${left}" ]]; then _ok "no temp files / private tool dir left behind"; else _bad "no temp files / private tool dir left behind" "${left}"; fi

finish
