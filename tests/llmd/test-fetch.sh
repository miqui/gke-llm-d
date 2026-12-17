#!/usr/bin/env bash
# Pin by COMMIT, not branch tip: the real library function fetches exactly
# LLM_D_COMMIT from github.com (depth 1) and HEAD must equal it. The fetch is
# retried (retry_net) and shared with the other tests through UPSTREAM_CACHE
# (see ensure_upstream in helpers.sh). Needs git + network (github.com only; no
# GCP). SKIPs when offline (a FAILURE under REQUIRE_TOOLS=1).
set -uo pipefail
# shellcheck source-path=SCRIPTDIR source=helpers.sh
. "$(dirname "${BASH_SOURCE[0]}")/helpers.sh"

if ! command -v git >/dev/null 2>&1; then
  skip "git not installed"
  finish
  exit
fi

echo "llmd_fetch_commit (real git, real github.com; retried; shared cache)"
# --no-local: this test is about the fetch itself, so a pre-existing
# .cache/llm-d of the checkout must not stand in for it.
if ! ensure_upstream --no-local; then
  skip "cannot fetch ${PINNED_COMMIT:0:12} from github.com after ${RETRY_ATTEMPTS:-3} attempts (offline?)"
  finish
  exit
fi
head="$(git -C "${UPSTREAM}" rev-parse HEAD)"
if [[ "${head}" == "${PINNED_COMMIT}" ]]; then _ok "HEAD == the pinned commit"; else _bad "HEAD == the pinned commit (got ${head})"; fi
if [[ "$(git -C "${UPSTREAM}" rev-parse --is-shallow-repository)" == "true" ]]; then _ok "shallow checkout (depth 1)"; else _bad "shallow checkout (depth 1)"; fi
if [[ "$(git -C "${UPSTREAM}" rev-list --count HEAD)" == "1" ]]; then _ok "exactly one commit of history"; else _bad "exactly one commit of history"; fi
if [[ -d "${UPSTREAM}/guides/optimized-baseline" ]]; then _ok "guides/optimized-baseline present"; else _bad "guides/optimized-baseline present"; fi

finish
