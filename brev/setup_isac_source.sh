#!/bin/bash
# Brev Launchable setup script -- build-from-source variant.
#
# Brev requires a setup script to begin with exactly #!/bin/bash, so this is
# not the usual env-bash form. Harmless here: every target is Ubuntu.
#
# Needs no credentials and no container registry of your own. Everything comes
# from public sources: this SDK and the RAN agent from GitHub, the Triton base
# from nvcr.io (public, no login), and the Python stack from PyPI.
#
# The trade-off is that every deployment rebuilds the images, which dominates
# setup time.
#
# Nothing is installed into the host Python. Brev's image is Ubuntu 22.04 with
# Python 3.10, while the SDK requires >=3.11 and its Dr.Jit CPU backend needs
# an LLVM runtime that 22.04 does not package (libllvm18; 22.04 stops at 15).
# Trace generation therefore runs in a container that brings its own Python.
#
# Runtime mode: VM Mode. Runs once at first deployment as the ubuntu user with
# sudo. Brev does NOT re-run it after an instance restart, so the stack is left
# with a restart policy and a start script under workspace/.
#
# Launch parameters consumed:
#   ISAC_SDK_REPO    overrides the public SDK clone URL              (optional)
#   ISAC_SDK_REF     tag, branch or commit to check out          (recommended)
#   DAPP             001 | 002                                       (default 001)
#   DATA_SOURCE      synth | sionna | sionna-traj | ota               (default sionna)
#   OTA_RUN          dataset run to replay, 001 to 009                (default 001)
#   HF_TOKEN         HuggingFace token, only if the dataset is gated  (optional)
#   RAN_VERSION      aerial-cuda-accelerated-ran tag                  (default 26.2.1)
#
# Never echo HF_TOKEN: setup output is captured in Brev logs.
set -euo pipefail

WORK="$HOME/workspace"
SDK="$WORK/aerial-isac-sdk"
RAN="$WORK/aerial-cuda-accelerated-ran"
AGENT="$RAN/cuPHY-CP/e3agent-standalone"
DATA_SOURCE="${DATA_SOURCE:-sionna}"
GEN_IMG=isac-tracegen:local
ISAC_SDK_REPO="${ISAC_SDK_REPO:-https://github.com/NVIDIA/aerial-isac-sdk.git}"

# The agent and the dApp share a shared-memory protocol that is not stable
# across RAN releases. Building the agent from main (26.2.0) against this SDK
# yields a stack that looks entirely healthy -- E3 setup succeeds, the agent
# replays, both containers stay up -- while every indication arrives without IQ
# samples and the maps stay empty. The SDK's CHANGELOG names its target.
RAN_VERSION="${RAN_VERSION:-26.2.1}"

log() { echo "[isac-setup] $*"; }

# The data-source table lives beside this script so that reconfigure_isac.sh
# on the instance drives generation through exactly the same code. Resolved
# relative to the script rather than to $SDK, which works both when the
# bootstrap execs this out of the checkout and when it is run by hand.
HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
# Already in scope when the compact copy is used: a single pasted file has
# nothing to source, so make_compact.sh inlines the library instead.
if ! declare -f isac_generate >/dev/null 2>&1; then
    if [ ! -f "$HERE/isac_lib.sh" ]; then
        log "ERROR: isac_lib.sh is not next to this script ($HERE)."
        log "  The two ship together; copy both, or clone the SDK."
        exit 1
    fi
    # shellcheck source=isac_lib.sh
    . "$HERE/isac_lib.sh"
fi

# Consulted by the clone step, which reuses an existing checkout rather than
# replacing it: the bootstrap has normally cloned the SDK already and this
# script came out of that clone, so re-cloning would discard it mid-run.
sdk_present() { [ -f "$SDK/pyproject.toml" ] && [ -d "$SDK/.git" ]; }

# Validate here rather than letting the trace/profile branch below decide: that
# branch treats anything unrecognised as the simulation default and only the
# later data branch rejects it, so a typo would abort after the images have
# already been built.
case "$DATA_SOURCE" in
    synth|sionna|sionna-traj|ota) ;;
    *)  log "ERROR: DATA_SOURCE='$DATA_SOURCE' is not one of:"
        log "  sionna       ray-traced fixed target, empty scene (~120 MB)"
        log "  sionna-traj  ray-traced moving target, San Francisco (~4 GB)"
        log "  ota          one recorded run from the NVIDIA ISAC lab (11-28 GB)"
        log "  synth        analytic stub, no ray tracing"
        exit 1 ;;
