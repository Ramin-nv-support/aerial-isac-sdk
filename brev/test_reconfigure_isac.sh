#!/usr/bin/env bash
# Offline test for reconfigure_isac.sh.
#
# Builds a fake instance tree and stubs docker, so the control flow -- argument
# validation, preflight, trace reuse, config rewriting and restart ordering --
# can be exercised without a GPU, an x86 host or a 10 GiB download.
#
# What this cannot cover: whether the generated trace is correct, or whether the
# dApp actually emits maps. Only a real deployment shows that.
set -euo pipefail

HERE="$(cd "$(dirname "$(readlink -f "$0")")" && pwd)"
ROOT="$(mktemp -d)"
trap 'rm -rf "$ROOT"' EXIT

WORK="$ROOT/workspace"
SDK="$WORK/aerial-isac-sdk"
AGENT="$WORK/aerial-cuda-accelerated-ran/cuPHY-CP/e3agent-standalone"
DAPP_DIR="$SDK/dapps/isac-dapp-001"
DAPP2_DIR="$SDK/dapps/isac-dapp-002"
YAML="$AGENT/config/e3agent-standalone.brev.yaml"

pass=0; fail=0
ok()   { pass=$((pass+1)); printf '  ok   %s\n' "$1"; }
bad()  { fail=$((fail+1)); printf '  FAIL %s\n' "$1"; }
check() { if [ "$2" = "$3" ]; then ok "$1"; else bad "$1 (want '$3', got '$2')"; fi; }

# ---------------------------------------------------------- fake instance
mkdir -p "$AGENT/config" "$AGENT/data" "$DAPP_DIR/config" "$DAPP2_DIR/config" \
         "$SDK/examples/simulation" "$SDK/examples/ota" "$ROOT/stub"

# Profiles shaped like the real ones, so the sync has the keys it expects.
prof() {  # $1 = path under $SDK, $2 = slot_rate, $3 = carrier,
          # $4 = range_max, $5 = floor
    cat > "$SDK/$1" <<EOF
{
  "application": {
    "name": "isac-dapp-001",
    "isac_rd": {
      "_profile": "$1",
      "n_ant": 4,
      "window_size": 40,
      "window_stride": 40,
      "range_max_m": $4,
      "carrier_freq_hz": $3,
      "subcarrier_spacing_hz": 30000,
      "slot_rate_hz": $2,
      "srs": {"n_sym_buf": 6,
              "seq": {"sequence_id": 40, "config_idx": 61, "comb_size": 2,
                      "comb_offset": 0, "cyclic_shift": 0, "band_start_sc": 0}},
      "visualizer": {"enabled": true, "web_port": 5001, "rd_db_floor": $5}
    }
  }
}
EOF
}
SIM_PROFILE=examples/simulation/dapp-001-trace-replay.json
OTA_PROFILE=examples/ota/dapp-001-trace-replay.json
OTA2_PROFILE=examples/ota/dapp-002-trace-replay.json
prof "$SIM_PROFILE" 2000.0 3.75e9 150.0 -40.0
prof "$OTA_PROFILE"  400.0 3.624990e9  40.0 -30.0

# dApp 002's profile has its own DSP block and no pilot: it reads each UE's
# from the telemetry. The two keys that matter here are the ones the deployment
# has to fill in, since compose mounts the run rather than restart_script.sh.
cat > "$SDK/$OTA2_PROFILE" <<EOF
{
  "application": {
    "name": "isac-dapp-002",
    "isac_srs": {
      "_profile": "$OTA2_PROFILE",
      "n_ant": 4,
      "cpi_slots": 128,
      "slot_rate_hz": 400.0,
      "carrier_hz": 3624990000.0,
      "site_file": null,
      "ue_map_file": null,
      "tracking": {"enabled": true},
      "visualizer": {"enabled": true, "web_port": 5001}
    }
  }
}
EOF

# Each dApp ships one of these, holding the E3AP ports it will talk to the
# agent on. The second agent entry is here because the real file has one: the
# port rewrite must leave anything that is not NVIDIA_L1 alone.
for d in "$DAPP_DIR" "$DAPP2_DIR"; do
    cat > "$d/config/e3_config.json" <<'EOF'
{
  "app_config_file": "app_config.json",
  "e3_manager": {
    "dapp_client_endpoint": "tcp://*:5558",
    "e3_agents": [
      {"name": "NVIDIA_L1", "enabled": true, "host": "127.0.0.1",
       "agent_rep_port": 5555, "agent_pub_port": 5556, "agent_sub_port": 5557},
      {"name": "OAI_L2", "enabled": false, "host": "127.0.0.1",
       "agent_rep_port": 9990, "agent_pub_port": 9991, "agent_sub_port": 9999}
    ]
  }
}
EOF
done

