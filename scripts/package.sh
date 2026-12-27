#!/usr/bin/env bash
# Gathers the folder for the SD card. The game's own files are not copied.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
from="$base/fm4-app/package/switch/fm4-nx"; to="$FM4_KIT/out/sdmc/switch/fm4-nx"
for f in fm4nx.nro deko3d_glsl.bin fh1_shaders.nfsspv; do [ -f "$from/$f" ] || { echo "Missing $from/$f"; exit 1; }; done
mkdir -p "$to/game_root"
cp "$from/fm4nx.nro" "$from/deko3d_glsl.bin" "$from/fh1_shaders.nfsspv" "$FM4_KIT/CREDITS.txt" "$to/"
echo "DONE: copy the content of $FM4_KIT/out/sdmc to the SD card, then your Disc 1 into switch/fm4-nx/game_root"
