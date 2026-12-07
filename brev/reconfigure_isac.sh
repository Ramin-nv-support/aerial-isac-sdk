#!/usr/bin/env bash
# Reconfigure a running ISAC deployment in place: its data source, the dataset
# run it replays, or the dApp it runs.
#
#   reconfigure_isac.sh [options] [<source>]
#   reconfigure_isac.sh --show-params
#
# Options:
#   --dapp 001|002  move the instance to the other dApp, building that image
#                   the first time. 001 is bistatic: one UE, a range-Doppler
#                   map and a power-delay profile. 002 is multistatic: a map
#                   and CFAR detections per UE, fused into tracks on a site
#                   plan.
#   --run NNN       which recorded run to replay, 001 to 009. Written to
#                   isac.params, where it stays.
#   --force         regenerate the trace even if it is already on disk
#   --no-verify     return without waiting for the first maps
#   --show-params   print the simulation parameters and exit
#
# Sources: synth | sionna | sionna-traj | ota. Omit it to keep whichever the
# instance is already replaying. A dApp 002 deployment accepts only ota, since
# it tracks every UE in the cell and the generator produces one.
#
# Dataset runs, for ota. Only the chosen one is downloaded; the nine together
# are 141 GB. The current choice lives in ~/workspace/isac.params as OTA_RUN,
# and --run changes it.
#
#   run  fetched  scene                                     dApp
#   001  10.6 GB  Scene A: one UE, with people and a car    001 only
#   002  16.0 GB  Scene B: four UEs and one O-RU around     001 or 002
#   003  15.6 GB           a marked area
#   004  16.7 GB
#   005  27.9 GB
#   006  12.4 GB
#   007  13.3 GB
#   008  16.7 GB
#   009  10.9 GB
#
# dApp 002 places every UE on a site plan, so it needs the four-UE Scene B
# runs and refuses 001. dApp 001 senses with one UE and runs on any of them,
# and on the simulated sources too. Every run ships the network.json and
# ue_map.csv dApp 002 tracks with. What each one holds is on the dataset card:
# https://huggingface.co/datasets/nvidia/aerial-isac-srs-iq
#
# Only a dApp change builds anything, and only the first time: after the
# Launchable's setup script has run, the instance still holds the trace
# generator image, the SDK checkout and both Compose stacks, so the rest is
# producing a trace, repointing config and restarting. A source or run whose
# trace is already on disk switches without regenerating anything.
#
# Simulation parameters live in ~/workspace/isac.params. Edit a value there and
# re-run with --force to rebuild the trace; the DSP profile is kept in step
# automatically, which editing the generator by hand would not do.
#
# Costs, measured on an L40S: sionna ~2 min, sionna-traj ~2 min 16 s, ota
# 2 to 7 min to download depending on the run, nothing at all if the trace is
# already there, and roughly 4 min for a dApp image that has not been built on
# this instance yet. On top of that every change pays a restart, which is
# dominated by Triton reloading its model -- expect a minute or two before the
# first maps appear.
#
# HF_TOKEN is read from the environment if the OTA dataset is ever gated. Brev
# launch parameters are not available in an SSH session, so export it yourself.
set -euo pipefail

WORK="$HOME/workspace"
SDK="$WORK/aerial-isac-sdk"
RAN="$WORK/aerial-cuda-accelerated-ran"
AGENT="$RAN/cuPHY-CP/e3agent-standalone"
DATA="$AGENT/data"
YAML="$AGENT/config/e3agent-standalone.brev.yaml"
GEN_IMG=isac-tracegen:local

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
# shellcheck source=isac_lib.sh
. "$HERE/isac_lib.sh"

log() { echo "[isac-reconfig] $*"; }

force=0
verify=1
src=""
want_dapp=""
want_run=""
while [ $# -gt 0 ]; do
    case "$1" in
        --force)     force=1 ;;
        --no-verify) verify=0 ;;
        --dapp)      [ $# -ge 2 ] || { log "--dapp needs 001 or 002"; exit 2; }
                     want_dapp="$2"; shift ;;
        --dapp=*)    want_dapp="${1#*=}" ;;
        --run)       [ $# -ge 2 ] || { log "--run needs a run number"; exit 2; }
                     want_run="$2"; shift ;;
        --run=*)     want_run="${1#*=}" ;;
        --show-params)
            isac_params_show
            echo
            echo "  edit $ISAC_PARAMS, then: $(basename "$0") --force <source>"
            exit 0 ;;
        -h|--help)
            # The header block, however long it happens to be.
            awk 'NR>1 && /^#/ {sub(/^# ?/, ""); print; next} NR>1 {exit}' "$0"
            exit 0 ;;
        -*) log "unknown option: $1"; exit 2 ;;
        *)  src="$1" ;;
    esac
    shift