# Read a flag's value out of the last recorded generator invocation.
genflag() { sed -n 's/.* '"$1"' \([^ ]*\).*/\1/p' "$DOCKER_LOG" | tail -1; }
# Read a key out of the installed profile.
profkey() { python3 -c "
import json,sys
c=json.load(open('$DAPP_DIR/config/active_app_config.json'))['application']['isac_rd']
for k in sys.argv[1].split('.'): c=c[k]
print(c)" "$1"; }
profkey2() { python3 -c "
import json,sys
c=json.load(open('$DAPP2_DIR/config/active_app_config.json'))['application']['isac_srs']
for k in sys.argv[1].split('.'): c=c[k]
print(c)" "$1"; }
# The deployed agent config, with E3AP already shifted off 5555 by DCGM. The
# switch must preserve those ports: the dApp's own config already points there.
cat > "$YAML" <<'EOF'
mode: replay
e3ap:
  rep_port: 15555
  pub_port: 15556
  sub_port: 15557
  feeder_core: -1
replay:
  path: /data/sim_srs.trace   # in-container path
EOF
cat > "$WORK/start_isac.sh" <<EOF
#!/usr/bin/env bash
echo started >> "$ROOT/started.log"
EOF
chmod +x "$WORK/start_isac.sh"

# ------------------------------------------------------------- stub docker
cat > "$ROOT/stub/docker" <<'STUB'
#!/usr/bin/env bash
# Minimal docker stand-in: records invocations and fakes trace generation.
echo "$*" >> "$DOCKER_LOG"
case "$1" in
  image)                                   # image inspect: pretend it exists,
    if [ -n "${DOCKER_NO_IMAGE:-}" ]; then #   unless the test asked otherwise
      case "$*" in *"$DOCKER_NO_IMAGE"*) exit 1 ;; esac
    fi
    exit 0 ;;
  logs)    echo "[dapp] EMIT  RD: 5x512x492  PDP: 5x492  Latency: 10989us"; exit 0 ;;
  compose) exit 0 ;;
  # Teardown goes by container name rather than through compose, so every
  # lookup reports one. Which names were removed is what the tests assert on.
  ps)      echo c0ffeedeadbeef; exit 0 ;;
  # Registry auth, recorded so the tests can check the key arrives on stdin
  # rather than in the arguments, and that the login does not outlive the pull.
  login)
    cat > "${DOCKER_LOG%/*}/login.stdin"
    echo "$*" >> "${DOCKER_LOG%/*}/login.args"
    [ -n "${DOCKER_LOGIN_FAIL:-}" ] && exit 1
    exit 0 ;;
  logout) echo "$*" >> "${DOCKER_LOG%/*}/logout.args"; exit 0 ;;
  pull)
    if [ -n "${DOCKER_PULL_DENIED:-}" ]; then
      echo "Error response from daemon: pull access denied for $2," \
           "repository does not exist or may require 'docker login'" >&2
      exit 1
    fi
    exit 0 ;;
  run)
    # The GPU probe, recognised by the image and command isac_gpu_container_ok
    # runs, matched narrowly so that any other --gpus all invocation still
    # reaches the trace-writing branch below.
    case "$*" in
      *"ubuntu:24.04 true")
        if [ -n "${CDI_MARKER:-}" ] && [ ! -f "$CDI_MARKER" ]; then
          echo "docker: Error response from daemon: failed to create task for" \
               "container: unresolvable CDI devices nvidia.com/gpu=all: unknown." >&2
          exit 125
        fi
        exit 0 ;;
    esac
    # The tracegen entrypoint's own arguments follow the image name, as
    # "ota <dest> <run>". Scanned separately from the docker flags below so
    # that a run number is not mistaken for one of them.
    ota_run=001; seen=0
    for a in "$@"; do
      case "$seen" in
        1) seen=2 ;;                      # the destination
        2) ota_run="$a"; seen=0 ;;
      esac
      [ "$a" = ota ] && seen=1
    done
    # Resolve "-v <host>:/out" and either "-o /out/<name>" (gen) or the fixed
    # HuggingFace layout (ota), then create the file the real tool would.
    host=""; out=""; mode=""
    while [ $# -gt 0 ]; do
      case "$1" in
        # The output mount wins outright, so that a generator passing a
        # second -v does not have the trace written into that one instead.
        -v) case "$2" in
              *:/out) host="${2%%:*}"; out_mount=1 ;;
              *) [ -z "${out_mount:-}" ] && host="${2%%:*}" ;;
            esac
            shift ;;
        -o) out="${2#/out/}"; shift ;;
        gen|ota) [ -z "$mode" ] && mode="$1" ;;
      esac
      shift
    done
    if [ "$mode" = ota ]; then
      # A run directory as the dataset ships it: the trace, which the caller
      # moves out, and the site and UE map, which dApp 002 mounts in place.
      d="$host/data/aerial-isac-srs-iq-$ota_run"
      mkdir -p "$d"
      echo fake-ota-trace > "$d/srs_iq.trace"
      echo '{"nodes": []}' > "$d/network.json"
      echo 'rnti,imsi,t_start,t_end' > "$d/ue_map.csv"
    else
      mkdir -p "$host"; echo fake-trace > "$host/$out"
    fi
    exit 0 ;;
esac
exit 0
STUB
chmod +x "$ROOT/stub/docker"

export DOCKER_LOG="$ROOT/docker.log"
: > "$DOCKER_LOG"
install -m 755 "$HERE/reconfigure_isac.sh" "$HERE/isac_lib.sh" "$WORK/"

run() {  # run the reconfigurer against the fake tree
    : > "$DOCKER_LOG"; : > "$ROOT/started.log"
    PATH="$ROOT/stub:$PATH" HOME="$ROOT" \
        bash "$WORK/reconfigure_isac.sh" "$@" > "$ROOT/out.txt" 2>&1
}

# A dApp change regenerates start_isac.sh and then runs it, so these cannot
# use the fixture above and would otherwise pay its five-second pause for the
# agent each time. Nothing in this variant depends on real timing.
mkdir -p "$ROOT/nosleep"
printf '#!/bin/sh\nexit 0\n' > "$ROOT/nosleep/sleep"
chmod +x "$ROOT/nosleep/sleep"
runq() {
    : > "$DOCKER_LOG"; : > "$ROOT/started.log"
    PATH="$ROOT/nosleep:$ROOT/stub:$PATH" HOME="$ROOT" \
        bash "$WORK/reconfigure_isac.sh" "$@" > "$ROOT/out.txt" 2>&1
}
fake_start_script() {   # restore the fixture a dApp change replaced
    cat > "$WORK/start_isac.sh" <<EOF
#!/usr/bin/env bash
echo started >> "$ROOT/started.log"
EOF
    chmod +x "$WORK/start_isac.sh"
}

