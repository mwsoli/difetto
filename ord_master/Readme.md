# Running difetto against OpenROAD master

difetto's flake pins OpenROAD `dcf3613` (2026-02-17) and applies
[`nix/ord-scan_opt.patch`](../nix/ord-scan_opt.patch), which is where the whole
`opt` strategy comes from: at that revision `Dft::scanOpt()` is a stub that logs
*"Scan Opt is not currently implemented"*.

The scan optimizer has since been upstreamed, and in a much larger form —
`openroad/dft/src/optimizer/` now holds `Opt.cpp`, `KMeans.cpp` and
`NNReorder.cpp`, and `scan_opt` takes a `-rebalance_chains` flag. Nothing here
patches OpenROAD; the patch is simply unnecessary on master.

What *is* needed is on the LibreLane side, because master changed three things
LibreLane still depends on. This directory holds the glue.

## Quick start

```bash
# 1. the PDK revision LibreLane pins, into the default root (~/.ciel)
ciel enable --pdk sky130 8afc8346a57fe1ab7934ba5a6056ea8b43078e71

# 2. OpenROAD master — submodules are mandatory, bazelisk is not installed
git clone https://github.com/The-OpenROAD-Project/OpenROAD.git ~/work/ord-master
cd ~/work/ord-master && git submodule update --init --recursive --depth 1
nix shell nixpkgs#bazelisk --command \
  bazelisk build --jobs=4 //:openroad //python/openroad:openroad_wheel //:openroad-qt

# 3. the glue, from inside difetto's dev shell
cd /path/to/difetto && nix develop
./ord_master/setup.sh ~/work/ord-master

# 4. run
export PATH=~/work/ord-master/wrapper:$PATH
BENCH_CORES=4 python3 bench/benchmark.py 's27'
```

Each step is expanded below. To go back to the pinned OpenROAD, drop the
wrapper from `PATH`; nothing else changes.

## Building OpenROAD

OpenROAD removed its CMake build on 2026-11-01 (`1ae778b`); the top-level
`CMakeLists.txt` is now a `FATAL_ERROR` stub pointing at Bazel. Submodules must
be checked out or analysis fails with `no such package 'openroad/sta'`.

Neither difetto's dev shell nor a typical distro provides `bazelisk`, so pull it
in for the build:

```bash
git clone https://github.com/The-OpenROAD-Project/OpenROAD.git ~/work/ord-master
cd ~/work/ord-master
git submodule update --init --recursive --depth 1
nix shell nixpkgs#bazelisk --command \
  bazelisk build --jobs=4 //:openroad //python/openroad:openroad_wheel //:openroad-qt
```

`//:openroad` has no GUI. difetto's `OpenROAD.DumpCongestionHeatmap` passes
`-gui`, so `//:openroad-qt` is required too.

Budget roughly an hour on 20 cores (~32 min for the first two targets, ~16 for
`-qt`, much of it served from the remote cache), about 2.5 GB in the checkout
and another 2.6 GB in `~/.cache/bazel`. Lower `--jobs` if memory is tight; the
Qt and or-tools translation units are the heavy ones.

## Installing the PDK

`bench/benchmark.py` passes only `pdk`/`scl` to the flow, so LibreLane resolves
the PDK root itself: `$PDK_ROOT`, falling back to `~/.ciel`. If neither holds a
complete PDK the flow fails with *"The PDK sky130A was not found"*. Install the
revision LibreLane pins in `librelane/pdk_hashes.yaml`:

```bash
ciel enable --pdk sky130 8afc8346a57fe1ab7934ba5a6056ea8b43078e71
```

That uses the default root, `~/.ciel`, and then `PDK_ROOT` need not be set at
all. Pass `--pdk-root` to install elsewhere, and export `PDK_ROOT` to match.

## Setting up

From inside `nix develop`, so the LibreLane being patched is the one the flow
will use:

```bash
./ord_master/setup.sh ~/work/ord-master
```

Then:

```bash
export PATH=~/work/ord-master/wrapper:$PATH
export PDK_ROOT=$HOME/.volare
BENCH_CORES=4 python3 bench/benchmark.py 's27'
```

Re-run `setup.sh` after bumping the `librelane` flake input — it copies
LibreLane's scripts rather than vendoring them, so the copy goes stale.

## What the glue does

### `openroad` — the wrapper

Shadows the nix `openroad` on `PATH` and dispatches:

- **`-python`** was removed from master (`openroad/Main.cc` errors and exits 1).
  LibreLane still uses it for every `OdbpyStep` (`steps/odb.py`) and for
  `STAPostPNR` (`steps/openroad.py`). Those invocations go to a venv holding the
  official `openroad` wheel. `-metrics` is dropped on that path, which
  `OdbpyStep` tolerates — it guards the file with `os.path.exists`.
- **`-gui`** goes to `//:openroad-qt` with `QT_QPA_PLATFORM=offscreen`.
- Everything else goes straight to `//:openroad`.

### `sta3_compat.tcl` — the corner shim

Master bundles a fork of OpenSTA whose multi-mode/multi-corner rework removed
the corner API LibreLane's Tcl is written against — `define_corners`,
`read_liberty -corner`, `sta::corners`, `sta::find_corner`. Without this the
flow dies at `OpenROAD.Floorplan` with `sta_unknown define_corners`. Upstream
LibreLane has not ported this either.

A LibreLane corner maps 1:1 onto a scene, so the shim re-implements the old
spellings on top of `define_scene`: it buffers the libraries from
`read_liberty -corner`, creates one scene per corner in a finalize pass wrapped
around `read_pnr_libs`/`read_timing_info` (scenes must be defined after their
Liberty files are read), and rewrites `-corner` to `-scene`/`-scenes` elsewhere.

The translation table is built by scanning `::sta::cmd_args` rather than
hand-listed, so a command LibreLane passes `-corner` to cannot be missed;
`worst_slack`, `worst_negative_slack` and `total_negative_slack` are named
explicitly because they register no arg spec. OpenROAD's own commands
(`set_wire_rc`, `set_layer_rc`) already alias `-corner` themselves in
`ord::scene_from_corner_arg` and are left alone.

The file is inert when `define_corners` exists, so one script tree serves both
OpenROAD versions and the two can be compared with identical scripts.

## Known gaps

- **`bench/collect_results.py` raises `KeyError`** on
  `dft__chain_twl_internal__{init,post_opt}__chain:chain_0` (lines 133, 137).
  Master emits only the non-`_internal_` pair; it does not compute internal TWL
  at all, so those two columns have no source on master.
- **TWL units changed.** Master reports microns (`dbuToMicrons`); the patch
  reported raw DBU, which is 1000× larger on sky130. The `TWL Drop` column is a
  ratio and is unaffected. Note that rescaling does not make the two builds
  comparable regardless — they run different algorithms on different placement.
- **ODB schema is not backward compatible.** Master writes 0.143; the pinned
  build reads at most 0.126. A flow is all-master or all-pinned, never mixed.
