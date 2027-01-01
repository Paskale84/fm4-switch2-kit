#!/usr/bin/env bash
# Sets up everything on Ubuntu (or Bazzite, or another Linux with podman) and builds the game. It can be run again:
# it goes on from where it stopped. See README.md.
# Usage, from a normal terminal (not as root):
#   bash setup-linux.sh                              finds your extracted Disc 1 by itself
#   FM4_GAME=/path/to/disc1 bash setup-linux.sh      if it does not find it (the folder that holds default.xex)
#   bash setup-linux.sh fast                         quicker build, slightly slower game (for tests)
# Optional: FM4_BASE=/path (work folder, about 60 GB; default: work/ next to this script).
set -euo pipefail
kit="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
box="${FM4_BOX:-fm4-switch2}"
fail() { echo; echo "ERROR: $*"; exit 1; }
step() { echo; echo "== $*"; }

if [ "${1:-}" != inside ]; then
  mode="${1:-}"
  case "$mode" in ""|fast) ;; *) fail "usage: bash setup-linux.sh   or   bash setup-linux.sh fast";; esac
  [ "$(id -u)" != 0 ] || fail "run it without sudo"
  base="${FM4_BASE:-$kit/work}"
  case "$base$kit" in *[[:space:]]*) fail "the paths must not contain spaces: $kit, $base";; esac
  # Ubuntu and Debian do not have them; Bazzite does.
  if ! command -v distrobox >/dev/null || ! command -v podman >/dev/null; then
    command -v apt-get >/dev/null || fail "install podman and distrobox, then run this again"
    step "Installing podman and distrobox (asks for your password)"
    sudo apt-get update || echo "WARNING: apt update failed, trying anyway"
    sudo apt-get install -y podman distrobox uidmap || fail "podman and distrobox could not be installed: see the lines above"
  fi
  export DBX_CONTAINER_MANAGER=podman

  mkdir -p "$base"
  step "Looking for your extracted Disc 1"
  want=3618e85af83e972ddcc1b0d0dd808e78e29ab4ab3890a15b31c210a6a3e93e09
  game=""
  candidates() {
    if [ -n "${FM4_GAME:-}" ]; then find -L "$FM4_GAME" -maxdepth 2 -iname default.xex 2>/dev/null || true
    else find "$HOME" /run/media /var/mnt /media /mnt -path "*/.local/share/containers" -prune -o -iname default.xex -print 2>/dev/null || true; fi
  }
  while IFS= read -r x; do
    if [ -f "$x" ] && [ "$(sha256sum "$x" | cut -d' ' -f1)" = "$want" ]; then game="$(dirname "$x")"; break; fi
  done < <(candidates)
  [ -n "$game" ] || fail "no extracted Disc 1 (1.0 USA) found. Try: FM4_GAME=/path/to/the/folder/with/default.xex bash $0"
  free_gb=$(df -Pk "$base" | awk 'NR==2{print int($4/1048576)}')
  echo "Free space: $free_gb GB"
  if [ ! -d "$base/fm4-app" ] && [ "$free_gb" -lt 60 ]; then fail "at least 60 GB free are needed in $base"; fi
  case "$game" in *[[:space:]]*) fail "the path of the game contains spaces: $game";; esac
  if [ -z "$(find -L "$game" -maxdepth 1 -type d -iname media -print -quit)" ]; then
    echo "WARNING: there is no media folder next to default.xex. The build does not need it, but the game on the SD card does."
  fi
  echo "Game: $game"

  if ! distrobox list 2>/dev/null | awk -F'|' '{gsub(/ /,"",$2); print $2}' | grep -qx "$box"; then
    step "Creating the Ubuntu 26.04 container ($box)"
    distrobox create --yes -i docker.io/library/ubuntu:26.04 -n "$box"
  fi
  # devkitPro: from its official image on Docker Hub (the website often refuses direct downloads).
  dkp="$base/devkitpro"
  if [ ! -f "$dkp/.fm4-ready" ]; then
    step "devkitPro from its official image (about 700 MB to download)"
    log="$base/devkitpro.log"; : > "$log"
    image=docker.io/devkitpro/devkita64:20260219
    podman pull "$image" || fail "cannot download $image"
    podman rm -f fm4-dkp >/dev/null 2>&1 || true
    script=$(cat <<'INSIDE'
set -eu
cd /tmp
get() { if command -v curl >/dev/null; then curl -fsSL -o "$2" "$1"; else wget -q -O "$2" "$1"; fi; }
if dkp-pacman -Sy --noconfirm devkitA64; then echo "FM4: compiler updated"; else echo "FM4: compiler NOT updated, the image's one stays"; fi
if get https://raw.githubusercontent.com/ouncebrew/ounce-devkit/707bcc9f2ce4042bd34eff03b6d3f7eb2670aa2b/install.sh ounce.sh && sh ounce.sh; then
  echo "FM4: libounce from the package"
else
  echo "FM4: libounce from its source"
  git clone --depth 1 --branch 20261127 https://github.com/ouncebrew/libounce libounce
  make -C libounce/nx -j4 switch2
  make -C libounce/nx install-switch2
fi
rm -rf /opt/devkitpro/devkitARM
for f in devkitA64/bin/aarch64-none-elf-g++ libounce/switch2_rules libounce/switch.specs portlibs/switch/lib/libz.a portlibs/switch/lib/libzstd.a; do
  [ -e "/opt/devkitpro/$f" ] || { echo "FM4: missing $f"; exit 1; }
done
/opt/devkitpro/devkitA64/bin/aarch64-none-elf-gcc --version | head -1
echo "FM4: READY"
INSIDE
)
    echo "Preparing the compiler and libounce... log: $log"
    podman run --name fm4-dkp "$image" bash -c "$script" >> "$log" 2>&1 || { tail -25 "$log"; fail "devkitPro could not be prepared, log: $log"; }
    grep "^FM4:" "$log" || true
    rm -rf "$dkp"
    podman cp fm4-dkp:/opt/devkitpro - | tar -x -C "$base" || fail "devkitPro could not be copied"
    [ -x "$dkp/devkitA64/bin/aarch64-none-elf-g++" ] || fail "devkitPro was copied incompletely"
    touch "$dkp/.fm4-ready"
    podman rm -f fm4-dkp >/dev/null 2>&1 || true
  fi
  step "Entering the container (the first time takes a few minutes)"
  exec distrobox enter "$box" -- bash "$kit/setup-linux.sh" inside "$game" "$base" "$mode"