echo "== argument handling"
run --no-verify bogus && bad "rejects an unknown source" || ok "rejects an unknown source"
grep -q "is not a data source" "$ROOT/out.txt" && ok "names the valid sources" \
    || bad "names the valid sources"
run --no-verify --dapp 003 && bad "rejects an unknown dApp" || ok "rejects an unknown dApp"
run --no-verify --dapp && bad "--dapp needs a value" || ok "--dapp needs a value"
run --no-verify --run && bad "--run needs a value" || ok "--run needs a value"
run --no-verify --run 42 && bad "rejects a malformed run" || ok "rejects a malformed run"
grep -q "three-digit run number" "$ROOT/out.txt" && ok "says what a run looks like" \
    || bad "says what a run looks like"

echo
echo "== the source defaults to the one already deployed"
# The agent config says sim_srs.trace, so an invocation that names no source
# has to keep sionna rather than demanding to be told again.
run --no-verify || bad "omitting the source exited non-zero"
check "kept the deployed source" "$(sed -n 's|^  path: ||p' "$YAML")" \
      "/data/sim_srs.trace"

echo
echo "== switching to ota"
run --no-verify ota || bad "ota switch exited non-zero"
check "agent repointed"  "$(sed -n 's|^  path: ||p' "$YAML")" "/data/srs_iq-001.trace"
check "ports preserved"  "$(sed -n 's|^  rep_port: ||p' "$YAML")" "15555"
check "profile activated" "$(profkey _profile)" "$OTA_PROFILE"
check "trace present" "$([ -s "$AGENT/data/srs_iq-001.trace" ] && echo yes)" "yes"
check "the run number reached the image" \
      "$(sed -n 's/.*isac-tracegen:local ota [^ ]* //p' "$DOCKER_LOG")" "001"
check "stack restarted" "$(wc -l < "$ROOT/started.log")" "1"
# Both containers go down by name: compose will not recreate a service just
# because a mounted config changed, and the dApp joins the agent's IPC
# namespace, so a replaced agent would leave it attached to one that is gone.
check "the agent is brought down" \
      "$(grep -c 'rm -f e3agent-standalone' "$DOCKER_LOG" || true)" "1"
check "the dApp is brought down" \
      "$(grep -c 'rm -f isac-dapp-001' "$DOCKER_LOG" || true)" "1"

echo
echo "== the dataset download is scoped to one run"
# The regression this guards is expensive rather than wrong: with no filter,
# hf download fetches all nine runs, 141 GB, to extract the one trace the
# stack replays. The command lives in the entrypoint the setup script writes
# into the generator image, so it is lifted out of there and run against a
# stub rather than restated here, where it could drift.
awk '/^cat > "\$STAGE\/tracegen" <<.ENTRY.$/ {f=1; next} /^ENTRY$/ {f=0} f' \
    "$HERE/setup_isac_source.sh" > "$ROOT/tracegen"
check "the entrypoint was found" "$([ -s "$ROOT/tracegen" ] && echo yes)" "yes"
cat > "$ROOT/stub/hf" <<'HF'
#!/usr/bin/env bash
echo "$*" > "$HF_LOG"
HF
chmod +x "$ROOT/stub/hf"
hfrun() { HF_LOG="$ROOT/hf.args" PATH="$ROOT/stub:$PATH" bash "$ROOT/tracegen" "$@"; }
hfarg() { sed -n "s/.* $1 \([^ ]*\).*/\1/p" "$ROOT/hf.args"; }
hfrun ota /out 004 || bad "the ota entrypoint exited non-zero"
check "only the named run"  "$(hfarg --include)" "data/aerial-isac-srs-iq-004/*"
check "not the pov video"   "$(hfarg --exclude)" "*.mp4"
check "into the given dir"  "$(hfarg --local-dir)" "/out"
hfrun ota /out || bad "the ota entrypoint exited non-zero without a run"
check "run 001 by default"  "$(hfarg --include)" "data/aerial-isac-srs-iq-001/*"
hfrun ota 2>/dev/null && bad "the ota entrypoint needs a destination" \
    || ok "the ota entrypoint needs a destination"

echo
echo "== the dataset's runs do not collide"
sed -i 's|^OTA_RUN=001|OTA_RUN=004|' "$WORK/isac.params"
run --no-verify ota || bad "run 004 switch exited non-zero"
check "trace named for its run" "$(sed -n 's|^  path: ||p' "$YAML")" "/data/srs_iq-004.trace"
check "run 004 downloaded" "$(sed -n 's/.*isac-tracegen:local ota [^ ]* //p' "$DOCKER_LOG")" "004"
check "run 001 untouched" "$(cat "$AGENT/data/srs_iq-001.trace")" "fake-ota-trace"
run --no-verify ota || bad "second run 004 switch exited non-zero"
check "a downloaded run is not downloaded again" \
      "$(grep -c 'isac-tracegen:local ota' "$DOCKER_LOG" || true)" "0"
sed -i 's|^OTA_RUN=004|OTA_RUN=bogus|' "$WORK/isac.params"
run --no-verify ota && bad "rejects a malformed run number" \
    || ok "rejects a malformed run number"
grep -q "three-digit dataset run number" "$ROOT/out.txt" \
    && ok "says what a run number looks like" || bad "says what a run number looks like"
sed -i 's|^OTA_RUN=bogus|OTA_RUN=001|' "$WORK/isac.params"

echo
echo "== switching back to sionna reuses the cached trace"
echo fake-sionna > "$AGENT/data/sim_srs.trace"
run --no-verify sionna || bad "sionna switch exited non-zero"
check "no generator run" "$(grep -c 'gen -o' "$DOCKER_LOG" || true)" "0"
grep -q "reusing" "$ROOT/out.txt" && ok "says it reused the trace" \
    || bad "says it reused the trace"
