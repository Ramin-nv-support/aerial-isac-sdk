#!/bin/bash
# Shared data-source and parameter handling for the ISAC Brev deployment.
#
# Sourced by setup_isac_source.sh at deploy time and by reconfigure_isac.sh
# afterwards. Both go through the same table so that a source switched on a
# running instance produces exactly the trace a fresh deployment of that source
# would -- the generator arguments live here and nowhere else.
#
# Callers must have set GEN_IMG, WORK and SDK.

# Diagnostics go through the caller's log(), so they carry whichever tag that
# script uses and sit in sequence with the rest of its output. This is only a
# fallback for anything that sources the library without one.
declare -F log >/dev/null || log() { echo "[isac] $*"; }

# The sources this deployment accepts, narrowed to the deployed dApp's by
# isac_dapp_vars below.
ISAC_SOURCES="synth sionna sionna-traj ota"
ISAC_PARAMS="${ISAC_PARAMS:-$WORK/isac.params}"

# Every parameter the file is expected to define. Names only -- the values live
# in the file itself, which is the one place to edit them.
ISAC_PARAM_NAMES="SLOT_RATE_HZ CARRIER_HZ SCS_HZ RX_ROWS RX_COLS N_SYM_BUF
    SEQUENCE_ID CONFIG_IDX COMB_SIZE COMB_OFFSET CYCLIC_SHIFT BAND_START_SC
    SIONNA_NUM_SLOTS SIONNA_UE_XYZ SIONNA_RU_XYZ SIONNA_TARGET_XYZ
    SIONNA_TARGET_VEL SIONNA_TARGET_SCALE SIONNA_SCENE SIONNA_EXTRA
    TRAJ_SCENE TRAJ_UE_XYZ TRAJ_RU_XYZ TRAJ_WAYPOINTS TRAJ_SPEEDS
    TRAJ_TARGET_SCALE TRAJ_SLOTS_PER_SOLVE TRAJ_EXTRA
    SYNTH_NUM_SLOTS SYNTH_N_RX SYNTH_TARGET_RANGE SYNTH_TARGET_VELOCITY
    SYNTH_EXTRA OTA_RUN PROFILE_RANGE_MAX_M PROFILE_RD_DB_FLOOR
    PROFILE_WINDOW_SIZE"

# ------------------------------------------------------------------- dApp
# Which dApp this instance runs. 001 is bistatic: one UE, one O-RU, a
# range-Doppler map and a power-delay profile. 002 is multistatic: a map and
# CFAR detections for every UE in the cell, fused into tracks on a site plan.
#
# Recorded at deploy time rather than detected, because nothing in the tree
# reveals it afterwards and reconfigure_isac.sh needs the compose directory,
# the container name and the profile that go with it.
ISAC_DAPP_FILE="${ISAC_DAPP_FILE:-$WORK/isac.dapp}"

# 002 reads every UE's SRS out of the telemetry and places them on a site, so
# it needs a trace with several UEs and a site file to place them on. Only the
# recorded dataset has either: the generator produces one UE and no geometry.
isac_dapp_sources() {
    case "$1" in
        002) echo "ota" ;;
        *)   echo "synth sionna sionna-traj ota" ;;
    esac
}

isac_dapp_vars() {
    DAPP_NAME="isac-dapp-$ISAC_DAPP"
    DAPP_DIR="$SDK/dapps/$DAPP_NAME"
    ISAC_SOURCES=$(isac_dapp_sources "$ISAC_DAPP")
}

# Record the choice and adopt it: the setup script at deploy time, and
# reconfigure_isac.sh whenever it moves an instance to the other dApp.
isac_dapp_set() {
    ISAC_DAPP="$1"
    mkdir -p "$(dirname "$ISAC_DAPP_FILE")"
    printf '%s\n' "$ISAC_DAPP" > "$ISAC_DAPP_FILE"
    isac_dapp_vars
}

# Adopt the recorded choice. An instance deployed before dApp 002 existed has
# no file, and ran 001.
isac_dapp_load() {
    ISAC_DAPP=$(cat "$ISAC_DAPP_FILE" 2>/dev/null) || ISAC_DAPP=001
    case "$ISAC_DAPP" in 001|002) ;; *) ISAC_DAPP=001 ;; esac
    isac_dapp_vars
}

# Done on the way in so that DAPP_DIR, DAPP_NAME and ISAC_SOURCES are never
# unset. The setup script overrides it with isac_dapp_set once it has read its
# launch parameter.
isac_dapp_load

# Whether a dApp will work with a source and a run. The one place these rules
# live, so that a deployment and a later reconfiguration refuse the same
# combinations for the same reasons.
#
# This says why, and stops there. What to do instead is the caller's to print,
# because it differs: a deployment sets launch parameters and a reconfiguration
# passes flags, and telling someone to set DATA_SOURCE when they are holding a
# command line helps nobody.
isac_dapp_check() {                 # <dapp> <source> [run]
    local dapp=$1 src=$2 run=${3:-}
    case " $(isac_dapp_sources "$dapp") " in
        *" $src "*) ;;
        *)  log "ERROR: dApp $dapp places every UE in the cell on a site plan, so"
            log "  it needs a trace holding several UEs and a site file to place"
            log "  them on. Only the recorded dataset has either -- every"
            log "  simulated source produces one UE and no geometry -- so"
            log "  '$src' cannot drive it."
            return 1 ;;
    esac
    if [ "$dapp" = 002 ] && [ "$src" = ota ] && [ "$run" = 001 ]; then
        log "ERROR: dataset run $run is Scene A, which recorded a single UE."
        log "  dApp $dapp needs the four-UE Scene B runs, 002 to 009."
        return 1
    fi
    return 0
}

# ------------------------------------------------------- deployment shape
# The parts of a deployment that depend on which dApp is running. A first
# deployment writes them from the setup script and a reconfiguration rewrites
# them for the other dApp, so they live here rather than inline in either.
#
# These need AGENT set as well as WORK and SDK.

