#!/usr/bin/env bash
# Downloads the renderer's source and the SDK, applies the Switch 2 patch and builds the code generator.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
sdk="$base/sdk-fm4-sw2"; fh1src="$base/fh1-nx2-src"; log="$base/fm4-sdk.log"
[ -f "$base/venv/bin/activate" ] && source "$base/venv/bin/activate"
[ -d "$fh1src" ] || git clone --depth 1 --branch v0.3.0-rc1 https://github.com/HDErick/fh1-nx2 "$fh1src"
if [ ! -f "$sdk/.fm4-ready" ] && [ ! -x "$sdk/out/linux-amd64/Release/rexglue" ]; then
  if [ -e "$sdk" ]; then echo "$sdk is incomplete: delete it and run this step again."; exit 1; fi
  git clone https://github.com/i2kiselev/shiftglue-sdk "$sdk"
  git -C "$sdk" checkout -q -b fm4-sw2 910f900ca7fb86f5f8f75fb31723677302b88b21
  gzip -dc "$FM4_KIT/patches/sdk-switch2.patch.gz" | git -C "$sdk" apply --index --whitespace=nowarn -
  git -C "$sdk" submodule update --init --depth 1 --jobs 8
  ffmpeg="$sdk/patches/ffmpeg-0604b46-switch.patch"
  if [ -f "$ffmpeg" ] && [ ! -f "$sdk/thirdparty/FFmpeg/config_switch_aarch64.h" ]; then
    git -C "$sdk/thirdparty/FFmpeg" apply --whitespace=nowarn "$ffmpeg"
  fi
  touch "$sdk/.fm4-ready"
fi
if [ ! -x "$sdk/out/linux-amd64/Release/rexglue" ]; then
  echo "Building the code generator... log: $log"
  cd "$sdk"
  { cmake --preset linux-amd64 -DPython3_EXECUTABLE="$(command -v python3)" &&
    cmake --build out/build/linux-amd64 --config Release --target rexglue -j "$FM4_JOBS"; } > "$log" 2>&1 \
    || { echo "ERROR. Last lines:"; tail -30 "$log"; exit 1; }
fi
echo "DONE: $sdk"