check "agent repointed back" "$(sed -n 's|^  path: ||p' "$YAML")" "/data/sim_srs.trace"

echo
echo "== --force regenerates"
run --no-verify --force sionna || bad "forced switch exited non-zero"
check "generator ran" "$(grep -c 'gen -o /out/sim_srs.trace' "$DOCKER_LOG" || true)" "1"

echo
echo "== synth does not collide with sionna"
run --no-verify synth || bad "synth switch exited non-zero"
check "distinct trace file" "$(sed -n 's|^  path: ||p' "$YAML")" "/data/synth_srs.trace"
check "sionna trace untouched" "$(cat "$AGENT/data/sim_srs.trace")" "fake-trace"

echo
echo "== verification path"
run sionna || bad "verified switch exited non-zero"
grep -q "dsp confirmed" "$ROOT/out.txt" && ok "reports dsp confirmed" \
    || bad "reports dsp confirmed"

echo
echo "== parameter file"
check "created on first use" "$([ -f "$WORK/isac.params" ] && echo yes)" "yes"
run --show-params >/dev/null 2>&1 || true
PATH="$ROOT/stub:$PATH" HOME="$ROOT" bash "$WORK/reconfigure_isac.sh" \
    --show-params > "$ROOT/params.txt" 2>&1
grep -q 'SIONNA_TARGET_XYZ *30 20 5' "$ROOT/params.txt" \
    && ok "--show-params reports the live values" || bad "--show-params reports the live values"

echo
echo "== defaults reproduce the validated generator command"
run --no-verify --force sionna || bad "default sionna run exited non-zero"
check "one gen subcommand" "$(grep -co ' gen -o ' "$DOCKER_LOG" || true)" "1"
check "num-slots"     "$(genflag --num-slots)"     "400"
check "slot-rate-hz"  "$(genflag --slot-rate-hz)"  "2000"
check "carrier-hz"    "$(genflag --carrier-hz)"    "3.75e9"
check "scs-hz"        "$(genflag --scs-hz)"        "30000"
check "config-idx"    "$(genflag --config-idx)"    "61"
check "comb-size"     "$(genflag --comb-size)"     "2"
check "rx-rows"       "$(genflag --rx-rows)"       "2"
check "target-scale"  "$(genflag --target-scale)"  "3"
grep -q -- '--target-xyz 30 20 5 --target-vel 0 10 0' "$DOCKER_LOG" \
    && ok "vector arguments split correctly" || bad "vector arguments split correctly"

echo
echo "== the profile is kept in step with the generator"
check "slot_rate_hz mirrored"  "$(profkey slot_rate_hz)"           "2000.0"
check "carrier mirrored"       "$(profkey carrier_freq_hz)"        "3750000000.0"
check "n_ant = rows x cols"    "$(profkey n_ant)"                  "4"
check "seq.config_idx"         "$(profkey srs.seq.config_idx)"     "61"

echo
echo "== editing a parameter moves both halves together"
sed -i 's|^RX_COLS=2|RX_COLS=4|; s|^COMB_SIZE=2|COMB_SIZE=4|' "$WORK/isac.params"
run --no-verify --force sionna || bad "edited sionna run exited non-zero"
check "generator got rx-cols"  "$(genflag --rx-cols)"              "4"
check "generator got comb"     "$(genflag --comb-size)"            "4"
check "n_ant followed"         "$(profkey n_ant)"                  "8"
check "seq.comb_size followed" "$(profkey srs.seq.comb_size)"      "4"
sed -i 's|^RX_COLS=4|RX_COLS=2|; s|^COMB_SIZE=4|COMB_SIZE=2|' "$WORK/isac.params"

echo
echo "== ota keeps the recording's own radio configuration"
sed -i 's|^SLOT_RATE_HZ=2000|SLOT_RATE_HZ=9999|' "$WORK/isac.params"
run --no-verify ota || bad "ota switch exited non-zero"
check "slot_rate_hz untouched" "$(profkey slot_rate_hz)"           "400.0"
check "carrier untouched"      "$(profkey carrier_freq_hz)"        "3624990000.0"
sed -i 's|^SLOT_RATE_HZ=9999|SLOT_RATE_HZ=2000|' "$WORK/isac.params"

echo
echo "== profile-only overrides"
run --no-verify sionna >/dev/null 2>&1 || true
check "empty override leaves it" "$(profkey range_max_m)"          "150.0"
sed -i 's|^PROFILE_RANGE_MAX_M=""|PROFILE_RANGE_MAX_M="400"|; s|^PROFILE_WINDOW_SIZE=""|PROFILE_WINDOW_SIZE="80"|' "$WORK/isac.params"
run --no-verify sionna || bad "override run exited non-zero"
check "range_max_m applied"      "$(profkey range_max_m)"          "400.0"
check "window_size applied"      "$(profkey window_size)"          "80"
check "window_stride followed"   "$(profkey window_stride)"        "80"
check "override survives a switch" \
      "$(run --no-verify ota >/dev/null 2>&1; profkey range_max_m)" "400.0"