# Managed GPU hosts run NVIDIA DCGM, whose nv-hostengine binds 5555 -- the same
# port the agent wants for E3AP REP. The agent would exit with "Failed to
# initialize E3 sockets: Address already in use". Both sides have to move
# together or the dApp waits on the old port forever. Brev's images do run
# DCGM, so this fires in practice.
isac_ports_pick() {                 # sets REP PUB SUB
    REP=5555; PUB=5556; SUB=5557
    if ss -ltn 2>/dev/null | grep -qE ':5555\b'; then
        REP=15555; PUB=15556; SUB=15557
    fi
}

# Read back what a deployment settled on. A reconfiguration must not pick
# ports afresh: the agent is already configured, and on a host where 5555 is
# held the running agent is itself the reason 15555 now looks busy too.
isac_ports_read() {                 # <agent yaml>; sets REP PUB SUB
    REP=$(sed -n 's/^  rep_port: *//p' "$1" 2>/dev/null | head -1)
    PUB=$(sed -n 's/^  pub_port: *//p' "$1" 2>/dev/null | head -1)
    SUB=$(sed -n 's/^  sub_port: *//p' "$1" 2>/dev/null | head -1)
    case "${REP}-${PUB}-${SUB}" in
        *[!0-9-]*|*--*|-*|*-) return 1 ;;
    esac
    return 0
}

isac_ports_apply() {                # <dapp dir> <rep> <pub> <sub>
    # Host python3 is only editing JSON here, so 3.10 is fine.
    python3 - "$1/config/e3_config.json" "$2" "$3" "$4" <<'PY'
import json, pathlib, sys
p = pathlib.Path(sys.argv[1])
rep, pub, sub = (int(x) for x in sys.argv[2:5])
c = json.loads(p.read_text())
for a in c["e3_manager"]["e3_agents"]:
    if a["name"] == "NVIDIA_L1":
        a["agent_rep_port"], a["agent_pub_port"], a["agent_sub_port"] = rep, pub, sub
p.write_text(json.dumps(c, indent=2) + "\n")
PY
}

# Both shipped compose files leave containers stopped after a reboot (the agent
# sets restart: "no"). Brev does not re-run the setup script on restart, so
# without an override a stopped-and-resumed instance comes back with nothing
# running. compose.override.yml is merged automatically, which leaves the SDK's
# own files untouched.
isac_write_compose_override() {     # <dir> <service>
    cat > "$1/compose.override.yml" <<EOF
services:
  $2:
    restart: unless-stopped
EOF
}

# Keep the start script under workspace/: only that path survives a stop/start
# on Brev, so a copy in $HOME would be gone exactly when it is needed.
# restart_script.sh is deliberately not used -- it rebuilds the image.
isac_write_start_script() {         # uses WORK, AGENT, DAPP_DIR, DAPP_NAME
    local run_mount=""
    # dApp 002 mounts the dataset run for the site and UE map it tracks with.
    # The path is read from a file rather than written in here, so that
    # changing the run does not leave the stack mounting the one before.
    if [ "${ISAC_DAPP:-001}" = 002 ]; then
        run_mount="export ISAC_RUN_DIR=\"\$(cat '$WORK/ota/run.path')\""
    fi
    cat > "$WORK/start_isac.sh" <<EOF
#!/usr/bin/env bash
# Bring the ISAC stack up. The dApp joins the agent's IPC namespace, so the
# agent must be running first.
#
# Written by the ISAC setup script. Rewritten whenever the dApp changes, so
# edit reconfigure_isac.sh rather than this file.
set -euo pipefail

cd "$AGENT"
E3SA_CONFIG=config/e3agent-standalone.brev.yaml docker compose up -d
sleep 5

$run_mount
cd "$DAPP_DIR"
IPC_MODE=container:e3agent-standalone \\
APP_CONFIG=/opt/src/applications/$DAPP_NAME/config/active_app_config.json \\
  docker compose up -d
docker compose ps
EOF
    chmod +x "$WORK/start_isac.sh"
}

# Take a deployment's stack down by container name rather than through
# compose. The compose files live in trees these scripts replace, and after a
# dApp change the directory that brought a container up is no longer the one
# the caller is standing in.
isac_stack_down() {
    local c
    for c in isac-dapp-001 isac-dapp-002 e3agent-standalone; do
        if [ -n "$(docker ps -aq -f "name=^${c}\$" 2>/dev/null)" ]; then
            docker rm -f "$c" >/dev/null 2>&1 || true
        fi
    done
}

# Map a data source, and the deployed dApp, to a trace file and a DSP profile,
# in TRACE and PROFILE. PROFILE is a path relative to the SDK root; the SDK
# keeps the profiles in the example directory of the data each belongs to,
# rather than in one config/ tree.
#
# None of them is interchangeable with another. dApp 001's OTA profile differs
# from its simulation one in window_stride, svd_num_clutter, range_max_m,
# carrier_freq_hz, slot_rate_hz and timing-advance correction, so a trace
# replayed under the wrong one runs happily and produces meaningless maps, and
# dApp 002's is a different shape again -- its own DSP block, with tracking and
# a site.
#
# synth and sionna deliberately use different file names even though they share
# a profile: reconfigure_isac.sh treats an existing trace as reusable, which
# would otherwise hand a cached synth trace to sionna.
ISAC_PROFILE_SIM=examples/simulation/dapp-001-trace-replay.json
ISAC_PROFILE_OTA=examples/ota/dapp-001-trace-replay.json
ISAC_PROFILE_OTA_002=examples/ota/dapp-002-trace-replay.json
isac_resolve() {
    case "$1" in
        ota)          TRACE=;                PROFILE=$ISAC_PROFILE_OTA ;;
        sionna-traj)  TRACE=sf-traj.trace;   PROFILE=$ISAC_PROFILE_SIM ;;
        sionna)       TRACE=sim_srs.trace;   PROFILE=$ISAC_PROFILE_SIM ;;
        synth)        TRACE=synth_srs.trace; PROFILE=$ISAC_PROFILE_SIM ;;
        *) return 1 ;;
    esac
    if [ "$1" = ota ]; then
        # The run number is part of the file name because the nine runs are
        # nine different traces. Without it, switching runs would find the
        # previous one on disk and reuse it as this one.
        isac_params_load || return 1
        case "$OTA_RUN" in
            [0-9][0-9][0-9]) ;;
            *)  echo "ERROR: OTA_RUN='$OTA_RUN' in $ISAC_PARAMS is not a" >&2
                echo "       three-digit dataset run number, such as 004." >&2
                return 1 ;;
        esac
        TRACE="srs_iq-$OTA_RUN.trace"
    fi
    # dApp 002 has its own profile: different DSP block, different keys, and
    # the tracking and site settings dApp 001 has no use for.
    [ "${ISAC_DAPP:-001}" = 002 ] && PROFILE=$ISAC_PROFILE_OTA_002
    return 0
}