fi

game="$2"
base="$3"
mode="${4:-}"
export DEVKITPRO=/opt/devkitpro
log="$base/setup.log"
run() { echo "\$ $*" >> "$log"; "$@" >> "$log" 2>&1 || { echo; echo "ERROR in: $*"; tail -25 "$log"; echo "Full log: $log"; exit 1; }; }

step "1/7 Ubuntu tools"
if [ ! -f /opt/.fm4-apt ]; then
  run sudo apt-get update
  run sudo env DEBIAN_FRONTEND=noninteractive apt-get install -y git curl wget ca-certificates gnupg cmake ninja-build clang gcc g++ make \
    meson flex bison python3-venv python3-pip pkg-config zip unzip xz-utils zstd libx11-xcb-dev libwayland-dev libasound2-dev libpulse-dev \
    libxext-dev libxrandr-dev libxcursor-dev libxi-dev libxss-dev libxtst-dev libxkbcommon-dev libegl-dev libgl-dev \
    libdbus-1-dev libudev-dev
  sudo mkdir -p /opt && sudo touch /opt/.fm4-apt
fi

step "2/7 devkitPro and libounce"
if [ -e /opt/devkitpro ] && [ ! -L /opt/devkitpro ]; then fail "/opt/devkitpro already exists in the container"; fi
run sudo ln -sfn "$base/devkitpro" /opt/devkitpro
[ -f "$DEVKITPRO/.fm4-ready" ] || fail "devkitPro is missing: run the script again from a normal terminal"
run "$DEVKITPRO/devkitA64/bin/aarch64-none-elf-g++" --version