echo
echo "== the parameter file explains itself"
# The file is the one place these values are edited, so a name that reaches it
# without a word of explanation is a defect, and so is one declared but never
# written down. Both are easy to introduce when a new flag is wired up.
(
    WORK="$WORK" SDK="$SDK" GEN_IMG=x
    # shellcheck disable=SC1090
    . "$HERE/isac_lib.sh"
    pass=0; fail=0

    tmpl=$(isac_params_template)
    bare=$(echo "$tmpl" | awk '
        /^[A-Z][A-Z0-9_]*=/ { name=$0; sub(/=.*/, "", name)
                              if (index($0, "#") == 0) pending=name; next }
        /^[[:space:]]+#/    { pending=""; next }
        { if (pending != "") { print pending; pending="" } }
        END { if (pending != "") print pending }')
    check "every parameter is commented" "${bare:-none}" "none"

    declared=$(echo "$ISAC_PARAM_NAMES" | tr -s ' \n' '\n\n' | sort -u | grep .)
    written=$(echo "$tmpl" | sed -n 's/^\([A-Z][A-Z0-9_]*\)=.*/\1/p' | sort -u)
    check "declared and written agree" "$(comm -3 <(echo "$declared") <(echo "$written"))" ""

    printf '  %d passed, %d failed\n' "$pass" "$fail" > "$ROOT/params.count"
)
read -r p _ f _ < "$ROOT/params.count"
pass=$((pass + p)); fail=$((fail + f))

echo
echo "== an older parameter file gains new sections without losing edits"
# What an instance deployed before the synth source existed looks like. The
# section's inline comments go too, since the append is meant to bring those
# back as well.
grep -v '^SYNTH' "$WORK/isac.params" \
    | grep -v 'analytic stub\|written down\|rather than derived' > "$ROOT/old.params"
sed -i 's|^SIONNA_TARGET_SCALE=3|SIONNA_TARGET_SCALE=7|' "$ROOT/old.params"
cp "$ROOT/old.params" "$WORK/isac.params"
run --no-verify --force synth || bad "synth switch exited non-zero after an upgrade"
grep -q '^SYNTH_TARGET_VELOCITY=1.0' "$WORK/isac.params" \
    && ok "the missing section was appended" || bad "the missing section was appended"
grep -q '^SIONNA_TARGET_SCALE=7' "$WORK/isac.params" \
    && ok "the edited value survived" || bad "the edited value survived"
check "the section's comments came too" \
      "$(grep -c 'rather than derived from positions' "$WORK/isac.params")" "1"
check "appended once, not twice" "$(grep -c '^SYNTH_NUM_SLOTS=' "$WORK/isac.params")" "1"
run --no-verify --force synth || bad "second upgrade run exited non-zero"
check "still appended once" "$(grep -c '^SYNTH_NUM_SLOTS=' "$WORK/isac.params")" "1"

echo
echo "== a missing generator image is fatal"
# Exported and unset around the run rather than prefixed to it: a variable
# assignment in front of a *function* call outlives the call in bash.
export DOCKER_NO_IMAGE=isac-tracegen
run --no-verify --force sionna \
    && bad "fails on a missing generator image" \
    || ok "fails on a missing generator image"
unset DOCKER_NO_IMAGE

echo
echo "== a mangled parameter file is reported clearly"
cp "$WORK/isac.params" "$ROOT/params.bak"
sed -i '/^SIONNA_TARGET_XYZ=/d' "$WORK/isac.params"
run --no-verify --force sionna && bad "fails on a missing parameter" \
    || ok "fails on a missing parameter"
grep -q "is missing: SIONNA_TARGET_XYZ" "$ROOT/out.txt" && ok "names the missing one" \
    || bad "names the missing one"
cp "$ROOT/params.bak" "$WORK/isac.params"

echo
echo "== preflight catches a half-provisioned instance"
mv "$YAML" "$YAML.gone"
run --no-verify sionna && bad "fails when the agent config is missing" \
    || ok "fails when the agent config is missing"
grep -q "was the setup script run" "$ROOT/out.txt" && ok "explains why" || bad "explains why"
mv "$YAML.gone" "$YAML"

echo
echo "== progress reporting"
(
    WORK="$WORK" SDK="$SDK" GEN_IMG=x
    # shellcheck disable=SC1090
    . "$HERE/isac_lib.sh"
    PROGRESS_EVERY=1
    pass=0; fail=0

    check "bar is empty at zero"  "$(isac_bar 0)"   "[........................]   0%"
    check "bar is full at a hundred" "$(isac_bar 100)" "[########################] 100%"
    check "bar clamps above a hundred" "$(isac_bar 140)" "$(isac_bar 100)"
    check "bar clamps below zero" "$(isac_bar -5)"  "$(isac_bar 0)"
    check "seconds under a minute" "$(isac_hms 45)"  "45s"
    check "minutes and seconds"    "$(isac_hms 136)" "2m 16s"

    # The two shapes BuildKit emits, confirmed against docker 29. [internal]
    # and [auth] lines carry no step counter and must be ignored.
    cat > "$ROOT/build.log" <<'LOG'
#1 [internal] load build definition from Dockerfile
#3 [auth] library/busybox:pull token for registry-1.docker.io
#4 [1/5] FROM docker.io/library/busybox
#5 [2/5] RUN echo one
LOG
    check "single-stage percent" "$(isac_probe_build "$ROOT/build.log")" "40|step 2/5"
    cat >> "$ROOT/build.log" <<'LOG'
#7 [stage-1 2/3] COPY --from=base /bin/busybox /tmp/b
LOG
    check "multi-stage percent and name" \
          "$(isac_probe_build "$ROOT/build.log")" "66|step 2/3 of stage-1"
    echo '#8 [stage-1 3/3] RUN echo final' >> "$ROOT/build.log"
    check "the last step stays short of a hundred" \
          "$(isac_probe_build "$ROOT/build.log")" "99|step 3/3 of stage-1"

    # BuildKit right-aligns the step number against the width of the total, so
    # a twelve-step build pads steps one to nine. Missing this made the bar
    # vanish for the first nine steps of both twelve-step images.
    cat > "$ROOT/pad.log" <<'LOG'
#5 [ 1/12] FROM docker.io/library/busybox:latest@sha256:fd7dc98
#6 [ 2/12] RUN pip install -r requirements.txt
LOG
    check "a padded step number still counts" \
          "$(isac_probe_build "$ROOT/pad.log")" "16|step 2/12"
    echo '#14 [10/12] RUN pip install --no-deps -e .' >> "$ROOT/pad.log"
    check "an unpadded one still counts" \
          "$(isac_probe_build "$ROOT/pad.log")" "83|step 10/12"
    cat > "$ROOT/pad.log" <<'LOG'
#7 [isac-dapp-001  3/12] COPY requirements.txt ./
LOG
    check "a padded step number behind a stage name" \
          "$(isac_probe_build "$ROOT/pad.log")" "25|step 3/12 of isac-dapp-001"

    # The generator announces its solve count and then one line per solve.
    cat > "$ROOT/sionna.log" <<'LOG'
[sionna] trajectory dur=66.67 s -> 13333 slots, 67 solves of <= 200 slots
[sionna] block@slot    0  pos=(191.7,-97.8,40.0)  gt excess_range=+2.14 m
LOG
    check "the first solve is not yet complete" \
          "$(isac_probe_sionna "$ROOT/sionna.log")" "0|solve 0/67"
    for i in $(seq 2 35); do
        echo "[sionna] block@slot $((i*200))  pos=(0,0,0)" >> "$ROOT/sionna.log"
    done
    check "solves counted against the announced total" \
          "$(isac_probe_sionna "$ROOT/sionna.log")" "50|solve 34/67"
    echo '[sionna] paths=12  LOS_dist=50.00 m' > "$ROOT/sionna.log"
    isac_probe_sionna "$ROOT/sionna.log" >/dev/null 2>&1 \
        && bad "no solve count means no percent" || ok "no solve count means no percent"

    # The regression that prompted all this: the generator's own output was
    # being captured and then discarded on success.
    isac_step "streamed" 0 "" --stream -- \
        bash -c 'echo "[sionna] block@slot 0"' > "$ROOT/step.txt" 2>&1
    grep -q '\[sionna\] block@slot 0' "$ROOT/step.txt" \
        && ok "a streamed step passes its output through" \
        || bad "a streamed step passes its output through"
    isac_step "streamed" 0 "" --stream -- bash -c 'exit 7' >/dev/null 2>&1 \
        && bad "a streamed step reports its own status" \
        || ok "a streamed step reports its own status"
    : > "$ROOT/empty.log"
    isac_probe_build "$ROOT/empty.log" >/dev/null 2>&1 \
        && bad "no counter yet means no percent" || ok "no counter yet means no percent"

    log() { echo "[t] $*"; }
    isac_step "quick" 0 "" -- true > "$ROOT/step.txt" 2>&1
    grep -q "quick \[########################\] 100%  done in" "$ROOT/step.txt" \
        && ok "a step reports completion" || bad "a step reports completion"

    # A failing step must surface the output that was being withheld.
    isac_step "doomed" 0 "" -- bash -c 'echo the-real-error; exit 3' \
        > "$ROOT/step.txt" 2>&1 && bad "a failing step fails" || ok "a failing step fails"
    grep -q "the-real-error" "$ROOT/step.txt" && ok "a failure shows the captured output" \
        || bad "a failure shows the captured output"
    isac_step "chatty" 0 "" -- bash -c 'echo hidden-chatter' > "$ROOT/step.txt" 2>&1
    grep -q "hidden-chatter" "$ROOT/step.txt" && bad "success keeps the output quiet" \
        || ok "success keeps the output quiet"

    # Paced by elapsed time when there is nothing to probe, and never claiming
    # a completion it cannot see.
    isac_step "slow" 4 "" -- sleep 3 > "$ROOT/step.txt" 2>&1
    [ "$(grep -c 'slow \[' "$ROOT/step.txt")" -ge 3 ] \
        && ok "an unprobed step still ticks" || bad "an unprobed step still ticks"
    grep -q 'of ~4s' "$ROOT/step.txt" && ok "the estimate is marked as one" \
        || bad "the estimate is marked as one"

    # A log cannot redraw, so an unchanged bar used to repeat itself once per
    # interval -- five identical lines while one build step ran for 100s.
    probe_stuck() { printf '50|step 6/12\n'; }
    PROGRESS_KEEPALIVE=3600
    isac_step "stuck" 0 probe_stuck -- sleep 5 > "$ROOT/step.txt" 2>&1
    check "an unchanged bar is not repeated" \
          "$(grep -c 'step 6/12' "$ROOT/step.txt")" "1"
    # ...but it must not go quiet for so long that the step looks hung.
    PROGRESS_KEEPALIVE=2
    isac_step "stuck" 0 probe_stuck -- sleep 5 > "$ROOT/step.txt" 2>&1
    [ "$(grep -c 'step 6/12' "$ROOT/step.txt")" -ge 2 ] \
        && ok "a stalled step still reports it is alive" \
        || bad "a stalled step still reports it is alive"
    PROGRESS_KEEPALIVE=120

    attempts=0
    ready() { attempts=$((attempts+1)); [ "$attempts" -ge 3 ]; }
    isac_wait_for "waiting" 4 10 1 -- ready > "$ROOT/wait.txt" 2>&1 \
        && ok "a wait returns once the predicate holds" \
        || bad "a wait returns once the predicate holds"
    isac_wait_for "waiting" 2 2 1 -- false > /dev/null 2>&1 \
        && bad "a wait reports a timeout" || ok "a wait reports a timeout"

    printf '  %d passed, %d failed\n' "$pass" "$fail" > "$ROOT/progress.count"
)
read -r p _ f _ < "$ROOT/progress.count"
pass=$((pass + p)); fail=$((fail + f))

echo
echo "== a container that cannot reach the GPU"
# Brev's image leaves the container toolkit in CDI mode with no CDI spec, so
# --gpus all fails at container create while nvidia-smi on the host is perfectly
# happy. The repair has to happen before the builds, so this is about the probe
# reporting correctly and switching the mode, not about the GPU.
(
    WORK="$WORK" SDK="$SDK" GEN_IMG=x
    # shellcheck disable=SC1090
    . "$HERE/isac_lib.sh"
    log() { echo "[isac-setup] $*"; }
    pass=0; fail=0
    export CDI_MARKER="$ROOT/cdi-repaired"
    cat > "$ROOT/stub/sudo" <<'SUDO'
#!/usr/bin/env bash
exec "$@"
SUDO
    cat > "$ROOT/stub/nvidia-ctk" <<'CTK'
#!/usr/bin/env bash
echo "$*" >> "$CTK_LOG"
[ -n "${CTK_FAIL:-}" ] && exit 1
case "$*" in *mode=legacy*) touch "$CDI_MARKER" ;; esac
exit 0
CTK
    chmod +x "$ROOT/stub/sudo" "$ROOT/stub/nvidia-ctk"
    export PATH="$ROOT/stub:$PATH" CTK_LOG="$ROOT/ctk.log"

    # A host that already works is left alone: no mode is touched, which matters
    # because legacy is the fallback and not the better configuration.
    : > "$CTK_LOG"; rm -f "$CDI_MARKER"; unset CDI_MARKER
    isac_gpu_container_ok > "$ROOT/gpu.txt" 2>&1 \
        && ok "a working host passes" || bad "a working host passes"
    check "a working host is not reconfigured" "$(wc -c < "$CTK_LOG")" "0"

    # The CDI failure is repaired and the probe retried.
    export CDI_MARKER="$ROOT/cdi-repaired"
    : > "$CTK_LOG"; rm -f "$CDI_MARKER"
    isac_gpu_container_ok > "$ROOT/gpu.txt" 2>&1 \
        && ok "a CDI-broken host is repaired" || bad "a CDI-broken host is repaired"
    grep -q 'mode=legacy' "$CTK_LOG" && ok "legacy mode is set" || bad "legacy mode is set"
    grep -q 'CDI mode with no CDI spec' "$ROOT/gpu.txt" \
        && ok "the repair is reported" || bad "the repair is reported"

    # If the repair itself fails, say what to do by hand rather than carrying on
    # into three image builds that will all fail at the end.
    : > "$CTK_LOG"; rm -f "$CDI_MARKER"; CTK_FAIL=1 \
        isac_gpu_container_ok > "$ROOT/gpu.txt" 2>&1 \
        && bad "an unrepairable host fails" || ok "an unrepairable host fails"
    grep -q 'nvidia-ctk cdi generate' "$ROOT/gpu.txt" \
        && ok "the manual repair is named" || bad "the manual repair is named"

    # Any other GPU failure is reported as itself, not blamed on CDI. The
    # override goes in its own directory ahead of the shared stub rather than
    # on top of it, which would outlive this subshell and break later sections.
    mkdir -p "$ROOT/stub-gpu"
    cat > "$ROOT/stub-gpu/docker" <<'D'
#!/usr/bin/env bash
case "$*" in *"ubuntu:24.04 true") echo "some other docker failure" >&2; exit 125 ;; esac
exit 0
D
    chmod +x "$ROOT/stub-gpu/docker"
    export PATH="$ROOT/stub-gpu:$PATH"
    : > "$CTK_LOG"
    isac_gpu_container_ok > "$ROOT/gpu.txt" 2>&1 \
        && bad "an unrelated failure fails" || ok "an unrelated failure fails"
    check "an unrelated failure is not blamed on CDI" "$(wc -c < "$CTK_LOG")" "0"
    grep -q 'some other docker failure' "$ROOT/gpu.txt" \
        && ok "the real error is shown" || bad "the real error is shown"

    printf '  %d passed, %d failed\n' "$pass" "$fail" > "$ROOT/gpu.count"
)
read -r p _ f _ < "$ROOT/gpu.count"
pass=$((pass + p)); fail=$((fail + f))

