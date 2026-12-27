#!/usr/bin/env bash
# Adds the few shaders the game creates while it runs (texts and gauges), from the "captures" folder of the SD card.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
scarico="$FM4_CAPTURES"
lavoro="$base/shader-fm4"
fh1src="$base/fh1-nx2-src"
xr="$lavoro/XenosRecomp-src"
log="$lavoro/shader4.log"
[ -f "$base/venv/bin/activate" ] && source "$base/venv/bin/activate"
mkdir -p "$lavoro"
: > "$log"
errore() {
  echo "ERROR: $1"
  { echo "$1"; tail -80 "$log"; } > "$scarico/shaders-extra.txt" || true
  echo "Details: $scarico/shaders-extra.txt"
  exit 1
}
trap 'errore "stopped at line $LINENO"' ERR
[ -d "$lavoro/glsl3_ae" ] && [ -d "$lavoro/in3" ] || errore "Run first: ./build.sh shaders"
command -v zstd >/dev/null || export PATH="$lavoro/zstd/programs:$PATH"
export PYTHONDONTWRITEBYTECODE=1
rm -rf "$lavoro/in4" "$lavoro/spirv4" "$lavoro/glsl4" "$lavoro/glsl4_ae" "$lavoro/cache4" "$lavoro/pkg4"
mkdir -p "$lavoro/in4" "$lavoro/spirv4" "$lavoro/cache4" "$lavoro/pkg4"

echo "1/3 Looking for the shaders the game created..."
python3 - "$scarico" "$fh1src/tools/fh1_wrap_d3d_shaders.py" "$lavoro/in4" <<'PY' 2>&1 | tee -a "$log"
import importlib.util, pathlib, struct, sys, zipfile
import xxhash
scarico, strumento, uscita = map(pathlib.Path, sys.argv[1:4])
spec = importlib.util.spec_from_file_location('avvolgi', strumento)
avvolgi = importlib.util.module_from_spec(spec); spec.loader.exec_module(avvolgi)
CERCATI = ('B6C9863F710683EC', '1E6883FCCDE1F688', 'A4A965C189287B99')
trovati = {}
for f in scarico.glob('captures*/**/vs_*.bin'):
    trovati.setdefault(f.stem[3:].upper(), f.read_bytes())
for f in scarico.glob('captures*.zip'):
    with zipfile.ZipFile(f) as z:
        for n in z.namelist():
            p = pathlib.PurePosixPath(n)
            if p.name.startswith('vs_') and p.suffix == '.bin' and z.getinfo(n).file_size < 100000:
                trovati.setdefault(p.stem[3:].upper(), z.read(n))
print('shaders in the captures folder:', ' '.join(sorted(trovati)) or 'none')
def firma_ok(parole, h):
    return any(xxhash.xxh3_64_intdigest(struct.pack(f'{o}{len(parole)}I', *parole)) == int(h, 16) for o in '<>')
def scrivi(parole, fase, h):
    (uscita / f"d3d_{'ps' if fase else 'vs'}_{h}.bin").write_bytes(avvolgi.wrap(parole, fase))
ps = (0, 0x1001C400, 0x22000000, 0xC80F8000, 0, 0xE2000000, 0, 0, 0)
assert firma_ok(ps, 'D40DC7FFE00E211A')
scrivi(ps, 1, 'D40DC7FFE00E211A')
n = 0
for h in CERCATI:
    if h not in trovati:
        continue
    parole = struct.unpack(f'<{len(trovati[h]) // 4}I', trovati[h])
    if not firma_ok(parole, h):
        print('  wrong signature:', h)
        continue
    scrivi(parole, 0, h)
    n += 1
    print('  added', h, ' '.join(f'{p:08X}' for p in parole))
if 'B6C9863F710683EC' not in trovati:
    sys.exit('Missing vs_B6C9863F710683EC.bin: copy the "captures" folder of the SD card next to build.sh')
PY
[ "${PIPESTATUS[0]}" = 0 ] || errore "shaders created by the game not found"

echo "2/3 Converting..."
BANJO_DEKO3D_SPIRV_DIR="$lavoro/spirv4" LD_LIBRARY_PATH="$xr/thirdparty/dxc-bin/lib/x64" \
  "$xr/build/XenosRecomp/XenosRecomp" "$lavoro/in4" "$lavoro/cache4/g4.cpp" "$xr/XenosRecomp/shader_common.h" "$lavoro/hlsl4" \
  >>"$log" 2>&1 || errore "conversion failed"
attesi="$(ls "$lavoro/in4" | wc -l)"
cd "$fh1src"
FH1NX_SPIRV_CROSS="$lavoro/spirv-cross/b/spirv-cross" python3 tools/deko3d_shaders.py --no-uam --spirv "$lavoro/spirv4" --out "$lavoro/glsl4" >>"$log" 2>&1 \
  || errore "GLSL conversion failed"
python3 tools/deko3d_glsl_opt.py --in "$lavoro/glsl4/glsl" --out "$lavoro/glsl4_ae" --passes alpha,earlyz >>"$log" 2>&1 \
  || errore "GLSL optimization failed"
fatti="$(ls "$lavoro/glsl4_ae" | grep -c glsl || true)"
[ "$fatti" = "$attesi" ] || errore "converted $fatti shaders of $attesi"

echo "3/3 Packaging again..."
python3 tools/deko3d_shader_package.py --glsl "$lavoro/glsl3_ae" "$lavoro/glsl4_ae" --cache "$lavoro"/cache3/*.cpp "$lavoro"/cache4/*.cpp \
  --out "$lavoro/pkg4" 2>&1 | tee -a "$log"
[ "${PIPESTATUS[0]}" = 0 ] || errore "packaging failed"
python3 tools/fh1_shader_library.py --containers "$lavoro/in3" "$lavoro/in4" --glsl "$lavoro/glsl3_ae" "$lavoro/glsl4_ae" \
  --out "$lavoro/pkg4/fh1_shaders.nfsspv" 2>&1 | tee -a "$log"
[ "${PIPESTATUS[0]}" = 0 ] || errore "shader library failed"
pacco="$base/fm4-app/package/switch/fm4-nx"
mkdir -p "$pacco"
cp "$lavoro/pkg4/deko3d_glsl.bin" "$lavoro/pkg4/fh1_shaders.nfsspv" "$pacco/"
cp "$log" "$scarico/shaders-extra.txt"
echo "DONE: the two shader files are in $pacco"
