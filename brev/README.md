# Running the ISAC dApp on a Brev Launchable

These scripts stand up one of the ISAC dApps end to end on a single GPU
instance: they build the trace generator, the RAN E3 agent and the dApp from
source, generate or download a trace, wire the two halves together and start
the stack with its visualizer on port 5001.

Everything is fetched from public sources and no credential is required. A
deployment needs only a GPU instance type and, optionally, a tag to pin.

## What is here

| File | Role |
| --- | --- |
| `bootstrap_isac.sh` | Paste into the Launchable's setup-script field. Clones this repository and execs `setup_isac_source.sh` from it. |
| `setup_isac_source.sh` | The real deployment: eleven stages from GPU check to launch. |
| `isac_lib.sh` | Shared data-source table, parameter handling and progress reporting. Sourced by the other two. |
| `reconfigure_isac.sh` | Changes the data source, the dataset run or the dApp on a running instance. |
| `test_reconfigure_isac.sh` | 145 checks over the above, against a stubbed `docker`. Runs anywhere; needs no GPU. |

The bootstrap exists because Brev caps the setup-script field at 16 KiB. Rather
than paste the whole build in and keep trimming it to fit, the field holds a
short clone-and-exec and the deployed logic stays here, versioned and
reviewable.

## Deploying

Paste `bootstrap_isac.sh` into the Launchable's **setup script** field. It must
begin with exactly `#!/bin/bash`, which Brev requires. Use **VM Mode**: the
script expects to run once, as the `ubuntu` user, with `sudo`.

Launch parameters, all optional:

| Parameter | Default | Notes |
| --- | --- | --- |
| `ISAC_SDK_REF` | default branch | Tag, branch or commit. Pin a tag: a Launchable that works today should still work in a month. |
| `DAPP` | `001` | Which dApp to deploy. See below. |
| `DATA_SOURCE` | `sionna` | Which trace to deploy with. See below. |
| `OTA_RUN` | `001` | Which recorded run `ota` replays, `001` to `009`. |
| `RAN_VERSION` | `26.2.1` | `aerial-cuda-accelerated-ran` tag. |
| `HF_TOKEN` | unset | Only if the OTA dataset becomes gated. |
| `ISAC_SDK_REPO` | this repository | Override to deploy from a fork. |

Expose **only** port 5001, through a Secure Link. The E3AP ports are a
localhost transport between the agent and the dApp and must not be published.

Brev does not re-run the setup script after an instance restart, so the stack is
left with a Docker restart policy and `~/workspace/start_isac.sh` for the cases
that need a manual start.

## Which dApp

| `DAPP` | What it does | Works with |
| --- | --- | --- |
| `001` | Bistatic: one UE and one O-RU, a range-Doppler map and a power-delay profile. | any data source |
| `002` | Multistatic: a map and CFAR detections for every UE in the cell, fused into tracks on a site plan. | `ota`, runs `002` to `009` |

dApp 002 is restricted to the dataset because it needs several UEs and a site
to place them on, and the trace generator produces one UE and no geometry.
Within the dataset it needs a Scene B run: run `001` is Scene A, a single UE.
Both constraints are checked before anything is built.

A dataset run ships the two files dApp 002 needs for tracking — `network.json`
placing the O-RU and the UEs, and `ue_map.csv` naming the IMSI each RNTI held.
Upstream these are supplied by `restart_script.sh -r`, which this deployment
does not use because it starts the stack with Compose directly and that script
rebuilds the image. The deployment writes them into the staged profile instead
and mounts the run directory in the same place.

## Data sources

| Source | Trace | Cost on an L40S |
| --- | --- | --- |
| `synth` | analytic stub, no ray tracing | ~30 s |
| `sionna` | one target crossing an empty scene | ~2 min |
| `sionna-traj` | a target walking a waypoint path through the `san_francisco` scene | ~2 min 16 s, ~4 GB on disk |
| `ota` | one recorded run of the `aerial-isac-srs-iq` dataset from HuggingFace | 2 to 7 min to download, 11-28 GB |

`synth` and `sionna` deliberately use different trace file names even though
they share a DSP profile, because a switch treats an existing trace as reusable
and would otherwise hand a cached `synth` trace to `sionna`.

The DSP profiles are not interchangeable. `examples/ota/` and
`examples/simulation/` differ in `window_stride`, `svd_num_clutter`,
`range_max_m`, `carrier_freq_hz`, `slot_rate_hz` and timing-advance correction,
so a trace replayed under the wrong one runs happily and produces meaningless
maps, and dApp 002's profile is a different shape again. `isac_resolve` is the
single place that pairs a dApp and a source with a profile.