step "3/7 GPU libraries"
if [ ! -f "$base/uam2rt/lib/libuam2rt.a" ]; then
  z="$base/mesa-switch2.zip"
  run curl -fL --retry 3 -o "$z" https://github.com/NaGaa95/nagaa95.github.io/releases/download/mesa-sdk-26.3.1/mesa-26.3.1-switch2-horizon-sdk.zip
  echo "8ddb44134226073f3cfd57ca00893229474605bbee2959fd64dd86b7050cc961  $z" | sha256sum -c - >> "$log" 2>&1 || fail "the downloaded file is not the checked one: $z"
  rm -rf "$base/mesa-tmp"; run unzip -q "$z" -d "$base/mesa-tmp"
  mkdir -p "$base/uam2rt"; run cp -r "$base/mesa-tmp/opt/devkitpro/portlibs/switch2/." "$base/uam2rt/"
  rm -rf "$base/mesa-tmp" "$z"
fi
if [ ! -f "$base/drako3d/lib/libdrako3d.a" ]; then
  rm -rf "$base/drako3d" "$base/drakotools"
  run git clone https://github.com/ouncebrew/drakotools "$base/drakotools"
  run git -C "$base/drakotools" checkout -q 6569f54
  run meson setup "$base/drakotools/build" "$base/drakotools" --prefix="$base/drakotools/usr" --buildtype=release
  run ninja -C "$base/drakotools/build" install
  run git clone https://github.com/ouncebrew/drako3d "$base/drako3d"
  run git -C "$base/drako3d" checkout -q 1b8b4bb
  run env PATH="$base/drakotools/usr/bin:$DEVKITPRO/tools/bin:$DEVKITPRO/devkitA64/bin:$PATH" make -C "$base/drako3d" lib/libdrako3d.a
fi

step "4/7 Settings"
[ -x "$base/venv/bin/pip" ] || run python3 -m venv "$base/venv"
run "$base/venv/bin/pip" install -q xxhash pillow
# One compiler for every 2.5 GB of memory, at most one per processor.
mem=$(awk '/^MemTotal/{print int($2/1048576+0.5)}' /proc/meminfo)
jobs=$(( mem * 10 / 25 )); [ "$jobs" -ge 1 ] || jobs=1; [ "$jobs" -le "$(nproc)" ] || jobs="$(nproc)"
echo "Memory: $mem GB, compilers at once: $jobs"
# A view of the disc with the names the tools look for (Linux tells capitals apart). The disc itself is not touched.
view="$base/game"; mkdir -p "$view"
for n in default.xex SpeechFacade_default.xex XMediaFacade_default.xex media; do
  found="$(find -L "$game" -maxdepth 1 -iname "$n" -print -quit)"
  if [ -n "$found" ]; then rm -f "$view/$n"; if [ "$n" = media ]; then ln -s "$found" "$view/$n"; else cp "$found" "$view/$n"; fi
  elif [ "$n" != media ]; then fail "$n is missing next to default.xex"; fi
done
# config.sh: written by this script, unless you wrote your own.
if [ -f "$kit/config.sh" ] && ! grep -q "^# Written by setup-linux.sh" "$kit/config.sh"; then
  echo "WARNING: your own config.sh is kept. FM4_GAME must be $view and FM4_BASE $base."
else
  { echo "# Written by setup-linux.sh: it is rewritten on every run. Remove this line to keep your changes."
    echo "FM4_GAME=\"$view\""; echo "FM4_BASE=\"$base\""; echo "FM4_JOBS=\"\${FM4_JOBS:-$jobs}\""; } > "$kit/config.sh"
fi
if [ "$mode" = fast ]; then export FM4_LTO=0; echo "Fast build: without the final optimization of the whole game."; fi
cd "$kit"
bash build.sh check || fail "something is missing: see above"

step "5/7 SDK and translation of the game (long)"
bash build.sh sdk
if [ ! -f "$base/.translated" ]; then bash build.sh translate; touch "$base/.translated"; else echo "already done"; fi

step "6/7 Shaders"
if [ ! -f "$base/.shaders" ]; then bash build.sh shaders; touch "$base/.shaders"; else echo "already done"; fi

step "7/7 Compiling (the longest part: keep the PC on and plugged in)"
start=$SECONDS
bash build.sh nro
echo "Compiled in $(( (SECONDS - start) / 60 )) minutes"
bash build.sh package
echo
echo "DONE. Copy to the SD card the content of $kit/out/sdmc, then the files of your Disc 1 ($game) into switch/fm4-nx/game_root."
echo "Disc 2 (optional, more cars): ./build.sh disc2 /path/to/your/extracted/disc2"