done

# Fail on a half-provisioned instance before touching any config, rather than
# leaving the stack pointing at a trace that was never produced. The dApp
# directory is checked further down, once which dApp is known.
for p in "$YAML" "$AGENT" "$SDK" "$WORK/start_isac.sh"; do
    [ -e "$p" ] || { log "ERROR: $p is missing -- was the setup script run?"; exit 1; }
done
if ! docker image inspect "$GEN_IMG" >/dev/null 2>&1; then
    log "ERROR: the $GEN_IMG image is gone, so no trace can be generated."
    log "  Re-run the setup script to rebuild it."
    exit 1
fi

[ -z "$want_run" ] || isac_params_set_run "$want_run" || exit 1

# What the instance is replaying now, which is also the default for anything
# not named on the command line. The field carries a trailing comment in the
# shipped example, so take the first word rather than the rest of the line.
current=$(sed -n 's|^  path: */data/||p' "$YAML" | head -1 | awk '{print $1}')
from_dapp=$ISAC_DAPP
to_dapp=${want_dapp:-$ISAC_DAPP}
case "$to_dapp" in
    1|001) to_dapp=001 ;;
    2|002) to_dapp=002 ;;
    *)  log "ERROR: --dapp takes 001 or 002, not '$to_dapp'"; exit 1 ;;
esac

src_given=1
if [ -z "$src" ]; then
    src_given=0
    src=$(isac_source_of_trace "$current") || {
        log "ERROR: cannot tell which source produced '$current', so there is"
        log "  no default to keep. Name one: $(isac_dapp_sources "$to_dapp")"
        exit 1; }
fi
case " synth sionna sionna-traj ota " in
    *" $src "*) ;;
    *)  log "ERROR: '$src' is not a data source. Choose from:"
        log "  $(isac_dapp_sources "$to_dapp")"
        exit 1 ;;
esac

isac_params_load || exit 1
if ! isac_dapp_check "$to_dapp" "$src" "$OTA_RUN"; then
    # The combination is wrong, but it may not be the part that was typed:
    # with no source on the command line the deployed one is kept, so say so
    # before suggesting a replacement for it.
    self=$(basename "$0")
    if [ "$src_given" -eq 0 ]; then
        log "  You named no source, so the one this instance is already"
        log "  replaying was kept -- that is where '$src' came from."
    fi
    if [ "$to_dapp" = 002 ]; then
        log "  Try:  $self --dapp 002 --run 009 ota"
    else
        log "  Try:  $self --dapp $to_dapp <source>"
    fi
    log "  $self --help lists the dataset runs and what each one holds."
    exit 1
fi

# Adopt the target dApp before resolving, so that TRACE and PROFILE, and the
# compose directory and container name that go with them, all describe where
# the instance is going rather than where it has been. isac_stack_down takes
# both dApps' containers down by name, so nothing needs the old directory.
dapp_changed=0
if [ "$to_dapp" != "$from_dapp" ]; then
    dapp_changed=1
    isac_dapp_set "$to_dapp"
fi
isac_resolve "$src" || exit 1

for p in "$DAPP_DIR" "$SDK/$PROFILE"; do
    [ -e "$p" ] || { log "ERROR: $p is missing -- was the setup script run?"; exit 1; }
done

if [ "$dapp_changed" -eq 1 ]; then
    log "moving from dApp $from_dapp to $to_dapp"
fi
log "current trace: ${current:-unknown}   requested: $TRACE ($src)"

# Build before anything is taken down: an image that has never been built on
# this instance takes minutes, and there is no reason to be off the air for
# them. Compose reuses the existing image when it is already there.
if ! docker image inspect "$DAPP_NAME:latest" >/dev/null 2>&1; then
    log "the $DAPP_NAME image has not been built on this instance yet"
    isac_step "building the $DAPP_NAME image" 0 isac_probe_build -- \
        isac_compose_build "$DAPP_DIR"
fi

# The arriving dApp has to talk to the agent that is already running, so take
# the ports from the agent's own config rather than probing for a free one:
# where 5555 was held at deploy time the agent is now itself the reason 15555
# looks busy, and probing would move only one side of a pair that has to agree.
if [ "$dapp_changed" -eq 1 ]; then
    isac_ports_read "$YAML" || {
        log "ERROR: no rep/pub/sub ports in $YAML -- not guessing at them"; exit 1; }
    log "pointing $DAPP_NAME at E3AP $REP/$PUB/$SUB"
    isac_ports_apply "$DAPP_DIR" "$REP" "$PUB" "$SUB"
    isac_write_compose_override "$DAPP_DIR" "$DAPP_NAME"