# isac_resolve backwards: which source produced the trace a deployment is
# currently replaying. Lets a reconfiguration change the dApp or the run
# without being told again which source to keep.
isac_source_of_trace() {            # <trace file name>
    case "$1" in
        srs_iq-*.trace)  echo ota ;;
        sf-traj.trace)   echo sionna-traj ;;
        sim_srs.trace)   echo sionna ;;
        synth_srs.trace) echo synth ;;
        *) return 1 ;;
    esac
}

# Approximate download size of each dataset run, GB, from the HuggingFace API.
# Only the run that will be replayed is fetched; all nine come to 141 GB.
isac_ota_run_gb() {
    case "$1" in
        001) echo 11 ;; 002) echo 16 ;; 003) echo 16 ;;
        004) echo 17 ;; 005) echo 28 ;; 006) echo 13 ;;
        007) echo 13 ;; 008) echo 17 ;; 009) echo 11 ;;
        *)   echo 20 ;;
    esac
}

# Where a downloaded run lands. The trace is moved out of it into the agent's
# data directory, but the run directory stays: dApp 002 mounts it for the site
# and UE map the dataset ships with each run.
isac_ota_run_dir() { echo "$WORK/ota/data/aerial-isac-srs-iq-${1:-$OTA_RUN}"; }

# Name the run directory the stack should mount, for start_isac.sh to read.
# A file rather than a path baked into that script at deploy time, so that
# changing OTA_RUN does not leave it mounting the run before it.
isac_ota_mark_run() {
    local dir; dir="$(isac_ota_run_dir)"
    [ -d "$dir" ] || return 1
    printf '%s\n' "$dir" > "$WORK/ota/run.path"
}

# Reference durations for the data step, measured on an L40S. They only pace
# the progress bar; nothing depends on them being exact, and the OTA download
# in particular varies with the network and with the run.
isac_expect_seconds() {
    case "$1" in
        ota)         echo $(( $(isac_ota_run_gb "${OTA_RUN:-001}") * 14 )) ;;
        sionna-traj) echo 140 ;;
        sionna)      echo 120 ;;
        *)           echo 30  ;;
    esac
}

# What the data step is actually doing, for the progress line. The generator
# offers nothing to measure along the way -- it solves the whole channel before
# writing anything -- so these steps are paced by the durations above, except
# the one that reports its own solve count (see isac_probe_sionna).
isac_step_label() {
    case "$1" in
        synth)       echo "synthesising the trace" ;;
        sionna)      echo "ray tracing the single-target scene" ;;
        sionna-traj) echo "ray tracing the ${TRAJ_SCENE:-trajectory} scene, 4.0 GB" ;;
        *)           echo "generating the trace" ;;
    esac
}

# The shipped parameter file, as text. The values are the ones the validated
# deployment used, so an untouched file reproduces it exactly.
isac_params_template() {
    cat <<'PARAMS'
# Simulation parameters for the ISAC dApp on Brev.
#
# Edit a value, then regenerate the trace it belongs to:
#     ~/workspace/reconfigure_isac.sh --force sionna
#
# Change values, do not delete lines: every name below is required. Delete the
# whole file to get these defaults back. As shipped this reproduces the
# validated deployment exactly. Edits survive an upgrade: a newer deployment
# appends whole sections it is missing and leaves the rest alone.
#
# The radio block is mirrored into the dApp's DSP profile automatically, so the
# trace and the processing cannot disagree. That is the point of this file:
# editing the generator alone yields a stack that comes up healthy and produces
# wrong maps. Does not apply to ota, whose radio configuration comes from the
# recording rather than from here.

# ---- radio: mirrored into the DSP profile -----------------------------------
SLOT_RATE_HZ=2000           # SRS slots per second; sets the Doppler axis
CARRIER_HZ=3.75e9           # carrier frequency, Hz; with SLOT_RATE_HZ sets
                            #   the velocity each Doppler bin stands for
SCS_HZ=30000                # subcarrier spacing, Hz; sets the range extent
RX_ROWS=2                   # RU array rows    ) their product becomes n_ant
RX_COLS=2                   # RU array columns )
N_SYM_BUF=6                 # OFDM symbols in the SRS grid buffer
SEQUENCE_ID=40              # SRS base sequence; the receiver despreads with
                            #   this one exactly, so both ends must agree
CONFIG_IDX=61               # SRS bandwidth c_SRS; with COMB_SIZE sets the
COMB_SIZE=2                 #   comb width, M_SRS[c_SRS] * 12 / comb tones
COMB_OFFSET=0               # which comb tone the pilot sits on
CYCLIC_SHIFT=0              # SRS cyclic shift; separates UEs sharing a comb
BAND_START_SC=0             # first subcarrier of the SRS band

# ---- sionna: one target crossing an empty scene -----------------------------
SIONNA_NUM_SLOTS=400            # SRS slots to generate; the trace length
SIONNA_UE_XYZ="0 0 10"          # transmitter position x y z, m
SIONNA_RU_XYZ="50 0 10"         # receiver position x y z, m; the two of them
                                #   fix the bistatic baseline
SIONNA_TARGET_XYZ="30 20 5"     # target centre x y z, m; keep within
                                #   PROFILE_RANGE_MAX_M or it will not appear
SIONNA_TARGET_VEL="0 10 0"      # target velocity vx vy vz, m/s
SIONNA_TARGET_SCALE=3           # target sphere radius, m
SIONNA_SCENE=""                 # empty = no scene geometry
SIONNA_EXTRA=""                 # any other gen flag, passed through verbatim

# ---- sionna-traj: target walking a waypoint path ----------------------------
TRAJ_SCENE=san_francisco        # built-in scene name; "" for empty space.
                                #   Its buildings put the positions below in
                                #   a street, so move them together or not
                                #   at all
TRAJ_UE_XYZ="227.65 -95.49 40"  # transmitter position x y z, m
TRAJ_RU_XYZ="184.35 -70.49 40"  # receiver position x y z, m
TRAJ_WAYPOINTS="191.67 -97.81 40  211.67 -63.17 40"   # N+1 xyz points, m
TRAJ_SPEEDS="6"                                       # N speeds, m/s, one
                                                      #   per path segment
TRAJ_TARGET_SCALE=3             # target sphere radius, m
TRAJ_SLOTS_PER_SOLVE=200        # ray-trace solves are batched this many slots
TRAJ_EXTRA=""                   # any other gen flag, passed through verbatim
# Record count comes from the path, not a slot count: 40 m at 6 m/s at 2 kHz is
# 13,333 records and about 4 GiB on disk. Lengthening the path or lowering the
# speed grows the file in proportion.

# ---- synth: analytic stub, no ray tracing -----------------------------------
SYNTH_NUM_SLOTS=400             # SRS slots to generate; the trace length
SYNTH_N_RX=4                    # becomes n_ant for this source
SYNTH_TARGET_RANGE=6            # mover bistatic range, m. No geometry here:
                                #   the range and rate are written down
                                #   rather than derived from positions
SYNTH_TARGET_VELOCITY=1.0       # mover bistatic path rate dR/dt, m/s
SYNTH_EXTRA=""                  # any other gen flag, passed through verbatim

# ---- ota: which recorded run to replay --------------------------------------
OTA_RUN=001                     # dataset run, 001 to 009. Only this one is
                                #   downloaded: the nine together are 141 GB.
                                #   001 is Scene A, one UE, and is the run
                                #   dApp 001 is configured for. 002 to 009 are
                                #   Scene B, four UEs, for dApp 002

# ---- DSP profile: empty means leave the profile's own value alone -----------
# These are not derived from the generator, so they are not mirrored. They
# decide whether a change is visible at all: a target beyond range_max_m does
# not appear, and one below rd_db_floor is present but invisible.
PROFILE_RANGE_MAX_M=""          # simulation ships 150.0, OTA ships 40.0
PROFILE_RD_DB_FLOOR=""          # simulation ships -40.0, OTA ships -30.0
PROFILE_WINDOW_SIZE=""          # slow-time window; stride follows it
PARAMS
}