echo
echo "== a dApp 002 deployment"
# 002 tracks every UE in the cell at once, so only the recorded dataset suits
# it, and it needs the site and UE map the dataset ships beside each trace.
# restart_script.sh -r would supply those; here compose starts the stack, so
# the deployment has to put them into the profile itself.
echo 002 > "$WORK/isac.dapp"
sed -i 's|^OTA_RUN=001|OTA_RUN=004|' "$WORK/isac.params"
run --no-verify sionna && bad "a simulated source is refused" \
    || ok "a simulated source is refused"
grep -q "places every UE" "$ROOT/out.txt" && ok "says why" || bad "says why"
grep -q -- "--dapp 002 --run 009 ota" "$ROOT/out.txt" \
    && ok "says what to type instead" || bad "says what to type instead"
run --no-verify --force ota || bad "ota switch exited non-zero under dApp 002"
check "dApp 002's own profile"    "$(profkey2 _profile)"  "$OTA2_PROFILE"
check "site taken from the run"   "$(profkey2 site_file)" \
      "/opt/src/applications/isac-dapp-002/run/network.json"
check "ue map taken from the run" "$(profkey2 ue_map_file)" \
      "/opt/src/applications/isac-dapp-002/run/ue_map.csv"
check "the run to mount is recorded" "$(cat "$WORK/ota/run.path")" \
      "$WORK/ota/data/aerial-isac-srs-iq-004"