esac

case "${DAPP:-001}" in
    1|001) DAPP=001 ;;
    2|002) DAPP=002 ;;
    *)  log "ERROR: DAPP='$DAPP' is not one of:"
        log "  001  bistatic: one UE, a range-Doppler map and a power-delay profile"
        log "  002  multistatic: a map per UE, fused into tracks on a site plan"
        exit 1 ;;
esac
isac_dapp_set "$DAPP"

# A deploy-time choice arrives as a launch parameter, but the parameter file is
# where it lives afterwards and is created here. Reconcile the two once, in
# that direction, and leave the file authoritative from then on.
[ -z "${OTA_RUN:-}" ] || isac_params_set_run "$OTA_RUN" || exit 1

# The same rules reconfigure_isac.sh applies later, from the same function.
# What to do about them is phrased in launch parameters here, and in command
# line flags there.
isac_params_load || exit 1
if ! isac_dapp_check "$DAPP" "$DATA_SOURCE" "$OTA_RUN"; then
    if [ "$DAPP" = 002 ]; then
        log "  Deploy with DAPP=002 DATA_SOURCE=ota OTA_RUN=009, or with"
        log "  DAPP=001, which every source suits."
    fi
    exit 1
fi

# Reset here rather than at the top of the file so the figure covers the work,
# not the argument validation above it. Reported on the final line.
SECONDS=0

log "host: $(nproc) vCPU, $(free -g | awk '/^Mem:/{print $2}') GiB RAM, $(uname -m)"

# ------------------------------------------------------------- 0. GPU check
# Up front, so a GPU-less instance fails in seconds rather than after a build
# measured in tens of minutes.
if ! command -v nvidia-smi >/dev/null || ! nvidia-smi -L | grep -c '^GPU 0' >/dev/null; then
    log "ERROR: no GPU visible. The dApp runs its DSP on the GPU and will not"
    log "  start without one. Pick a GPU instance type."
    exit 1
fi
nvidia-smi --query-gpu=name,compute_cap,driver_version,memory.total \
           --format=csv,noheader | sed 's/^/[isac-setup] gpu: /'

# Measured peak for the whole stack -- Triton, CUDA context and the DSP -- is
# about 1.9 GiB on both shipped profiles. 8 GiB is a wide margin, so dropping
# below it means something is unusual rather than merely tight.
vram=$(nvidia-smi --query-gpu=memory.total --format=csv,noheader,nounits | head -1)
if [ "$vram" -lt 8192 ]; then
    log "WARNING: ${vram} MiB of VRAM. The stack needs ~1.9 GiB free; if other"
    log "  work shares this GPU the dApp may fail to allocate."
fi

# The checks above only prove the host can see the GPU. Whether a container can
# is a separate question with its own failure modes, and asking it here rather
# than at the first GPU container keeps a misconfigured runtime from costing
# three image builds first.
log "verifying a container can use the GPU"
isac_gpu_container_ok || exit 1

# -------------------------------------------------------- 0b. previous stack
# Re-running this on a live instance is supported, and is how a deployment
# changes dApp. It does mean an earlier stack may still be up, which matters
# because step 3 deletes and re-clones the RAN tree that the agent bind-mounts
# its config and trace out of. Left running, the agent dies the moment those
# vanish, and since this script gives it restart: unless-stopped, Docker
# brings it back and recreates the missing mount sources -- as root, in the
# middle of git's checkout, which then fails with "Permission denied" on paths
# git had just created itself. A stale agent would also still hold the E3AP
# ports that step 6 is about to hand to its replacement.
#
# By name rather than through compose, because the compose files live in the
# tree being replaced and may already be half-deleted by a previous attempt.
if [ -n "$(docker ps -aq -f name=isac-dapp- 2>/dev/null)$(docker ps -aq \
           -f name=e3agent-standalone 2>/dev/null)" ]; then
    log "removing containers left by a previous run"
    isac_stack_down
fi

# ---------------------------------------------------------------- 1. packages
log "installing host packages"
# The Brev image carries NVIDIA's CUDA apt repository, which is sometimes
# mid-sync. apt-get update then exits non-zero over an index this script never
# reads, which under set -e would end the deploy well after the image builds
# have been paid for. Judge the result by what is on PATH, not by apt.
sudo apt-get update -qq || log "  apt indexes refreshed incompletely"
for pkg in git git-lfs; do
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" \
        || log "  apt could not install $pkg"
