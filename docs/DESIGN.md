# gke-llm-d — design & contracts

Learning environment for [llm-d](https://llm-d.ai): a private GKE Standard
cluster running the llm-d **Optimized Baseline** well-lit path (standalone
router) with `Qwen/Qwen2.5-0.5B-Instruct` on CPU. Mirrors the "Meet the
Cluster" diagram: control plane + 3 worker nodes, llm-d router in front,
one model-server replica per node.

## Architecture

```mermaid
flowchart TB
  user["kubectl run curl (in-cluster client)"]
  subgraph vpc["VPC llm-d-vpc / subnet llm-d-subnet (us-central1)"]
    nat["Cloud Router + Cloud NAT (egress: HF, ghcr.io, docker.io)"]
    subgraph gke["GKE Standard, private nodes, zonal us-central1-a"]
      cp["Managed control plane (Google-run) = 'Control plane' in diagram"]
      subgraph ns["namespace llm-d"]
        epp["llm-d router (EPP + Envoy) svc optimized-baseline-epp :80"]
      end
      n1["Node 01 c3-standard-8 -> vLLM replica (Qwen2.5-0.5B)"]
      n2["Node 02 c3-standard-8 -> vLLM replica (Qwen2.5-0.5B)"]
      n3["Node 03 c3-standard-8 -> vLLM replica (Qwen2.5-0.5B)"]
    end
  end
  user --> epp
  epp --> n1 & n2 & n3
  n1 & n2 & n3 -. model pull .-> nat
```

## Hard constraints (from the owner)

- **No Terraform.** Bash wrapping the `gcloud` CLI.
- **No GCP calls during build/validation.** `--dry-run` must never invoke
  `gcloud`/`kubectl` against a real endpoint. Tests use a stub `gcloud` on PATH.
- Project `k8s-dev-412419`, zone `us-central1-a`, Cloud NAT = yes, model pulled
  directly from public Hugging Face (no HF token / secret).
- Router mode = **standalone** (llm-d built-in Envoy). Gateway = later layer.
- CPU by default; GPU (L4) selectable through `ACCELERATOR=gpu`.

## Script contract (all scripts)

- `#!/usr/bin/env bash`, `set -euo pipefail`, shellcheck-clean, `shfmt -i 2` clean.
- Source `config.env` from the repo root (resolve root from `BASH_SOURCE`).
- Common flags: `-h|--help`, `-n|--dry-run`, `-y|--yes`.
  - Without `--dry-run`, mutating scripts require `--yes` (else print the plan and exit 2).
  - `--dry-run` prints each command as `+ <cmd>` and executes **nothing**
    (no describe/exists probes, no network). Exit 0.
- Every `gcloud` call passes `--project "$PROJECT_ID"` explicitly (never rely on the active config).
- Idempotent: re-running `*-up.sh` skips resources that exist; `*-down.sh` skips ones that don't.
- Shared helpers live in `scripts/lib.sh` (owned by the cluster-layer agent;
  the llm-d-layer agent may source it but must not edit it — request additions
  by writing a `scripts/lib-llmd.sh` instead).

## Ownership (parallel work)

| Area | Owner | Files |
| --- | --- | --- |
| Cluster layer | agent A | `scripts/lib.sh`, `scripts/cluster-up.sh`, `scripts/cluster-down.sh`, `scripts/cluster-status.sh`, `tests/cluster/**`, `tests/stubs/gcloud`, `tests/stubs/curl` |
| llm-d layer | agent B | `scripts/lib-llmd.sh`, `scripts/llm-d-up.sh`, `scripts/llm-d-down.sh`, `scripts/smoke-test.sh`, `manifests/**`, `tests/llmd/**` (incl. `tests/llmd/stubs/*`, `tests/llmd/inpod-stubs/*`), `tests/stubs/helm` |
| Shared | A + B | `tests/stubs/kubectl` (extend backward-compatibly; `bash tests/cluster/run.sh` and `bash tests/llmd/run.sh` must both stay green) |
| Docs, CI, test runner | agent C (after A+B) | `README.md`, `.github/workflows/**`, `tests/run.sh` (top-level runner: both suites, `--require-tools`, the shared `UPSTREAM_CACHE`), `.gitignore`, `.editorconfig` |
| Config / design | orchestrator | `config.env`, `docs/DESIGN.md` |

There is no `.shellcheckrc`: shellcheck is run as `shellcheck -x <files>` (CI and
locally) and exceptions are inline `# shellcheck disable=...` directives with a
reason, so a lint exception is visible next to the code it excuses. Formatting
is `shfmt -i 2` (+ `.editorconfig`).

## Cluster identity, the state file and the kube-context guard

`scripts/cluster-up.sh` records the names it actually used (`PROJECT_ID`,
`REGION`, `ZONE`, `CLUSTER_NAME`, `NETWORK`, ...) in `.cache/cluster-state.env`
(mode 600, gitignored, `KEY=VALUE` lines; path = `CLUSTER_STATE_FILE`). It is
**parsed against a whitelist, never sourced**. Writer and the cluster-layer
precedence (`explicit env > state file > config.env`) live in `scripts/lib.sh`.

The llm-d scripts (`llm-d-up/-down`, `smoke-test`) must not touch a cluster other
than the one `cluster-up.sh` made, so `lib-llmd.sh` does two things:

1. **Expected context** = `gke_<PROJECT_ID>_<ZONE>_<CLUSTER_NAME>`
   (`LLMD_EXPECT_CONTEXT=auto`). `PROJECT_ID` / `ZONE` / `CLUSTER_NAME` come, per
   key, from: an explicitly exported value, else the state file, else the
   `config.env` default; the run prints which source each came from. An
   explicit value that **differs** from the recorded one is refused (exit 2)
   rather than guessed. `LLMD_EXPECT_CONTEXT=<literal context>` (e.g. a kind
   cluster) skips the derivation; `LLMD_EXPECT_CONTEXT=any` switches the guard off.
2. **Pinning**: the context found current is read once and every
   `kubectl`/`helm` call carries it (`--context` / `--kube-context`), so a
   `kubectl config use-context` elsewhere cannot redirect a running script.

Preflight order (real runs only; `--dry-run` prints `# would check`): kubectl
context equals the expected one -> for a `gke_*` context
`gke-gcloud-auth-plugin` is on `PATH` (else the install instructions, taken from
the local gcloud SDK: `gcloud components install gke-gcloud-auth-plugin`) -> API
`/readyz` answers (only then the "authorized networks" hint) -> selector /
release / second-decode-Deployment checks -> capacity (warning only).

## CI design (implemented by agent C; keyless — no cloud creds)

Workflow `ci.yml`, triggers: `pull_request` (always) and `push` to `main`.
Required status-check job names (branch protection): `lint`, `test`.

- `lint`: shellcheck (`-x`) over **every** shell script in `scripts/` and `tests/`
  (`*.sh` plus the extension-less stub executables in `tests/stubs`,
  `tests/llmd/stubs`, `tests/llmd/inpod-stubs`, recognised by their shebang; a
  guard fails the job if a file in a `*stubs/` directory would escape the linter)
  and `config.env`; `shfmt -d -i 2 scripts tests`; `betterleaks dir .`.
- `test`: `bash tests/run.sh` (`CI=true` => `REQUIRE_TOOLS=1`: a skipped test is a
  failure) — stub-based unit tests (dry-run makes zero gcloud/kubectl calls;
  command ordering; idempotency; `--yes` guard; ACCELERATOR=gpu flag set; state
  file + kube-context guard; auth-plugin preflight) + `kubectl kustomize` render
  of the model-server overlay asserting replicas=3, model name, no HF secret,
  anti-affinity, pinned image tag + `helm template` of the pinned router chart.
  Tool guard step: `bash git curl jq kubectl helm gcloud` must be on `PATH`.
- Network in tests (github.com fetch of the pinned llm-d commit, ghcr.io chart
  pull): done **once per run** into `UPSTREAM_CACHE` (a temp dir `tests/run.sh`
  creates and removes; tests fall back to a private one when run alone) and
  wrapped in `retry_net` (`tests/llmd/helpers.sh`: 3 attempts, 2 s / 4 s backoff,
  `RETRY_ATTEMPTS` / `RETRY_DELAY`). A transient error retries; a persistent one
  still fails the job under `REQUIRE_TOOLS=1` (never a silent skip).
- No job authenticates to GCP. Pins: actions by commit SHA
  (`actions/checkout@3d3c42e5… # v7.0.1`); `permissions: contents: read`;
  `ubuntu-24.04` (not `-latest`); shellcheck 0.11.0 / shfmt 3.15.0 /
  betterleaks 1.10.1 downloaded as release binaries and verified with sha256
  (bump version + hash together). Runner-preinstalled tools are NOT pinned by us;
  what the workflow assumes (git 2.56.1, kubectl 1.37.3, helm 3.22.1, Google
  Cloud CLI 594.0.1, jq 1.7) was read from actions/runner-images
  `Ubuntu2404-Readme.md`, image `20261129.29.1`, and the tool guard fails loudly
  if a future image drops one. The tests must not depend on where `gcloud` lives.

## Sizing rationale (CPU path)

Upstream CPU recipe targets Llama-3.2-3B with 64 vCPU/64 GiB per replica. This
repo substitutes Qwen2.5-0.5B-Instruct (~1 GB weights) on `c3-standard-8`
(8 vCPU = 4 physical cores / 32 GB; ~7.9 CPU / ~28 GB allocatable):

- model server: request = limit = **5 CPU / 12 GiB**; `VLLM_CPU_KVCACHE_SPACE=4`;
  `VLLM_CPU_NUM_OF_RESERVED_CPU=1`; `--max_model_len=4096`. vLLM CPU binds one
  OpenMP thread per physical core minus the reserved ones => ~3 threads on this
  shape, under the 5-CPU limit (no CFS throttling).
- router: upstream asks 4 CPU + 8 GiB for EPP *and* 4 CPU + 8 GiB for Envoy
  (8 CPU / 16 GiB per pod), which can never schedule here, so
  `manifests/router/cpu-lab.values.yaml` downsizes both (250m each, Envoy
  `--concurrency 2`).
- one replica per node: required pod anti-affinity (hostname). Rollout strategy
  `maxSurge 0 / maxUnavailable 1` so a template change cannot strand a 4th pod.
- Deployment `spec.selector` is only `llm-d.ai/role: decode` (the immutable
  field stays stable); `llm-d.ai/guide` / `model` labels live on the pod
  template, which is what the router's InferencePool selects. **Limitation, and
  a guard for it**: both the selector and the anti-affinity match on `role`
  alone, so any *other* Deployment in the namespace whose pods carry
  `llm-d.ai/role=decode` would collide with ours (shared anti-affinity,
  overlapping selectors). `llm-d-up.sh` therefore refuses (real runs) when it
  finds one that is not `optimized-baseline-cpu-vllm-decode`; use another
  `NAMESPACE`. (A cheap, testable check, so a guard rather than a comment only.)
- capacity preflight (warning only): per labelled node, free CPU = allocatable -
  requests of all non-decode pods must cover one replica (5 CPU) **plus the
  router's 0.5 CPU while the router is not installed yet** (the preflight runs
  before the router lands, and the router pod may land on any node). Once the
  router Deployment exists its requests are already part of "requested".
  `LLMD_ROUTER_CPU_MILLI` must equal the requests in
  `manifests/router/cpu-lab.values.yaml` (asserted by `test-render.sh`).
- every read-only `kubectl get` probe carries `--request-timeout 30s`
  (kubectl's default is no timeout); long operations carry explicit
  `--timeout` values (`rollout status`, `wait`, `delete`, `helm uninstall`).
- upstream is pinned by COMMIT (`LLM_D_COMMIT`), fetched with
  `git fetch --depth 1 origin <sha>`, not by branch tip.

These numbers are UNVERIFIED on real GKE hardware until the owner runs the
cluster (only exercised on a local kind cluster with reduced resources); the
README must say so.

## Cost (approx; NOT verified — check cloud.google.com/products/calculator)

3 × c3-standard-8 nodes ≈ $1.1–1.3/h, plus disks, Cloud NAT (≈ $0.045/h + data)
and a possible $0.10/h cluster management fee outside the free-tier credit.
Scripts print ≈ $1.2–1.5/h (≈ $29–36/day). Always run `scripts/cluster-down.sh`
after a session.