# Write the parameter file, if it is not already there. An existing one is left
# alone except for whole sections it does not have at all.
#
# Appending rather than rewriting matters because this file exists to be edited:
# a deployment that gains a data source would otherwise fail the strict check in
# isac_params_load until someone deleted the file, taking their edits with it.
# Sections are appended whole, comments included, so an upgraded file reads the
# same as a fresh one.
#
# Only sections with none of their names present are appended, which is what an
# upgrade looks like. A section with a hole in it is someone having deleted a
# line, and that still fails the check in isac_params_load rather than being
# quietly reverted to a default they may have meant to change.
isac_params_init() {
    mkdir -p "$(dirname "$ISAC_PARAMS")"
    if [ ! -f "$ISAC_PARAMS" ]; then
        isac_params_template > "$ISAC_PARAMS"
        chmod 644 "$ISAC_PARAMS"
        return 0
    fi

    local tmpl; tmpl=$(mktemp)
    isac_params_template > "$tmpl"
    local sec names n have added=0
    # Each "# ---- " banner begins a section and the next one ends it.
    for sec in $(grep -n '^# ---- ' "$tmpl" | cut -d: -f1); do
        names=$(awk -v s="$sec" 'NR > s && /^# ---- / { exit }
                                 NR >= s && /^[A-Z][A-Z0-9_]*=/ {
                                     sub(/=.*/, ""); print }' "$tmpl")
        [ -n "$names" ] || continue
        have=0
        for n in $names; do
            grep -q "^$n=" "$ISAC_PARAMS" && { have=1; break; }
        done
        [ "$have" -eq 1 ] && continue
        { echo
          awk -v s="$sec" 'NR > s && /^# ---- / { exit } NR >= s' "$tmpl"
        } >> "$ISAC_PARAMS"
        added=1
    done
    rm -f "$tmpl"
    [ "$added" -eq 1 ] && echo "[isac] added new parameters to $ISAC_PARAMS" >&2
    return 0
}

# Set the dataset run in the parameter file. Only the value is replaced, so
# the line keeps the comment that explains it; run numbers are always three
# digits, so the alignment survives too.
isac_params_set_run() {             # <run>
    case "$1" in
        [0-9][0-9][0-9]) ;;
        *)  echo "ERROR: '$1' is not a three-digit run number." >&2
            echo "       The dataset ships runs 001 to 009." >&2
            return 1 ;;
    esac
    isac_params_init
    sed -i "s|^OTA_RUN=[^ ]*|OTA_RUN=$1|" "$ISAC_PARAMS"
    grep -q "^OTA_RUN=$1\b" "$ISAC_PARAMS" || {
        echo "ERROR: could not set OTA_RUN in $ISAC_PARAMS" >&2; return 1; }
    # Anything that loaded the old value has to load it again.
    OTA_RUN=$1
    return 0
}

# Load the parameter file, creating it first if need be.
isac_params_load() {
    [ -n "${ISAC_PARAMS_LOADED:-}" ] && return 0
    isac_params_init
    # shellcheck disable=SC1090
    . "$ISAC_PARAMS"
    local missing=""
    for v in $ISAC_PARAM_NAMES; do
        eval "[ -n \"\${$v+x}\" ]" || missing="$missing $v"
    done
    if [ -n "$missing" ]; then
        echo "ERROR: $ISAC_PARAMS is missing:$missing" >&2
        echo "       Change values rather than removing lines, or delete the" >&2
        echo "       file to regenerate it with the defaults." >&2
        return 1
    fi
    ISAC_PARAMS_LOADED=1
}

