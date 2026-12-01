#!/usr/bin/env bash
# Prepare a Bazel-built OpenROAD master checkout to be driven by LibreLane and
# difetto. Run from inside `nix develop` so the LibreLane whose scripts are
# patched is the one the flow will actually use.
#
#   ./ord_master/setup.sh ~/work/ord-master
#
# Creates, inside the given OpenROAD checkout:
#   venv/              the openroad wheel plus what LibreLane's odbpy scripts import
#   librelane-scripts/ a copy of LibreLane's scripts carrying sta3_compat.tcl
#   wrapper/openroad   the stand-in to put on PATH
#
# Nothing of LibreLane's is vendored into difetto: the copy is made here, at
# setup time, from whichever LibreLane the dev shell provides. Re-run this after
# bumping the librelane flake input.
set -euo pipefail

here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <openroad-master-checkout>" >&2
  exit 2
fi
ord_root="$(readlink -f "$1")"

# ---------------------------------------------------------------- build check
real="$ord_root/bazel-bin/openroad/openroad"
wheel_glob=("$ord_root"/bazel-bin/python/openroad/openroad-*.whl)
if [ ! -x "$real" ] || [ ! -e "${wheel_glob[0]}" ]; then
  cat >&2 <<EOF
$ord_root does not look built. OpenROAD removed its CMake build on 2026-11-01;
Bazel is the only supported route, and the OpenSTA submodule must be present or
analysis fails with "no such package 'openroad/sta'":

  cd $ord_root
  git submodule update --init --recursive --depth 1
  bazelisk build //:openroad //python/openroad:openroad_wheel //:openroad-qt
EOF
  exit 1
fi

# ----------------------------------------------------------------- wheel venv
# The wheel is abi3, so it installs into the dev shell's interpreter whatever
# its minor version. click/rich/pyyaml are what LibreLane's odbpy scripts import
# alongside odb and openroad.
echo "Creating venv at $ord_root/venv…"
python3 -m venv "$ord_root/venv"
"$ord_root/venv/bin/python3" -m pip install --quiet --upgrade pip
"$ord_root/venv/bin/python3" -m pip install --quiet \
  "${wheel_glob[0]}" click rich pyyaml
"$ord_root/venv/bin/python3" -c 'import odb; from openroad import Tech, Design' \
  || { echo "the openroad wheel does not import; aborting" >&2; exit 1; }

# -------------------------------------------------------- patched script tree
scripts="$(python3 -c 'from librelane.common import get_script_dir; print(get_script_dir())')"
echo "Copying LibreLane scripts from $scripts…"
rm -rf "$ord_root/librelane-scripts"
cp -rL "$scripts" "$ord_root/librelane-scripts"
chmod -R u+w "$ord_root/librelane-scripts"

cp "$here/sta3_compat.tcl" "$ord_root/librelane-scripts/openroad/common/sta3_compat.tcl"
cat >> "$ord_root/librelane-scripts/openroad/common/io.tcl" <<'EOF'

# Compatibility with OpenROAD master's OpenSTA fork (modes/scenes).
# Inert on builds that still provide define_corners.
source $::env(SCRIPTS_DIR)/openroad/common/sta3_compat.tcl
EOF

# --------------------------------------------------------------- the wrapper
install -D -m755 "$here/openroad" "$ord_root/wrapper/openroad"

cat <<EOF

Done. To run difetto against this OpenROAD:

  export PATH=$ord_root/wrapper:\$PATH
  export PDK_ROOT=\$HOME/.volare      # wherever ciel put the PDK
  python3 bench/benchmark.py 's27'

EOF