done
if ! command -v git >/dev/null; then
    log "ERROR: git is missing and apt could not install it. Retry the"
    log "  deploy; an apt mirror mid-sync usually clears within minutes."
    exit 1
fi

# Installing git-lfs only provides the binary; without registering the filters
# a clone silently yields pointer stubs instead of anything tracked that way,
# and nothing errors. The SDK tracks nothing through LFS today, so this is
# insurance against that changing rather than a requirement.
if command -v git-lfs >/dev/null; then
    git lfs install --skip-repo >/dev/null
fi

# ------------------------------------------------------------- 2. SDK source
# Normally bootstrap_isac.sh has already cloned the SDK that this script
# arrives in, and the clone below is only for running the script standalone on
# a machine with no checkout yet.
mkdir -p "$WORK"

if sdk_present; then
    # bootstrap_isac.sh already cloned the SDK -- this script lives in it.
    # Re-cloning would throw away the very checkout being executed, so reuse
    # it. This also makes the script safe to re-run by hand on a live
    # instance.
    log "reusing the SDK checkout in $SDK at $(git -C "$SDK" describe --tags \
        --always 2>/dev/null || echo unknown)"
else
    log "cloning the public SDK from $ISAC_SDK_REPO"
    rm -rf "$SDK"
    # --depth 1 --branch covers a tag or a branch. A bare commit SHA cannot be
    # fetched shallowly, so fall back to a full clone and check out after.
    if ! git clone -q --depth 1 ${ISAC_SDK_REF:+--branch "$ISAC_SDK_REF"} \
            "$ISAC_SDK_REPO" "$SDK" 2>/dev/null; then
        rm -rf "$SDK"
        git clone -q "$ISAC_SDK_REPO" "$SDK" || {
            log "ERROR: cannot clone $ISAC_SDK_REPO"; exit 1; }
        [ -z "${ISAC_SDK_REF:-}" ] || \
            git -C "$SDK" -c advice.detachedHead=false checkout -q "$ISAC_SDK_REF" || {
                log "ERROR: '$ISAC_SDK_REF' is not a ref in $ISAC_SDK_REPO"; exit 1; }
    fi
    [ -f "$SDK/pyproject.toml" ] || {
        log "ERROR: $ISAC_SDK_REPO does not look like an aerial-isac-sdk checkout"
        exit 1; }
    log "SDK cloned to $SDK at $(git -C "$SDK" describe --tags --always 2>/dev/null \
        || echo unknown) ($(du -sh "$SDK" | cut -f1))"
    if [ -z "${ISAC_SDK_REF:-}" ]; then
        log "WARNING: ISAC_SDK_REF not set, so this took the default branch."
        log "  Pin a tag; a Launchable that works today should still work in a"
        log "  month, and the RAN pin below is useless if the SDK floats."
    fi
fi

# ------------------------------------------------------------- 3. RAN source
log "cloning aerial-cuda-accelerated-ran at $RAN_VERSION (public)"
# Docker creates a missing bind-mount source as a root-owned directory, so a
# tree this script owns can still hold paths it cannot remove. Stopping the
# stack above prevents new ones; this clears any a previous run left behind.
rm -rf "$RAN" 2>/dev/null || sudo rm -rf "$RAN"
# advice.detachedHead off because --branch on a tag always detaches, and git's
# paragraph about experimental commits reads like a fault in a deploy log.
git -c advice.detachedHead=false clone -q --branch "$RAN_VERSION" --depth 1 \
    https://github.com/NVIDIA/aerial-cuda-accelerated-ran.git "$RAN"
log "  RAN at $(git -C "$RAN" describe --tags --always)"

# The agent's build context must contain .aerial_src/, holding three sources
# copied from the sibling cuPHY-CP/data_lake/. That directory is gitignored, so
# a fresh clone never has it and cmake fails with "invalid AERIAL_DATA_LAKE_DIR
# (no e3_agent.cpp)". restart_e3agent_standalone.sh normally stages it, but it
# also rebuilds and attaches to the container, so do just the staging here.
LAKE="$RAN/cuPHY-CP/data_lake"
[ -f "$LAKE/e3_agent.cpp" ] || { log "ERROR: no data_lake sources at $LAKE"; exit 1; }
rm -rf "$AGENT/.aerial_src"; mkdir -p "$AGENT/.aerial_src"
cp "$LAKE"/e3_agent.cpp "$LAKE"/e3_agent.hpp "$LAKE"/data_lake.hpp "$AGENT/.aerial_src/"

