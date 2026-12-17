# gke-llm-d — a small llm-d lab on GKE

A learning environment for [llm-d](https://llm-d.ai), the Kubernetes-native
LLM inference stack. A handful of bash scripts (no Terraform) wrap `gcloud`,
`kubectl` and `helm` to build a private GKE Standard cluster with three
`c3-standard-8` nodes, install the llm-d **Optimized Baseline** router in
front of three vLLM replicas serving `Qwen/Qwen2.5-0.5B-Instruct` on CPU
(one replica per node), and tear it all down again. The point is to have a
cheap-ish, repeatable cluster where you can *watch* an LLM-aware router
(prefix-cache affinity + load awareness) make decisions, not to serve real
traffic.

> **Status: written and tested offline.** Every script has been exercised
> with `--dry-run` and against stub `gcloud`/`kubectl`/`helm` binaries
> (that is what CI runs); the llm-d layer was additionally tried on a local
> kind cluster by the author (see the sizing notes below). **None of it has
> been run against real GCP yet.**
> The first real run is the owner's; see
> [Sizing & known unverified items](#sizing--known-unverified-items).

## Cost & teardown (read this first)

A running lab bills **roughly $1.2–1.5 per hour (about $29–36 per day)**:
3 × `c3-standard-8` + boot disks + Cloud NAT, plus a possible $0.10/h cluster
management fee if the free-tier credit is already used. These figures are
the author's **estimate and are not verified** — check the
[Google Cloud pricing calculator](https://cloud.google.com/products/calculator).

- Nothing stops by itself. **Always finish a session with
  `./scripts/cluster-down.sh --yes`.**
- Afterwards, confirm nothing is left billing:
  `gcloud container clusters list --project k8s-dev-412419` (should be empty).
- `./scripts/llm-d-down.sh --yes` only removes llm-d; the nodes keep billing
  until `cluster-down.sh` runs.

## Architecture

The same picture as "Meet the Cluster": a control plane, three worker
nodes, the llm-d router in front, one model-server replica per node.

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

Mapping to the picture:

- **Control plane** — run and billed-for by GKE; you never see its VMs. It is
  reachable on a public endpoint restricted to *your* IP (master authorized
  networks).
- **Node 01–03** — one node pool `llm-d-pool`, 3 × `c3-standard-8`, private
  (no public IPs), zonal in `us-central1-a`.
- **llm-d router** — the `optimized-baseline-epp` pod: Envoy proxy + the
  Endpoint Picker (EPP), reachable in-cluster as Service
  `optimized-baseline-epp:80`.
- **Model servers** — Deployment `optimized-baseline-cpu-vllm-decode`,
  3 replicas, forced onto different nodes by required anti-affinity, each
  running vLLM with `Qwen/Qwen2.5-0.5B-Instruct`.
- **Cloud NAT** — the only way out for the private nodes: image pulls
  (Docker Hub, ghcr.io) and the model download (Hugging Face, no token).

## Prerequisites

- `gcloud` (Google Cloud CLI), logged in (`gcloud auth login`), plus the
  **`gke-gcloud-auth-plugin`** component. `kubectl` cannot authenticate to
  GKE without it. `cluster-up.sh` and `cluster-status.sh` (real runs) print
  an `ACTION REQUIRED` block with the install command if it is missing
  (`gcloud components install gke-gcloud-auth-plugin`; if your gcloud came
  from a package manager that may be disabled — install the plugin through
  that package manager, see Google's
  [install instructions](https://cloud.google.com/kubernetes-engine/docs/how-to/cluster-access-for-kubectl#install_plugin)).
  Check with `gke-gcloud-auth-plugin --version`.
- `kubectl`, `helm` (3.x) and `git` (the llm-d layer clones the upstream
  repo at a pinned commit into `.cache/llm-d`). For a `gke_*` kube-context
  the llm-d scripts also require `gke-gcloud-auth-plugin` on `PATH` and stop
  with an install hint if it is missing. `jq` is needed only to run the test
  suite (`tests/`).
- `curl` (to detect your egress IP via `https://api.ipify.org`; skip with
  `MASTER_AUTHORIZED_NETWORKS=<your-cidr>`).
- bash 3.2 or newer (the macOS system bash is fine).
- A GCP project with **billing enabled** (default in `config.env`:
  `k8s-dev-412419` — change `PROJECT_ID` if that is not yours). The scripts
  enable `container.googleapis.com` and `compute.googleapis.com` themselves.
- **Quota** in `us-central1`: 24 C3 vCPUs (3 × 8) for the node pool, **plus 2
  vCPUs for the temporary `e2-medium` default pool** that `clusters create`
  always adds (it is deleted again at step 6), and the same 24 + 2 against
  the project-wide `CPUS_ALL_REGIONS` limit. `cluster-up.sh` does a
  non-fatal, warn-only preflight of these three (regional `C3_CPUS`,
  `E2_CPUS`-or-`CPUS`, global `CPUS_ALL_REGIONS`). The parsing of the quota
  output is **unverified against the live API** (only a stub); the shortfall
  warning is a hint, not a gate — and on a re-run the nodes that already
  exist count as "used".

## Quick start

> **Not yet executed against real GCP by the author.** The commands below
> are the intended flow; the first real run is the owner's. Expect to fix
> something small (quota, a flag, a timeout) the first time.

```bash
./scripts/cluster-up.sh --yes     # VPC, NAT, private GKE cluster, 3 x c3 nodes, kubectl creds
./scripts/llm-d-up.sh --yes       # router + 3 vLLM replicas (first start is slow: image + model pull)
./scripts/smoke-test.sh           # in-cluster curl: /v1/models, a completion, a spread check
./scripts/llm-d-down.sh --yes     # remove llm-d (optional)
./scripts/cluster-down.sh --yes   # delete the cluster, NAT, router, subnet, VPC  <-- do not skip
```

Every mutating script refuses to act without `--yes` (it prints its plan
and exits 2) and understands `-n/--dry-run`, which prints each command as
`+ <cmd>` and executes **nothing** (no gcloud, kubectl, helm, git or network
calls). Start with `--dry-run` to see what a script would do.

## Run manually

Everything in this section was **actually executed by the author on a
laptop with no GCP access** (all `--dry-run`, tests against stubs, linters).
Output is pasted verbatim from that run; lines longer than 200 characters
are cut and marked `[…]`, and paths like
`/Users/miqui/development/gke-llm-d` are the author's checkout (yours will
differ). Every `--dry-run` block was produced with
`env -i HOME=$HOME PATH=$PATH ./scripts/<script> --dry-run`, so no stray
exported variable (`HTTPS_PROXY`, `PROJECT_ID`, `NAMESPACE`, …) could leak in;
that wrapper is how the author ran them, the scripts themselves do not
require it. The `cluster-up.sh --dry-run` output below does not read the state
file; `cluster-down.sh` / `cluster-status.sh` and the three llm-d scripts
(`llm-d-up.sh`, `llm-d-down.sh`, `smoke-test.sh`) first read the state file
`.cache/cluster-state.env` if one exists (see [State file](#state-file)), so on
a machine where you already ran `cluster-up.sh` with overridden names their
dry-run shows those recorded names. The blocks below were produced with no
state file present.

### Dry-run: build the cluster

```console
$ ./scripts/cluster-up.sh --dry-run
# EFFECTIVE TARGET
#   project:      k8s-dev-412419
#   zone/region:  us-central1-a / us-central1
#   cluster:      llm-d-lab
#   network:      llm-d-vpc (subnet llm-d-subnet, router llm-d-router, nat llm-d-nat)
#   nodes:        3 x c3-standard-8 in pool llm-d-pool (accelerator=cpu, spot=false, disk=100GB pd-balanced)
#   authorized:   <auto-detected egress IP>/32 at run time

# 1/7 enable APIs
+ gcloud services enable container.googleapis.com compute.googleapis.com --project k8s-dev-412419

# quota preflight (non-fatal): C3_CPUS in us-central1, CPUS_ALL_REGIONS
# would check C3_CPUS quota in us-central1 (need >= 24 vCPUs = 3 x 8; real runs only, warns but never aborts)
# would check the temporary e2-medium default pool: E2_CPUS (else CPUS) in us-central1, need >= 2 vCPUs
# would check CPUS_ALL_REGIONS (project-wide), need >= 26 vCPUs = 24 + 2 for the default pool

# 2/7 VPC llm-d-vpc
+ gcloud compute networks create llm-d-vpc --project k8s-dev-412419 --subnet-mode custom

# 3/7 subnet llm-d-subnet
+ gcloud compute networks subnets create llm-d-subnet --project k8s-dev-412419 --network llm-d-vpc --region us-central1 --range 10.10.0.0/20 --secondary-range llm-d-pods=10.20.0.0/16,llm-d-services=10 […]

# 4/7 Cloud Router llm-d-router + Cloud NAT llm-d-nat
+ gcloud compute routers create llm-d-router --project k8s-dev-412419 --network llm-d-vpc --region us-central1
+ gcloud compute routers nats create llm-d-nat --project k8s-dev-412419 --router llm-d-router --region us-central1 --auto-allocate-nat-external-ips --nat-all-subnet-ip-ranges

# 5/7 GKE cluster llm-d-lab
+ gcloud container clusters create llm-d-lab --project k8s-dev-412419 --zone us-central1-a --network llm-d-vpc --subnetwork llm-d-subnet --enable-ip-alias --cluster-secondary-range-name llm-d-pods --s […]

# would write the effective names to /Users/miqui/development/gke-llm-d/.cache/cluster-state.env (mode 600) once the cluster exists

# 6/7 node pool llm-d-pool (cpu)
+ gcloud container node-pools create llm-d-pool --project k8s-dev-412419 --cluster llm-d-lab --zone us-central1-a --num-nodes 3 --disk-size 100 --disk-type pd-balanced --workload-metadata GKE_METADATA […]
+ gcloud container node-pools delete default-pool --project k8s-dev-412419 --cluster llm-d-lab --zone us-central1-a --quiet

# 7/7 kubectl credentials
+ gcloud container clusters get-credentials llm-d-lab --project k8s-dev-412419 --zone us-central1-a

# dry-run: nothing was executed. Re-run with --yes to create.
# COST WARNING: approx $1.2-1.5/hour (~$29-36 per day) for 3 x c3-standard-8 + disks + NAT (+ possible $0.10/h cluster fee); approx, check cloud.google.com/products/calculator
# Run ./scripts/cluster-down.sh --yes when done.
```

### Dry-run: the GPU variant (cluster layer only)

`ACCELERATOR=gpu` changes the machine type, adds the GPU accelerator flag to
the node pool and prints an override warning. Only the interesting lines:

```console
$ ACCELERATOR=gpu ./scripts/cluster-up.sh --dry-run 2>&1 | grep -E 'nodes: |OVERRIDE|node-pools create|COST WARNING'
#   nodes:        3 x g2-standard-4 in pool llm-d-pool (accelerator=gpu, spot=false, disk=100GB pd-balanced)
[cluster-up.sh] WARN: OVERRIDE ACCELERATOR='gpu' differs from the config.env default 'cpu' (source: environment)
+ gcloud container node-pools create llm-d-pool --project k8s-dev-412419 --cluster llm-d-lab --zone us-central1-a --num-nodes 3 --disk-size 100 --disk-type pd-balanced --workload-metadata GKE_METADATA […]
# COST WARNING: cost depends on 3 x g2-standard-4 (accelerator=gpu, spot=false); no estimate for this shape, check cloud.google.com/products/calculator
```

(The `node-pools create` line is cut by this README's elision; the full line
also contains `--machine-type g2-standard-4 --accelerator
type=nvidia-l4,count=1,gpu-driver-version=default`, as printed by the
full dry-run.)

### Dry-run: status and teardown of the cluster layer

```console
$ ./scripts/cluster-status.sh --dry-run
# EFFECTIVE TARGET
#   project:      k8s-dev-412419
#   zone/region:  us-central1-a / us-central1
#   cluster:      llm-d-lab (node pool llm-d-pool)
#   network:      llm-d-vpc (subnet llm-d-subnet, router llm-d-router, nat llm-d-nat)

# control plane
+ gcloud container clusters describe llm-d-lab --project k8s-dev-412419 --zone us-central1-a --format 'yaml(name,status,currentMasterVersion,releaseChannel.channel,privateClusterConfig,masterAuthorize […]

# node pool
+ gcloud container node-pools describe llm-d-pool --project k8s-dev-412419 --cluster llm-d-lab --zone us-central1-a --format 'yaml(name,status,version,initialNodeCount,config.machineType,config.spot,c […]

# nodes
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab get nodes -o wide
```

```console
$ ./scripts/cluster-down.sh --dry-run
# EFFECTIVE TARGET
#   project:      k8s-dev-412419
#   zone/region:  us-central1-a / us-central1
#   cluster:      llm-d-lab (node pool llm-d-pool)
#   network:      llm-d-vpc (subnet llm-d-subnet, router llm-d-router, nat llm-d-nat)

# 1/5 GKE cluster llm-d-lab
+ gcloud container clusters delete llm-d-lab --project k8s-dev-412419 --zone us-central1-a --quiet

# 2/5 Cloud NAT llm-d-nat
+ gcloud compute routers nats delete llm-d-nat --project k8s-dev-412419 --router llm-d-router --region us-central1 --quiet

# 3/5 Cloud Router llm-d-router
+ gcloud compute routers delete llm-d-router --project k8s-dev-412419 --region us-central1 --quiet

# 4/5 subnet llm-d-subnet
+ gcloud compute networks subnets delete llm-d-subnet --project k8s-dev-412419 --region us-central1 --quiet

# 5/5 VPC llm-d-vpc
+ gcloud compute networks delete llm-d-vpc --project k8s-dev-412419 --quiet

# dry-run: nothing was executed. Re-run with --yes to delete.
```

### Dry-run: deploy and remove llm-d

```console
$ ./scripts/llm-d-up.sh --dry-run
llm-d layer plan: namespace=llm-d release=optimized-baseline model=Qwen/Qwen2.5-0.5B-Instruct replicas=3
  upstream: https://github.com/llm-d/llm-d.git @ e7732dc910d4 (release-1.0)  router chart: oci://ghcr.io/llm-d/charts/llm-d-router-standalone:v1.0.0
effective target:
  kube-context : gke_k8s-dev-412419_us-central1-a_llm-d-lab
  gcp          : project k8s-dev-412419, zone us-central1-a, cluster llm-d-lab
  namespace    : llm-d
  release      : optimized-baseline
  model        : Qwen/Qwen2.5-0.5B-Instruct
  replicas     : 3

# 1/7 Preflight
# would check: kubectl/helm/git on PATH, kubectl context == gke_k8s-dev-412419_us-central1-a_llm-d-lab (LLMD_EXPECT_CONTEXT=auto), API reachable
# would check: if the context starts with gke_, gke-gcloud-auth-plugin is on PATH (else: install instructions) BEFORE the API-reachable check
# would check: no existing optimized-baseline-cpu-vllm-decode with a different (immutable) selector -> else 'run llm-d-down.sh first'
# would check: no OTHER Deployment in llm-d labelled llm-d.ai/role=decode (selector + anti-affinity would collide)
# would check (warn only): >= 3 Ready nodes labelled llm-d.ai/pool=model-server, each with 5 CPU unrequested (+0.5 for the router pod until it is installed)

# 2/7 Pinned upstream llm-d checkout
# skip if .cache/llm-d already exists at e7732dc910d4
+ git init --quiet /Users/miqui/development/gke-llm-d/.cache/llm-d
+ git -C /Users/miqui/development/gke-llm-d/.cache/llm-d remote add origin https://github.com/llm-d/llm-d.git
+ git -C /Users/miqui/development/gke-llm-d/.cache/llm-d fetch --quiet --depth 1 origin e7732dc910d4becb731f73c6a4ed6e4c582221db
# fallback if the server refuses a bare SHA: fetch release-1.0 with --depth 50/500, then checkout e7732dc910d4
+ git -C /Users/miqui/development/gke-llm-d/.cache/llm-d -c advice.detachedHead=false checkout --quiet FETCH_HEAD
+ git -C /Users/miqui/development/gke-llm-d/.cache/llm-d rev-parse HEAD
# must equal LLM_D_COMMIT=e7732dc910d4becb731f73c6a4ed6e4c582221db (else abort)

# 3/7 Gateway API Inference Extension CRDs (v1.6.2)
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab apply -f https://github.com/kubernetes-sigs/gateway-api-inference-extension/releases/download/v1.6.2/v1-manifests.yaml
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab wait --for condition=Established crd/inferencepools.inference.networking.k8s.io --timeout=120s

# 4/7 Namespace llm-d
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab create namespace llm-d --dry-run=client -o yaml | kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab apply -f -

# 5/7 llm-d router (helm release optimized-baseline)
+ helm --kube-context gke_k8s-dev-412419_us-central1-a_llm-d-lab upgrade --install optimized-baseline oci://ghcr.io/llm-d/charts/llm-d-router-standalone --version v1.0.0 --namespace llm-d -f /Users/mi […]

# 6/7 Model servers (3 x vLLM CPU, one per node)
# generate .cache/render.XXXXXX/kustomization.yaml (config.env values layered over manifests/modelserver-qwen-cpu)
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab kustomize /Users/miqui/development/gke-llm-d/.cache/render.XXXXXX | kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab apply --namespa […]

# 7/7 Wait for readiness (timeout 1800s)
First start is slow: each node pulls the vLLM CPU image (several GB) and then
downloads Qwen/Qwen2.5-0.5B-Instruct from huggingface.co through Cloud NAT. Watch it in another
terminal:   kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab get pods -n llm-d -o wide -w
            kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab logs -n llm-d -l llm-d.ai/guide=optimized-baseline,llm-d.ai/role=decode -f --tail=20
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab rollout status deployment/optimized-baseline-epp --namespace llm-d --timeout 1800s
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab rollout status deployment/optimized-baseline-cpu-vllm-decode --namespace llm-d --timeout 1800s

# Done
```

```console
$ ./scripts/llm-d-down.sh --dry-run
llm-d teardown plan: namespace=llm-d release=optimized-baseline (CRDs are kept)
effective target:
  kube-context : gke_k8s-dev-412419_us-central1-a_llm-d-lab
  gcp          : project k8s-dev-412419, zone us-central1-a, cluster llm-d-lab
  namespace    : llm-d
  release      : optimized-baseline
  model        : Qwen/Qwen2.5-0.5B-Instruct
  replicas     : 3

# 1/4 Preflight
# would check: kubectl/helm on PATH, kubectl context == gke_k8s-dev-412419_us-central1-a_llm-d-lab (LLMD_EXPECT_CONTEXT=auto), API reachable
# would check: if the context starts with gke_, gke-gcloud-auth-plugin is on PATH (else: install instructions) BEFORE the API-reachable check

# 2/4 Uninstall router release optimized-baseline
+ helm --kube-context gke_k8s-dev-412419_us-central1-a_llm-d-lab uninstall optimized-baseline --namespace llm-d --wait --timeout 600s

# 3/4 Delete model servers
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab delete deployment,serviceaccount --namespace llm-d --selector llm-d.ai/guide=optimized-baseline --ignore-not-found --wait=true --timeout= […]

# 4/4 Delete namespace llm-d
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab delete namespace llm-d --ignore-not-found --wait=true --timeout=600s

# Done
```

```console
$ ./scripts/smoke-test.sh --dry-run
smoke test: namespace=llm-d service=optimized-baseline-epp:80 model=Qwen/Qwen2.5-0.5B-Instruct
effective target:
  kube-context : gke_k8s-dev-412419_us-central1-a_llm-d-lab
  gcp          : project k8s-dev-412419, zone us-central1-a, cluster llm-d-lab
  namespace    : llm-d
  release      : optimized-baseline
  model        : Qwen/Qwen2.5-0.5B-Instruct
  replicas     : 3

# Preflight
# would check: kubectl on PATH, kubectl context == gke_k8s-dev-412419_us-central1-a_llm-d-lab (LLMD_EXPECT_CONTEXT=auto), API reachable
# would check: if the context starts with gke_, gke-gcloud-auth-plugin is on PATH (else: install instructions) BEFORE the API-reachable check

# Find the model-server pods (name=podIP)
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab get pods --namespace llm-d --selector llm-d.ai/guide=optimized-baseline,llm-d.ai/role=decode --field-selector status.phase=Running --requ […]

# Run the in-cluster test pod
+ kubectl --context gke_k8s-dev-412419_us-central1-a_llm-d-lab run smoke-curl --namespace llm-d --rm -i --quiet --restart=Never --pod-running-timeout=5m --image=cfmanteiga/alpine-bash-curl-jq@sha256:e […]
```

### The `--yes` guard and the GPU limitation of the llm-d layer

Without `--yes` (and without `--dry-run`) a mutating script prints its plan
and exits 2. The first lines of what `./scripts/llm-d-up.sh` prints (banner and plan):

```console
$ ./scripts/llm-d-up.sh > "$TMPDIR/plan.txt" 2>&1; echo "exit: $?"; head -n 9 "$TMPDIR/plan.txt"
exit: 2
llm-d layer plan: namespace=llm-d release=optimized-baseline model=Qwen/Qwen2.5-0.5B-Instruct replicas=3
  upstream: https://github.com/llm-d/llm-d.git @ e7732dc910d4 (release-1.0)  router chart: oci://ghcr.io/llm-d/charts/llm-d-router-standalone:v1.0.0
effective target:
  kube-context : gke_k8s-dev-412419_us-central1-a_llm-d-lab
  gcp          : project k8s-dev-412419, zone us-central1-a, cluster llm-d-lab
  namespace    : llm-d
  release      : optimized-baseline
  model        : Qwen/Qwen2.5-0.5B-Instruct
  replicas     : 3
```

`ACCELERATOR=gpu` is rejected by the llm-d layer today (see
[GPU later](#gpu-later)):

```console
$ ACCELERATOR=gpu ./scripts/llm-d-up.sh --dry-run; echo "exit: $?"
[llm-d-up.sh] ERROR: ACCELERATOR=gpu is not implemented in the llm-d layer yet (only the CPU overlay manifests/modelserver-qwen-cpu exists)
exit: 2
```

### Tests (stubs only, no GCP)

Run with the macOS system bash (GNU bash 3.2.57), so the bash 3.2 claim above is tested rather than assumed.

```console
$ bash tests/run.sh | grep -E '^(tests/run.sh:|#+ suite|test-[a-z-]+\.sh: [0-9]+ passed|cluster tests:|llmd tests:|=+ summary|  (cluster|llmd) |all [0-9]+ suites)'
tests/run.sh: REQUIRE_TOOLS unset (tests needing missing tools print SKIP)
######## suite: cluster ########
test-banner.sh: 43 passed, 0 failed, 0 skipped
test-down.sh: 44 passed, 0 failed, 0 skipped
test-dry-run.sh: 54 passed, 0 failed, 0 skipped
test-flags-help.sh: 27 passed, 0 failed, 0 skipped
test-guard.sh: 34 passed, 0 failed, 0 skipped
test-pinned-hints.sh: 40 passed, 0 failed, 0 skipped
test-plugin.sh: 18 passed, 0 failed, 0 skipped
test-recovery.sh: 147 passed, 0 failed, 0 skipped
test-skip-policy.sh: 17 passed, 0 failed, 0 skipped
test-state.sh: 88 passed, 0 failed, 0 skipped
test-up.sh: 46 passed, 0 failed, 0 skipped
cluster tests: all 11 files passed
######## suite: llmd ########
test-down.sh: 31 passed, 0 failed
test-dry-run.sh: 45 passed, 0 failed
test-fetch.sh: 4 passed, 0 failed
test-guard.sh: 43 passed, 0 failed
test-preflight.sh: 66 passed, 0 failed
test-render-dir.sh: 42 passed, 0 failed
test-render.sh: 49 passed, 0 failed
test-retry.sh: 28 passed, 0 failed
test-router-chart.sh: 14 passed, 0 failed
test-smoke-inpod-path.sh: 8 passed, 0 failed
test-smoke-inpod.sh: 32 passed, 0 failed
test-smoke.sh: 29 passed, 0 failed
test-state.sh: 44 passed, 0 failed
test-up.sh: 116 passed, 0 failed
llmd tests: all 14 files passed
======== summary ========
  cluster  PASS
  llmd     PASS
all 2 suites passed
```

(The `grep` only keeps the per-file result lines and the summary; the
unfiltered run prints every individual assertion, about 1,300 lines.)
The suites can also be run one at a time (llm-d suite with tools required;
cluster suite; both exit 0 here, per-file counts as in the table above):

```console
$ REQUIRE_TOOLS=1 bash tests/llmd/run.sh | tail -n 1
llmd tests: all 14 files passed
$ bash tests/cluster/run.sh | tail -n 1
cluster tests: all 11 files passed
```

The same full run with tools required, last four lines (it also exits 0 here,
and no test was skipped, because gcloud, kubectl, helm, git, jq and network
were all available on the author's machine):

```console
$ REQUIRE_TOOLS=1 bash tests/run.sh | tail -n 4
======== summary ========
  cluster  PASS
  llmd     PASS
all 2 suites passed
```

`bash tests/run.sh --require-tools` (or `CI=true`, or `REQUIRE_TOOLS=1`)
turns "skipped because a tool or the network is missing" into a failure;
that is how CI runs it. Without it, a missing `gcloud`/`kubectl`/`helm` or
no network prints `SKIP`/`SKIPPED` and the suite can still pass. **`jq` is
needed by the tests** (`tests/llmd/test-smoke-inpod.sh`); CI's `test` job
checks that `bash git curl jq kubectl helm gcloud` are all present before it
starts. Some tests need the network (GitHub, to fetch the pinned llm-d
commit; ghcr.io, for the router chart); one calls the real
`gcloud <command> --help` (local text only) to check that every flag the
scripts use exists. Those network fetches happen **once per run**, into a
shared temp cache (`UPSTREAM_CACHE`, created by `tests/run.sh`), and each is
retried 3 times with 2 s / 4 s backoff (`RETRY_ATTEMPTS`, default 3, and
`RETRY_DELAY`, default 2, both overridable; see `retry_net` in
`tests/llmd/helpers.sh`). A transient blip therefore does not fail the run,
but a persistent failure still does under `REQUIRE_TOOLS=1`. The cluster tests run every
script under `env -i` with a **hermetic `PATH`** (the stubs plus a private
directory of symlinks to a fixed list of coreutils), so a `gcloud`,
`kubectl` or `gke-gcloud-auth-plugin` installed anywhere on the host (e.g.
`/usr/bin` on a CI image) cannot change a result.

### Lint (what CI's `lint` job runs)

CI (`.github/workflows/ci.yml`, job `lint`) installs pinned, sha256-verified
`shellcheck` 0.11.0, `shfmt` 3.15.0 and `betterleaks` 1.10.1, then runs three
checks. The shellcheck step does **not** use a path glob: it lints every file
under `scripts/` and `tests/` that is either `*.sh` or has a shell shebang
(the extension-less stub executables in `tests/stubs`, `tests/llmd/stubs` and
`tests/llmd/inpod-stubs`), because a glob such as `'*/stubs/*'` silently skips
`inpod-stubs`. A second loop fails the job if any file under a `stubs/`
directory escaped the list. The step, as in the workflow:

```bash
set -euo pipefail
files=()
while IFS= read -r -d '' f; do
  case "${f}" in
  *.sh) files+=("${f}") ;;
  *)
    first="$(head -n 1 "${f}" || true)"
    case "${first}" in
    '#!'*sh*) files+=("${f}") ;;
    esac
    ;;
  esac
done < <(find scripts tests -type f -print0 | sort -z)
# Guard: nothing living in a stubs directory may escape the linter.
unlinted=0
while IFS= read -r -d '' f; do
  found=0
  for g in "${files[@]}"; do
    if [ "${g}" = "${f}" ]; then found=1; fi
  done
  if [ "${found}" -eq 0 ]; then
    echo "NOT LINTED: ${f}"
    unlinted=1
  fi
done < <(find scripts tests -type f -path '*stubs/*' -print0)
[ "${unlinted}" -eq 0 ] || { echo "a stub script has no shell shebang"; exit 1; }
echo "shellcheck: ${#files[@]} files"
printf '  %s\n' "${files[@]}"
shellcheck -x "${files[@]}"
shellcheck -x config.env
```

The other two CI steps are `shfmt -i 2 -d scripts tests` and
`betterleaks dir .`. `config.env` is checked by shellcheck but deliberately
**not** by shfmt (its aligned trailing comments are not shfmt-canonical).

What the author ran locally (shellcheck 0.11.0 and shfmt 3.15.0, the CI
versions; betterleaks was **1.7.3**, not CI's 1.10.1). The script above was run
verbatim (exit 0; its 42-line file list is omitted here); betterleaks ran on a
copy of the tree without `.cache/`:

```console
$ bash <the step above>
shellcheck: 42 files
  scripts/cluster-down.sh
  […]
$ shfmt -i 2 -d scripts tests; echo "shfmt rc=$?"
shfmt rc=0
$ betterleaks dir .
8:40PM INF scanned ~372288 bytes (372.29 KB) in 128ms
8:40PM INF no leaks found
```

No output from `shellcheck`/`shfmt` means clean (exit 0). Run in a checkout
that has already run `llm-d-up.sh`, `betterleaks dir .` also scans the
gitignored `.cache/llm-d` upstream clone and reports false positives from
upstream docs; CI scans a fresh checkout, which does not contain `.cache/`.

### Real-cluster commands (not executed by the author)

These need real GCP credentials and cost money. They are listed **without
output** because the author has not run them.

```bash
# --- create ---
./scripts/cluster-up.sh --yes
./scripts/cluster-status.sh                     # control plane, node pool, kubectl get nodes
./scripts/llm-d-up.sh --yes
./scripts/smoke-test.sh

# --- look around ---
kubectl get nodes -o wide
kubectl get pods -n llm-d -o wide
kubectl get inferencepool -n llm-d
kubectl get svc -n llm-d

# --- destroy ---
./scripts/llm-d-down.sh --yes
./scripts/cluster-down.sh --yes
gcloud container clusters list --project k8s-dev-412419   # expect: empty
```

## How the pieces work

### Layers and scripts

- `config.env` — the single source of truth, sourced by every script. Each
  value can be overridden by exporting the variable first.
- `scripts/lib.sh`, `scripts/lib-llmd.sh` — shared helpers (flag parsing,
  `+ cmd` dry-run printing, target banner, guards).
- **Cluster layer** (`gcloud` only):
  - `cluster-up.sh` — creates the cluster in **7 steps**, skipping any that
    already exist (safe to re-run): 1) enable APIs (plus a non-fatal,
    warn-only CPU quota preflight: regional C3, the temporary `e2-medium`
    default pool, and global `CPUS_ALL_REGIONS`); 2) VPC `llm-d-vpc`; 3) subnet `llm-d-subnet` with
    secondary ranges for pods and services; 4) Cloud Router + Cloud NAT;
    5) private, zonal GKE Standard cluster `llm-d-lab` (Dataplane V2,
    Workload Identity, shielded nodes, public endpoint limited to your IP)
    with a throw-away 1-node `e2-medium` default pool; 6) node pool
    `llm-d-pool` (3 × `c3-standard-8`, label `llm-d.ai/pool=model-server`),
    then delete the throw-away default pool; 7) `get-credentials` so
    `kubectl` works. On a re-run the master authorized networks are
    re-synced: your current egress IP is **added** to the cluster's existing
    list (see [Authorized networks on re-runs](#authorized-networks-on-re-runs)).
    If a step fails, an exit trap lists what may be billing — including
    resources that already existed before this run.
  - `cluster-status.sh` — read-only: cluster, node pool, `kubectl get nodes`
    (warns loudly if `gke-gcloud-auth-plugin` is missing).
  - `cluster-down.sh` — deletes in reverse order: cluster, NAT, router,
    subnet, VPC (5 steps). APIs stay enabled (free). If deleting the
    subnet or VPC fails (e.g. GKE left something attached), it prints the
    commands to inspect leftovers and exits 1
    (see [Troubleshooting](#troubleshooting)).
- **llm-d layer** (`kubectl` + `helm`):
  - `llm-d-up.sh` — **7 steps**: 1) preflight (tools, context guard, the GKE
    auth plugin, API reachable, no incompatible model-server Deployment, and
    a warn-only check that each labelled node has 5 CPU unrequested — see
    [kube-context guard](#kube-context-guard)); 2) fetch the upstream llm-d repo at the pinned commit
    into `.cache/llm-d` (`git init` + `git fetch --depth 1 origin <sha>`, not
    a branch tip); 3) install the Gateway API Inference Extension CRDs
    (`v1.6.2`); 4) create namespace `llm-d`; 5) `helm upgrade --install` the
    standalone router chart `llm-d-router-standalone` (`v1.0.0`) with three
    values files layered: upstream base, upstream optimized-baseline,
    then this repo's `manifests/router/cpu-lab.values.yaml`; 6) render the
    model servers with `kubectl kustomize` (the upstream CPU/vLLM recipe
    plus `manifests/modelserver-qwen-cpu`) and apply them; 7) wait for the
    router and the model servers to become ready (up to `LLMD_READY_TIMEOUT`).
  - `llm-d-down.sh` — 4 steps: preflight, `helm uninstall`, delete the model
    servers, delete the namespace. Does **not** delete the cluster or the
    CRDs.
  - `smoke-test.sh` — starts one short-lived pod in the cluster, calls
    `/v1/models`, sends a completion through the router, then fires
    `SMOKE_SPREAD_REQUESTS` varied requests and reports how many each
    replica served (counter deltas of `vllm:request_success_total`).
    `SMOKE_REQUIRE_SPREAD=true` turns "only one replica served traffic"
    from a warning into a failure.
- `tests/` — `tests/run.sh` runs `tests/cluster/run.sh` and
  `tests/llmd/run.sh`; see [Tests](#tests-stubs-only-no-gcp).
- `.github/workflows/ci.yml` — jobs `lint` and `test`, no cloud credentials.

### `config.env` knobs you are likely to touch

Override by exporting before running, e.g.
`MODEL_REPLICAS=2 ./scripts/llm-d-up.sh --yes`.

- `PROJECT_ID`, `REGION`, `ZONE` — where everything lives
  (`k8s-dev-412419`, `us-central1`, `us-central1-a`).
- `CLUSTER_NAME`, `NETWORK`, `SUBNET`, `NODE_POOL`, `ROUTER_NAME`,
  `NAT_NAME` — resource names. `NODE_POOL` must not be `default-pool`
  (GKE's temporary initial pool, which `cluster-up.sh` deletes): the script
  rejects it with exit 2 before doing anything, also with `--dry-run`.
- `NODE_COUNT` (3), `CPU_MACHINE_TYPE` (`c3-standard-8`), `NODE_DISK_SIZE_GB`
  (100), `NODE_DISK_TYPE` (`pd-balanced`; C3 cannot use `pd-standard`).
- `ACCELERATOR` — `cpu` (default) or `gpu` (see [GPU later](#gpu-later));
  `GPU_MACHINE_TYPE` / `GPU_TYPE` / `GPU_COUNT` apply to `gpu`.
- `USE_SPOT` — `true` creates spot nodes (cheaper, can be preempted).
- `MASTER_AUTHORIZED_NETWORKS` — CIDR list allowed to reach the control
  plane; empty means "detect my egress IP at run time". When set it is an
  **exact list that replaces** whatever the cluster has on a re-run.
- `AUTHORIZED_NETWORKS_REPLACE` (`false`) — with `MASTER_AUTHORIZED_NETWORKS`
  empty, a re-run **merges** the detected `/32` into the cluster's current
  list; `true` replaces the list with just that `/32` (prunes old IPs).
- `SKIP_QUOTA_PREFLIGHT` — `true` skips the CPU-quota checks (regional,
  default pool, global).
- `NAMESPACE` (`llm-d`), `GUIDE_NAME` (`optimized-baseline`; also the Helm
  release name and the prefix of the router Service), `MODEL`,
  `MODEL_REPLICAS` (3).
- `LLM_D_COMMIT` / `LLM_D_REF`, `GAIE_VERSION`, `ROUTER_CHART_VERSION`,
  `VLLM_CPU_IMAGE` / `VLLM_CPU_TAG` — the pinned upstream versions.
- `LLMD_READY_TIMEOUT` (1800 s), `LLMD_POLL_INTERVAL`, `LLMD_DELETE_TIMEOUT`
  — waiting behaviour.
- `LLMD_EXPECT_CONTEXT` — the kube-context guard (see
  [kube-context guard](#kube-context-guard)): `auto` (default), an exact
  context name, or `any` (guard off).
- `VLLM_CPU_RESERVED_CPUS` — physical cores kept away from vLLM's threads.
- `SMOKE_SPREAD_REQUESTS` (20), `SMOKE_REQUIRE_SPREAD` (false).

### State file

`cluster-up.sh` records the names it actually used in
`.cache/cluster-state.env` (mode 600, gitignored; path =
`CLUSTER_STATE_FILE`). `cluster-down.sh` and `cluster-status.sh` read it, so
tearing down still targets the right cluster if you created it with
overridden names. Precedence: **exported env > state file > `config.env`
default**, key by key, with one safety rule so a delete never runs against a
hybrid of two sources:

- an exported variable whose value **equals** the recorded one is harmless
  (`export REGION=us-central1` does not hide a recorded
  `CLUSTER_NAME=mine`: down still targets `mine`);
- an exported variable that **differs** from the recorded one is a conflict:
  `cluster-down.sh` prints a `refusing to continue` error listing every
  difference and exits **2** (also with `--dry-run`), touching nothing. Either
  unset those variables (then the recorded names are used) or pass
  `--ignore-state` to target exactly the environment / `config.env` names
  (the recorded cluster is then not touched and keeps billing);
- `cluster-status.sh` (read-only) does not abort on a conflict: it WARNs and
  ignores the state file; `--ignore-state` is accepted there too.

If `cluster-down.sh` finds nothing matching it says so and lists the
project's clusters instead of reporting success.

`cluster-up.sh` never reads the state file, so commands the scripts **print**
for a specific run carry the effective target themselves: the failure banner
and (when the state file could not be written) the final summary print
`PROJECT_ID=… REGION=… ZONE=… CLUSTER_NAME=… NETWORK=… SUBNET=… ROUTER_NAME=…
NAT_NAME=… NODE_POOL=… ./scripts/cluster-down.sh --ignore-state --yes`, and
`cluster-status.sh` prefixes its suggested `./scripts/cluster-up.sh --yes` with
the same assignments (values taken from the state file when that is where the
target came from). Without them a bare command would be re-targeted by an older
state file (teardown) or by the `config.env` defaults (re-run).

The llm-d scripts (`llm-d-up.sh`, `llm-d-down.sh`, `smoke-test.sh`) read the
same file, but **only to derive the expected kube-context**:

- they take just `PROJECT_ID`, `ZONE` and `CLUSTER_NAME` from it, whitelist-parsed
  line by line (the file is **never sourced**; a value with unexpected
  characters is ignored with a WARN);
- a variable you did not export takes the recorded value; an explicitly
  exported value that **differs** from the recorded one is refused with exit
  **2** (also in `--dry-run`) — which cluster you mean would be ambiguous, and
  this layer deploys into and deletes a namespace of it. Unset the variable,
  export exactly what `cluster-up.sh` was run with, or name the context
  yourself (next bullet);
- `LLMD_EXPECT_CONTEXT=<context>` names the kube-context yourself and skips the
  file entirely;
- when a state file is found, every run prints one line saying which source
  each of the three values came from (`state file`, `environment` or
  `config.env default`). With no state file nothing is printed and the
  `config.env` / exported values are used.

Real output (a throw-away state file pointed to by `CLUSTER_STATE_FILE`, not
a cluster; the file holds `PROJECT_ID=my-proj`, `ZONE=europe-west1-b`,
`CLUSTER_NAME=mine`; first lines only):

```console
$ env -i HOME=$HOME PATH=$PATH CLUSTER_STATE_FILE=$TMPDIR/st.env ./scripts/llm-d-down.sh --dry-run 2>&1 | head -n 8
[llm-d-down.sh] expected kube-context gke_my-proj_europe-west1-b_mine from PROJECT_ID=my-proj (state file), ZONE=europe-west1-b (state file), CLUSTER_NAME=mine (state file); state file /var/folders/yd […]
llm-d teardown plan: namespace=llm-d release=optimized-baseline (CRDs are kept)
effective target:
  kube-context : gke_my-proj_europe-west1-b_mine
  gcp          : project my-proj, zone europe-west1-b, cluster mine
  namespace    : llm-d
  release      : optimized-baseline
  model        : Qwen/Qwen2.5-0.5B-Instruct

$ env -i HOME=$HOME PATH=$PATH CLUSTER_STATE_FILE=$TMPDIR/st.env CLUSTER_NAME=other ./scripts/llm-d-down.sh --dry-run; echo "exit: $?"
[llm-d-down.sh] ERROR: your explicit settings contradict the cluster that scripts/cluster-up.sh recorded in /var/folders/yd/mjk_203n5gdg1788hgwbxvvw0000gn/T//st.env:
         CLUSTER_NAME: you set 'other', the state file records 'mine'
       Refusing to guess which cluster you mean (this layer deploys into / deletes a namespace of it).
       Either unset those variables (the recorded values are then used), or export exactly the
       names cluster-up.sh was run with, or name the kube-context yourself with
       LLMD_EXPECT_CONTEXT=<context> (skips this check), or delete the state file.
exit: 2
```

(Long line cut with `[…]` like the others; `$TMPDIR` expanded to the author's
temp directory in the output.)

### Authorized networks on re-runs

The control plane's public endpoint is limited to the CIDRs in its master
authorized networks. Re-running `cluster-up.sh` on an existing cluster
re-syncs them:

- `MASTER_AUTHORIZED_NETWORKS` **set** → that exact list **replaces** the
  cluster's list (a CIDR not in it is dropped).
- `MASTER_AUTHORIZED_NETWORKS` **empty** (egress IP auto-detected) → the
  detected `/32` is **merged** into the cluster's current list; CIDRs added
  at create time or by hand are kept. Consequence: old home IPs accumulate;
  prune them with `AUTHORIZED_NETWORKS_REPLACE=true` (current list :=
  detected `/32`) or an explicit `MASTER_AUTHORIZED_NETWORKS`.
- If the current list cannot be read, merge mode does **not** update (a blind
  update could drop CIDRs); the script says so and how to proceed.

(The format of the `describe` output used to read the current list is
unverified against the live API; the comparison tolerates `;`, `,` and
whitespace separators and ignores order.)

### Banner and override warnings

Every real run prints an **EFFECTIVE TARGET** banner first — also with
`--yes`. `cluster-up.sh` shows project, zone, cluster, network, node shape
and authorized network; `cluster-down.sh` / `cluster-status.sh` show only
what identifies existing resources (project, zone, cluster + node pool,
network + subnet/router/NAT) and only warn about those names. For every
variable whose effective value differs from the
`config.env` default it adds a `WARN: OVERRIDE ...` line saying where the
value came from (environment, state file). This protects you from a stale
`export NAMESPACE=...` or `MODEL=...` left over from following another
llm-d guide in the same shell.

### kube-context guard

The llm-d scripts check that kubectl's current context equals the expected
context name and refuse to continue otherwise, then pass `--context` /
`--kube-context` on **every** kubectl/helm call, so switching context in
another terminal mid-run cannot redirect them. (The one exception is
`kubectl config current-context`, used once to learn the current context.)

The expected name is `gke_<PROJECT_ID>_<ZONE>_<CLUSTER_NAME>` (what
`get-credentials` creates), with the three values taken from, in this order:
the **exported** `PROJECT_ID` / `ZONE` / `CLUSTER_NAME`, else the cluster
state file (see [State file](#state-file)), else `config.env`.
`LLMD_EXPECT_CONTEXT=<context>` replaces all of that with a literal name.

Order of checks in a real run: context name → (for a `gke_*` context only)
`gke-gcloud-auth-plugin` must be on `PATH`, else the script stops with an
install hint **before** it probes the API, so a missing plugin is not
mistaken for a network problem → API reachable.

Prefer an exact `LLMD_EXPECT_CONTEXT=<context>` (e.g. `kind-kind` for a local
kind cluster) over `LLMD_EXPECT_CONTEXT=any`: `any` turns the guard off
entirely.

Other `llm-d-up.sh` guards, all in its step 1 (preflight) and shown in the
dry-run above:

- it refuses if a Deployment other than `optimized-baseline-cpu-vllm-decode`
  in the namespace carries pods labelled `llm-d.ai/role=decode` (this repo's
  selector and required anti-affinity use that label alone, so the two would
  collide);
- the warn-only free-CPU check needs 5 CPU per node, plus 0.5 CPU for the
  router pod while the router is not installed yet;
- every read-only `kubectl` probe of the preflight (selector, decode-collision
  and capacity checks) and the smoke test's pod lookup carries
  `--request-timeout 30s` (the API-reachability probe uses 20s), so a
  half-dead endpoint cannot hang a preflight. (The progress/diagnostic
  `kubectl get pods` printouts while waiting in step 7 have no timeout.)

## Learning llm-d

### What is going on

llm-d adds an LLM-aware routing layer in front of ordinary model servers
(here vLLM). Plain round-robin assumes requests are fast, uniform and
cheap; LLM requests are long, uneven, and multi-turn conversations resend the
same growing prefix, which a server may already hold in its KV cache. The
pieces ([architecture overview](https://llm-d.ai/docs/architecture),
[router](https://llm-d.ai/docs/architecture/router)):

- **Proxy (Envoy)** — the data plane. In this repo's *standalone* mode it
  is a sidecar in the `optimized-baseline-epp` pod. It receives your request
  and, for every request, asks the EPP where to send it (Envoy `ext-proc`).
- **EPP — Endpoint Picker**
  ([docs](https://llm-d.ai/docs/architecture/router/epp)) — the brains. It
  watches the model-server pods and their metrics (queue depth, KV-cache
  use, prefix-cache locality) and returns the pod that should serve this
  request. Its scheduler runs a *filter → score → pick* pipeline
  ([scheduling](https://llm-d.ai/docs/architecture/router/scheduling),
  [configuration](https://llm-d.ai/docs/architecture/router/configuration)).
- **InferencePool**
  ([docs](https://llm-d.ai/docs/architecture/router/inferencepool)) — a
  Kubernetes custom resource (from the Gateway API Inference Extension,
  installed in step 3 of `llm-d-up.sh`) that selects the model-server pods
  by label. Here: pods labelled `llm-d.ai/guide=optimized-baseline`. Scale the
  Deployment and the EPP's candidate list follows.
- **Optimized Baseline** — the "well-lit path" this repo deploys
  ([guide](https://llm-d.ai/docs/well-lit-paths/foundations/optimized-baseline)).
  Its EPP config (`.cache/llm-d/guides/optimized-baseline/router/optimized-baseline.values.yaml`
  after `llm-d-up.sh`) enables two decision criteria:
  - **Prefix-cache affinity** (`prefix-cache-affinity-filter`, fed by
    `approx-prefix-cache-producer`): requests whose prompt prefix was
    probably already processed by some replica are narrowed down to that
    "sticky" replica, because its cached KV blocks make the prefill
    nearly free — unless that replica is saturated, in which case the
    filter lets load spread.
  - **Token load** (`token-load-scorer`, fed by `inflight-load-producer`):
    scores replicas by the total prefill-token load they are handling, so
    new work goes to the less loaded one.

### Experiments to try

These assume a running lab and the default names. They are suggestions, not
verified procedures: the author has not run them on a live cluster. Commands
use kubectl's current context, which `cluster-up.sh` set.

1. **See the topology.** `kubectl get pods -n llm-d -o wide` — one
   `optimized-baseline-cpu-vllm-decode-…` pod per node (different `NODE`
   column) plus the `optimized-baseline-epp-…` router pod. Then
   `kubectl get inferencepool -n llm-d` and
   `kubectl describe inferencepool optimized-baseline -n llm-d` to see the
   label selector that defines the pool.
2. **Talk to the router.** From a throw-away pod (the image is pinned in
   `config.env`):
   ```bash
   . ./config.env
   kubectl run curl-once --rm -i --restart=Never -n llm-d --image="$CURL_TEST_IMAGE" -- \
     curl -sS http://optimized-baseline-epp/v1/completions \
       -H 'Content-Type: application/json' \
       -d '{"model":"Qwen/Qwen2.5-0.5B-Instruct","prompt":"How are you today?","max_tokens":32}'
   ```
   Port 80 of that Service is Envoy (container port 8081); the EPP picks
   which vLLM replica actually answers.
3. **Prefix-cache affinity.** Send ~10 requests that share one long prompt
   prefix (the upstream guide's recipe: a long repeated sentence, differing
   only in the final question), then read each replica's counters through
   the API server proxy:
   ```bash
   for pod in $(kubectl get pods -n llm-d -l llm-d.ai/guide=optimized-baseline,llm-d.ai/role=decode -o jsonpath='{.items[*].metadata.name}'); do
     echo "== ${pod}"
     kubectl get --raw "/api/v1/namespaces/llm-d/pods/${pod}:8000/proxy/metrics" \
       | grep -E '^vllm:(prefix_cache_(hits|queries)_total|request_success_total)' || true
   done
   ```
   The guide expects one pod to receive most requests with a high
   `prefix_cache_hits_total / prefix_cache_queries_total` ratio.
   **Whether that happens on this CPU/0.5B setup is exactly what is
   unverified** (see sizing below) — noticing that it does not is a
   valid result. Metric names:
   [vLLM metrics](https://docs.vllm.ai/en/latest/design/metrics/).
4. **Load awareness.** Fire many *different* prompts concurrently (that is
   what `./scripts/smoke-test.sh` does) and compare the per-replica
   `request_success_total` deltas it prints. Then rerun with
   `SMOKE_REQUIRE_SPREAD=true ./scripts/smoke-test.sh` to make a
   single-replica outcome fail.
5. **Scale and break things.** `kubectl scale deploy/optimized-baseline-cpu-vllm-decode -n llm-d --replicas=2`
   and watch the pool shrink; scale to 4 and see the 4th pod stay `Pending`
   (`kubectl describe pod` → anti-affinity / insufficient CPU: three nodes,
   one replica each). Delete a pod
   (`kubectl delete pod -n llm-d <decode-pod>`) while sending requests in a
   loop, and watch the router stop picking it and the Deployment replace it.
   `./scripts/llm-d-up.sh --yes` puts the replica count back to
   `MODEL_REPLICAS`.
6. **Change the model.** `MODEL=<another small public HF model> ./scripts/llm-d-up.sh --yes`
   (and use the same `MODEL` for `smoke-test.sh`). The overlay keeps the
   model out of the Deployment's immutable selector so this is meant to work
   as a rolling update (one pod at a time; a template change must not surge
   a 4th pod). Whether a bigger model fits the 5 CPU / 12 GiB requests is not
   verified.
7. **Read the router.** `kubectl logs -n llm-d deploy/optimized-baseline-epp -c epp -f`
   shows the EPP (add `-c envoy-proxy` for Envoy) while you run the
   experiments above. The EPP config is read only at startup, so editing the
   plugins means `helm upgrade` plus a restart
   ([configuration](https://llm-d.ai/docs/architecture/router/configuration)).

More: the [llm-d quickstart](https://llm-d.ai/docs/getting-started/quickstart)
(the GPU/`Qwen3-32B` original of what this repo shrinks to CPU),
[documentation home](https://llm-d.ai/docs).

## Sizing & known unverified items

Honest list of what has **not** been proven on real hardware:

- **CPU sizing is unverified on real `c3-standard-8`.** Upstream's CPU
  recipe targets Llama-3.2-3B with 64 vCPU / 64 GiB per replica (upstream
  marks the CPU path "community", not nightly-tested). This repo swaps in
  Qwen2.5-0.5B-Instruct (~1 GB of weights) and requests/limits **5 CPU /
  12 GiB** per replica, `VLLM_CPU_KVCACHE_SPACE=4`,
  `--max_model_len=4096`. A `c3-standard-8` has 8 vCPUs = 4 physical cores
  and ~7.9 CPU / ~28 GB allocatable; vLLM CPU binds one thread per physical
  core minus `VLLM_CPU_NUM_OF_RESERVED_CPU` (1), so roughly 3 inference
  threads. Whether everything (DaemonSets, kube-dns, router, replica) fits
  and performs acceptably is untested; the author exercised the llm-d layer
  only on a local kind cluster with reduced resources (no kind setup is
  shipped in this repo).
- **Router downsized.** Upstream asks for 4 CPU + 8 GiB for the EPP *and* 4
  CPU + 8 GiB for Envoy (8 CPU / 16 GiB per router pod), which cannot be
  scheduled next to a 5-CPU replica on this node size.
  `manifests/router/cpu-lab.values.yaml` lowers both to 250m CPU and Envoy
  to `--concurrency 2`.
- **Spread across replicas is not proven.** The Optimized Baseline's
  prefix-cache affinity filter has a saturation override whose default
  `peakPrefillThroughput` (15928) is **calibrated for Qwen3-32B on H100**
  GPUs, not for a 0.5B model on CPU. It may keep traffic on one replica
  longer (or spread it sooner) than intended. `smoke-test.sh` only warns
  about this unless `SMOKE_REQUIRE_SPREAD=true`. Its metric-delta logic was
  written offline and is also unverified against a live cluster.
- **Cold start.** First start pulls a multi-GB image and downloads the model
  through Cloud NAT. The model-server startup probe allows 120 × 30 s = 60
  minutes; real timings are unknown, and the upstream readiness probe
  (2 s) may flap under CPU load.
- **Cost** figures above are estimates, not from the price list.
- **gcloud flags** are checked against the *installed* gcloud's local
  `--help` text by the test suite, but never against the live API.
  C3 availability in `us-central1-a`, and the default node service account's
  permissions, are untested.
- **Pinned versions.** `LLM_D_COMMIT` / chart / image pins match the
  upstream `release-1.0` guide at the time of writing; they will go stale.

## Troubleshooting

- **Node pool creation fails / `QUOTA:` warning from `cluster-up.sh`** —
  you need ≥ 24 free `C3_CPUS` in `us-central1`, **plus 2 vCPUs** of
  `E2_CPUS`/`CPUS` for the temporary `e2-medium` default pool, and 26 free
  in the project-wide `CPUS_ALL_REGIONS`. The warning names which of the
  three metrics is short. Request more under
  IAM & Admin → Quotas, or pick another `REGION`/`ZONE`. The cluster and
  NAT created before that step keep billing: re-run `cluster-up.sh --yes`
  after fixing quota, or tear down with the `cluster-down.sh` command the
  script prints when a step fails (also on a re-run where everything already
  existed). That command lists **every** resource name explicitly and passes
  `--ignore-state`, so it targets this run's resources even if an older
  `.cache/cluster-state.env` records a different cluster; paste it as printed.
  `SKIP_QUOTA_PREFLIGHT=true` silences the preflight. The warning is
  advisory: the quota parsing is unverified against the live API, and on a
  re-run the existing nodes already count as "used".
- **`kubectl` times out / "not reachable"** — first, a missing
  `gke-gcloud-auth-plugin` is reported first: `cluster-status.sh` prints its
  `ACTION REQUIRED` block before it runs anything, and the llm-d scripts stop
  with an install hint before they probe the API. If you see that, install the
  plugin (next item) instead of chasing the network. Otherwise
  your public IP changed and is
  no longer in the control plane's authorized networks. Re-run
  `./scripts/cluster-up.sh --yes`: on a re-run it **adds** your current IP to
  the authorized networks (other CIDRs are kept; see
  [Authorized networks on re-runs](#authorized-networks-on-re-runs)). Or set
  `MASTER_AUTHORIZED_NETWORKS=<cidrs>` (exact list, replaces).
- **`kubectl` auth errors / `ACTION REQUIRED: gke-gcloud-auth-plugin was NOT
  found`** — install the plugin: `gcloud components install
  gke-gcloud-auth-plugin` (if your gcloud came from a package manager,
  `gcloud components` may be disabled: install it through that manager; see
  Google's
  [instructions](https://cloud.google.com/kubernetes-engine/docs/how-to/cluster-access-for-kubectl#install_plugin)),
  then `gke-gcloud-auth-plugin --version`.
- **`cluster-down.sh`: `refusing to continue: the environment names a
  DIFFERENT target than the state file`** — an exported variable (say
  `CLUSTER_NAME`) differs from what `cluster-up.sh` recorded. `unset` it to
  delete the recorded cluster, or pass `--ignore-state` to delete exactly the
  names in your environment.
- **A decode pod stays `Pending`** — `kubectl describe pod -n llm-d <pod>`.
  Required anti-affinity allows one replica per node, and each requests 5
  CPU; with fewer than 3 healthy `llm-d-pool` nodes (or `MODEL_REPLICAS` > 3)
  a pod cannot be placed. `llm-d-up.sh` warns about too few or too-full nodes before
  deploying.
- **`llm-d-up.sh` seems stuck on the first run** — normal for a while: each
  node pulls the vLLM CPU image and then downloads the model via NAT. Watch
  `kubectl get pods -n llm-d -o wide -w` and
  `kubectl logs -n llm-d -l llm-d.ai/guide=optimized-baseline,llm-d.ai/role=decode -f`.
  The script waits up to `LLMD_READY_TIMEOUT` (1800 s) and then exits 1; raise
  it and re-run (re-runs are idempotent).
- **"kubectl context is X, expected Y"** — the context guard. The expected
  name comes from your exported `PROJECT_ID`/`ZONE`/`CLUSTER_NAME`, else the
  state file, else `config.env` (when a state file exists, the message names
  the source of each value). Run
  `gcloud container clusters get-credentials llm-d-lab --zone us-central1-a --project k8s-dev-412419`
  or `kubectl config use-context gke_k8s-dev-412419_us-central1-a_llm-d-lab`.
  For another cluster, export `LLMD_EXPECT_CONTEXT=<exact context name>`
  (`any` also works but switches the guard off).
- **"differs from the config.env default"** warnings — a variable like
  `NAMESPACE`, `MODEL` or `GUIDE_NAME` is exported in your shell. Unset it
  unless you meant it.
- **`llm-d-up.sh` refuses: "other Deployment(s) whose pods are labelled
  llm-d.ai/role=decode"** — the model-server Deployment's selector and
  anti-affinity use that one label, so a second decode Deployment in the same
  namespace would collide with it. Use another `NAMESPACE` or remove the other
  Deployment.
- **Re-run says the Deployment selector differs** — `llm-d-up.sh` tells you
  to run `llm-d-down.sh --yes` first (a Deployment's selector is immutable).
- **Leftover billing** — run `./scripts/cluster-down.sh --yes`, then
  `gcloud container clusters list --project k8s-dev-412419` and
  `gcloud compute networks list --project k8s-dev-412419`. If you created
  the lab with overridden names and no state file, export the same names
  before running `cluster-down.sh`.
- **`cluster-down.sh` fails deleting the subnet or VPC** (it exits 1 and
  prints `Billing resources may REMAIN`) — something is still attached to the
  network; GKE can leave firewall rules, load-balancer forwarding rules,
  routes or disks behind. The script prints these inspection commands (flags
  checked against the local `gcloud ... list --help`; that `network:NAME`
  matches these resources' network URLs and that GKE named the disks
  `gke-<cluster>-…` is **unverified**):

  ```bash
  gcloud compute firewall-rules list --project k8s-dev-412419 --filter network:llm-d-vpc
  gcloud compute networks subnets list --project k8s-dev-412419 --filter network:llm-d-vpc
  gcloud compute routes list --project k8s-dev-412419 --filter network:llm-d-vpc
  gcloud compute disks list --project k8s-dev-412419 --filter 'name~^gke-llm-d-lab'
  gcloud compute forwarding-rules list --project k8s-dev-412419
  ```

  Delete what is left (`gcloud compute firewall-rules delete …`, `… disks
  delete …`, `… forwarding-rules delete …`), then re-run
  `./scripts/cluster-down.sh --yes` (it skips what is already gone). External
  load-balancer forwarding rules may not have a network field to filter on
  (unverified), so that last command lists the whole project: look for ones
  that belong to the lab.

## GPU later

`ACCELERATOR=gpu` is **accepted by the cluster scripts only**: `cluster-up.sh`
(and `cluster-down.sh` / `cluster-status.sh`) will build 3 ×
`g2-standard-4` nodes with one `nvidia-l4` each (see the dry-run above).
The llm-d layer is **CPU-only today**: `llm-d-up.sh` (and the other llm-d
scripts) exit with `ACCELERATOR=gpu is not implemented in the llm-d layer
yet`, because the only model-server overlay in this repo is
`manifests/modelserver-qwen-cpu`. A GPU overlay (and probably a different
model) would be needed first; the upstream guide has GPU variants.

## License

Upstream llm-d is licensed under the Apache License 2.0 (its repository's
`LICENSE`; the llm-d.ai site footer says the same). Scripts in this repo:
<leave LICENSE choice to owner> — no license file has been added.