# Produce $2/<trace> for source $1. Leaves TRACE and PROFILE set.
#
# Word splitting on the vector parameters is deliberate: --ue-xyz and friends
# take three separate arguments, and --waypoints a variable number.
isac_generate() {
    local src="$1" data="$2"
    isac_resolve "$src" || return 1
    isac_params_load || return 1
    mkdir -p "$data"

    if [ "$src" = ota ]; then
        # --user keeps the download owned by the invoking user; without it the
        # container writes as root and the move below fails with "Permission
        # denied" after the full download has already completed. HF_HOME has to
        # move too, since --user leaves no writable home for the default cache,
        # and the mount point must exist first because Docker creates a missing
        # bind-mount source as root.
        mkdir -p "$WORK/ota/.cache"
        local rundir; rundir="$(isac_ota_run_dir)"
        isac_step "downloading dataset run $OTA_RUN, ~$(isac_ota_run_gb "$OTA_RUN") GB" \
            "$(isac_expect_seconds ota)" isac_probe_ota -- \
            docker run --rm --user "$(id -u):$(id -g)" \
                -e HF_HOME=/out/.cache \
                -v "$WORK/ota:/out" \
                ${HF_TOKEN:+-e HF_TOKEN="$HF_TOKEN"} \
                "$GEN_IMG" ota /out "$OTA_RUN"
        # A run that does not exist matches no files, which the client reports
        # as a successful download of nothing. Say so here rather than let the
        # agent fail later on a missing trace.
        if [ ! -s "$rundir/srs_iq.trace" ]; then
            log "ERROR: run $OTA_RUN holds no srs_iq.trace."
            log "  OTA_RUN in $ISAC_PARAMS names a run of the dataset at"
            log "  https://huggingface.co/datasets/nvidia/aerial-isac-srs-iq,"
            log "  which ships 001 to 009. A name matching nothing downloads"
            log "  nothing and reports no error."
            return 1
        fi
        # Moved rather than copied: it is 10 GB and more. What stays behind is
        # the run's site and UE map, which dApp 002 mounts.
        mv "$rundir/srs_iq.trace" "$data/$TRACE"
        [ -s "$data/$TRACE" ]
        return
    fi

    local -a args=(-o "/out/$TRACE")
    local extra=""
    case "$src" in
      synth)
        args+=(--num-slots "$SYNTH_NUM_SLOTS" --n-rx "$SYNTH_N_RX"
               --target-range "$SYNTH_TARGET_RANGE"
               --target-velocity "$SYNTH_TARGET_VELOCITY")
        extra="$SYNTH_EXTRA"
        ;;
      sionna)
        # shellcheck disable=SC2206
        args+=(--source sionna --num-slots "$SIONNA_NUM_SLOTS"
               --ue-xyz $SIONNA_UE_XYZ --ru-xyz $SIONNA_RU_XYZ
               --target-xyz $SIONNA_TARGET_XYZ --target-vel $SIONNA_TARGET_VEL
               --target-scale "$SIONNA_TARGET_SCALE"
               --rx-rows "$RX_ROWS" --rx-cols "$RX_COLS")
        [ -n "$SIONNA_SCENE" ] && args+=(--scene "$SIONNA_SCENE")
        extra="$SIONNA_EXTRA"
        ;;
      sionna-traj)
        # shellcheck disable=SC2206
        args+=(--source sionna-traj --scene "$TRAJ_SCENE"
               --ue-xyz $TRAJ_UE_XYZ --ru-xyz $TRAJ_RU_XYZ
               --waypoints $TRAJ_WAYPOINTS --speeds $TRAJ_SPEEDS
               --target-scale "$TRAJ_TARGET_SCALE"
               --rx-rows "$RX_ROWS" --rx-cols "$RX_COLS"
               --slots-per-solve "$TRAJ_SLOTS_PER_SOLVE")
        extra="$TRAJ_EXTRA"
        ;;
    esac

    # Passed explicitly rather than left to the generator's defaults, so that
    # the values mirrored into the DSP profile are the values actually used.
    args+=(--slot-rate-hz "$SLOT_RATE_HZ" --carrier-hz "$CARRIER_HZ"
           --scs-hz "$SCS_HZ" --n-sym-buf "$N_SYM_BUF"
           --sequence-id "$SEQUENCE_ID" --config-idx "$CONFIG_IDX"
           --comb-size "$COMB_SIZE" --comb-offset "$COMB_OFFSET"
           --cyclic-shift "$CYCLIC_SHIFT" --band-start-sc "$BAND_START_SC")

    local probe=isac_probe_sionna
    local -a run=(docker run --rm -e PYTHONUNBUFFERED=1 -v "$data:/out"
                  "$GEN_IMG" gen)

    # Streamed rather than withheld: the generator's own [sionna] lines report
    # the scene geometry and the ground truth for every solve, which is worth
    # having on record. The probe reads the same lines for the bar.
    #
    # PYTHONUNBUFFERED because the container's stdout is a pipe, so CPython
    # block-buffers it. Without this the solve lines sit in an 8 KiB buffer
    # instead of arriving as they happen, and the bar has nothing to count.
    # shellcheck disable=SC2086
    isac_step "$(isac_step_label "$src")" "$(isac_expect_seconds "$src")" \
        "$probe" --stream -- "${run[@]}" "${args[@]}" $extra
    [ -s "$data/$TRACE" ]
}
# Confirm a container can reach the GPU, repairing the host if it cannot.
#
# nvidia-smi on the host says nothing about this, and on Brev's current image
# the answer is no: the container toolkit is set to CDI mode but no CDI spec
# was ever generated, so every --gpus all fails at container create with
# "unresolvable CDI devices nvidia.com/gpu=all".
#
# Generating the spec is the documented repair and it does not work here:
# nvidia-ctk 1.20.1 segfaults against driver 565, dying inside
# libnvidia-sandboxutils on the way out having enumerated every device and
# written nothing, in both auto and management mode. Later toolkits can be told
# to leave that library alone; 1.20.1 has no such option. So the repair is to
# leave CDI mode, which routes --gpus all back through libnvidia-container.
#
# The injection happens at container create, before any process starts, so the
# probe needs no GPU code and no CUDA image: it runs true in ubuntu:24.04,
# which the tracegen build pulls a minute later anyway.
isac_gpu_container_ok() {
    local img=ubuntu:24.04 out cfg=/etc/nvidia-container-runtime/config.toml
    docker image inspect "$img" >/dev/null 2>&1 \
        || docker pull -q "$img" >/dev/null 2>&1 || return 1

    out=$(docker run --rm --gpus all "$img" true 2>&1) && return 0
    case "$out" in
      *"unresolvable CDI devices"*) ;;
      *)  log "ERROR: a container cannot use this GPU."
          echo "$out" | tail -3 | sed 's/^/[isac-setup]   /'
          return 1 ;;
    esac

    log "the container toolkit is in CDI mode with no CDI spec; using legacy mode"
    if ! sudo nvidia-ctk config --in-place --set \
            nvidia-container-runtime.mode=legacy >/dev/null 2>&1; then
        log "ERROR: could not set legacy mode in $cfg. Either generate a CDI"
        log "  spec with 'nvidia-ctk cdi generate --output=/etc/cdi/nvidia.yaml'"
        log "  or set mode=\"legacy\" there by hand, then re-run this script."
        return 1
    fi

    out=$(docker run --rm --gpus all "$img" true 2>&1) && return 0
    log "ERROR: a container still cannot use this GPU after switching to legacy."
    echo "$out" | tail -3 | sed 's/^/[isac-setup]   /'
    return 1
}

