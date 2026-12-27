#!/usr/bin/env bash
# Checks tools, GPU libraries and game version before anything is built.
set -uo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
[ -f "$base/venv/bin/activate" ] && source "$base/venv/bin/activate"
bad=0
no() { echo "  MISSING  $1"; bad=1; }
echo "Tools"
for t in git cmake ninja clang clang++ gcc make python3; do command -v "$t" >/dev/null || no "$t"; done
python3 -c 'import sys; sys.exit(sys.version_info < (3, 11))' 2>/dev/null || no "Python 3.11 or newer"
python3 -c 'import xxhash' 2>/dev/null || no "Python module xxhash (pip install xxhash)"
[ -x "$DEVKITPRO/devkitA64/bin/aarch64-none-elf-g++" ] || no "devkitA64 in $DEVKITPRO"
[ -d "$DEVKITPRO/libounce" ] || no "libounce in $DEVKITPRO (https://github.com/ouncebrew/libounce)"
for l in libz.a libzstd.a; do [ -f "$DEVKITPRO/portlibs/switch/lib/$l" ] || no "$l (dkp-pacman -S switch-zlib switch-libzstd)"; done
echo "GPU libraries"
[ -f "$DRAKO3D_INCLUDE/drako3d.h" ] || no "$DRAKO3D_INCLUDE/drako3d.h"
[ -f "$DRAKO3D_LIBRARY" ] || no "$DRAKO3D_LIBRARY"
[ -f "$UAM2RT_DIR/lib/libuam2rt.a" ] || no "$UAM2RT_DIR/lib/libuam2rt.a"
if [ ! -f "$UAM2RT_DIR/include/uam2rt.h" ]; then no "$UAM2RT_DIR/include/uam2rt.h"
elif ! grep -q uam2rtCompileGlsl "$UAM2RT_DIR/include/uam2rt.h"; then echo "  WRONG    this uam2rt cannot compile GLSL: see README, step 2"; bad=1; fi
echo "Game: $FM4_GAME"
want=3618e85af83e972ddcc1b0d0dd808e78e29ab4ab3890a15b31c210a6a3e93e09
if [ ! -f "$FM4_GAME/default.xex" ]; then no "$FM4_GAME/default.xex"
else
  got="$(sha256sum "$FM4_GAME/default.xex" | cut -d' ' -f1)"
  if [ "$got" = "$want" ]; then echo "  OK       Disc 1, 1.0 USA"
  else echo "  WARNING  this is not the tested 1.0 USA disc: see README, step 3"; echo "           $got"; fi
fi
[ $bad = 0 ] && echo "Ready." || { echo "Fix the lines above, then run ./build.sh check again."; exit 1; }