# ------------------------------------------------------------- 4. trace gen
# A small image whose only job is to run gen_srs_trace and the HuggingFace
# download. It exists because the host Python is too old for the SDK and
# because the dApp image does not carry the ray-tracing stack -- its
# requirements install omits sionna and mitsuba.
#
# libatomic1 and libllvm18 are not optional and not pip-installable. Dr.Jit's
# binary extension links libatomic, and its LLVM (CPU) backend dlopens
# libLLVM.so at runtime. Without them the build succeeds and generation fails
# with a misleading "Python version ... is incompatible" message, or with "the
# LLVM backend is inactive because libLLVM.so could not be found".
STAGE="$SDK/.brev-build"
mkdir -p "$STAGE"
cat > "$STAGE/tracegen" <<'ENTRY'
#!/usr/bin/env bash
set -euo pipefail
cmd="${1:-gen}"; shift || true
case "$cmd" in
  gen)
    # sionna.rt only selects a variant if none is set yet, so the CUDA/OptiX
    # path has to be pre-empted before it is imported. Mitsuba 3.8.0 ships its
    # OptiX kernels as PTX targeting sm_50, which a CUDA 13 driver refuses to
    # load ("Invalid PTX input ... Target architecture invalid", then abort).
    exec python -c '
import sys, runpy
import mitsuba as mi
mi.set_variant("llvm_ad_mono_polarized")
sys.argv = ["gen_srs_trace"] + sys.argv[1:]
runpy.run_module("aerial_isac.pipeline.gen_srs_trace", run_name="__main__")
' "$@" ;;
  ota)
    dest="${1:?usage: ota <dest-dir> [run]}"
    run="${2:-001}"
    # Scoped to one run, and without that run's point-of-view video. The
    # dataset holds nine runs and comes to 141 GB; the stack replays one of
    # them, and of that run needs the trace, the site and the UE map.
    exec hf download nvidia/aerial-isac-srs-iq --repo-type dataset \
         --include "data/aerial-isac-srs-iq-$run/*" --exclude '*.mp4' \
         --local-dir "$dest" ;;
  sh) exec /bin/bash "$@" ;;
  *)  echo "usage: gen <args> | ota <dir> [run] | sh" >&2; exit 2 ;;
esac
ENTRY
cat > "$STAGE/Dockerfile.tracegen" <<'DOCKERFILE'
FROM ubuntu:24.04
ENV DEBIAN_FRONTEND=noninteractive PIP_NO_CACHE_DIR=1 \
    PIP_DISABLE_PIP_VERSION_CHECK=1 VIRTUAL_ENV=/opt/venv PATH=/opt/venv/bin:$PATH
