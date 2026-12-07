#!/bin/bash
# Brev Launchable setup script -- bootstrap.
#
# Brev caps the setup-script field at 16 KiB and requires this exact shebang.
# Rather than paste the whole build in and keep trimming it to fit, this clones
# the SDK and hands over to the real script committed alongside the source. The
# deployed logic is then versioned, reviewable and no longer size-limited, and
# the helper scripts travel with it.
#
# Launch parameters consumed here:
#   ISAC_SDK_REF   tag, branch or commit to check out            (recommended)
#   ISAC_SDK_REPO  overrides the clone URL, for a fork              (optional)
# DAPP, DATA_SOURCE, OTA_RUN, HF_TOKEN and RAN_VERSION are read by the script
# this execs and reach it through the environment.
set -euo pipefail

WORK="$HOME/workspace"
SDK="$WORK/aerial-isac-sdk"
REPO="${ISAC_SDK_REPO:-https://github.com/NVIDIA/aerial-isac-sdk.git}"
REF="${ISAC_SDK_REF:-}"
# These arrive from a web form, where a trailing space or newline is invisible
# and makes the URL 404 -- which git reports as a request for a username, not
# as a bad address. Neither value can legitimately contain whitespace.
REPO="$(printf '%s' "$REPO" | tr -d '[:space:]')"
REF="$(printf '%s' "$REF" | tr -d '[:space:]')"
log() { echo "[isac-bootstrap] $*"; }

log "installing git and git-lfs"
# The Brev image carries NVIDIA's CUDA apt repository, which is sometimes
# mid-sync. apt-get update then exits non-zero over an index this script never
# reads, which under set -e would end the deploy. Install each package on its
# own so one unavailable package cannot block the other, and judge the result
# by what is on PATH afterwards rather than by apt's exit status.
sudo apt-get update -qq || log "  apt indexes refreshed incompletely"
for pkg in git git-lfs; do
    sudo DEBIAN_FRONTEND=noninteractive apt-get install -y -qq "$pkg" \
        || log "  apt could not install $pkg"
done
if ! command -v git >/dev/null; then
    log "ERROR: git is missing and apt could not install it. The package"
    log "  indexes did not refresh. A mirror mid-sync usually clears within"
    log "  a few minutes, so try the deploy again."
    exit 1
fi
# The package only provides the binary. Without registering the filters a clone
# silently yields pointer stubs instead of anything tracked through LFS. The
# SDK tracks nothing that way today, which is why a missing git-lfs is worth a
# line in the log rather than a failed deploy.
if command -v git-lfs >/dev/null; then
    git lfs install --skip-repo >/dev/null
fi

mkdir -p "$WORK"
log "cloning the SDK${REF:+ at $REF}"
rm -rf "$SDK"
# --depth 1 --branch covers a tag or a branch. A bare commit SHA cannot be
# fetched shallowly, so fall back to a full clone and check out after.
if ! git clone -q --depth 1 ${REF:+--branch "$REF"} "$REPO" "$SDK" 2>/dev/null; then
    rm -rf "$SDK"
    git clone -q "$REPO" "$SDK" || {
        log "ERROR: cannot clone '$REPO' from this instance."
        # Quoted, because the usual cause is a character that is hard to see
        # unquoted: git asks for a username whenever the URL 404s, so a typo
        # and a genuinely private repository fail identically.
        log "  If git asked for a username, that URL returned 404. Check it"
        log "  for a stray character, and that the repository is public."
        exit 1; }
    [ -z "$REF" ] || git -C "$SDK" -c advice.detachedHead=false checkout -q "$REF" || {
        log "ERROR: '$REF' is not a ref in $REPO"; exit 1; }
fi

RUN="$SDK/brev/setup_isac_source.sh"
[ -f "$RUN" ] || {
    log "ERROR: $RUN is missing at ${REF:-the default branch}."
    log "  A revision published before brev/ was added will not have one."
    exit 1; }

log "handing over to brev/setup_isac_source.sh"
exec bash "$RUN"