run ota || bad "verified dApp 002 switch exited non-zero"
grep -q 'logs isac-dapp-002' "$DOCKER_LOG" \
    && ok "dApp 002 is the container inspected" || bad "dApp 002 is the container inspected"

# The trace is cached but its site and UE map are gone. Tracking would simply
# be off, with the maps still arriving, so the run has to be fetched again
# rather than reused.
rm -rf "$WORK/ota/data/aerial-isac-srs-iq-004"
run --no-verify ota || bad "ota re-fetch exited non-zero"
check "a run without its site is fetched again" \
      "$(grep -c 'isac-tracegen:local ota' "$DOCKER_LOG" || true)" "1"
echo 001 > "$WORK/isac.dapp"
sed -i 's|^OTA_RUN=004|OTA_RUN=001|' "$WORK/isac.params"

echo
echo "== changing the dApp"
# The deployment records which dApp it runs, and everything that depends on
# it -- the compose directory, the container name, the profile, the start
# script -- has to follow in one go.
runq --no-verify --dapp 002 --run 005 ota || bad "--dapp 002 exited non-zero"
check "the dApp is recorded"  "$(cat "$WORK/isac.dapp")" "002"
check "the run is recorded"   "$(sed -n 's|^OTA_RUN=\([0-9]*\).*|\1|p' "$WORK/isac.params")" "005"
check "002's profile staged"  "$(profkey2 _profile)" "$OTA2_PROFILE"
check "002's trace requested" "$(sed -n 's|^  path: ||p' "$YAML")" "/data/srs_iq-005.trace"
grep -q "moving from dApp 001 to 002" "$ROOT/out.txt" \
    && ok "says which way it moved" || bad "says which way it moved"