RUN apt-get update \
 && apt-get install -y --no-install-recommends \
        ca-certificates python3.12 python3.12-venv libatomic1 libllvm18 \
 && rm -rf /var/lib/apt/lists/*
RUN python3.12 -m venv "$VIRTUAL_ENV"
WORKDIR /opt/aerial-isac-sdk
COPY requirements.txt ./
RUN pip install -U pip && pip install -r requirements.txt && pip install 'huggingface_hub[cli]'
# README.md, LICENSE and ATTRIBUTION.rst are not documentation here: the
# project's license-files metadata names them, and the editable install fails
# outright if they are absent.
COPY pyproject.toml README.md LICENSE ATTRIBUTION.rst ./
COPY src ./src
RUN pip install --no-deps -e .
# Only the dApp profiles are needed, but they now sit beside the example data
# each belongs to rather than in one config/ tree.
COPY examples/simulation ./examples/simulation
COPY examples/ota ./examples/ota
COPY --chmod=0755 .brev-build/tracegen /usr/local/bin/tracegen
ENTRYPOINT ["/usr/local/bin/tracegen"]
CMD ["gen", "--help"]
DOCKERFILE
isac_step "building the trace generator image" 0 isac_probe_build -- \
    isac_docker_build -f "$STAGE/Dockerfile.tracegen" -t "$GEN_IMG" "$SDK"
rm -rf "$STAGE"

# ----------------------------------------------------------------- 5. build
isac_step "building the E3 agent image" 0 isac_probe_build -- \
    isac_compose_build "$AGENT"

isac_step "building the $DAPP_NAME image" 0 isac_probe_build -- \
    isac_compose_build "$DAPP_DIR"

# Now that the image exists, prove the GPU can actually run its torch build.
# Pass python3 as the command rather than as --entrypoint: the Triton base's
# entrypoint is what enables CUDA forward compatibility, swapping in a newer
# libcuda from /usr/local/cuda/compat when the host driver predates the
# image's CUDA. Overriding the entrypoint skips that and reports a failure on
# hosts where the dApp runs perfectly well -- Brev's L40S image is exactly
# such a host (driver 565.57.01, CUDA 12.7, against a cu130 image).
log "verifying the GPU can run the dApp's torch build"
if ! gpu_check=$(docker run --rm --runtime=nvidia -e NVIDIA_VISIBLE_DEVICES=all \
        "$DAPP_NAME:latest" python3 -c "
import torch
assert torch.cuda.is_available(), 'torch sees no CUDA device'
# A kernel launch is the point: enumerating the device succeeds even when no
# cubin matches its architecture.
torch.zeros(1024, device='cuda').sum().item()
print('GPUOK', torch.cuda.get_device_name(0), torch.cuda.get_device_capability(0))
" 2>&1); then
    log "ERROR: the dApp image cannot use this GPU."
    echo "$gpu_check" | tail -5 | sed 's/^/[isac-setup]   /'
    case "$gpu_check" in
      *"no kernel image"*|*"not compatible"*)
        cap=$(nvidia-smi --query-gpu=compute_cap --format=csv,noheader | head -1)
        log "  This GPU is compute capability $cap, which the image's torch was"
        log "  not built for. Architectures it does carry:"
        # Safe to override the entrypoint here: reading the compiled arch list
        # needs no driver, and it keeps the Triton banner out of the way.
        docker run --rm --entrypoint python3 "$DAPP_NAME:latest" \
            -c "import torch; print(torch.cuda.get_arch_list())" \
            2>/dev/null | sed 's/^/[isac-setup]   /' ;;
      *"driver version is insufficient"*)
        log "  The host driver predates the CUDA runtime in the image." ;;
      *"could not select device driver"*|*"unknown or invalid runtime"*)
        log "  The NVIDIA container runtime is not wired into Docker here." ;;
    esac
    exit 1
fi
log "  $(echo "$gpu_check" | grep '^GPUOK' | sed 's/^GPUOK/GPU ready:/')"

# --------------------------------------------------------- 6. port conflicts
# Both the agent and the dApp have to move together, so the choice is made
# once here and applied to each. isac_ports_pick explains why it fires.
isac_ports_pick
if [ "$REP" != 5555 ]; then
    log "port 5555 is already held; moving E3AP to $REP/$PUB/$SUB"
fi
isac_ports_apply "$DAPP_DIR" "$REP" "$PUB" "$SUB"

# ----------------------------------------------------------- 7. agent config
# Two edits matter beyond the ports. The example ships mode: synth, which runs
# the built-in synthetic feeder and ignores the replay block entirely -- the
# trace is mounted and never read, and the dApp logs "No srs_iq_samples in
# indication" while everything else looks healthy. And feeder_core ships pinned
# to core 12, which fails on any smaller instance with "failed to pin thread to
# core 12: Invalid argument"; -1 disables pinning.
isac_resolve "$DATA_SOURCE"

log "writing agent config for DATA_SOURCE=$DATA_SOURCE"
sed -e "s|^mode:.*|mode: replay|" \
    -e "s|^  rep_port:.*|  rep_port: $REP|" \
    -e "s|^  pub_port:.*|  pub_port: $PUB|" \
    -e "s|^  sub_port:.*|  sub_port: $SUB|" \
    -e "s|^  feeder_core:.*|  feeder_core: -1|" \
    -e "s|^  path:.*|  path: /data/$TRACE|" \
    "$AGENT/config/e3agent-standalone.example.yaml" \
    > "$AGENT/config/e3agent-standalone.brev.yaml"

# The dApp compose mounts ./config, so stage the chosen profile under a fixed
# name and point APP_CONFIG at it. isac_apply_profile also makes the profile
# agree with the generator parameters in workspace/isac.params, which for an
# untouched file means the values validated here.
isac_apply_profile "$DATA_SOURCE" "$SDK/$PROFILE" \
                   "$DAPP_DIR/config/active_app_config.json"

# ------------------------------------------------------------------ 8. data
DATA="$AGENT/data"
log "preparing trace data for DATA_SOURCE=$DATA_SOURCE"
isac_generate "$DATA_SOURCE" "$DATA" \
    || { log "ERROR: $DATA/$TRACE was not produced"; exit 1; }
log "trace ready: $(du -h "$DATA/$TRACE" | cut -f1)"
if [ "$DATA_SOURCE" = ota ]; then
    isac_ota_mark_run || { log "ERROR: run $OTA_RUN left no directory behind"; exit 1; }
fi

# ---------------------------------------------------------- 9. restart policy
isac_write_compose_override "$AGENT" e3agent-standalone
isac_write_compose_override "$DAPP_DIR" "$DAPP_NAME"
isac_write_start_script
ln -sf "$WORK/start_isac.sh" "$HOME/start_isac.sh" 2>/dev/null || true

# Developer tooling, installed beside start_isac.sh for the same reason: only
# workspace/ survives a stop/start, so a copy in $HOME is gone exactly when it
# is needed. Copied rather than symlinked into the SDK checkout so it survives
# someone re-cloning or deleting that tree.
if [ -f "$HERE/reconfigure_isac.sh" ] && [ -f "$HERE/isac_lib.sh" ]; then
    install -m 755 "$HERE/reconfigure_isac.sh" "$HERE/isac_lib.sh" "$WORK/"
    log "installed $WORK/reconfigure_isac.sh"
    log "simulation parameters: $ISAC_PARAMS"
else
    log "note: reconfigure_isac.sh was not alongside this script, so this"
    log "  instance cannot be reconfigured in place. Deploy via"
    log "  bootstrap_isac.sh to get it, or copy brev/ from the SDK into $WORK."
fi

# ---------------------------------------------------------------- 10. launch
log "starting the stack"
bash "$WORK/start_isac.sh" >/dev/null

# A misconfigured agent still starts, still serves E3AP and still looks healthy
# in docker ps -- it just feeds synthetic slots with no IQ, so the maps stay
# empty. Confirm real traffic rather than mere liveness. Poll, because Triton
# needs well over a minute to load its model.
# Poll on the dApp emitting maps rather than on the agent replaying. Replay
# starts within a second of the agent booting, while Triton needs a minute or
# more to load its model, so breaking on "replay:" reports success before the
# DSP has produced anything and the dsp line below is then silently skipped.
isac_wait_for "waiting for Triton and the first maps" 90 60 5 -- \
    isac_logs_have "$DAPP_NAME" "EMIT" || true

# Emitted maps are the end-to-end proof: the dApp cannot produce them without
# I/Q arriving over shared memory. Report replay separately but never treat its
# absence as failure here -- the agent writes a "replay:" line only when a pass
# completes, which for the 33k-record OTA trace takes ~17 s and routinely lands
# after the first maps appear.
if isac_logs_have "$DAPP_NAME" "EMIT"; then
    log "dsp confirmed: $(docker logs "$DAPP_NAME" 2>&1 |
                          grep 'EMIT' | tail -1 | sed 's/.*EMIT  *//')"
    if isac_logs_have e3agent-standalone "replay:"; then
        log "replay confirmed: $(docker logs e3agent-standalone 2>&1 |
                                 grep 'replay:' | tail -1 | sed 's/.*replay: //')"
    fi
else
    log "WARNING: no range-Doppler maps were emitted."
    if ! isac_logs_have e3agent-standalone "replay:"; then
        log "  The agent is not replaying the trace. Check that $AGENT/config/e3agent-standalone.brev.yaml"
        log "  has mode: replay -- setting replay.path alone is not enough."
    elif isac_logs_have "$DAPP_NAME" "No srs_iq_samples"; then
        log "  Indications are arriving without I/Q samples. The usual cause"
        log "  is an agent/dApp version mismatch; RAN must be $RAN_VERSION."
    fi
fi

log "done in $(isac_hms $SECONDS): DAPP=$DAPP DATA_SOURCE=$DATA_SOURCE profile=$PROFILE E3AP=$REP/$PUB/$SUB"
log "visualizer on port 5001; re-run $WORK/start_isac.sh if the stack is down"
