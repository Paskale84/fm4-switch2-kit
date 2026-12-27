#!/usr/bin/env bash
# Reads every shader of your Disc 1 and converts them for the Switch 2 renderer. Only reads the game's files.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
scarico="$base"
lavoro="$base/shader-fm4"
fh1src="$base/fh1-nx2-src"
sdk="$base/sdk-fm4-sw2"
xr="$lavoro/XenosRecomp-src"
log="$lavoro/shader3.log"
[ -f "$base/venv/bin/activate" ] && source "$base/venv/bin/activate"
mkdir -p "$lavoro"
: > "$log"
errore() {
  echo "ERROR: $1"
  { echo "$1"; tail -80 "$log"; } > "$scarico/shader3-fm4.txt" || true
  echo "Details: $scarico/shader3-fm4.txt"
  exit 1
}
trap 'errore "stopped at line $LINENO"' ERR

game="$FM4_GAME"
if [ ! -x "$xr/build/XenosRecomp/XenosRecomp" ]; then
mkdir -p "$base/dxc"
command -v cmake >/dev/null || errore "Missing cmake"
command -v ninja >/dev/null || errore "Missing ninja"
cxx=""
for v in clang++ clang++-21 clang++-20 clang++-19 clang++-18; do
  command -v "$v" >/dev/null && { cxx="$v"; break; }
done
[ -n "$cxx" ] || errore "Missing clang (sudo apt install clang)"
cc="${cxx/clang++/clang}"

repo="$fh1src"
[ -d "$xr" ] || cp -r "$repo/thirdparty/reblue-XenosRecomp" "$xr"

# 2. Il compilatore di Microsoft (DXC), versione indicata dal progetto FH1.
lib="$(find "$base/dxc" -name libdxcompiler.so -print -quit)"
if [ -z "$lib" ]; then
  echo "Downloading DXC..."
  python3 -I - "$base/dxc" >>"$log" 2>&1 <<'PY' || errore "Cannot download DXC"
import json, pathlib, sys, tarfile, urllib.request
dest = pathlib.Path(sys.argv[1])
api = 'https://api.github.com/repos/microsoft/DirectXShaderCompiler/releases/tags/v1.9.2607'
with urllib.request.urlopen(api, timeout=60) as r:
    assets = json.load(r)['assets']
scelti = [a for a in assets if 'linux' in a['name'].lower() and a['name'].endswith('.tar.gz')]
assert scelti, 'nessun pacchetto Linux: ' + str([a['name'] for a in assets])
file = dest / scelti[0]['name']
urllib.request.urlretrieve(scelti[0]['browser_download_url'], file)
with tarfile.open(file) as t:
    t.extractall(dest, filter='data') if hasattr(tarfile, 'data_filter') else t.extractall(dest)
print('DXC:', file.name)
PY
  lib="$(find "$base/dxc" -name libdxcompiler.so -print -quit)"