# The arriving dApp must talk to the agent that is already running. Probing
# for a free port would find 5555 free on this host and split the pair.
check "002 given the agent's ports" \
      "$(python3 -c "
import json
c=json.load(open('$DAPP2_DIR/config/e3_config.json'))
a=[x for x in c['e3_manager']['e3_agents'] if x['name']=='NVIDIA_L1'][0]
print(a['agent_rep_port'], a['agent_pub_port'], a['agent_sub_port'])")" \
      "15555 15556 15557"
check "other agents left alone" \
      "$(python3 -c "
import json
c=json.load(open('$DAPP2_DIR/config/e3_config.json'))
a=[x for x in c['e3_manager']['e3_agents'] if x['name']=='OAI_L2'][0]
print(a['agent_rep_port'])")" \
      "9990"
check "002 gets a restart policy" \
      "$([ -f "$DAPP2_DIR/compose.override.yml" ] && echo yes)" "yes"

# start_isac.sh is regenerated, because it names the compose directory, the
# container and -- for 002 only -- the run directory to mount.
grep -q 'isac-dapp-002' "$WORK/start_isac.sh" \
    && ok "start script follows the dApp" || bad "start script follows the dApp"
grep -q 'ISAC_RUN_DIR' "$WORK/start_isac.sh" \
    && ok "start script mounts the run" || bad "start script mounts the run"
check "the old dApp is brought down" \
      "$(grep -c 'rm -f isac-dapp-001' "$DOCKER_LOG" || true)" "1"

# Going back drops the run mount again: 001 has no use for it, and leaving it
# there would pin the instance to a dataset run it is no longer replaying.
runq --no-verify --dapp 001 sionna || bad "--dapp 001 exited non-zero"
check "the dApp is recorded"   "$(cat "$WORK/isac.dapp")" "001"
check "001's profile staged"   "$(profkey _profile)" "$SIM_PROFILE"
grep -q 'ISAC_RUN_DIR' "$WORK/start_isac.sh" \
    && bad "the run mount is dropped" || ok "the run mount is dropped"
# Both images now exist on the instance, so neither direction rebuilds.
check "nothing is rebuilt the second time" \
      "$(grep -c 'compose build' "$DOCKER_LOG" || true)" "0"

# An image that has never been built here is built before anything stops, so
# the instance is not off the air for the minutes that takes.
DOCKER_NO_IMAGE=isac-dapp-002 runq --no-verify --dapp 002 --run 006 ota \
    || bad "a first switch to 002 exited non-zero"
check "the missing image is built" \
      "$(grep -c 'compose build' "$DOCKER_LOG" || true)" "1"
built=$(grep -n 'compose build' "$DOCKER_LOG" | cut -d: -f1 | head -1)
stopped=$(grep -n 'rm -f e3agent-standalone' "$DOCKER_LOG" | cut -d: -f1 | head -1)
if [ "$built" -lt "$stopped" ]; then ok "built before the stack came down"
else bad "built before the stack came down"; fi
echo 001 > "$WORK/isac.dapp"
sed -i 's|^OTA_RUN=00[0-9]|OTA_RUN=001|' "$WORK/isac.params"
fake_start_script

echo
echo "== dApp 002 is refused the combinations it cannot run"
run --no-verify --dapp 002 --run 001 ota && bad "run 001 is refused for 002" \
    || ok "run 001 is refused for 002"
grep -q "Scene A" "$ROOT/out.txt" && ok "says why run 001 will not do" \
    || bad "says why run 001 will not do"
run --no-verify --dapp 002 sionna && bad "a simulated source is refused for 002" \
    || ok "a simulated source is refused for 002"
# A source that was inherited rather than typed has to be identified as such,
# or the complaint is about a word the reader never wrote.
run --no-verify --dapp 002 && bad "an inherited source is refused too" \
    || ok "an inherited source is refused too"
grep -q "You named no source" "$ROOT/out.txt" \
    && ok "says where the source came from" || bad "says where the source came from"
run --no-verify --dapp 002 sionna || true
grep -q "You named no source" "$ROOT/out.txt" \
    && bad "and not when it was typed" || ok "and not when it was typed"
check "a refused change leaves the dApp alone" "$(cat "$WORK/isac.dapp")" "001"

echo
printf '  %d passed, %d failed\n' "$pass" "$fail"
[ "$fail" -eq 0 ]