### Dataset runs

`ota` downloads one run, named by `OTA_RUN`, and not the whole dataset: the
nine runs come to 141 GB. The run's trace moves to the agent's data directory
and the rest of the run stays where it landed, under `~/workspace/ota/data/`,
because dApp 002 mounts it.

Each run keeps its own trace file name, so moving between runs does not hand
the previous run's trace to the new one, and a run already downloaded comes
back without downloading it again:

```
~/workspace/reconfigure_isac.sh --run 004 ota
```

Run `001` is Scene A: one UE, with people and a car. Runs `002` to `009` are
Scene B: four UEs and one O-RU around a marked area. The [dataset
card](https://huggingface.co/datasets/nvidia/aerial-isac-srs-iq) says what each
one holds.

## Reconfiguring afterwards

`reconfigure_isac.sh` changes a running deployment in place. It is installed
next to `start_isac.sh`:

```
~/workspace/reconfigure_isac.sh sionna-traj      # another data source
~/workspace/reconfigure_isac.sh --run 004 ota    # another recorded run
~/workspace/reconfigure_isac.sh --dapp 002 --run 009 ota
~/workspace/reconfigure_isac.sh --help
```

Omit the source to keep whichever the instance is already replaying, which is
what makes `--dapp` and `--run` usable on their own. `--force` regenerates a
trace that is already on disk, and `--no-verify` returns without waiting for
the first maps.

Only a dApp change builds anything, and only the first time that dApp is used
on the instance; both images then stay cached, so moving back and forth after
that costs a restart. Everything else reuses what the deployment left behind —
the generator image, the SDK checkout and both Compose stacks — so a switch
produces the trace, repoints config and restarts. A source or run whose trace
is already on disk switches without regenerating anything.

Changing dApp also rewrites `start_isac.sh`, gives the arriving dApp the E3AP
ports the agent is already using rather than probing for free ones, and for
dApp 002 mounts the dataset run that holds the site and UE map it tracks with.

Every change pays a restart, dominated by Triton reloading its model, so expect
a minute or two before the first maps appear.

## Simulation parameters

Scene geometry, the radio configuration and a few DSP overrides live in
`~/workspace/isac.params`, which is generated on first use and is meant to be
edited. Change a value there and re-run the switch with `--force`.

The point of the file is that the generator arguments and the dApp's DSP
profile are derived from one source. Editing the generator command by hand
changes the trace without changing the profile that interprets it, which is a
silent way to produce wrong maps. `reconfigure_isac.sh --show-params` prints
the current values.

A file written by an older deployment is upgraded in place: sections it has
never seen are appended whole, comments included, and existing edits are left
alone. A section with a *hole* in it is treated as someone having deleted a
line and still fails the load, rather than being quietly reverted to a default
they may have meant to change.

## Host constraints worth knowing

Nothing is installed into the host Python. Brev's image is Ubuntu 22.04 with
Python 3.10, while this SDK requires >=3.11 and its Dr.Jit CPU backend needs an
LLVM runtime that 22.04 does not package. Trace generation therefore runs in a
container that brings its own Python.

Managed GPU hosts run NVIDIA DCGM, whose `nv-hostengine` binds port 5555 — the
same port the agent wants for E3AP REP. The setup script detects this and moves
the agent and the dApp together to 15555/15556/15557; moving one side alone
leaves the dApp waiting on the old port forever.

`RAN_VERSION` is a pin, not a preference. The agent and the dApp share a
shared-memory protocol that is not stable across RAN releases. Building the
agent from a different release yields a stack that looks entirely healthy —
E3 setup succeeds, both containers stay up — while every indication arrives
without I/Q samples and the maps stay empty.

## Tests

```
./test_reconfigure_isac.sh
```

Runs in about 35 seconds on any Linux host, with no GPU, no Docker and no
network. A stub `docker` on `PATH` stands in for the image checks, the trace
generator and the dataset download, and asserts on the arguments it was given.
The suite covers argument handling, the dApp and source/profile pairing,
parameter load and upgrade, generator arguments against the validated
defaults, dataset run selection, preflight failures, progress reporting and
the container GPU probe. Changing dApp is covered end to end: the recorded
choice, the staged profile, the ports handed to the arriving dApp, the
regenerated start script, the combinations dApp 002 refuses, and that the
image is built before the running stack is taken down.

The download command is not restated in the test. It lives in the entrypoint
`setup_isac_source.sh` writes into the generator image, and the test lifts it
out of there and runs it against a stub `hf`, so the assertion that it fetches
one run cannot drift from the command that actually runs.
