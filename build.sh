#!/usr/bin/env bash
# Forza Motorsport 4 for Nintendo Switch 2, built from your own copy of the game. See README.md.
set -euo pipefail
kit="$(cd "$(dirname "$0")" && pwd)"
step() { echo; echo "== $1"; bash "$kit/scripts/$1.sh" "${@:2}"; }
case "${1:-}" in
  check|sdk|translate|shaders|nro|package) step "$1" ;;
  shaders-extra) step shaders-extra; step package ;;
  disc2) shift; step disc2 "$@" ;;
  all) for s in check sdk translate shaders nro package; do step "$s"; done ;;
  *) echo "Usage: ./build.sh check | sdk | translate | shaders | nro | package | all"
     echo "       ./build.sh shaders-extra              (after the first run on the console)"
     echo "       ./build.sh disc2 <Disc 2 folder or ISO>"; exit 1 ;;
esac