# Install the DSP profile for source $1, copying $2 to $3 and then making it
# agree with the parameters the trace was generated with.
#
# Rewriting rather than editing in place: reconfigure_isac.sh reinstalls the
# profile on every run, so a hand-edited active_app_config.json would be lost.
# Putting the overrides in isac.params makes them survive a switch.
isac_apply_profile() {
    local src="$1" from="$2" to="$3"
    isac_params_load || return 1
    cp "$from" "$to"

    if [ "${ISAC_DAPP:-001}" = 002 ]; then
        # Nothing to mirror: dApp 002 only runs on a recording, whose radio
        # configuration comes from the recording itself, and it reads each
        # UE's pilot from the telemetry rather than from a configured one.
        # What it does need is the site and the UE map, which the dataset
        # ships with each run -- the same substitution restart_script.sh -r
        # makes, done here because the stack is started by compose directly.
        ISAC_RUN_MOUNT="/opt/src/applications/isac-dapp-002/run" \
        python3 - "$to" <<'PY'
import json, os, sys

path = sys.argv[1]
cfg = json.load(open(path))
srs = cfg["application"]["isac_srs"]
run = os.environ["ISAC_RUN_MOUNT"]
srs["site_file"] = f"{run}/network.json"
srs["ue_map_file"] = f"{run}/ue_map.csv"
# A recording has no live network behind it to resolve RNTIs against. The
# shipped profile leaves this out, so only an edited one reaches the branch.
if "live_ue_map" in srs:
    srs["live_ue_map"]["enabled"] = False
json.dump(cfg, open(path, "w"), indent=2)
open(path, "a").write("\n")
PY
        return
    fi

    # An OTA capture's radio configuration comes from the recording, so only
    # the explicit PROFILE_ overrides apply to it.
    local sync=1 n_ant
    case "$src" in
        ota)   sync=0; n_ant="" ;;
        synth) n_ant="$SYNTH_N_RX" ;;
        *)     n_ant=$(( RX_ROWS * RX_COLS )) ;;
    esac

    ISAC_SYNC="$sync" ISAC_N_ANT="$n_ant" \
    SLOT_RATE_HZ="$SLOT_RATE_HZ" CARRIER_HZ="$CARRIER_HZ" SCS_HZ="$SCS_HZ" \
    N_SYM_BUF="$N_SYM_BUF" SEQUENCE_ID="$SEQUENCE_ID" CONFIG_IDX="$CONFIG_IDX" \
    COMB_SIZE="$COMB_SIZE" COMB_OFFSET="$COMB_OFFSET" CYCLIC_SHIFT="$CYCLIC_SHIFT" \
    BAND_START_SC="$BAND_START_SC" PROFILE_RANGE_MAX_M="$PROFILE_RANGE_MAX_M" \
    PROFILE_RD_DB_FLOOR="$PROFILE_RD_DB_FLOOR" PROFILE_WINDOW_SIZE="$PROFILE_WINDOW_SIZE" \
    python3 - "$to" <<'PY'
import json, os, sys

path = sys.argv[1]
cfg = json.load(open(path))
rd = cfg["application"]["isac_rd"]
env = os.environ


def put(key, value, container=None):
    (container if container is not None else rd)[key] = value


if env["ISAC_SYNC"] == "1":
    put("slot_rate_hz", float(env["SLOT_RATE_HZ"]))
    put("carrier_freq_hz", float(env["CARRIER_HZ"]))
    put("subcarrier_spacing_hz", int(float(env["SCS_HZ"])))
    put("n_ant", int(env["ISAC_N_ANT"]))
    srs = rd.setdefault("srs", {})
    srs["n_sym_buf"] = int(env["N_SYM_BUF"])
    seq = srs.setdefault("seq", {})
    seq["sequence_id"] = int(env["SEQUENCE_ID"])
    seq["config_idx"] = int(env["CONFIG_IDX"])
    seq["comb_size"] = int(env["COMB_SIZE"])
    seq["comb_offset"] = int(env["COMB_OFFSET"])
    seq["cyclic_shift"] = int(env["CYCLIC_SHIFT"])
    seq["band_start_sc"] = int(env["BAND_START_SC"])
    # The comb width needs no entry of its own: the dApp builds the sequence
    # from the block above and takes its length, so the two cannot disagree.

for name, key, cast, container in (
        ("PROFILE_RANGE_MAX_M", "range_max_m", float, rd),
        ("PROFILE_WINDOW_SIZE", "window_size", int, rd),
        ("PROFILE_RD_DB_FLOOR", "rd_db_floor", float, rd.get("visualizer", {}))):
    value = env.get(name, "")
    if value:
        container[key] = cast(value)
        # stride follows the window, or a solve spans more than one window
        if key == "window_size":
            rd["window_stride"] = int(value)