fi

[ "$force" -eq 1 ] && rm -f "$DATA/$TRACE"

# dApp 002 mounts the run directory for the site and UE map the dataset ships
# with each run, so a cached trace is only reusable while that directory is
# still beside it. Dropping the trace is what makes isac_generate fetch both.
if [ "$ISAC_DAPP" = 002 ] && [ -s "$DATA/$TRACE" ]; then
    rundir="$(isac_ota_run_dir)"
    if [ ! -f "$rundir/network.json" ] || [ ! -f "$rundir/ue_map.csv" ]; then
        log "run $OTA_RUN has no site or UE map on disk; fetching it again"
        rm -f "$DATA/$TRACE"
    fi
fi

if [ -s "$DATA/$TRACE" ]; then
    log "reusing $DATA/$TRACE ($(du -h "$DATA/$TRACE" | cut -f1)); --force to rebuild"
else
    if ! isac_generate "$src" "$DATA"; then
        log "ERROR: $DATA/$TRACE was not produced"
        exit 1
    fi
    log "trace ready: $(du -h "$DATA/$TRACE" | cut -f1)"
fi
if [ "$src" = ota ]; then
    isac_ota_mark_run || { log "ERROR: run $OTA_RUN has no directory on disk"; exit 1; }
fi

# Edit the existing config rather than regenerating it from the example: the
# E3AP ports were resolved at deploy time (DCGM holds 5555, so they may have
# been shifted to 15555/15556/15557) and the dApp's own e3_config.json already
# points at whatever was chosen. Rewriting from the example would silently
# reset them and the dApp would wait on the wrong port forever.
log "repointing the agent at /data/$TRACE"
tmp="$(mktemp)"
sed "s|^  path:.*|  path: /data/$TRACE|" "$YAML" > "$tmp"
grep -q "^  path: /data/$TRACE\$" "$tmp" || {
    log "ERROR: no 'path:' line in $YAML -- not overwriting it"; rm -f "$tmp"; exit 1; }
mv "$tmp" "$YAML"

# Reinstalled every run, and made to agree with the parameters the trace was
# generated with. Hand edits to active_app_config.json do not survive this;
# put them in isac.params, which does.
log "activating profile $PROFILE"
isac_apply_profile "$src" "$SDK/$PROFILE" \
                   "$DAPP_DIR/config/active_app_config.json"

# Only on a dApp change: the script names the compose directory, the container
# and -- for 002 -- the run directory to mount, and none of those depend on the
# data source. Rewriting it on every switch would also quietly discard whatever
# someone had edited into it.
if [ "$dapp_changed" -eq 1 ]; then
    isac_write_start_script
fi

# Both containers have to go down. Compose will not recreate a service just
# because a mounted config file changed, and the dApp joins the agent's IPC
# namespace by container name, so a replaced agent leaves the dApp attached to
# a namespace that no longer exists. By name rather than through compose,
# because on a dApp change the container to stop was brought up from a
# directory this script is no longer pointing at.
log "restarting the stack"
isac_stack_down
bash "$WORK/start_isac.sh" >/dev/null

if [ "$verify" -eq 0 ]; then
    log "done: dApp $ISAC_DAPP, $src -> /data/$TRACE, profile $PROFILE (not verified)"
    exit 0
fi

# Liveness proves nothing here: a stack pointed at the wrong trace still starts
# and still looks healthy in docker ps. Emitted maps are the end-to-end proof,
# since the dApp cannot produce them without I/Q arriving over shared memory.
isac_wait_for "waiting for the first maps" 90 60 5 -- \
    isac_logs_have "$DAPP_NAME" "EMIT" || true

if isac_logs_have "$DAPP_NAME" "EMIT"; then
    log "dsp confirmed: $(docker logs "$DAPP_NAME" 2>&1 |
                          grep 'EMIT' | tail -1 | sed 's/.*EMIT  *//')"
    log "done: dApp $ISAC_DAPP, $src -> /data/$TRACE, profile $PROFILE"
    log "visualizer on port 5001"
else
    log "WARNING: no maps were emitted."
    log "  docker logs $DAPP_NAME | tail -40"
    log "  docker logs e3agent-standalone | tail -40"
    exit 1
fi