fi
[ -n "$lib" ] || errore "DXC downloaded but libdxcompiler.so is missing"
mkdir -p "$xr/thirdparty/dxc-bin/lib/x64"
cp "$(dirname "$lib")"/*.so "$xr/thirdparty/dxc-bin/lib/x64/"

# 3. Compila il traduttore.
echo "Building XenosRecomp (a few minutes)..."
extra=()
[ -f /usr/include/tbb/tbb.h ] && extra=(-DCMAKE_EXE_LINKER_FLAGS=-ltbb)
CC="$cc" CXX="$cxx" cmake -S "$xr" -B "$xr/build" -G Ninja -DCMAKE_BUILD_TYPE=Release \
  -DXENOS_RECOMP_RENUT=ON -DCMAKE_POLICY_VERSION_MINIMUM=3.5 "${extra[@]}" >>"$log" 2>&1 || errore "cmake failed"
ninja -C "$xr/build" -j 4 XenosRecomp >>"$log" 2>&1 || errore "cannot build XenosRecomp"

fi
[ -x "$xr/build/XenosRecomp/XenosRecomp" ] || errore "XenosRecomp was not built"
[ -f "$fh1src/tools/deko3d_shader_package.py" ] || errore "Missing $fh1src"
python3 -c "import xxhash" 2>>"$log" || errore "Python module xxhash missing (pip install xxhash)"

echo "1/5 Preparing the tools..."
lzxd="$(find "$sdk/thirdparty/libmspack" "$sdk/thirdparty/libmspack" -path '*libmspack/mspack/lzxd.c' -print -quit 2>/dev/null || true)"
[ -n "$lzxd" ] || errore "lzxd.c not found in the SDK"
ms="$(dirname "$lzxd")"; cr="$sdk/thirdparty/crypto"
cat > "$lavoro/estrai.c" <<'CSRC'
#include <stdlib.h>
#include <string.h>
#include <mspack.h>
#include <lzx.h>
#include "rijndael-alg-fst.h"
typedef struct { unsigned char* p; size_t n, o; } mem;
static int leggi(struct mspack_file* f, void* b, int c) { mem* m = (mem*)f; size_t r = m->n - m->o; if ((size_t)c < r) r = c; memcpy(b, m->p + m->o, r); m->o += r; return (int)r; }
static int scrivi(struct mspack_file* f, void* b, int c) { mem* m = (mem*)f; size_t r = m->n - m->o; if ((size_t)c < r) r = c; memcpy(m->p + m->o, b, r); m->o += r; return (int)r; }
static void* alloca_(struct mspack_system* s, size_t n) { (void)s; return calloc(n, 1); }
static void copia(void* a, void* b, size_t n) { memcpy(b, a, n); }
int lzx(unsigned char* in, size_t n, unsigned char* out, size_t m, int bits) {
  struct mspack_system s; memset(&s, 0, sizeof s);
  s.read = leggi; s.write = scrivi; s.alloc = alloca_; s.free = free; s.copy = copia;
  mem a = {in, n, 0}, b = {out, m, 0};
  struct lzxd_stream* z = lzxd_init(&s, (struct mspack_file*)&a, (struct mspack_file*)&b, bits, 0, 0x8000, (off_t)m, 0);
  if (!z) return -1;
  int r = lzxd_decompress(z, (off_t)m); lzxd_free(z); return r;
}
void aes_cbc(const unsigned char* k, const unsigned char* in, size_t n, unsigned char* out) {
  u32 rk[4 * (MAXNR + 1)]; unsigned char iv[16] = {0}; int nr = rijndaelKeySetupDec(rk, k, 128);
  for (size_t i = 0; i + 16 <= n; i += 16) { rijndaelDecrypt(rk, nr, in + i, out + i); for (int j = 0; j < 16; ++j) out[i + j] ^= iv[j]; memcpy(iv, in + i, 16); }
}
CSRC
gcc -O2 -w -shared -fPIC -DHAVE_INTTYPES_H -I"$ms" -I"$cr" "$lavoro/estrai.c" "$ms/lzxd.c" "$cr/rijndael-alg-fst.c" \
  -o "$lavoro/estrai.so" >>"$log" 2>&1 || errore "cannot build the extractor"
sc="$lavoro/spirv-cross/b/spirv-cross"
if [ ! -x "$sc" ]; then
  rm -rf "$lavoro/spirv-cross"
  git clone -q --depth 1 --branch vulkan-sdk-1.4.363.0 https://github.com/KhronosGroup/SPIRV-Cross "$lavoro/spirv-cross" >>"$log" 2>&1 \
    || errore "Cannot download SPIRV-Cross"
  cmake -S "$lavoro/spirv-cross" -B "$lavoro/spirv-cross/b" -G Ninja -DCMAKE_BUILD_TYPE=Release -DSPIRV_CROSS_ENABLE_TESTS=OFF \
    -DSPIRV_CROSS_SHARED=OFF -DSPIRV_CROSS_ENABLE_C_API=OFF >>"$log" 2>&1 || errore "SPIRV-Cross: cmake failed"
  ninja -C "$lavoro/spirv-cross/b" -j 4 spirv-cross >>"$log" 2>&1 || errore "cannot build SPIRV-Cross"
fi
if ! command -v zstd >/dev/null; then
  [ -x "$lavoro/zstd/programs/zstd" ] || {
    rm -rf "$lavoro/zstd"; cp -r "$xr/thirdparty/zstd" "$lavoro/zstd"
    make -C "$lavoro/zstd/programs" -j 4 zstd >>"$log" 2>&1 || errore "cannot build zstd"; }
  export PATH="$lavoro/zstd/programs:$PATH"
fi

echo "2/5 Extracting the shaders..."
rm -rf "$lavoro/in3" "$lavoro/spirv3" "$lavoro/glsl3" "$lavoro/glsl3_ae" "$lavoro/cache3" "$lavoro/pkg3"
mkdir -p "$lavoro/in3" "$lavoro/spirv3" "$lavoro/cache3" "$lavoro/pkg3"
python3 - "$game" "$lavoro" "$sdk" <<'PY' 2>&1 | tee -a "$log"
import ctypes, pathlib, re, struct, sys, zipfile, zlib
import xxhash
game, lavoro = map(pathlib.Path, sys.argv[1:3])
lib = ctypes.CDLL(str(lavoro / 'estrai.so'))
N = ctypes.c_size_t
testa = struct.Struct('>9I')
# The console's public decryption key, read from the SDK's own source.
CHIAVE = bytes(int(x, 16) for x in re.search(r'xe_xex2_retail_key\[16\] = \{([^}]*)\}', pathlib.Path(sys.argv[3], 'src/system/xex_module.cpp').read_text())[1].replace('\n', ' ').split(',') if x.strip())
assert len(CHIAVE) == 16

def contenitori(d):
    i = d.find(b'\x10\x2a\x11')
    while i >= 0 and i + testa.size < len(d):
        f = testa.unpack_from(d, i)
        n = f[1] + f[2]
        if i % 4 == 0 and testa.size <= n <= len(d) - i and f[7] == 0 and f[8] == 0:
            yield d[i:i + n]
            i = d.find(b'\x10\x2a\x11', i + n)
        else:
            i = d.find(b'\x10\x2a\x11', i + 1)

def xmem(c, n):
    """Metodo 21 (LZX di Xbox) dei bin.zip."""
    dati, o, fatto = bytearray(), 0, 0
    while fatto < n:
        if c[o] == 0xFF:
            us, cs = struct.unpack_from('>HH', c, o + 1); o += 5
        else:
            cs, = struct.unpack_from('>H', c, o); us = min(0x8000, n - fatto); o += 2
        if not cs or not us:
            raise ValueError('blocco vuoto')
        dati += c[o:o + cs]; o += cs; fatto += us
    for bit in (16, 17, 15):
        out = ctypes.create_string_buffer(n)
        if lib.lzx(bytes(dati), N(len(dati)), out, N(n), bit) == 0:
            yield out.raw

def xex(path):
    raw = path.read_bytes()
    _, pe, _, sec, count = struct.unpack('>IIIII', raw[4:24])
    h = dict(struct.unpack('>II', raw[24 + i * 8:32 + i * 8]) for i in range(count))
    fmt = h[0x3FF]
    info, cifra, comp = struct.unpack('>IHH', raw[fmt:fmt + 8])
    assert comp == 1, f'compressione {comp}'
    dati = raw[pe:]
    if cifra:
        k = ctypes.create_string_buffer(16)
        lib.aes_cbc(CHIAVE, raw[sec + 0x150:sec + 0x160], N(16), k)
        dati = dati[:len(dati) & ~15]
        out = ctypes.create_string_buffer(len(dati))
        lib.aes_cbc(k.raw, dati, N(len(dati)), out)
        dati = out.raw
    img, pos = bytearray(), 0
    for i in range((info - 8) // 8):
        a, z = struct.unpack('>II', raw[fmt + 8 + i * 8:fmt + 16 + i * 8])
        img += dati[pos:pos + a] + bytes(z); pos += a
    assert img[:2] == b'MZ', 'default.xex non decifrato'
    return bytes(img)

trovati, conta = {}, {}
def tieni(d, dove):
    for c in contenitori(d):
        h = xxhash.xxh3_64_intdigest(c)
        if h not in trovati:
            trovati[h] = c
            conta[dove] = conta.get(dove, 0) + 1

tieni(xex(game / 'default.xex'), 'default.xex')
media = next(p for p in game.iterdir() if p.name.lower() == 'media')
letti = falliti = 0
for p in sorted(media.rglob('*')):
    nome = p.name.lower()
    if not p.is_file():
        continue
    if 'shaders' in p.relative_to(media).parts[0].lower() or nome.endswith('.fxobj'):
        tieni(p.read_bytes(), 'file sciolti')
    if nome.endswith('.zip'):
        try:
            with zipfile.ZipFile(p) as z:
                membri = [m for m in z.infolist() if m.filename.lower().endswith('.fxobj')
                          or m.filename.lower().replace('\\', '/').startswith('shaders/')]
        except zipfile.BadZipFile:
            continue
        if not membri:
            continue
        with p.open('rb') as f:
            for m in membri:
                f.seek(m.header_offset)
                t = f.read(30)
                inizio = m.header_offset
                if t[:4] == b'PK\x03\x04':
                    inizio += 30 + sum(struct.unpack_from('<HH', t, 26))
                f.seek(inizio)
                c = f.read(m.compress_size)
                if m.compress_type == 0:
                    prove = [c]
                elif m.compress_type == 8:
                    prove = [zlib.decompress(c, -15)]
                else:
                    try:
                        prove = xmem(c, m.file_size)
                        prove = list(prove)
                    except (ValueError, IndexError, struct.error):
                        prove = []
                buono = next((d for d in prove if zlib.crc32(d) == m.CRC), None)
                if buono is None:
                    falliti += 1
                    if falliti <= 5:
                        print('  non estratto:', p.name, m.filename)
                else:
                    letti += 1
                    tieni(buono, 'piste e altri zip')
for h, c in trovati.items():
    (lavoro / 'in3' / f'c_{h:016X}.bin').write_bytes(c)
v = sum(c[3] & 1 for c in trovati.values())
print(f'zip members read: {letti}, failed: {falliti}')
print('new shaders by origin:', conta)
print(f'different shaders: {len(trovati)} (vertex {v}, pixel {len(trovati) - v})')
PY
[ "${PIPESTATUS[0]}" = 0 ] || errore "extraction failed"

echo "3/5 Converting the shaders (the longest part)..."
python3 - "$lavoro" "$xr" <<'PY' 2>&1 | tee -a "$log"
import os, pathlib, re, shutil, subprocess, sys
lavoro, xr = map(pathlib.Path, sys.argv[1:3])
tutti = sorted((lavoro / 'in3').glob('c_*.bin'))
env = dict(os.environ, BANJO_DEKO3D_SPIRV_DIR=str(lavoro / 'spirv3'), LD_LIBRARY_PATH=str(xr / 'thirdparty/dxc-bin/lib/x64'))
scartati = []
def giro(file, nome):
    """Un gruppo di shader: la tabella degli ingressi esce solo se nessuno fallisce, quindi si riprova senza i falliti."""
    for _ in range(4):
        if not file:
            return
        d = lavoro / 'gruppo'
        shutil.rmtree(d, ignore_errors=True); d.mkdir()
        for f in file:
            shutil.copy(f, d)
        r = subprocess.run([xr / 'build/XenosRecomp/XenosRecomp', d, lavoro / 'cache3' / f'{nome}.cpp',
                            xr / 'XenosRecomp/shader_common.h'], env=env, capture_output=True, text=True, errors='replace')
        if r.returncode == 0:
            return
        if r.returncode < 0:  # si e' chiuso: a meta' per volta finche' si trova chi lo fa chiudere
            if len(file) == 1:
                scartati.append(file[0].stem[2:] + ' chiusura'); return
            m = len(file) // 2
            giro(file[:m], nome + 'a'); giro(file[m:], nome + 'b'); return
        falliti = {int(h, 16): c for h, c in re.findall(r'hash=0x([0-9A-F]{16}) reason=(\S+)', r.stderr + r.stdout)}
        if not falliti:
            scartati.append(f'{nome}: codice {r.returncode} {r.stderr[-300:]}'); return
        dxc = [l for l in r.stderr.splitlines() if 'error' in l][:3]
        scartati.extend(f'{h:016X} {c} {dxc}' for h, c in falliti.items())
        file = [f for f in file if int(f.stem[2:], 16) not in falliti]
for i in range(0, len(tutti), 150):
    giro(tutti[i:i + 150], f'g{i // 150:02}')
    print(f'  {min(i + 150, len(tutti))} di {len(tutti)}', flush=True)
print('SPIR-V:', len(list((lavoro / 'spirv3').glob('*.spv'))), 'di', len(tutti), '- rejected:', len(scartati))
for s in scartati[:60]:
    print('  rejected', s)
PY
[ "${PIPESTATUS[0]}" = 0 ] || errore "conversion failed"

echo "4/5 Preparing the GLSL..."
cd "$fh1src"
export PYTHONDONTWRITEBYTECODE=1
FH1NX_SPIRV_CROSS="$sc" python3 tools/deko3d_shaders.py --no-uam --spirv "$lavoro/spirv3" --out "$lavoro/glsl3" >>"$log" 2>&1 \
  || errore "GLSL conversion failed"
python3 tools/deko3d_glsl_opt.py --in "$lavoro/glsl3/glsl" --out "$lavoro/glsl3_ae" --passes alpha,earlyz >>"$log" 2>&1 \
  || errore "GLSL optimization failed"

echo "5/5 Packaging..."
python3 tools/deko3d_shader_package.py --glsl "$lavoro/glsl3_ae" --cache "$lavoro"/cache3/*.cpp --out "$lavoro/pkg3" 2>&1 | tee -a "$log"
[ "${PIPESTATUS[0]}" = 0 ] || errore "packaging failed"
python3 tools/fh1_shader_library.py --containers "$lavoro/in3" --glsl "$lavoro/glsl3_ae" --out "$lavoro/pkg3/fh1_shaders.nfsspv" 2>&1 | tee -a "$log"
[ "${PIPESTATUS[0]}" = 0 ] || errore "shader library failed"
pacco="$base/fm4-app/pacco/switch/fm4-nx"
mkdir -p "$pacco"
cp "$lavoro/pkg3/deko3d_glsl.bin" "$lavoro/pkg3/fh1_shaders.nfsspv" "$pacco/"
cp "$log" "$scarico/shader3-fm4.txt"
echo "DONE: the two shader files are in $pacco"
ls -l "$pacco"/deko3d_glsl.bin "$pacco"/fh1_shaders.nfsspv