json.dump(cfg, open(path, "w"), indent=2)
open(path, "a").write("\n")
PY
}

# Print what the trace on disk was built with, for `reconfigure_isac.sh
# --show-params`.
isac_params_show() {
    isac_params_load || return 1
    local v
    for v in $ISAC_PARAM_NAMES; do
        eval "printf '  %-22s %s\n' '$v' \"\${$v}\""
    done
}

# Search a container's logs for a pattern.
#
# Deliberately grep -c rather than grep -q: grep -q exits the moment it matches,
# docker logs then dies of SIGPIPE, and under pipefail the pipeline returns 141
# -- so a successful match reads as a failure. grep -c reads to EOF.
isac_logs_have() {
    [ "$(docker logs "$1" 2>&1 | grep -c -- "$2" || true)" -gt 0 ]
}

# --------------------------------------------------------------- progress
# On a terminal the bar is redrawn in place, so a step occupies one line. Brev
# captures setup output to a log rather than a terminal, and there a carriage
# return would arrive as one unreadable line thousands of characters long -- so
# a log gets whole lines, less often.
PROGRESS_EVERY="${PROGRESS_EVERY:-}"        # seconds between updates; per-mode
PROGRESS_EVERY_TTY=2
PROGRESS_EVERY_LOG=20
PROGRESS_KEEPALIVE=120                      # repeat an unchanged bar this often
PROGRESS_WIDTH=24
PROGRESS_FULL='########################'
PROGRESS_EMPTY='........................'

# A default, in case a caller sources this before defining its own.
if ! declare -f log >/dev/null 2>&1; then
    log() { echo "[isac] $*"; }
fi

isac_hms() {
    if [ "$1" -ge 60 ]; then printf '%dm %02ds' $(( $1 / 60 )) $(( $1 % 60 ))
    else printf '%ds' "$1"; fi
}

isac_bar() {
    local pct="$1" n
    [ "$pct" -lt 0 ] && pct=0
    [ "$pct" -gt 100 ] && pct=100
    n=$(( pct * PROGRESS_WIDTH / 100 ))
    printf '[%s%s] %3d%%' "${PROGRESS_FULL:0:n}" \
        "${PROGRESS_EMPTY:0:$(( PROGRESS_WIDTH - n ))}" "$pct"
}

# Build with BuildKit's plain output, which is what isac_probe_build reads.
# Set through the environment rather than --progress: compose does not list
# that flag on every version that ships with Brev's docker, but both docker
# build and compose honour the variable.
isac_docker_build() { env BUILDKIT_PROGRESS=plain docker build "$@"; }
isac_compose_build() {
    ( cd "$1" && env BUILDKIT_PROGRESS=plain docker compose build )
}

# A probe reads a step's captured output and echoes "<percent>|<detail>".
# Either side may be empty; a missing percent falls back to elapsed time.

# Real progress for a BuildKit build. The format was confirmed against docker
# 29: "#5 [2/5] RUN ..." for a single stage, "#7 [stage-1 2/3] ..." when there
# are several, plus [internal] and [auth] lines that carry no step counter. A
# multi-stage build restarts the count at each stage, so the stage name is
# reported alongside to explain a bar that goes backwards.
#
# The leading " *" is not cosmetic. BuildKit right-aligns the step number
# against the width of the total, so a twelve-step build renders steps one to
# nine as "[ 1/12]". Without it every such step goes unmatched and the bar only
# appears once the count reaches double digits.
isac_probe_build() {
    local mt pct
    mt=$(sed -n 's|^#[0-9]\{1,\} \[\([A-Za-z0-9_.-]\{1,\} \)\{0,1\} *\([0-9]\{1,\}\)/\([0-9]\{1,\}\)\].*|\2 \3 \1|p' \
         "$1" 2>/dev/null | tail -1)
    [ -n "$mt" ] || return 1
    # shellcheck disable=SC2086
    set -- $mt
    [ "${2:-0}" -gt 0 ] || return 1
    # Held below 100 so the bar never announces a completion isac_step has not
    # seen: the last step of a stage is reported while it is still running, and
    # in a multi-stage build another stage follows it.
    pct=$(( $1 * 100 / $2 ))
    [ "$pct" -gt 99 ] && pct=99
    printf '%d|step %s/%s%s\n' "$pct" "$1" "$2" "${3:+ of $3}"
}

# Real progress for a trajectory solve, from the generator's own output. It
# announces the number of solves up front ("-> 13333 slots, 67 solves of <= 200
# slots") and then prints one "block@slot N" line as each begins, which is a
# far better signal than any elapsed-time estimate.
isac_probe_sionna() {
    local total done pct
    total=$(sed -n 's|.*slots, \([0-9]\{1,\}\) solves .*|\1|p' "$1" 2>/dev/null | tail -1)
    [ -n "$total" ] && [ "$total" -gt 0 ] || return 1
    done=$(grep -c 'block@slot' "$1" 2>/dev/null || true)
    [ "${done:-0}" -gt 0 ] || return 1
    # A block is announced as it starts, not as it finishes, so the one in
    # flight is not counted as complete.
    done=$(( done - 1 ))
    pct=$(( done * 100 / total ))
    [ "$pct" -gt 99 ] && pct=99
    printf '%d|solve %d/%d\n' "$pct" "$done" "$total"
}

# Bytes fetched so far, with no percentage: the HuggingFace client stages into
# a cache and then materialises the local directory, so what is on disk peaks
# well above the dataset size and a ratio would read as nonsense.
isac_probe_ota() {
    local b
    b=$(du -sb "$WORK/ota" 2>/dev/null | cut -f1) || return 1
    [ -n "$b" ] || return 1
    printf '|%s fetched\n' \
        "$(numfmt --to=iec --suffix=B "$b" 2>/dev/null || echo "${b}B")"
}

# Emit one progress update, redrawing in place when $1 says the destination is
# a terminal. log() supplies the prefix either way, so the two modes read the
# same.
isac_emit() {
    if [ "$1" -eq 1 ]; then printf '\r\033[K%s' "$(log "$2")"
    else log "$2"; fi
}

