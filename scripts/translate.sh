#!/usr/bin/env bash
# Translates the game's own code (default.xex and its two modules) to C++.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
app="$base/fm4-app"
rexglue="$base/sdk-fm4-sw2/out/linux-amd64/Release/rexglue"
log="$base/fm4-codegen.log"
[ -x "$rexglue" ] || { echo "Generator missing: $rexglue (run: ./build.sh sdk)"; exit 1; }

game="$FM4_GAME"
echo "Game: $game"

[ -d "$app" ] || git clone -q --branch v0.4.0 https://github.com/i2kiselev/fm4-static-recomp "$app"
cd "$app"
python3 -I tools/release_analysis.py --game-root "$game"
image="$(sed -n 's/^set(FM4_CODE_IMAGE "\(.*\)")$/\1/p' .local/generated/code-image.cmake)"
echo "Translating... log: $log"
rm -f "$log"
if "$rexglue" --log-level info --log-file "$log" codegen ".local/generated/$image/fm4_manifest.toml" > "$log.out" 2>&1; then
  echo "DONE: $(find .local/generated -name '*.cpp' | wc -l) C++ files"
else
  echo "ERROR. Last lines:"; tail -30 "$log.out"; [ -f "$log" ] && tail -30 "$log"; exit 1
fi
