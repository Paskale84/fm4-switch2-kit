# Shared settings. Values come from config.sh (see config.example.sh) or from the environment.
FM4_KIT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
[ -f "$FM4_KIT/config.sh" ] && source "$FM4_KIT/config.sh"
base="${FM4_BASE:-$FM4_KIT/work}"
case "$base$FM4_KIT" in *[[:space:]]*) echo "The paths must not contain spaces: $base"; exit 1;; esac
FM4_GAME="${FM4_GAME:-$FM4_KIT/game}"
FM4_CAPTURES="${FM4_CAPTURES:-$FM4_KIT}"
FM4_JOBS="${FM4_JOBS:-4}"
FM4_LTO="${FM4_LTO:-1}"
export DEVKITPRO="${DEVKITPRO:-/opt/devkitpro}"
DRAKO3D_INCLUDE="${DRAKO3D_INCLUDE:-$base/drako3d/include}"
DRAKO3D_LIBRARY="${DRAKO3D_LIBRARY:-$base/drako3d/lib/libdrako3d.a}"
UAM2RT_DIR="${UAM2RT_DIR:-$base/uam2rt}"
# CMake 4 refuses third-party projects that ask for very old versions.
export CMAKE_POLICY_VERSION_MINIMUM="${CMAKE_POLICY_VERSION_MINIMUM:-3.5}"
mkdir -p "$base"