# Run a long step, reporting progress until it finishes.
#
#   isac_step <label> <expect_seconds|0> <probe|""> [--stream] -- command...
#
# Output is captured and shown only if the step fails, which keeps build
# chatter out of the log. --stream forwards it as it arrives, for a command
# whose own output is worth reading -- the trace generator reports every solve.
# The forwarding is done here rather than by tee so that it can be interleaved
# with the bar: on a terminal the bar is erased first, so output scrolls above
# it and the bar stays on one line.
#
# With no probe percentage the bar is driven by elapsed time against
# expect_seconds, marked as an estimate, and held at 99% rather than claiming a
# completion it cannot observe.
isac_step() {
    local label="$1" expect="$2" probe="$3"; shift 3
    local stream=0
    while [ $# -gt 0 ] && [ "${1:-}" != "--" ]; do
        case "$1" in
            --stream) stream=1; shift ;;
            *) break ;;
        esac
    done
    [ "${1:-}" = "--" ] && shift

    local inplace=0 every="${PROGRESS_EVERY:-}"
    if [ -t 1 ]; then inplace=1; : "${every:=$PROGRESS_EVERY_TTY}"
    else : "${every:=$PROGRESS_EVERY_LOG}"; fi

    local logf; logf=$(mktemp)
    local started=$SECONDS tick=0 rc=0 pid elapsed pct detail line est
    local shown=0 total state last_state="" last_at=0

    isac_emit "$inplace" "$label $(isac_bar 0)"
    "$@" >"$logf" 2>&1 &
    pid=$!
    while kill -0 "$pid" 2>/dev/null; do
        sleep 1
        tick=$(( tick + 1 ))
        [ "$tick" -ge "$every" ] || continue
        tick=0
        elapsed=$(( SECONDS - started ))

        if [ "$stream" -eq 1 ]; then
            # wc -l counts newlines, so a line still being written is left for
            # the next pass rather than forwarded in half.
            total=$(wc -l < "$logf" 2>/dev/null || echo 0)
            if [ "$total" -gt "$shown" ]; then
                [ "$inplace" -eq 1 ] && printf '\r\033[K'
                sed -n "$(( shown + 1 )),${total}p" "$logf"
                shown="$total"
                last_state=""       # the bar scrolled away; draw it again
            fi
        fi

        pct=""; detail=""; est=""
        if [ -n "$probe" ] && line=$("$probe" "$logf" 2>/dev/null); then
            pct="${line%%|*}"
            detail="${line#*|}"
        fi
        if [ -z "$pct" ] && [ "$expect" -gt 0 ]; then
            pct=$(( elapsed * 100 / expect ))
            [ "$pct" -gt 99 ] && pct=99
            est=" of ~$(isac_hms "$expect")"
        fi

        # A log cannot redraw, so an unchanged bar would simply repeat itself --
        # which is what a long build step looks like. Stay quiet until something
        # moves, but not so long that the step reads as hung.
        state="$pct|$detail"
        if [ "$inplace" -eq 0 ] && [ "$state" = "$last_state" ] &&
           [ $(( elapsed - last_at )) -lt "$PROGRESS_KEEPALIVE" ]; then
            continue
        fi
        last_state="$state"; last_at="$elapsed"

        if [ -n "$pct" ]; then
            isac_emit "$inplace" \
                "$label $(isac_bar "$pct")  $(isac_hms "$elapsed")$est${detail:+  $detail}"
        else
            isac_emit "$inplace" "$label  $(isac_hms "$elapsed")${detail:+  $detail}"
        fi
    done

    wait "$pid" || rc=$?
    if [ "$stream" -eq 1 ]; then
        total=$(wc -l < "$logf" 2>/dev/null || echo 0)
        if [ "$total" -gt "$shown" ]; then
            [ "$inplace" -eq 1 ] && printf '\r\033[K'
            sed -n "$(( shown + 1 )),${total}p" "$logf"
        fi
    fi
    [ "$inplace" -eq 1 ] && printf '\r\033[K'
    elapsed=$(( SECONDS - started ))
    if [ "$rc" -ne 0 ]; then
        log "ERROR: $label failed after $(isac_hms "$elapsed")"
        tail -40 "$logf" | sed 's/^/  | /'
        rm -f "$logf"
        return "$rc"
    fi
    log "$label $(isac_bar 100)  done in $(isac_hms "$elapsed")"
    rm -f "$logf"
}

# Poll a predicate until it holds, reporting progress meanwhile.
#
#   isac_wait_for <label> <expect_seconds> <tries> <interval> -- predicate...
#
# Returns non-zero if the predicate never held; the caller decides whether that
# is fatal. tries x interval is the real ceiling -- expect_seconds only paces
# the bar, so it is deliberately the typical wait rather than the limit.
isac_wait_for() {
    local label="$1" expect="$2" tries="$3" interval="$4"; shift 4
    [ "${1:-}" = "--" ] && shift

    local inplace=0 every="${PROGRESS_EVERY:-}"
    if [ -t 1 ]; then inplace=1; : "${every:=$PROGRESS_EVERY_TTY}"
    else : "${every:=$PROGRESS_EVERY_LOG}"; fi

    local started=$SECONDS i elapsed pct next="$every"
    isac_emit "$inplace" "$label $(isac_bar 0)"
    for (( i = 0; i < tries; i++ )); do
        if "$@"; then
            [ "$inplace" -eq 1 ] && printf '\r\033[K'
            log "$label $(isac_bar 100)  done in $(isac_hms $(( SECONDS - started )))"
            return 0
        fi
        sleep "$interval"
        elapsed=$(( SECONDS - started ))
        [ "$elapsed" -ge "$next" ] || continue
        next=$(( elapsed + every ))
        pct=$(( elapsed * 100 / expect ))
        [ "$pct" -gt 99 ] && pct=99
        isac_emit "$inplace" \
            "$label $(isac_bar "$pct")  $(isac_hms "$elapsed") of ~$(isac_hms "$expect")"
    done
    [ "$inplace" -eq 1 ] && printf '\r\033[K'
    return 1
}
