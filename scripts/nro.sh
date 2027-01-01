#!/usr/bin/env bash
# Patches the SDK and the FH1-nx2 renderer for FM4, then compiles and packages fm4nx.nro.
set -euo pipefail
here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"; source "$here/common.sh"
app="$base/fm4-app"
sdk="$base/sdk-fm4-sw2"
toolchain="$base/fh1-nx2-src/tools/switch2/cmake/switch2-devkitA64.cmake"
log="$base/fm4-nro.log"
icona="$app/icona-fm4.jpg"
export DEVKITPRO="${DEVKITPRO:-/opt/devkitpro}"
export CMAKE_POLICY_VERSION_MINIMUM=3.5
[ -f "$base/venv/bin/activate" ] && source "$base/venv/bin/activate"
[ -f "$app/.local/generated/code-image.cmake" ] || { echo "Translated code missing (run: ./build.sh translate)"; exit 1; }
[ -f "$toolchain" ] || { echo "Missing $toolchain"; exit 1; }


# The "cache" folder inside Disc 2 is not a package.
python3 -I - "$sdk/src/system/xam/content_manager.cpp" <<'PY' || { echo "Cannot patch the SDK"; exit 1; }
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'FM4 cache' not in s:
    a = '      // Directories only.\n      continue;\n    }\n'
    assert s.count(a) == 1
    p.write_text(s.replace(a, a + '    if (rex::path_to_utf8(file_info.name) == "cache") continue;  // FM4 cache\n'))
PY
# Adds two log lines to the SDK about the memory the game asks for.
python3 -I - "$sdk/src/kernel/xboxkrnl/xboxkrnl_memory.cpp" <<'PY' || { echo "Cannot patch the SDK"; exit 1; }
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'FM4DIAG' not in s:
    a = '  // Zero memory, if needed.\n'
    b = '    result = heap->Release(base_addr_value, &region_size_value);\n  }\n'
    assert s.count(a) == 1 and s.count(b) == 1
    s = s.replace(a, '  if (address >= 0x40000000 && address < 0x42000000)  // FM4DIAG\n'
        '    REXKRNL_INFO("MEMORIA chiede {:08X} byte {:X} tipo {:X} gia_presa {}", address, adjusted_size,\n'
        '                 (uint32_t)alloc_type, was_commited);\n' + a)
    s = s.replace(b, b + '  if (base_addr_value >= 0x40000000 && base_addr_value < 0x42000000)  // FM4DIAG\n'
        '    REXKRNL_INFO("MEMORIA rende {:08X} byte {:X} tipo {:X} riuscita {}", base_addr_value,\n'
        '                 region_size_value, (uint32_t)free_type, result);\n')
    p.write_text(s)
PY
# And a log line for every file read into that memory area.
python3 -I - "$sdk/src/system/xfile.cpp" <<'PY' || { echo "Cannot patch the SDK"; exit 1; }
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'FM4DIAG' not in s:
    a = '  if (!result_captured) capture_result(nullptr);\n'
    assert s.count(a) == 1
    s = s.replace(a, '  if (buffer_guest_address >= 0x40000000 && buffer_guest_address < 0x42000000)  // FM4DIAG\n'
        '    REXSYS_INFO("LETTURA in {:08X} chiesti {:X} letti {:X} da {:X} esito {:08X} file {}", buffer_guest_address,\n'
        '                buffer_length, bytes_read, byte_offset, static_cast<uint32_t>(result), entry()->name());\n' + a)
    p.write_text(s)
PY
# Fix: reading past the end of a file must return "end of file", as on Xbox 360 and Windows.
python3 -I - "$sdk/src/system/xfile.cpp" <<'PY' || { echo "Cannot patch the SDK"; exit 1; }
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'FM4FIX' not in s:
    a = '  if (!result_captured) capture_result(nullptr);\n'
    assert s.count(a) == 1
    s = s.replace(a, '  if (result == X_STATUS_SUCCESS && buffer_length && !bytes_read)  // FM4FIX\n'
                     '    result = X_STATUS_END_OF_FILE;\n' + a)
    p.write_text(s)
PY
# Fix 2: the file is read into a separate buffer and only the bytes really read are copied to the game.
python3 -I - "$sdk/src/system/xfile.cpp" <<'PY' || { echo "Cannot patch the SDK"; exit 1; }
import pathlib, re, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'FM4BUF' not in s:
    a = re.compile(r'( *)result = file_->ReadSync\(std::span<uint8_t>\(read_buffer, buffer_length\),\s*'
                   r'size_t\(byte_offset\), &bytes_read\);\n')
    nuovo = ('          {  // FM4BUF\n'
             '            std::vector<uint8_t> a_parte(buffer_length);\n'
             '            result = file_->ReadSync(std::span<uint8_t>(a_parte.data(), a_parte.size()),\n'
             '                size_t(byte_offset), &bytes_read);\n'
             '            if (bytes_read) std::memcpy(read_buffer, a_parte.data(), bytes_read);\n'
             '          }\n')
    s, n = a.subn(lambda m: nuovo, s)
    assert n == 1
    s = '#include <cstring>\n#include <vector>\n' + s
    p.write_text(s)
PY
# Audio measure: how many pieces are missing when the console has to play them.
python3 -I - "$sdk/src/audio/switch/switch_audio_system.cpp" <<'PY' || { echo "Cannot patch the SDK"; exit 1; }
import pathlib, sys
p = pathlib.Path(sys.argv[1])
s = p.read_text()
if 'AUDIO: ' not in s:
    a = '  RexSwitchPerfAdd(25, frames_missing);\n'
    assert s.count(a) == 1
    s = s.replace(a, a + """  static uint32_t fm4_buffer = 0, fm4_suonati = 0, fm4_mancanti = 0, fm4_vuoti = 0;
  fm4_suonati += frames_mixed;
  fm4_mancanti += frames_missing;
  fm4_vuoti += frames_missing ? 1 : 0;
  if (++fm4_buffer == 469) {  // 10 seconds
    REXLOG_INFO("AUDIO: in 10 s pieces played {}, missing {}, blocks with gaps {} of 469", fm4_suonati, fm4_mancanti, fm4_vuoti);
    fm4_buffer = fm4_suonati = fm4_mancanti = fm4_vuoti = 0;
  }
""")
    p.write_text(s)
PY
# The game code translated with the optimizations that the Forza Horizon port uses and that were off for FM4.
immagine="$(sed -n 's/^set(FM4_CODE_IMAGE "\(.*\)")$/\1/p' "$app/.local/generated/code-image.cmake")"
vecchio="$app/.local/generated/$immagine"
gen="$app/.local/gen49"
nuovo="$gen/$immagine"
rexglue="$sdk/out/linux-amd64/Release/rexglue"
[ -n "$immagine" ] && [ -f "$vecchio/fm4_manifest.toml" ] || { echo "Translation settings missing: $vecchio/fm4_manifest.toml"; exit 1; }
[ -x "$rexglue" ] || { echo "Generator missing: $rexglue (run: ./build.sh sdk)"; exit 1; }
if [ ! -f "$gen/fatto" ]; then
  libero=$(df -Pk "$app" | awk 'NR==2{print int($4/1048576)}')
  [ "$libero" -ge 10 ] || { echo "ERROR: 10 GB of free disk needed, only $libero left."; exit 1; }
  echo "Translating again, with more optimizations..."
  mkdir -p "$nuovo/analysis"
  find "$vecchio" -maxdepth 1 -type f -exec cp {} "$nuovo/" \;
  python3 -I - "$vecchio" "$nuovo" <<'PY' || { echo "Cannot prepare the translation"; exit 1; }
import bisect, pathlib, re, sys
vecchio, nuovo = map(pathlib.Path, sys.argv[1:3])
CALDI = """8238C6B8 8238C73C 8230FE64 82B951E8 82B56440 82B3E610 82B5E270 82B5CD00 82BA3F90 8238F490 82B403AC 82B3FC50 822E587C 822B97E0 82B400E8 82873B24 82B8BF38 82AF3B90 82310E80 826E0C80 8233F210 823074BC 822EA1B8 826EBB94 8230FD04 8233D730 8230FE48 8234A848 82B8BD30 8230B2A0 826EBB88 826EBB7C 8231013C 822F70A8 82B47E64 8233A9B0 82311500 828EF928 822FFC24 828B6B50 826E8360 82B47D28 8230AFEC 8230C4E0 82309438 8230D970 826E83D8 82AEF12C 8230A65C 82B58C98 8230BAB8 82310120 82AEFE88 828EDB9C 82309F9C 8230AA30 82309ECC 8230A594 8230A730 8230BE10 823476C8 82971260 8230ACE8 828B3078 82B58B90 8230A02C 82346DC0 82347170 82C873E0 823040FC 823340E0 82362DAC 8230C40C 82311EB4 823445A8 823126A8 82B564EC 82B5E2A4 8233EE94 8233D9A4 822FB4EC 822A59E8 82343700 82938298 82309DE4 8234C890 82857560 82AA305C 8233CD98 8230C360 822FA17C 82A6EE6C 8233E698 822C4760 8230A128 8234CBA8 8233CC00 822FC9E8 822CF3F8 8299AA20 822FCD30 8230FF70 8233F030 8233F588 82335FC8 82367434 82758F64 8233F038 822FE678 8230FA48 82310538 8233CD58 822A92D0 822D51F4 82339EA0 822F4850 822F4ED0 8233DA34 822FD5C0 822FB9D4 8234CDBC 82873B10 82309140 822FC324 8233DD38 8233E038 828F0C70 82B400D8 82B8EDD8 82B57AA0 822FE748 823101C4 82AEF384 8233D6EC 828EE54C 8234388C 822D6F04 82B3FC90 822FD124 822FB2F0 82338AC4 82B93B00 82300960 822F1B38 8230A948 82361894 822E9A28 82AF1460 822D2BD0 82AF14C8 82307208 828690E0 823001A8 82309A6C 8233F338 8233F880 82B47FD4 82350B20 82C55074 822D2A60 82AF3AE8 82AF1478 822FBAE8 822CF570 822FECF8 822E187C 822E6C70 822DAE90 829204F4 8230B9D4 822FB258 8230D784 8230D340 8230D5BC 82757810 822C4900 82354430 826CD9C8 828207B0 8295D2EC 82361820 82340548 82B92340 822E70AC 822E7414 822D29B0 822EB774 823427AC 822C4C90 822FD330 8233C3F8 822E3BD8 8230FE74 82360080 822FCFF4 822FBBC4 82C81C28 82B5ECC0 822F0F34 822FB1A0 822FBABC 826E1D5C 822FD398 822FC130 82C8817C 822C4CE0 822D94DC 8233FC00 82336670 82C8799C 82C87068 8233DDF4 8236248C 823348D0 8236630C 822F49AC 8234F980 822FC958 822E3BB0 82C87FD8 82B5ED14 822EFAC8 8233A2AC 82338E30 82361878 823674C8 8233CE90 82765AD0 8295D1D0 8296F144 82757818 82AA1E60 82AA2618 82359CC0 822B5C2C 822B5BFC 82AA21C4 82955890 822B5B70 8295DB54 82359C18 823582D0 82C87F7C"""
# Measured during crashes.
CALDI += """ 82318178 822B0820 82310820 8230B878 823180C8 8230AF38 823108D0 823168F0 8230AE90 82312E04 82335ED0 823165AC 82312B9C 82312A2C 82ACE908 82334DF0 823073BC 822A9188 822D7784 8233DF0C 82312DD8 823175CC 822F0E40 82343610 828EDB7C 82338A90 822A8FE8"""
caldi = {int(a, 16) for a in CALDI.split()}
inizi, chiamate = set(), set()
for f in (vecchio / 'default').glob('*.cpp'):
    testo = f.read_text(errors='replace')
    inizi.update(int(a, 16) for a in re.findall(r'^DEFINE_REX_FUNC\(sub_([0-9A-F]{8})\)', testo, re.M))
    # The measure records the return address: when the function called there does the work, only its caller shows.
    # So the function called at every measured point is added too.
    for r, a in re.findall(r'ctx\.lr = 0x([0-9A-F]{8});\s*(?://[^\n]*\s*)*(?:__imp__)?sub_([0-9A-F]{8})\(ctx, base\);', testo):
        if int(r, 16) in caldi:
            chiamate.add(int(a, 16))
inizi = sorted(inizi)
assert len(inizi) > 10000, len(inizi)
funzioni = sorted({inizi[bisect.bisect_right(inizi, a) - 1] for a in caldi} | (chiamate & set(inizi)))
lista = '[' + ', '.join(f'0x{a:08X}' for a in funzioni) + ']'
t = (vecchio / 'analysis' / 'main-xex.toml').read_text(encoding='utf-8')
m = re.search(r'^includes = \[.*\]\n', t, re.M)
assert m and not re.search(r'^\[', t[:m.end()], re.M) and 'cr_as_local' not in t
opzioni = """
cr_as_local = true
ctr_as_local = true
xer_as_local = true
interior_resume = false
direct_calls_bypass_thunk = true
fold_rodata_loads = true
host_local_register_saves = true
host_local_lr = true
rotate_word_shifts = true
fcti_inline = true
fctiwz_inline = true
div_inline = true
dcbt_prefetch = true
""" + f'register_locals_functions = {lista}\nfixed_fp_mode_functions = {lista}\n\n'
(nuovo / 'analysis' / 'main-xex.toml').write_text(t[:m.end()] + opzioni + t[m.end():], encoding='utf-8')
print(f'{len(funzioni)} hot functions of {len(inizi)} ({len(chiamate)} called at the measured points)')
PY
  if ! "$rexglue" --log-level info --log-file "$base/fm4-codegen49.log" codegen "$nuovo/fm4_manifest.toml" > "$base/fm4-codegen49.out" 2>&1; then
    { tail -60 "$base/fm4-codegen49.out"; tail -60 "$base/fm4-codegen49.log"; } > "$base/errors-nro.txt" 2>/dev/null || true
      echo "ERROR in the translation. See $base/errors-nro.txt."; tail -15 "$base/fm4-codegen49.out"; exit 1
  fi
  for d in default speech xmedia; do
    [ -f "$nuovo/$d/sources.cmake" ] || { echo "ERROR: the translation did not create $nuovo/$d"; exit 1; }
  done
  touch "$gen/fatto"
fi
echo "Game code: $(find "$nuovo" -name '*.cpp' | wc -l) files."
# Fix 3: the cleanup after a failed start must not use an object that does not exist.
# It also logs each step of that start, to know which one fails.
python3 -I - "$gen" <<'PY' || { echo "Cannot patch the translated code"; exit 1; }
import pathlib, re, sys
decl = 'extern "C" void fm4_dice(unsigned, unsigned, unsigned);  // FM4NULL\n'
da_fare = {'sub_82CB9858', 'sub_82CB3858', 'sub_82CB1E00'}
fatte = set()
for path in pathlib.Path(sys.argv[1]).glob('*/default/*.cpp'):
    text = path.read_text(encoding='utf-8')
    cambiato = False
    for nome in sorted(da_fare):
        m = re.search(r'^DEFINE_REX_FUNC\(%s\).*?^\}' % nome, text, re.M | re.S)
        if not m:
            continue
        fatte.add(nome)
        corpo = m.group(0)
        if 'fm4_dice' in corpo:
            continue
        if nome == 'sub_82CB9858':
            a = 'REX_FUNC_PROLOGUE();\n'
            assert corpo.count(a) == 1
            corpo = corpo.replace(a, a + '\tif (!ctx.r3.u32) { fm4_dice(0x82CB9858, 0, 0); return; }  // FM4NULL\n')
        else:
            corpo = re.sub(r'^(loc_([0-9A-F]{8}):)[ \t]*$',
                           lambda x: x[1] + '\n\tfm4_dice(0x%s, ctx.r3.u32, ctx.r30.u32);' % x[2], corpo, flags=re.M)
        text = text[:m.start()] + decl + corpo + text[m.end():]
        cambiato = True
    if cambiato:
        path.write_text(text, encoding='utf-8')
assert fatte == da_fare, 'functions not found: ' + str(da_fare - fatte)
print('translated code patched')
PY
# --- the FH1 renderer (drako3d) inside the FM4 NRO ---
fh1src="$base/fh1-nx2-src"
for f in src/renderer/fh1_dk_nucleo.cpp app/src/fh1_dk_graphics.cpp tools/switch2/include/deko3d.h \
         thirdparty/lsfg-deko3d/src/binding.cpp thirdparty/uam/uam_api.h; do
  [ -f "$fh1src/$f" ] || { echo "Missing $fh1src/$f"; exit 1; }
done
drako_inc="$DRAKO3D_INCLUDE"; drako_lib="$DRAKO3D_LIBRARY"; uam2="$UAM2RT_DIR"
# The test lines about memory and files slow the game down: off.
sed -i 's|if (buffer_guest_address >= 0x40000000 \&\& buffer_guest_address < 0x42000000)  // FM4DIAG|if (false)  // FM4DIAG|' "$sdk/src/system/xfile.cpp"
sed -i 's|if (address >= 0x40000000 \&\& address < 0x42000000)  // FM4DIAG|if (false)  // FM4DIAG|; s|if (base_addr_value >= 0x40000000 \&\& base_addr_value < 0x42000000)  // FM4DIAG|if (false)  // FM4DIAG|' "$sdk/src/kernel/xboxkrnl/xboxkrnl_memory.cpp"
mkdir -p "$app/switch2/dk"
# Copy of the main graphics file, without the check on an address that exists only in Horizon.
python3 -I - "$fh1src/app/src/fh1_dk_graphics.cpp" "$app/switch2/dk/fh1_dk_graphics.cpp" <<'PY' || { echo "Cannot prepare the renderer"; exit 1; }
import pathlib, sys
s = pathlib.Path(sys.argv[1]).read_text()
g = '  destinos_->RampaGamma(rampa);\n  rampa_actual_ = rampa;\n'
assert s.count(g) == 1
s = s.replace(g, """  static const bool come_pc = [] {  // the starting curve stays, as on the PC: it does not lift the blacks. game-brightness.txt: the game's own
    std::error_code error;
    const bool si = !std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "game-brightness.txt", error);
    REXLOG_INFO("BRIGHTNESS: {}", si ? "as on the PC" : "the game's (game-brightness.txt)");
    return si;
  }();
  if (!come_pc || rampa[0][0] == 0) destinos_->RampaGamma(rampa);
  rampa_actual_ = rampa;
""")
g = '#include <rex/cvar.h>\n'
assert s.count(g) >= 1
s = s.replace(g, g + '#include <filesystem>\n#include <rex/filesystem.h>\n', 1)
g = '  if (rampas_enviadas_++ < 6) {\n'
assert s.count(g) == 1
s = s.replace(g, '  if (++rampas_enviadas_ < 6 || (rampas_enviadas_ % 8 == 0 && rampas_enviadas_ < 800)) {\n')
a = 'void Deko3dCommandProcessor::VigilarPalabra(const char* tras, uint32_t detalle) {\n'
assert s.count(a) == 1
s = s.replace(a, a + '  return;  // FM4: a Forza Horizon address\n')
b = '  const bool solo_profundidad = (r[kRegModeControl] & 0x7) == 5;  // the Xenos runs no pixel shader\n'
assert s.count(b) == 1
s = s.replace(b, b + """  if (ps && ps->ucode_data_hash() == 0x5B29EBD47C6B9100ull) {  // FM4: draws the ground shadow map
    static uint32_t volte = 0;
    if (++volte == 2 || volte == 900 || volte == 3600) {
      for (uint32_t k = 0; k < 6; ++k) {
        const uint32_t* f = &r[0x4800 + k * 6];
        REXLOG_INFO("SHADOW fetch {}: {:08X} {:08X} {:08X} {:08X} {:08X} {:08X}", k, f[0], f[1], f[2], f[3], f[4], f[5]);
      }
      for (uint32_t k = 0; k < 256; ++k) {
        float c[4];
        std::memcpy(c, &r[0x4400 + k * 4], 16);
        if (k < 24 || k >= 240) REXLOG_INFO("SHADOW c{}: {:g} {:g} {:g} {:g}", k, c[0], c[1], c[2], c[3]);
      }
    }
  }
  if (ps && !solo_profundidad) {  // FM4: who reads the shadow map (fetch 11), and what it contains
    const uint32_t* f = &r[0x4800 + 11 * 6];
    if ((f[0] & 3) == 2 && (f[1] & 0x3F) == 6 && (f[2] & 0x3FFFFFF) == (255u | 255u << 13) && (f[5] & 3) == 1) {
      static uint32_t volte = 0;
      if (volte % 250000 == 0 && volte < 10000000) {
        const uint32_t base = (f[1] >> 12 << 12) & 0x1FFFFFFF;
        const auto* b = memory_->TranslatePhysical<const uint8_t*>(base);
        uint32_t neri[4] = {}, bianchi[4] = {};
        for (uint32_t k = 0; b && k < 256 * 256 * 4; ++k) {
          neri[k & 3] += b[k] == 0;
          bianchi[k & 3] += b[k] == 255;
        }
        REXLOG_INFO("SHADOW map {:08X} read by PS {:016X}: of 65536 points, black {} {} {} {}, white {} {} {} {}; fetch "
                    "{:08X} {:08X} {:08X} {:08X} {:08X} {:08X}", base, ps->ucode_data_hash(), neri[0], neri[1], neri[2],
                    neri[3], bianchi[0], bianchi[1], bianchi[2], bianchi[3], f[0], f[1], f[2], f[3], f[4], f[5]);
      }
      ++volte;
    }
  }
  if (vs && vs->ucode_data_hash() == 0x1E6883FCCDE1F688ull) {  // FM4: the Clear command of the game
    static std::unordered_set<uint64_t> viste;
    const uint64_t tipo = (uint64_t(r[kRegSurfaceInfo]) << 32 | r[kRegColorInfo]) ^ (uint64_t(r[kRegDepthInfo]) << 13) ^
                          (uint64_t(r[kRegWindowOffset]) << 7) ^ (uint64_t(r[0x2200]) << 24) ^ (uint64_t(r[0x2104]) << 57);
    if (viste.size() < 80 && viste.insert(tipo).second) {
      const uint32_t f0 = r[kRegFetch], f1 = r[kRegFetch + 1];
      const auto* v = memory_->TranslatePhysical<const uint32_t*>((f0 >> 2) * 4 & 0x1FFFFFFF);
      std::string punti;
      for (uint32_t k = 0; v && k < 21 && k < ((f1 >> 2) & 0xFFFFFF); ++k) {
        const uint32_t w = gr::xenos::GpuSwap(v[k], static_cast<gr::xenos::Endian>(f1 & 3));
        float x;
        std::memcpy(&x, &w, 4);
        punti += fmt::format(" {:g}", x);
      }
      REXLOG_INFO("CLEAR surface {:08X} color {:08X} depth {:08X} window {:08X} scissor {:08X}-{:08X} "
                  "control {:08X} mask {:X} vte {:08X} type {:08X} stencil {:08X} points{}", r[kRegSurfaceInfo], r[kRegColorInfo],
                  r[kRegDepthInfo], r[kRegWindowOffset], r[kRegScissorTl], r[kRegScissorBr], r[0x2200], r[0x2104],
                  r[0x2206], r[0x21FC], r[0x210D], punti);
    }
  }
""")
# TIRE: the car part drawn with a shader whose vertex format changes in turns.
def cambia(a, b):
    global s
    assert s.count(a) == 1, a[:60]
    s = s.replace(a, b)
cambia('  const int32_t por_bytes = cargas_por_bytes_;\n', '  const int32_t por_bytes = g_prova_fm4.load(std::memory_order_relaxed) == 6 ? 0 : cargas_por_bytes_;\n')
cambia('#include "fh1_perfil.h"\n', '#include "fh1_perfil.h"\nextern std::atomic<int> g_prova_fm4;\n')
cambia('void Deko3dCommandProcessor::VigilarPalabra(const char* tras, uint32_t detalle) {\n',
"""namespace {
std::array<std::atomic<const void*>, 64> g_alterni_fm4{};
std::atomic<uint32_t> g_alterni_n_fm4{0};
bool AlternoFm4(const void* vs) {
  const uint32_t n = std::min<uint32_t>(g_alterni_n_fm4.load(std::memory_order_acquire), 64);
  for (uint32_t i = 0; i < n; ++i) {
    if (g_alterni_fm4[i].load(std::memory_order_relaxed) == vs) return true;
  }
  return false;
}
void SegnaAlternoFm4(const void* vs) {  // only from the decoding thread
  const uint32_t n = g_alterni_n_fm4.load(std::memory_order_relaxed);
  if (n >= 64 || AlternoFm4(vs)) return;
  g_alterni_fm4[n].store(vs, std::memory_order_relaxed);
  g_alterni_n_fm4.store(n + 1, std::memory_order_release);
}
}  // namespace

void Deko3dCommandProcessor::VigilarPalabra(const char* tras, uint32_t detalle) {
""")
cambia("""          Sumar(cargas_.por_version);
""", """          Sumar(cargas_.por_version);
          if (!AlternoFm4(ultimo.versiones[0].shader)) {
            const auto& nuova = ultimo.versiones[0];
            const auto& vecchia = ultimo.versiones[1];
            std::string t;
            for (uint32_t k = 0, viste = 0; k < dword_count && viste < 24 && vecchia.crudo.size() == dword_count; ++k) {
              if (nuova.crudo[k] != vecchia.crudo[k]) {
                t += fmt::format(" {}:{:08X}/{:08X}", k, __builtin_bswap32(nuova.crudo[k]), __builtin_bswap32(vecchia.crudo[k]));
                ++viste;
              }
            }
            REXLOG_INFO("TIRE shader {:08X} {} words, {:016X} in place of {:016X}, same program {}:{}", guest_address,
                        dword_count, nuova.shader->ucode_data_hash(), vecchia.shader ? vecchia.shader->ucode_data_hash() : 0,
                        vecchia.shader && vecchia.shader->entrada == nuova.shader->entrada, t);
            SegnaAlternoFm4(nuova.shader);
            if (vecchia.shader) SegnaAlternoFm4(vecchia.shader);
          }
""")
cambia('  const uint32_t alto = alto_destilado_;\n  if (alto) {\n', """  RaccoltaFm4(r, memory_, static_cast<ShaderDk*>(active_vertex_shader_), static_cast<ShaderDk*>(active_pixel_shader_),
              cuentas_.swaps);
  const uint32_t alto = alto_destilado_;
  if (alto) {
""")
cambia('#include "fh1_nativo_shaders.h"\n', '#include "fh1_nativo_shaders.h"\n#include "fh1_shader_library.h"\n#include <string>\n#include <unordered_map>\n#include <unordered_set>\n')
cambia('bool Deko3dCommandProcessor::IssueDraw(', """namespace {
// With the file tire-capture.txt: every 12 seconds saves the parts drawn several times in the same frame (the wheels).
template <class S>
void RaccoltaFm4(const uint32_t* r, rex::memory::Memory* memoria, S* vs, S* ps, uint64_t fotogramma) {
  static const bool attiva = [] {
    std::error_code e;
    const bool si = std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "tire-capture.txt", e);
    REXLOG_INFO("CAPTURE: {}", si ? "on (tire-capture.txt)" : "off");
    return si;
  }();
  if (!attiva || !vs || !vs->entrada) return;
  static uint64_t ultimo = 0, contato = 0, salvato = 0;
  static uint32_t numero = 0;
  static auto prossima = std::chrono::steady_clock::now() + std::chrono::seconds(12);
  static std::unordered_map<uint64_t, uint32_t> conta;
  static FILE* f = nullptr;
  static std::unordered_set<uint64_t> blocchi;
  static uint64_t scritti = 0;
  static uint32_t disegni = 0;
  if (fotogramma != ultimo) {
    ultimo = fotogramma;
    if (f) {
      std::fclose(f);
      f = nullptr;
      REXLOG_INFO("CAPTURE tire{}.bin: {} draws, {} MB, frame {}", numero % 3, disegni, scritti >> 20, salvato);
      ++numero;
      prossima = std::chrono::steady_clock::now() + std::chrono::seconds(12);
    } else if (contato && fotogramma == contato + 1) {
      contato = 0;
      salvato = fotogramma;
      scritti = 0;
      disegni = 0;
      blocchi.clear();
      f = std::fopen((rex::filesystem::GetExecutableFolder() / fmt::format("tire{}.bin", numero % 3)).string().c_str(), "wb");
    } else if (std::chrono::steady_clock::now() >= prossima) {
      contato = fotogramma;
      conta.clear();
    } else {
      contato = 0;
    }
  }
  if (!f && contato != fotogramma) return;
  const uint32_t inizio = r[0x21FC], sorgente = (inizio >> 6) & 3, quanti = inizio >> 16;
  if (sorgente != 0 || quanti < 60 || (r[0x2000] & 0x3FFF) < 1280) return;  // only with indices and in the large scene
  const uint64_t chi = (uint64_t(r[0x21FA]) << 32 | inizio) ^ (vs->ucode_data_hash() * 0x9E3779B97F4A7C15ull);
  if (!f) {
    ++conta[chi];
    return;
  }
  const auto it = conta.find(chi);
  if (it == conta.end() || it->second < 2 || scritti > (22u << 20) || disegni >= 700) return;
  const auto scrivi = [&](const void* p, size_t n) { std::fwrite(p, 1, n, f); scritti += n; };
  const auto blocco = [&](uint32_t indirizzo, uint32_t byte) {
    if (!byte || byte > (3u << 20) || uint64_t(indirizzo) + byte > 0x20000000ull) return;
    if (!blocchi.insert(uint64_t(indirizzo) << 32 | byte).second) return;
    const uint32_t t[3] = {0x4B434C42u, indirizzo, byte};  // BLCK
    scrivi(t, sizeof(t));
    scrivi(memoria->TranslatePhysical<const uint8_t*>(indirizzo), byte);
  };
  ++disegni;
  const uint32_t larghi = (inizio >> 11) & 1 ? 4 : 2;
  blocco(r[0x21FA] & 0x1FFFFFFE, quanti * larghi);
  std::string canali;
  uint32_t n_el = 0;
  std::vector<uint32_t> el;
  for (const auto& e : vs->entrada->elementos) {
    const size_t p = size_t(e.instruccion) * 3;
    if (p + 2 >= vs->ucode_dword_count()) continue;
    const uint32_t d0 = vs->ucode_dwords()[p], d1 = vs->ucode_dwords()[p + 1], d2 = vs->ucode_dwords()[p + 2];
    const uint32_t ranura = ((d0 >> 20) & 0x1F) * 3 + ((d0 >> 25) & 3);
    const uint32_t f0 = r[0x4800 + ranura * 2], f1 = r[0x4800 + ranura * 2 + 1];
    for (const uint32_t w : {uint32_t(e.uso) << 8 | e.indice_uso, d0, d1, d2, f0, f1}) el.push_back(w);
    ++n_el;
    if ((f0 & 3) == 3) blocco(f0 & 0x1FFFFFFC, ((f1 >> 2) & 0xFFFFFF) * 4);
  }
  if (r[0x4000 + 127 * 4] << 1) {  // the squashed shape of the tire
    const uint32_t f0 = r[0x4800 + 90 * 2], f1 = r[0x4800 + 90 * 2 + 1];
    if ((f0 & 3) == 3) blocco(f0 & 0x1FFFFFFC, ((f1 >> 2) & 0xFFFFFF) * 4);
  }
  const uint64_t hv = vs->ucode_data_hash(), hp = ps ? ps->ucode_data_hash() : 0;
  const uint64_t gv = vs->entrada->shader->huella, gp = ps && ps->entrada ? ps->entrada->shader->huella : 0;
  const uint32_t t[20] = {0x57415244u, uint32_t(hv), uint32_t(hv >> 32), uint32_t(hp), uint32_t(hp >> 32), uint32_t(gv), uint32_t(gv >> 32),
                          uint32_t(gp), uint32_t(gp >> 32), inizio, r[0x21FA], r[0x21FB], r[0x2102], r[0x2205], r[0x2200], r[0x2104],
                          r[0x2000], it->second, n_el, uint32_t(vs->ucode_dword_count())};  // DRAW
  scrivi(t, sizeof(t));
  scrivi(el.data(), el.size() * 4);
  scrivi(&r[0x4000], 1024 * 4);
  scrivi(&r[0x4800], 192 * 4);
  scrivi(&r[0x4900], 40 * 4);
  scrivi(vs->ucode_dwords(), vs->ucode_dword_count() * 4);
}
}  // namespace

bool Deko3dCommandProcessor::IssueDraw(""")
cambia('  fh1::nativo::PeticionDibujo peticion;\n  peticion.registros = r;\n',
"""  if (vs && AlternoFm4(vs)) {
    static const bool salta = [] {
      std::error_code errore;
      return std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "test-skip.txt", errore);
    }();
    static std::unordered_set<uint64_t> viste;
    const uint64_t chi = vs->ucode_data_hash() ^ (ps ? ps->ucode_data_hash() * 3 : 0) ^ (uint64_t(r[0x21FC]) << 20);
    if (viste.size() < 60 && viste.insert(chi).second) {
      std::string t;
      if (vs->entrada) {
        for (const auto& el : vs->entrada->elementos) {
          const size_t p = size_t(el.instruccion) * 3;
          if (p + 2 >= vs->ucode_dword_count()) continue;
          const uint32_t d0 = vs->ucode_dwords()[p], d1 = vs->ucode_dwords()[p + 1], d2 = vs->ucode_dwords()[p + 2];
          const uint32_t ranura = ((d0 >> 20) & 0x1F) * 3 + ((d0 >> 25) & 3);
          const uint32_t f0 = r[0x4800 + ranura * 2], f1 = r[0x4800 + ranura * 2 + 1];
          t += fmt::format(" [uso {}.{} canale {} formato {} passo {} posto {} mini {} segno {} intero {} indirizzo {:08X} parole {}:",
                           el.uso, el.indice_uso, ranura, (d1 >> 16) & 0x3F, (d2 & 0xFF) * 4, (int32_t(d2 << 1) >> 9) * 4,
                           (d1 >> 30) & 1, (d1 >> 12) & 1, (d1 >> 13) & 1, f0, (f1 >> 2) & 0xFFFFFF);
          const auto* v = (f0 & 3) == 3 ? memory_->TranslatePhysical<const uint32_t*>(f0 & 0x1FFFFFFC) : nullptr;
          for (uint32_t k = 0; v && k < 4; ++k) {
            t += fmt::format(" {:08X}", gr::xenos::GpuSwap(v[(d2 << 1 >> 9) % 64 + k], static_cast<gr::xenos::Endian>(f1 & 3)));
          }
          t += "]";
        }
      }
      REXLOG_INFO("TIRE draw VS {:016X} PS {:016X} type {:08X} dma {:08X} {:08X} base {} surface {:08X} skipped {}:{}",
                  vs->ucode_data_hash(), ps ? ps->ucode_data_hash() : 0, r[0x21FC], r[0x21FA], r[0x21FB], r[0x2102],
                  r[kRegSurfaceInfo], salta, t);
    }
    if (salta) return true;
  }
  fh1::nativo::PeticionDibujo peticion;
  peticion.registros = r;
""")
d = pathlib.Path(sys.argv[2])
if not d.exists() or d.read_text() != s:
    d.write_text(s)
PY
# Renderer fixes for FM4, on copies of the two files (the FH1 sources do not change).
python3 -I - "$fh1src/src/renderer" "$app/switch2/dk" <<'PY' || { echo "Cannot patch the renderer"; exit 1; }
import pathlib, sys
da, a = map(pathlib.Path, sys.argv[1:3])
def scrivi(nome, cambi):
    s = (da / nome).read_text()
    for vecchio, nuovo in cambi:
        assert s.count(vecchio) == 1, (nome, vecchio[:70], s.count(vecchio))
        s = s.replace(vecchio, nuovo)
    d = a / nome
    if not d.exists() or d.read_text() != s:
        d.write_text(s)

# 1. A vertex shader without inputs has a 36-byte header: it was rejected.
scrivi('fh1_nativo_shaders.cpp', [('(shader.vertices ? 40 : 32) > virtuales', '(shader.vertices ? (fh1 ? 36 : 40) : 32) > virtuales')])

scrivi('fh1_dk_destinos.cpp', [
    # 7. With the tiles drawn one by one, each tile is at the top of the target: the copy must not look for it lower down.
    ('int32_t RenderDk::BandaDeMosaico(const RegistrosCopia& reg) {\n  if (reg.alto_destilado) {\n',
     'int32_t RenderDk::BandaDeMosaico(const RegistrosCopia& reg) {\n'
     '  static const bool fasce_separate = REXCVAR_GET(fh1_untile_height) <= 0;\n'
     '  if (reg.alto_destilado || fasce_separate) {\n'),
    # 10. The maps read back by the CPU also take the target's exponent into account.
    ('if (const int32_t sesgo = SesgoDeCopia(reg.rb_copy_dest_info)) {\n      EscalarHalfEnSitio', 'if (const int32_t sesgo = imagen.sesgo) {\n      EscalarHalfEnSitio'),
    ('  if (++lecturas_sincronas_ <= 16) {\n    REXLOG_INFO("[deko3d] sync color read-back #{}: base {:08X} ({},{}) {}x{} pitch {} fmt {}",\n',
     '  if (++lecturas_sincronas_ <= 16) {\n    REXLOG_INFO("[deko3d] sync color read-back #{}: base {:08X} ({},{}) {}x{} pitch {} fmt {}",\n'),
    # 11. Pictures of the surroundings from which the CPU works out the light on the car: the pink filler must not count.
    ('  uint8_t* const fisica = memoria_->TranslatePhysical(0);\n  const auto& tabla = TablaMosaico2DTexel4();\n  const uint32_t copy_w = std::min(ancho, rect.width);\n  const uint32_t copy_h = std::min(alto, rect.height);\n',
     '  uint8_t* const fisica = memoria_->TranslatePhysical(0);\n  const auto& tabla = TablaMosaico2DTexel4();\n  const uint32_t copy_w = std::min(ancho, rect.width);\n  const uint32_t copy_h = std::min(alto, rect.height);\n'
     '  static std::vector<uint8_t> facce_fm4[6];\n'
     '  static uint32_t facce_base_fm4[6] = {}, faccia_fm4 = 0, foto_fm4 = 0;\n'
     '  if (!medio && foto_fm4 < 6 && copy_w == 512 && copy_h == 512 && bytes == 512u * 512u * 4u) {\n'
     '    facce_base_fm4[faccia_fm4 % 6] = base_resuelta;\n'
     '    facce_fm4[faccia_fm4++ % 6].assign(cpu, cpu + bytes);\n'
     '  }\n'
     '  if (medio && copy_w == 256 && copy_h == 128 && bytes == 256u * 128u * 8u) {\n'
     '    const auto valore = [](uint16_t h) {\n'
     '      const int e = (h >> 10) & 31;\n'
     '      const float v = std::ldexp(float((h & 1023) | (e ? 1024 : 0)), (e ? e : 1) - 25);\n'
     '      return (h & 0x8000) ? -v : v;\n'
     '    };\n'
     '    uint16_t* const h = reinterpret_cast<uint16_t*>(cpu);\n'
     '    const auto rosa = [&](uint32_t i) {\n'
     '      const float r = valore(h[i * 4]), g = valore(h[i * 4 + 1]), b = valore(h[i * 4 + 2]);\n'
     '      return r >= 16.0f && b >= 16.0f && g < r * 0.05f;\n'
     '    };\n'
     '    double somma[3] = {};\n'
     '    uint32_t rosa_n = 0, riga_min = 128, riga_max = 0, col_min = 256, col_max = 0;\n'
     '    for (uint32_t i = 0; i < 256 * 128; ++i) {\n'
     '      if (rosa(i)) {\n'
     '        ++rosa_n;\n'
     '        riga_min = std::min(riga_min, i / 256); riga_max = std::max(riga_max, i / 256);\n'
     '        col_min = std::min(col_min, i % 256); col_max = std::max(col_max, i % 256);\n'
     '      } else {\n'
     '        for (uint32_t k = 0; k < 3; ++k) somma[k] += valore(h[i * 4 + k]);\n'
     '      }\n'
     '    }\n'
     '    if (foto_fm4 < 6) {  // the six faces, in squares of 64 points: 0 = empty, 9 = full\n'
     '      for (uint32_t k = 0; k < 6; ++k) {\n'
     '        if (facce_fm4[k].size() != 512u * 512u * 4u) continue;\n'
     '        std::string griglia;\n'
     '        uint32_t zeri[4] = {};\n'
     '        for (uint32_t gy = 0; gy < 8; ++gy) {\n'
     '          for (uint32_t gx = 0; gx < 8; ++gx) {\n'
     '            uint32_t pieni = 0;\n'
     '            for (uint32_t y = 0; y < 64; ++y) {\n'
     '              const uint8_t* q = facce_fm4[k].data() + ((gy * 64 + y) * 512 + gx * 64) * 4;\n'
     '              for (uint32_t x = 0; x < 64; ++x, q += 4) {\n'
     '                pieni += q[1] != 0;\n'
     '                for (uint32_t c = 0; c < 4; ++c) zeri[c] += q[c] == 0;\n'
     '              }\n'
     '            }\n'
     '            griglia += char(48 + pieni * 9 / 4096);\n'
     '          }\n'
     '          griglia += 32;\n'
     '        }\n'
     '        REXLOG_INFO("FACE {:08X}: empty {} {} {} {} | {}", facce_base_fm4[k], zeri[0], zeri[1], zeri[2], zeri[3], griglia);\n'
     '      }\n'
     '      ++foto_fm4;\n'
     '    }\n'
     '    const uint32_t buoni = 256 * 128 - rosa_n;\n'
     '    static uint32_t grezzi_fm4 = 0;\n'
     '    if (grezzi_fm4++ < 40) {\n'
     '      std::string t;\n'
     '      for (const uint32_t x : {0u, 15u, 31u, 32u, 64u, 200u}) {\n'
     '        const uint16_t* q = h + (64 * 256 + x) * 4;\n'
     '        t += fmt::format(" {}=({:.3f} {:.3f} {:.3f} {:.3f})", x, valore(q[0]), valore(q[1]), valore(q[2]), valore(q[3]));\n'
     '      }\n'
     '      REXLOG_INFO("RAW LIGHT {:08X} compressed {} shader {}:{}", base_resuelta, imagen.comprimido, fs_copia_color_valido_, t);\n'
     '    }\n'
     '    if (rosa_n && buoni) {\n'
     '      uint16_t medio_h[3];\n'
     '      for (uint32_t k = 0; k < 3; ++k) {\n'
     '        const __fp16 v = __fp16(float(somma[k] / buoni));\n'
     '        std::memcpy(&medio_h[k], &v, 2);\n'
     '      }\n'
     '      for (uint32_t i = 0; i < 256 * 128; ++i) {\n'
     '        if (rosa(i)) std::memcpy(h + i * 4, medio_h, 6);\n'
     '      }\n'
     '    }\n'
     '    static uint32_t volte = 0;\n'
     '    if (volte++ < 200) {\n'
     '      REXLOG_INFO("CAR LIGHT {:08X}: red {:.3f} green {:.3f} blue {:.3f}; pink points removed {} (rows {}-{}, columns {}-{}), frame {}",\n'
     '                  base_resuelta, buoni ? somma[0] / buoni : 0.0, buoni ? somma[1] / buoni : 0.0, buoni ? somma[2] / buoni : 0.0,\n'
     '                  rosa_n, riga_min, riga_max, col_min, col_max, fotograma_);\n'
     '    }\n'
     '  }\n'),
    # 12. The copies that the game reads back with the CPU (light on the cars, thumbnails) are not compressed: the reader cannot
    #     decompress them and the first piece came out wrong.
    ('                  : DkImageFlags_UsageRender | DkImageFlags_Usage2DEngine |\n                        (REXCVAR_GET(fh1_dk_compresion_color) ? DkImageFlags_HwCompression : 0u);\n  if (!CrearImagen(r.imagen,',
     '                  : DkImageFlags_UsageRender | DkImageFlags_Usage2DEngine |\n                        (REXCVAR_GET(fh1_dk_compresion_color) && uint64_t(ancho) * alto > 768u * 384u ? DkImageFlags_HwCompression : 0u);\n  if (!CrearImagen(r.imagen,'),
    # 13. A rewritten cube face makes its users check it again at once.
    ('          if (hecho_3d || volcado_motor) {\n            if (!resuelta->escrita) {\n',
     '          if (hecho_3d || volcado_motor) {\n            if (ancho == 512 && alto == 512) ++generacion_resueltas_;\n            if (!resuelta->escrita) {\n'),
    # 14. The light map computed here.
    ('constexpr const char* kFsCopiaEstirada = R"(#version 460\n',
     '// FM4: the map of the light on the cars, computed from the six cube faces (as the game does).\nconstexpr const char* kFsMappaFm4 = R"(#version 460\nlayout(binding = 1) uniform samplerCube cubo;\nlayout(std140, binding = 0) uniform Copia {\n  ivec4 desplazamiento;\n  vec4 escala;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  const float alto = float(copia.desplazamiento.z);\n  const int n = clamp(2 * (384 / copia.desplazamiento.z), 1, 16);\n  const int m = copia.desplazamiento.z == 128 || copia.desplazamiento.z == 384 ? 1 : n;\n  vec3 somma = vec3(0.0);\n  for (int j = 0; j < m; ++j) {\n    for (int i = 0; i < m; ++i) {\n      const vec2 p = floor(gl_FragCoord.xy) + (vec2(i, j) + 0.5) / float(m);\n      const float th = 3.14159265 * p.y / alto;\n      const float ph = 6.28318531 * fract(p.x / (2.0 * alto)) - 3.14159265;\n      const vec3 dir = vec3(sin(th) * cos(ph), cos(th), sin(th) * sin(ph));\n      const vec4 t = textureLod(cubo, dir, 0.0);\n      if (t.y > 0.0) {\n        const float y = exp2((t.z * 255.0 + t.w - 127.0) * 0.5);\n        const float z = y / t.y;\n        const float x = t.x * z;\n        const vec3 rgb = vec3(6.0014 * x - 1.3320 * y + 0.3008 * z, -2.7008 * x + 3.1029 * y - 1.0882 * z,\n                              -1.7996 * x - 5.7721 * y + 5.6268 * z);\n        const bool guasto = rgb.r > 4.0 * (y + 0.05) || rgb.b > 4.0 * (y + 0.05) || rgb.g < 0.0;  // impossible color: the brightness is kept\n        somma += clamp(guasto ? vec3(y) : rgb, vec3(0.0), vec3(256.0));\n      }\n    }\n  }\n  color = vec4(somma / float(m * m), 1.0) * copia.escala;\n}\n)";\nDkShader g_fs_mappa_fm4{};\nbool g_fs_mappa_fm4_valido = false;\nImagenDk g_cubo_fm4;\nconstexpr const char* kFsCopiaEstirada = R"(#version 460\n'),
    ('  const deko::Compilador::Resultado z = compilador_.Compilar(false, kFsCopiaProfundidad);\n',
     '  const deko::Compilador::Resultado mappa_fm4 = compilador_.Compilar(false, kFsMappaFm4);\n  g_fs_mappa_fm4_valido = mappa_fm4.ok && nucleo_.CargarShader(g_fs_mappa_fm4, mappa_fm4.dksh, "FM4 light map");\n  REXLOG_INFO("MAP: shader {} {}", g_fs_mappa_fm4_valido, mappa_fm4.log);\n  const deko::Compilador::Resultado z = compilador_.Compilar(false, kFsCopiaProfundidad);\n'),
    ('            if (ancho == 512 && alto == 512) ++generacion_resueltas_;\n',
     '            if (ancho == 512 && alto == 512) ++generacion_resueltas_;\n            if (ancho == 512 && alto == 512 && formato_color == 0 && pitch == 520 && dx == 0 && dy == 0) {\n              g_cara_fm4 = base_resuelta;\n            }\n            if (g_foto_fm4 && x0 == 0 && fy0 == 0 && dx == 0 && dy == 0 && !encoger && g_fs_mappa_fm4_valido && g_cara_fm4 &&\n                ((pitch == 320 && ancho == 256 && alto == 128) || (pitch == 800 && alto <= 384 && 384 % alto == 0))) {\n              CaraCubo3D caras_fm4[6];\n              uint32_t base_fm4 = 0;\n              for (uint32_t k = 0; k < 6 && !base_fm4 && g_cara_fm4 >= k * 0x100000u; ++k) {\n                const uint32_t b = g_cara_fm4 - k * 0x100000u;\n                bool todas = b != 0;\n                for (uint32_t c = 0; c < 6 && todas; ++c) {\n                  const auto it = resueltas_.find(b + c * 0x100000u);\n                  todas = it != resueltas_.end() && it->second.escrita && it->second.imagen.viva && it->second.imagen.ancho == 512 &&\n                          it->second.imagen.alto == 512 && it->second.imagen.formato == DkImageFormat_RGBA8_Unorm &&\n                          it->second.imagen.escala == 1.0f;\n                  if (todas) caras_fm4[c] = {0, c, 512, 512, &it->second.imagen};\n                }\n                if (todas) base_fm4 = b;\n              }\n              bool fatta_fm4 = false;\n              if (base_fm4 && (g_cubo_fm4.viva || CrearImagen(g_cubo_fm4, DkImageType_Cubemap, DkImageFormat_RGBA8_Unorm, 512, 512, 1, 1,\n                                                              DkImageFlags_UsageRender, "FM4 light cube")) &&\n                  CopiarCarasCubo3D(g_cubo_fm4, caras_fm4, 6, 1.0f)) {\n                EmitirBarreraFragmentos();\n                fatta_fm4 = Copiar3D(*caras_fm4[0].origen, 0, 0, ancho, alto, resuelta->imagen, 0, 0, escala, &g_fs_mappa_fm4,\n                                     VistaDe(g_cubo_fm4, 0x688, 0x688));\n              }\n              static uint32_t righe_fm4 = 0;\n              if (righe_fm4++ < 60) {\n                REXLOG_INFO("MAP {:08X} {}x{}: cube {:08X}, computed {}, source write {}", base_resuelta, ancho, alto,\n                            base_fm4, fatta_fm4, destino_render->escritura);\n              }\n            }\n'),
    # 8. The target's exponent (RB_COLOR_INFO, bits 20-25): FM4 writes the shadow distances multiplied by 32.
    ('(info_destino >> 24) & 0x1, false, SesgoDeCopia(info_destino), escala_destino);', '(info_destino >> 24) & 0x1, false, SesgoDeCopia(info_destino) + sesgo_bersaglio_fm4, escala_destino);'),
    ('resuelta->imagen.sesgo = flotante ? SesgoDeCopia(info_destino) : 0;', 'resuelta->imagen.sesgo = flotante ? SesgoDeCopia(info_destino) + sesgo_bersaglio_fm4 : 0;\n'
     '        if (const int32_t e = SesgoDeCopia(info_destino); e < 0 && num_destino == 0 && (formato_destino == 6 || formato_destino == 7)) {\n'
     '          static const bool taglia = [] {\n'
     '            std::error_code errore;\n'
     '            const bool si = !std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-glow-limit.txt", errore);\n'
     '            REXLOG_INFO("GLOW: {}", si ? "limited as on the Xbox 360" : "not limited (no-glow-limit.txt)");\n'
     '            return si;\n'
     '          }();\n'
     '          if (taglia) {\n'
     '            g_taglio_fm4 = std::ldexp(1.0f, -e);\n'
     '            g_meta_fm4 = &resuelta->imagen;\n'
     '          }\n'
     '        }'),
    ('      const int32_t sesgo = SesgoDeCopia(reg.rb_copy_dest_info);\n      // A float texture holds', '      const int32_t sesgo = SesgoDeCopia(reg.rb_copy_dest_info) + sesgo_bersaglio_fm4;\n      // A float texture holds'),
    ('  int32_t x0, y0, x1, y1;\n  if (!Rectangulo(reg, pitch, x0, y0, x1, y1)) {\n    return false;\n  }\n  const int32_t banda = BandaDeMosaico(reg);\n  ImagenDk* destino_render',
     '  const int32_t sesgo_bersaglio_fm4 = formato_color == 4 || formato_color == 5 ? int32_t(((info_color >> 20) & 0x3F) << 26) >> 26 : 0;\n'
     '  if (sesgo_bersaglio_fm4) {\n'
     '    static bool avisado = false;\n'
     '    if (!avisado) {\n'
     '      avisado = true;\n'
     '      REXLOG_INFO("SHADOW: target {:08X} with exponent {}", info_color, sesgo_bersaglio_fm4);\n'
     '    }\n'
     '  }\n'
     '  int32_t x0, y0, x1, y1;\n  if (!Rectangulo(reg, pitch, x0, y0, x1, y1)) {\n    return false;\n  }\n  const int32_t banda = BandaDeMosaico(reg);\n  ImagenDk* destino_render'),
    # 9. The stencil does not go through the depth copy: the bytes are made at once, from the target.
    ('  SombraMinimoResueltaEscrita(base);\n  if (!intercambio) {\n    ++copias_;\n  }\n',
     '  SombraMinimoResueltaEscrita(base);\n  if (!intercambio) {\n    ++copias_;\n  }\n'
     '  if (!intercambio && formato_textura == 22 && x0 == 0 && y0 + banda == 0 && dx == 0 && dy == 0 && ancho <= 1024 &&\n'
     '      ancho == resuelta->imagen.ancho && alto == resuelta->imagen.alto && profundidad->muestras <= 1) {\n'
     '    g_origen_bytes_fm4 = profundidad;\n'
     '    ResueltaBytesProfundidad(base, resuelta->imagen);\n'
     '    g_origen_bytes_fm4 = nullptr;\n'
     '  }\n'),
    ('    const uint32_t ranura_estencil = VistaEstencilDe(fuente);\n    if (!ranura_estencil || !Copiar3D(fuente, 0, 0,',
     '    const ImagenDk& origen_fm4 = g_origen_bytes_fm4 ? *g_origen_bytes_fm4 : fuente;\n'
     '    const uint32_t ranura_estencil = VistaEstencilDe(origen_fm4);\n    if (!ranura_estencil || !Copiar3D(origen_fm4, 0, 0,'),
    # 6. Ground shadow: FM4 reads back as bytes a 24-bit integer depth (k_24_8), not FH1's floating-point one.
    ('const ImagenDk* RenderDk::ResueltaBytesProfundidad(uint32_t base, const ImagenDk& fuente) {\n',
     'static const ImagenDk* g_origen_bytes_fm4 = nullptr;\n'
     'static const char kFsBytesProfundidadEntera[] = R"(#version 460\n'
     'layout(binding = 0) uniform sampler2D profundidad;\n'
     'layout(binding = 1) uniform usampler2D estencil;\n'
     'layout(location = 0) out vec4 salida;\n'
     'void main() {\n'
     '  const ivec2 p = ivec2(gl_FragCoord.xy);\n'
     '  const float d = clamp(texelFetch(profundidad, p, 0).r, 0.0, 1.0);\n'
     '  const uint palabra = min(uint(d * 16777215.0), 16777215u);\n'
     '  const uint s = texelFetch(estencil, p, 0).r;\n'
     '  salida = vec4(float(s), float(palabra & 255u), float((palabra >> 8u) & 255u), float(palabra >> 16u)) / 255.0;\n'
     '}\n'
     ')";\n\n'
     'const ImagenDk* RenderDk::ResueltaBytesProfundidad(uint32_t base, const ImagenDk& fuente) {\n'
     '  static decltype(fs_bytes_) fs_entera;\n'
     '  static bool entera_intentada = false, entera_valida = false;\n'
     '  const auto it_guest = resueltas_.find(base);\n'
     '  const bool entera = it_guest != resueltas_.end() && it_guest->second.formato_guest == 22;\n'
     '  if (entera && !entera_intentada) {\n'
     '    entera_intentada = true;\n'
     '    const deko::Compilador::Resultado r = compilador_.Compilar(false, kFsBytesProfundidadEntera);\n'
     '    entera_valida = r.ok && nucleo_.CargarShader(fs_entera, r.dksh, "integer depth as bytes");\n'
     '    if (entera_valida) {\n'
     '      REXLOG_INFO("SHADOW: depth {:08X} read as bytes of a 24-bit integer", base);\n'
     '    } else {\n'
     '      REXLOG_ERROR("SHADOW: shader not compiled: {}", r.log);\n'
     '    }\n'
     '  }\n'),
    ('fuente.alto, e.imagen, 0, 0, 1.0f, &fs_bytes_, ranura_estencil)',
     'fuente.alto, e.imagen, 0, 0, 1.0f, entera && entera_valida ? &fs_entera : &fs_bytes_, ranura_estencil)'),
    ('#include "live/readback_wait.h"\n', '#include "live/readback_wait.h"\n#include <algorithm>\n#include <bit>\n#include <cmath>\n#include <cstdio>\n#include <filesystem>\n#include <rex/filesystem.h>\n#include <rex/graphics/fm4_resolve_readbacks.h>\nREXCVAR_DECLARE(int32_t, fh1_untile_height);\n'),
    # 5. The brightness limit of the Xbox's 7e3 targets (31.875; alpha 0-1; no NaN), applied to the copy.
    ('constexpr const char* kFsCopiaColor = R"(#version 460\n', 'static float g_limite_fm4 = 0.0f;\nstatic bool g_foto_fm4 = false;\n'
     '// A copy to a texture of 0-1 numbers also cuts what does not fit after its exponent: with -2 (the glow) nothing above 4 is left.\n'
     '// The texture here is a floating-point one, and without the cut the reflection of the sun on a car glowed up to 8 times too much.\n'
     '// Only for the copy to that texture, not for the others made on the way.\n'
     'static float g_taglio_fm4 = 31.875f;\nstatic const void* g_meta_fm4 = nullptr;\n'
     'static float LimiteDellaCopiaFm4(const void* destino) {\n'
     '  return g_limite_fm4 > 0.0f && destino == g_meta_fm4 ? std::min(g_limite_fm4, g_taglio_fm4) : g_limite_fm4;\n}\n'
     'constexpr const char* kFsCopiaColor = R"(#version 460\n'),
    ('  color = texelFetch(origen, ivec2(gl_FragCoord.xy) + copia.desplazamiento.xy, 0) * copia.escala;\n',
     '  vec4 c = texelFetch(origen, max(ivec2(gl_FragCoord.xy) + copia.desplazamiento.xy, ivec2(copia.borde.xy)), 0);\n'
     '  if (copia.desplazamiento.w > 0) {  // FM4 pictures of the surroundings\n'
     '    if (any(isnan(c)) || any(isinf(c)) || max(max(abs(c.r), abs(c.g)), abs(c.b)) >= 64.0 ||\n'
     '        (c.r >= 8.0 && c.b >= 8.0 && c.g < c.r * 0.05)) {\n'
     '      const int largo = copia.desplazamiento.w;\n'
     '      vec4 somma = vec4(0.0);\n'
     '      float buoni = 0.0;\n'
     '      for (int i = 1; i < 8; ++i) {\n'
     '        int q = int(gl_FragCoord.x) + ((largo * i) >> 3);\n'
     '        if (q >= largo) q -= largo;\n'
     '        const ivec2 p = ivec2(q, int(gl_FragCoord.y)) + copia.desplazamiento.xy;\n'
     '        const vec4 v = texelFetch(origen, p, 0);\n'
     '        if (!any(isnan(v)) && !any(isinf(v)) && max(max(abs(v.r), abs(v.g)), abs(v.b)) < 64.0 &&\n'
     '            !(v.r >= 8.0 && v.b >= 8.0 && v.g < v.r * 0.05)) {\n'
     '          somma += v;\n'
     '          buoni += 1.0;\n'
     '        }\n'
     '      }\n'
     '      c = buoni > 0.0 ? somma / buoni : vec4(0.0, 0.0, 0.0, 1.0);\n'
     '    }\n'
     '  }\n'
     '  if (copia.desplazamiento.z != 0) {\n'
     '    c = mix(c, vec4(0.0), isnan(c));\n'
     '    c = clamp(c, vec4(0.0), vec4(vec3(intBitsToFloat(copia.desplazamiento.z)), 1.0));\n'
     '  }\n  color = c * copia.escala;\n'),
    ('  vec4 escala;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  const vec2 uv',
     '  vec4 escala;\n  vec4 limite;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  const vec2 uv'),
    ('  color = textureLod(origen, uv, 0.0) * copia.escala;\n',
     '  vec4 c = textureLod(origen, uv, 0.0);\n'
     '  if (copia.limite.x > 0.0) {\n'
     '    c = mix(c, vec4(0.0), isnan(c));\n'
     '    c = clamp(c, vec4(0.0), vec4(copia.limite.xxx, 1.0));\n'
     '  }\n  color = c * copia.escala;\n'),
    ('int32_t(sy_h) - int32_t(dy_h), 0, 0};\n', 'int32_t(sy_h) - int32_t(dy_h), fs && g_foto_fm4 ? int32_t(alto_h) : std::bit_cast<int32_t>(LimiteDellaCopiaFm4(&destino)), g_foto_fm4 && dx_h == 0 ? int32_t(ancho_h) : 0};\n'),
    ('    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(params), escalas, sizeof(escalas));\n',
     '    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(params), escalas, sizeof(escalas));\n'
     '    const float limites[4] = {LimiteDellaCopiaFm4(&destino), 0.0f, 0.0f, 0.0f};\n'
     '    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(params) + sizeof(escalas), limites, sizeof(limites));\n'),
    ('    const uint32_t info_destino = reg.rb_copy_dest_info;\n    const uint32_t formato_destino',
     '    const uint32_t info_destino = reg.rb_copy_dest_info;\n'
     '    struct LimiteFm4 {\n'
     '      LimiteFm4(bool si, bool foto) { g_limite_fm4 = si ? 31.875f : 0.0f; g_foto_fm4 = foto; }\n'
     '      ~LimiteFm4() { g_limite_fm4 = 0.0f; g_foto_fm4 = false; g_taglio_fm4 = 31.875f; g_meta_fm4 = nullptr; }\n'
     '    } limite_fm4(formato_color == 3 || formato_color == 12, formato_color == 5 && ((info_destino >> 7) & 0x3F) == 32);\n    const uint32_t formato_destino'),
    ('puede_intercambiar = sin_copia && volcar_copia < 0', 'puede_intercambiar = g_limite_fm4 == 0.0f && sin_copia && volcar_copia < 0'),
    ('              !intercambio_entero && !ms && (!encoger || encoger_bloque_min)', '              g_limite_fm4 == 0.0f && !intercambio_entero && !ms && (!encoger || encoger_bloque_min)'),
    ('if (!cubo_directo_hecho && !intercambio_entero && !ms', 'if (g_limite_fm4 == 0.0f && !cubo_directo_hecho && !intercambio_entero && !ms'),
    # 2. Copies to a texture with two 8-bit channels (k_8_8): they were missing.
    ('DkImageFormat FormatoResuelta(uint32_t formato) {\n  switch (formato) {\n',
     'DkImageFormat FormatoResuelta(uint32_t formato) {\n  switch (formato) {\n'
     '    case uint32_t(xenos::ColorFormat::k_8_8):  // FM4\n      return DkImageFormat_RG8_Unorm;\n'
     '    case uint32_t(xenos::ColorFormat::k_8):  // FM4\n      return DkImageFormat_R8_Unorm;\n'),
    ('        return f == DkImageFormat_RGBA16_Float || f == DkImageFormat_RGBA16_Unorm ? 3 : 2;\n',
     '        return f == DkImageFormat_RGBA16_Float || f == DkImageFormat_RGBA16_Unorm ? 3 : f == DkImageFormat_RG8_Unorm ? 1 : f == DkImageFormat_R8_Unorm ? 0 : 2;\n'),
    ('(formato_guest == 26 || formato_guest == 32 || formato_guest == 37) ? 3 : 2;',
     '(formato_guest == 26 || formato_guest == 32 || formato_guest == 37) ? 3 : formato_guest == 10 ? 1 : formato_guest == 2 ? 0 : 2;'),
    # 3. Copies in 16 bits, signed or integer: the true floating-point values are kept, instead of clamping them to 0-1.
    ('    const uint32_t formato_destino = (info_destino >> 7) & 0x3F;\n',
     '    const uint32_t formato_guest_fm4 = (info_destino >> 7) & 0x3F, numero_fm4 = (info_destino >> 13) & 0x7;\n'
     '    const bool con_signo_fm4 = numero_fm4 >= 1 && numero_fm4 <= 3;\n'
     '    const uint32_t formato_destino = !con_signo_fm4 ? formato_guest_fm4\n'
     '        : formato_guest_fm4 == uint32_t(xenos::ColorFormat::k_16_16) ? uint32_t(xenos::ColorFormat::k_16_16_FLOAT)\n'
     '        : formato_guest_fm4 == uint32_t(xenos::ColorFormat::k_16_16_16_16) ? uint32_t(xenos::ColorFormat::k_16_16_16_16_FLOAT)\n'
     '        : formato_guest_fm4;\n'),
    ('      if (num_destino != 0 && !(num_destino == 7 && destino_flotante)) {\n',
     '      if (num_destino != 0 && !destino_flotante) {\n'),
    # 4. The copies that the game reads back with the CPU (ambient light of the cars, asphalt strips, thumbnails).
    ('      if (espera_lectura) {\n        escala_destino = 1.0f;\n',
     '      if (!espera_lectura && uint64_t(pitch_destino) * alto_destino <= 768u * 384u &&\n'
     '          (fmt_destino == DkImageFormat_RGBA16_Float ||\n'
     '           (SesgoDeCopia(info_destino) == 0 &&\n'
     '            (fmt_destino == DkImageFormat_RGBA8_Unorm || fmt_destino == DkImageFormat_RGB10A2_Unorm)))) {\n'
     '        static rex::graphics::Fm4ResolveReadbacks lecturas_fm4;\n'
     '        espera_lectura = lecturas_fm4.Resolve(base_resuelta,\n'
     '            pitch_destino * alto_destino * (fmt_destino == DkImageFormat_RGBA16_Float ? 8u : 4u),\n'
     '            uint64_t(fotograma_) + 1, false, fmt_destino == DkImageFormat_RGBA16_Float).read_back;\n'
     '      }\n'
     '      if (!espera_lectura && pitch_destino == 256 && alto_destino == 256 && fmt_destino == DkImageFormat_RGBA8_Unorm &&\n'
     '          fotograma_ % 300 == 0) {\n'
     '        espera_lectura = true;  // now and then, for the SHADOW map measure\n'
     '      }\n'
     '      {  // One line for each kind of copy, to compare them with the Xbox 360.\n'
     '        static std::unordered_map<uint64_t, bool> viste_fm4;\n'
     '        const uint64_t tipo = uint64_t(info_destino & 0x3FFFFF) << 32 | uint64_t(pitch_destino & 0x1FFF) << 19 |\n'
     '                              uint64_t(alto_destino & 0x1FFF) << 6 | formato_color;\n'
     '        if (viste_fm4.size() < 80 && viste_fm4.emplace(tipo, true).second) {\n'
     '          REXLOG_INFO("COPY {:08X} {}x{} format {} number {} exponent {} from format {} read back {} surface {:08X} window {:08X}", base_resuelta,\n'
     '                      pitch_destino, alto_destino, formato_guest_fm4, numero_fm4, SesgoDeCopia(info_destino),\n'
     '                      formato_color, espera_lectura, reg.rb_surface_info, reg.pa_sc_window_offset);\n'
     '        }\n'
     '      }\n'
     '      if (espera_lectura) {\n        escala_destino = 1.0f;\n'),
    # 16. The small copies: the console always copies in blocks of 8; the extra rows must be cut, not squashed.
    ('                           (pedido_ancho * 4 >= cabe_ancho * 5 || pedido_alto * 4 >= cabe_alto * 5);\n',
     '                           ((pedido_ancho * 4 >= cabe_ancho * 5 && pedido_ancho >= cabe_ancho + 8) ||\n                            (pedido_alto * 4 >= cabe_alto * 5 && pedido_alto >= cabe_alto + 8));  // FM4: less than 8 is only rounding\n'),
    # 18. 1080p when docked: FH1's dynamic resolution can only go below 1280x720; here it starts from 1920x1080
    #     and steps down to 1280x720 when the GPU cannot keep 60 frames a second.
    ('float RenderDk::EscalaDeClase(uint32_t pitch, uint32_t muestras) const {\n',
     '// The highest resolution: one and a half times (1920x1080) or twice (2560x1440) when docked, the size of the game in handheld.\n'
     'static float TettoFm4() {\n'
     '  return appletGetOperationMode() == AppletOperationMode_Console ? float(g_righe_fm4.load(std::memory_order_relaxed)) / 720.0f : 1.0f;\n'
     '}\n\n'
     'float RenderDk::EscalaDeClase(uint32_t pitch, uint32_t muestras) const {\n'),
    ('#include <unistd.h>  // fsync\n', '#include <unistd.h>  // fsync\n#include <switch.h>\n'),
    # FM4 also uses targets 1360-1440 wide to compose the liveries: those stay as they are.
    ('muestras <= 1 && pitch >= 1280 && pitch < 1600) ? escala_dr_', 'muestras <= 1 && pitch == 1280) ? escala_dr_'),
    ('  if (dr_escalas_[0] == 0.0f || minimo != dr_minimo_) {\n    dr_minimo_ = minimo;\n    dr_pasos_ = fh1::dr::PasosDe(minimo, dr_escalas_.data());\n',
     '  static float tetto_fm4 = 1.0f;\n'
     '  static bool al_tetto_fm4 = false;\n'
     '  static uint64_t oltre_da_fm4 = 0;\n'
     '  if (g_righe_fm4.load(std::memory_order_relaxed) > 720 && fotograma_ % 30 == 0) {\n'
     '    if (const float t = activo ? TettoFm4() : 1.0f; t != tetto_fm4) {\n'
     '      tetto_fm4 = t;\n'
     '      al_tetto_fm4 = true;\n'
     '      dr_escalas_[0] = 0.0f;\n'
     '      REXLOG_INFO("RESOLUTION: {}, from {} rows down", t > 1.0f ? "docked" : "handheld", int(720.0f * t + 0.5f));\n'
     '    }\n'
     '  }\n'
     '  if (dr_escalas_[0] == 0.0f || minimo != dr_minimo_) {\n    dr_minimo_ = minimo;\n'
     '    uint32_t sopra_fm4 = 0;\n'
     '    if (tetto_fm4 > 1.0f) {\n'
     '      for (const float e : {2.0f, 1.75f, 1.5f, 1.375f, 1.25f, 1.125f}) {\n'
     '        if (e <= tetto_fm4) dr_escalas_[sopra_fm4++] = e;\n'
     '      }\n'
     '    }\n'
     '    std::array<float, fh1::dr::kMaxPasos> base_fm4{};\n'
     '    const uint32_t n_fm4 = fh1::dr::PasosDe(minimo, base_fm4.data());\n'
     '    dr_pasos_ = sopra_fm4;\n'
     '    for (uint32_t k = 0; k < n_fm4 && dr_pasos_ < fh1::dr::kMaxPasos; ++k) dr_escalas_[dr_pasos_++] = base_fm4[k];\n'),
    ('  if (fh1::dr::BajoElPiso(escala_dr_, minimo)) {\n',
     '  if (al_tetto_fm4) {  // docked or undocked: straight to the highest resolution of that mode\n'
     '    cambiar(0, "dock");\n'
     '    al_tetto_fm4 = escala_dr_ != dr_escalas_[0];\n'
     '    if (!al_tetto_fm4) dr_ultimo_fue_bajada_ = false;\n'
     '    return;\n'
     '  }\n'
     '  if (fh1::dr::BajoElPiso(escala_dr_, minimo)) {\n'),
    ('  fh1::dr::Entrada e;\n  e.gpu_ms = dr_gpu_ms_;\n',
     '  if (tetto_fm4 > 1.0f) {\n'
     '    // The rule for 60 frames a second (the one of FH1 is for 30). Down if the GPU is over 15.2 ms for half a\n'
     '    // second and it is the limit; up one step when the one above fits with room to spare.\n'
     '    const auto previsto = [&](uint32_t p) {\n'
     '      const double r = double(dr_escalas_[p]) / double(escala_dr_);\n'
     '      return dr_gpu_ms_ * (0.3 + 0.7 * r * r);\n'
     '    };\n'
     '    const double dal_cambio = double(ahora - dr_ultimo_cambio_ns_) / 1e9;\n'
     '    if (ahora - dr_informe_ns_ >= 10\'000\'000\'000ull) {\n'
     '      dr_informe_ns_ = ahora;\n'
     '      REXLOG_INFO("RESOLUTION: {}x{}, GPU {:.1f} ms, frame {:.1f} ms", int(1280.0f * escala_dr_ + 0.5f),\n'
     '                  int(720.0f * escala_dr_ + 0.5f), dr_gpu_ms_, dr_cuadro_ms_);\n'
     '    }\n'
     '    const bool oltre = dr_gpu_ms_ > 15.2 && dr_gpu_ms_ > dr_cuadro_ms_ - 3.0;\n'
     '    if (!oltre) {\n'
     '      oltre_da_fm4 = 0;\n'
     '    } else if (!oltre_da_fm4) {\n'
     '      oltre_da_fm4 = ahora;\n'
     '    }\n'
     '    if (oltre && dr_paso_ + 1 < dr_pasos_) {\n'
     '      dr_encaja_desde_ns_ = 0;\n'
     '      if (dal_cambio >= 2.0 && ahora - oltre_da_fm4 >= 500\'000\'000ull) {\n'
     '        uint32_t p = dr_paso_ + 1;\n'
     '        while (p + 1 < dr_pasos_ && previsto(p) > 14.0) ++p;\n'
     '        oltre_da_fm4 = 0;\n'
     '        cambiar(p, "over the budget");\n'
     '      }\n'
     '    } else if (dr_paso_ > 0 && previsto(dr_paso_ - 1) <= 13.0) {\n'
     '      if (!dr_encaja_desde_ns_) {\n'
     '        dr_encaja_desde_ns_ = ahora;\n'
     '      } else if (ahora - dr_encaja_desde_ns_ >= 1\'000\'000\'000ull &&\n'
     '                 dal_cambio >= (dr_ultimo_fue_bajada_ ? std::min(dr_espera_subir_s_, 60.0) : 8.0)) {\n'
     '        cambiar(dr_paso_ - 1, "fits again");\n'
     '      }\n'
     '    } else {\n'
     '      dr_encaja_desde_ns_ = 0;\n'
     '    }\n'
     '    return;\n'
     '  }\n'
     '  fh1::dr::Entrada e;\n  e.gpu_ms = dr_gpu_ms_;\n'),
    # At the screen's resolution the output copies texel for texel, without scaling or sharpening.
    ('  const bool exacta = ancho_salida == ancho && alto_salida == alto && origen.escala == 1.0f;\n',
     '  const bool exacta = ancho_salida == origen.H(ancho) && alto_salida == origen.H(alto);\n'),
    # From 1440 rows the picture is shrunk: no extra sharpening, which would bring the jagged edges back.
    ('      (!exacta && !fxaa && !usa_fsr)\n', '      (!exacta && !fxaa && !usa_fsr && origen.H(alto) < alto_salida)\n'),
    # 19. The white line on the left: the game draws some full-screen rectangles half a pixel off. At 1280x720 it cannot be
    #     seen, at 1920x1080 the half pixel is almost a whole one and the first column (or row) keeps its old content. In the
    #     copies that edge is filled with the pixel next to it, and the final picture is always copied instead of swapped.
    ('  ivec4 desplazamiento;\n  vec4 escala;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  vec4 c = texelFetch(origen, max(',
     '  ivec4 desplazamiento;\n  vec4 escala;\n  vec4 borde;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  vec4 c = texelFetch(origen, max('),
    ('  const float escalas[4] = {escala, escala, escala, escala};\n  if (estirada) {\n',
     '  const float escalas[4] = {escala, escala, escala, escala};\n'
     '  const bool riempi_fm4 = origen.escala > 1.0f && !z && !fs && !ms;\n'
     '  const float borde_fm4[4] = {riempi_fm4 && x0 == 0 && dx == 0 ? 1.0f : 0.0f, riempi_fm4 && y0 == 0 && dy == 0 ? 1.0f : 0.0f, 0.0f, 0.0f};\n'
     '  if (estirada) {\n'),
    ('        (float(sx_h) + 0.5f) * inv_w,\n        (float(sy_h) + 0.5f) * inv_h,\n',
     '        (float(sx_h) + 0.5f + borde_fm4[0]) * inv_w,\n        (float(sy_h) + 0.5f + borde_fm4[1]) * inv_h,\n'),
    ('    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(desplazamiento), escalas, sizeof(escalas));\n  }\n',
     '    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(desplazamiento), escalas, sizeof(escalas));\n'
     '    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(desplazamiento) + sizeof(escalas), borde_fm4, sizeof(borde_fm4));\n  }\n'),
    # The other two copies that use the same shader (cube faces): no edge.
    ('  const deko::Subida ubo = Reservar(32, DK_UNIFORM_BUF_ALIGNMENT);\n  if (!ubo) {\n    return false;\n', '  const deko::Subida ubo = Reservar(48, DK_UNIFORM_BUF_ALIGNMENT);\n  if (!ubo) {\n    return false;\n'),
    ('  const deko::Subida ubo = Reservar(32, DK_UNIFORM_BUF_ALIGNMENT);\n  if (!ubo) {\n    return;\n', '  const deko::Subida ubo = Reservar(48, DK_UNIFORM_BUF_ALIGNMENT);\n  if (!ubo) {\n    return;\n'),
    ('  const float esc[4] = {escala, escala, escala, escala};\n', '  const float esc[8] = {escala, escala, escala, escala};\n'),
    ('  const float esc[4] = {1.0f, 1.0f, 1.0f, 1.0f};\n', '  const float esc[8] = {1.0f, 1.0f, 1.0f, 1.0f};\n'),
    ('ubo.gpu, 32);\n\n  for (uint32_t idx', 'ubo.gpu, 48);\n\n  for (uint32_t idx'),
    ('ubo.gpu, 32);\n  const DkImageView vista_dst', 'ubo.gpu, 48);\n  const DkImageView vista_dst'),
    ('const bool puede_intercambiar = g_limite_fm4 == 0.0f && sin_copia',
     'const bool puede_intercambiar = g_limite_fm4 == 0.0f && !(es_frontal && destino_render->escala > 1.0f) && sin_copia'),
    # 17. The car pictures (768x288): every copy completely written to the game's memory is counted.
    ('\nnamespace fh1::nativo {\n', '\nstd::atomic<int> g_righe_fm4{720};  // rows when docked: 720, 1080 or 1440 (chosen by main.cpp)\nstd::atomic<uint32_t> g_foto_scritte_fm4{0};\nstd::atomic<uint32_t> g_cara_fm4{0};  // the last cube face drawn in this scene\n\nnamespace fh1::nativo {\n'),
    ('  if (++lecturas_sincronas_ <= 16) {\n    REXLOG_INFO("[deko3d] sync color read-back #{}',
     '  if (pitch_destino == 768 && alto_destino == 288) g_foto_scritte_fm4.fetch_add(1, std::memory_order_release);\n'
     '  if (++lecturas_sincronas_ <= 16) {\n    REXLOG_INFO("[deko3d] sync color read-back #{}'),
    ('constexpr uint32_t kBytesLecturaRanura = 256u << 10;',
     'constexpr uint32_t kBytesLecturaRanura = 1024u << 10;'),
    ('  const uint32_t copy_h = std::min(alto, rect.height);\n',
     '  const uint32_t copy_h = std::min(alto, rect.height);\n'
     '  // The strips of blurred asphalt, prepared while a race loads: is there one left white or empty?\n'
     '  if (!medio && copy_w == 32 && copy_h == 512) {\n'
     '    static uint32_t strisce_fm4 = 0;\n'
     '    static std::string riga_fm4;\n'
     '    uint32_t bianchi = 0, vuoti = 0;\n'
     '    uint64_t luce = 0;\n'
     '    for (uint32_t y = 0; y < copy_h; ++y) {\n'
     '      for (uint32_t x = 0; x < copy_w; ++x) {\n'
     '        uint32_t v = 0;\n'
     '        std::memcpy(&v, cpu + y * bytes_fila + x * 4, 4);\n'
     '        bianchi += (v & 0xFFFFFF) == 0xFFFFFF;\n'
     '        vuoti += v == 0;\n'
     '        luce += (v >> 8) & 0xFF;\n'
     '      }\n'
     '    }\n'
     '    riga_fm4 += fmt::format(" {}/{}/{}", luce / 16384, bianchi * 100 / 16384, vuoti * 100 / 16384);\n'
     '    if (++strisce_fm4 % 16 == 0) {\n'
     '      if (strisce_fm4 <= 4096) REXLOG_INFO("ROAD strips {}-{}, last {:08X}, light/white %/empty %:{}", strisce_fm4 - 15, strisce_fm4, base_resuelta, riga_fm4);\n'
     '      riga_fm4.clear();\n'
     '    }\n'
     '  }\n'
     '  static uint32_t piccole_fm4 = 0;\n  if (copy_w <= 32 && copy_h <= 16 && piccole_fm4 < 48) {  // the smallest copies of the light: empty = pink cars\n    ++piccole_fm4;\n    uint32_t vuoti = 0;\n    const uint32_t passo = medio ? 8 : 4;\n    const uint32_t n_ancho = std::min(copy_w, copy_h);\n    for (uint32_t y = 0; y < copy_h; ++y) {\n      for (uint32_t x = 0; x < n_ancho; ++x) {\n        uint32_t v = 0;\n        std::memcpy(&v, cpu + y * bytes_fila + x * passo, 4);\n        vuoti += v == 0;\n      }\n    }\n    uint32_t v0 = 0, v1 = 0;\n    std::memcpy(&v0, cpu, 4);\n    std::memcpy(&v1, cpu + (copy_h - 1) * bytes_fila, 4);\n    REXLOG_INFO("SMALL {:08X} {}x{}: empty {}, first {:08X}, last {:08X}", base_resuelta, copy_w, copy_h, vuoti, v0, v1);\n  }\n'),
])
PY
# The tires: the second read of the shape used the result of the first one as the vertex number.
python3 -I - "$fh1src/src/renderer/fh1_dk_shaders.cpp" "$app/switch2/dk/fh1_dk_shaders.cpp" <<'PY' || { echo "Cannot patch the shader loader"; exit 1; }
import pathlib, sys
s = pathlib.Path(sys.argv[1]).read_text()
a = """    const size_t pf = l.find("float _");
    if (pf == std::string_view::npos) {
      continue;
    }
"""
assert s.count(a) == 1
s = s.replace(a, """    // FM4: the same without the temporary variable: min((<base> + (uint((int(floor(_v.x)) * ...
    {
      const std::string prima = std::string(kMin) + base_full + std::string(kMiniMid);
      if (const size_t pd = l.find(prima); pd != std::string_view::npos) {
        const size_t pi = pd + prima.size();
        const size_t pe = l.find(")) * ", pi);
        if (pe != std::string_view::npos && pe > pi + 2) {
          const std::string_view idx = l.substr(pi, pe - pi);
          if (idx != idx_full && idx.front() == '_' && idx.substr(idx.size() - 2) == ".x" &&
              idx.find_first_not_of("0123456789", 1) == idx.size() - 2) {
            const std::string decl = "vec4 " + std::string(idx.substr(0, idx.size() - 2)) + " = ";
            for (size_t k = linea_full + 1; k < i; ++k) {
              const std::string_view d = sv_linea(k);
              if (d.find(decl) != std::string_view::npos && d.find("unpackHalf2x16(") != std::string_view::npos) {
                reemplazos.push_back({lineas[i].ini + pi, idx.size(), idx_full});
                break;
              }
            }
          }
        }
        continue;
      }
    }
""" + a)
b = """  for (auto it = reemplazos.rbegin(); it != reemplazos.rend(); ++it) {
"""
assert s.count(b) == 1
s = s.replace(b, """  REXLOG_INFO("TIRE: second read fixed in a shader ({} places)", reemplazos.size());
""" + b)
if 'rex/logging.h' not in s:
    i = s.index('#include')
    s = s[:i] + '#include <rex/logging.h>\n' + s[i:]
# The carbon fiber: the level written by the shader is added to the one computed from the distance (always in FM4: 241 reads of 241),
# the translation used it alone and the full pattern stayed visible from far away.
c = """    CorregirIndiceCuboEnBucle(texto);
"""
assert s.count(c) == 1
s = s.replace(c, c + """    for (size_t p = texto.find("textureLod(dk_tex_b"); p != std::string::npos; p = texto.find("textureLod(dk_tex_b", p)) {
      texto.erase(p + 7, 3);  // textureLod -> texture: the last number becomes a bias
    }
""")
d = pathlib.Path(sys.argv[2])
if not d.exists() or d.read_text() != s:
    d.write_text(s)
PY
python3 -I - "$fh1src/src/renderer/fh1_dk_texturas.cpp" "$app/switch2/dk/fh1_dk_texturas.cpp" <<'PY' || { echo "Cannot patch the renderer"; exit 1; }
import pathlib, sys
s = pathlib.Path(sys.argv[1]).read_text()
for a, b in (
    ('  if (aniso > 1 && s.minFilter == DkFilter_Linear',
     '  if (aniso > 1 && s.wrapMode[0] != DkWrapMode_ClampToBorder && s.minFilter == DkFilter_Linear'),
    # The road: two bands where the asphalt goes from sharp to blurred. The game's sampler takes one level at a time (mip filter
    # point): for the road it blends between the levels, and so the 8x anisotropic filter works on it too.
    ('  const uint32_t campo_filtros = (f[3] >> 19) & 0xFFF;  // mag in 0-1, min in 2-3, mip in 4-5\n',
     '  uint32_t campo_filtros = (f[3] >> 19) & 0xFFF;  // mag in 0-1, min in 2-3, mip in 4-5\n'
     '  if ((f[1] & 0x3F) == 10 && (f[2] & 0x1FFF) == 511 && ((f[2] >> 13) & 0x1FFF) == 511 && ((f[4] >> 6) & 0xF) != 0 && !puntual) {\n'
     '    static uint32_t filtro_visto = UINT32_MAX, righe_filtro = 0;\n'
     '    if (campo_filtros != filtro_visto && righe_filtro < 8) {\n'
     '      filtro_visto = campo_filtros;\n'
     '      ++righe_filtro;\n'
     '      REXLOG_INFO("ROAD filter: mag {} min {} mip {} aniso {}", campo_filtros & 3, (campo_filtros >> 2) & 3, (campo_filtros >> 4) & 3,\n'
     '                  (campo_filtros >> 6) & 7);\n'
     '    }\n'
     '    const uint32_t mip_gioco = (campo_filtros >> 4) & 0x3;\n'
     '    if (((campo_filtros >> 2) & 0x3) == 1 && (mip_gioco == 0 || mip_gioco == 3)) campo_filtros = (campo_filtros & ~0x30u) | 0x10u;\n'
     '  }\n'),
    ('      // The emulation\'s copy swaps channels in memory (copy_dest_swap) and the fetch swizzle undoes it; here the copy\n',
     '      // FM4: the mip levels too (asphalt, paint): the game copies them one by one after the base. Without them, far surfaces look grainy.\n      if (!unidimensional && ajuste + resuelta->sesgo == 0 && !resuelta->comprimido && resuelta->escala == 1.0f &&\n          resuelta->ancho == (f[2] & 0x1FFF) + 1 && resuelta->alto == ((f[2] >> 13) & 0x1FFF) + 1 && (f[5] >> 12) != 0 &&\n          ((f[4] >> 6) & 0xF) != 0 && ((f[4] >> 2) & 0xF) == 0 && resuelta == TexturaResuelta(base_phys)) {\n        const uint32_t w0 = resuelta->ancho, h0 = resuelta->alto;\n        const auto it_base = resueltas_.find(base_phys);\n        const uint32_t fg = it_base != resueltas_.end() ? it_base->second.formato_guest : 6;\n        const uint32_t byte = fg == 26 || fg == 32 || fg == 37 ? 8 : fg == 2 ? 1 : fg == 10 || fg == 24 || fg == 30 || fg == 4 ? 2 : 4;\n        uint32_t ultimo = std::min({(f[4] >> 6) & 0xFu, Log2Suelo(std::max(w0, h0)), 11u});\n        if ((f[5] >> 11) & 0x1) ultimo = std::min(ultimo, std::max(NivelEmpaquetado(w0, h0), 1u) - 1u);\n        std::array<const ImagenDk*, 12> livelli{};\n        livelli[0] = resuelta;\n        uint32_t n = 1, dir = ((f[5] >> 12) & 0x1FFFF) << 12;\n        const auto quando = [&](uint32_t d) -> uint64_t {\n          const auto it = resueltas_.find(d);\n          return it == resueltas_.end() || it->second.fotograma_resolucion == UINT64_MAX ? 0 : it->second.fotograma_resolucion;\n        };\n        // Just rewritten: only the base. Not for the road (512x512, two channels): the game rewrites it every few frames with all of its\n        // levels at once, and without them the asphalt flickered between smooth and grainy.\n        const bool strada = fg == 10 && w0 == 512 && h0 == 512;\n        if (!strada && quando(base_phys) + 2 > fotograma_) ultimo = 0;\n        for (uint32_t k = 1; k <= ultimo; ++k) {\n          const uint32_t w = std::max(w0 >> k, 1u), h = std::max(h0 >> k, 1u);\n          const ImagenDk* m = TexturaResuelta(dir & 0x1FFFFFFF);\n          if (!m || m->profundidad || m->comprimido || m->formato != resuelta->formato || m->escala != 1.0f || m->ancho < w ||\n              m->alto < h || m->ancho > ((w + 31) & ~31u) || m->alto > ((h + 31) & ~31u) ||\n              (!strada && quando(base_phys) > quando(dir & 0x1FFFFFFF) + 1)) {\n            break;\n          }\n          livelli[k] = m;\n          n = k + 1;\n          dir += (((std::max(std::bit_ceil(w0) >> k, 1u) + 31) & ~31u) * ((std::max(std::bit_ceil(h0) >> k, 1u) + 31) & ~31u) * byte +\n                  4095) & ~4095u;\n        }\n        // The road: the game rewrites the base first and the smaller levels in the next frames. Before, the chain stopped at the\n        // base in those frames (grainy asphalt) and came back after (smooth): now the levels are taken even if one frame older.\n        if (strada) {\n          static uint32_t n_strada = 0, righe_strada = 0;\n          if (n != n_strada && righe_strada < 40) {\n            ++righe_strada;\n            REXLOG_INFO(\"ROAD levels {:08X}: {} of {}\", base_phys, n, ultimo + 1);\n          }\n          n_strada = n;\n        }\n        if (n > 1) {\n          struct Catena { ImagenDk imagen; std::array<uint64_t, 12> versioni{}; uint64_t uso = 0; };\n          static std::unordered_map<uint32_t, Catena> catene;\n          if (catene.size() >= 96 && !catene.count(base_phys)) {\n            for (auto it = catene.begin(); it != catene.end();) {\n              if (it->second.uso + 300 < fotograma_) {\n                if (it->second.imagen.viva) DestruirImagen(it->second.imagen);\n                it = catene.erase(it);\n              } else {\n                ++it;\n              }\n            }\n          }\n          if (catene.size() < 256 || catene.count(base_phys)) {\n            Catena& c = catene[base_phys];\n            c.uso = fotograma_;\n            if (c.imagen.viva && (c.imagen.ancho != w0 || c.imagen.alto != h0 || c.imagen.formato != resuelta->formato ||\n                                  c.imagen.niveles != n)) {\n              DestruirImagen(c.imagen);\n              c.imagen = ImagenDk{};\n              c.versioni = {};\n            }\n            if (!c.imagen.viva) {\n              CrearImagen(c.imagen, DkImageType_2D, resuelta->formato, w0, h0, 1, n,\n                          DkImageFlags_UsageRender | DkImageFlags_Usage2DEngine, "FM4 mip chain");\n              static uint32_t righe = 0;\n              if (righe++ < 60) {\n                REXLOG_INFO("LEVELS {:08X} {}x{} format {}: {} levels of {}, created {}", base_phys, w0, h0, fg, n, ultimo + 1,\n                            c.imagen.viva);\n              }\n            }\n            if (c.imagen.viva) {\n              bool sporca = false;\n              for (uint32_t k = 0; k < n; ++k) sporca |= c.versioni[k] != livelli[k]->version + 1;\n              if (sporca) {\n                AsegurarTrabajo();\n                DkCmdBuf cmd = nucleo_.comandos();\n                DesactivarTiledCache(true);\n                pase_admite_tiled_cache_ = false;\n                const bool tenia_pase = g_.pase_valido;\n                const uint32_t cat_previa = categoria_pase_;\n                MarcarGpu(kGpuCopias);\n                AntesDeTransferir();\n                for (uint32_t k = 0; k < n; ++k) {\n                  if (c.versioni[k] == livelli[k]->version + 1) continue;\n                  c.versioni[k] = livelli[k]->version + 1;\n                  const uint32_t w = std::max(w0 >> k, 1u), h = std::max(h0 >> k, 1u);\n                  DkImageView da, verso;\n                  dkImageViewDefaults(&da, &livelli[k]->imagen);\n                  dkImageViewDefaults(&verso, &c.imagen.imagen);\n                  verso.mipLevelOffset = uint8_t(k);\n                  verso.mipLevelCount = 1;\n                  const DkImageRect r = {0, 0, 0, w, h, 1};\n                  dkCmdBufCopyImage(cmd, &da, &r, &verso, &r, 0);\n                  MarcarTransferencia(7, livelli[k], &c.imagen, w, h);\n                }\n                trabajo_3d_sin_barrera_ = false;\n                rop_sin_barrera_ = false;\n                copia3d_pendiente_ = false;\n                n_copias_cadena_ = 0;\n                Escribio(c.imagen);\n                OlvidarEstado();\n                copia_epoca_enlazada_ = copia_epoca_;\n                if (tenia_pase) MarcarGpu(cat_previa);\n              }\n              prueba(true);\n              return VistaDe(c.imagen, swizzle, resuelta->intercambio_rb ? kSwizzleBGRA : kSwizzleRGBA);\n            }\n          }\n        }\n      }\n      // The emulation\'s copy swaps channels in memory (copy_dest_swap) and the fetch swizzle undoes it; here the copy\n'),
    ('#include <rex/cvar.h>\n', '#include <rex/cvar.h>\n#include <rex/filesystem.h>\n'),
    # Black tires: a one-channel texture (DXT5A) stored with gamma. The GPU does not convert it in that format and the
    # black came out gray: it is unpacked here, with the Xbox 360's curve. The fourth channel is left as it is.
    ('constexpr uint16_t kSwizzleRGGG = ', 'constexpr uint16_t kSwizzleRRRG = 1 << 9;\nconstexpr uint16_t kSwizzleRGGG = '),
    ('enum class ConvCpu : uint8_t { Ninguna, Dxt3a, ', 'enum class ConvCpu : uint8_t { Ninguna, Dxt5aGamma, Dxt3a, '),
    ('  } else if (es_uncomp_entero) {\n    bool todos_cero = true',
     '  } else if (formato == 59 && signos[0] == 3 && signos[3] != 3 && ajuste_mem == 0) {\n'
     '    conv_cpu = ConvCpu::Dxt5aGamma;\n'
     '    tf_host = {DkImageFormat_RG16_Unorm, 1, 4, 0, kSwizzleRRRG};\n'
     '    static uint32_t gamma_fm4 = 0;\n'
     '    if (gamma_fm4++ == 0) REXLOG_INFO("TIRE: one-channel gamma textures converted");\n'
     '  } else if (es_uncomp_entero) {\n    bool todos_cero = true'),
    ('    case ConvCpu::Dxt3a:\n      temporal_conv_.resize(bytes_datos_host);\n',
     '    case ConvCpu::Dxt5aGamma:\n'
     '      temporal_conv_.assign(bytes_datos_host, 0);\n'
     '      for (uint32_t n = 0; n < img.niveles; ++n) {\n'
     '        const uint32_t w = std::max(img.ancho >> n, 1u), h = std::max(img.alto >> n, 1u), bx = (w + 3) / 4;\n'
     '        for (uint32_t c = 0; c < num_capas; ++c) {\n'
     '          const uint8_t* b = temporal_.data() + desplazamiento_nivel[n] + bytes_capa_nivel[n] * c;\n'
     '          uint8_t* const d = temporal_conv_.data() + desplazamiento_host[n] + bytes_capa_host[n] * c;\n'
     '          for (uint32_t y = 0; y < h; y += 4) {\n'
     '            for (uint32_t x = 0; x < bx * 4; x += 4, b += 8) {\n'
     '              float v[8] = {float(b[0]), float(b[1])};\n'
     '              const bool otto = b[0] > b[1];\n'
     '              for (int k = 2; k < 8; ++k) {\n'
     '                v[k] = otto ? (v[0] * float(8 - k) + v[1] * float(k - 1)) / 7.0f\n'
     '                       : k < 6 ? (v[0] * float(6 - k) + v[1] * float(k - 1)) / 5.0f : k == 6 ? 0.0f : 255.0f;\n'
     '              }\n'
     '              uint16_t t[8][2];\n'
     '              for (int k = 0; k < 8; ++k) {\n'
     '                t[k][0] = uint16_t(std::clamp(XenosGammaALineal(v[k] / 255.0f), 0.0f, 1.0f) * 65535.0f + 0.5f);\n'
     '                t[k][1] = uint16_t(v[k] * 257.0f + 0.5f);\n'
     '              }\n'
     '              uint64_t bit = 0;\n'
     '              std::memcpy(&bit, b + 2, 6);\n'
     '              for (uint32_t j = 0; j < 4; ++j) {\n'
     '                for (uint32_t i = 0; i < 4; ++i, bit >>= 3) {\n'
     '                  if (x + i < w && y + j < h) std::memcpy(d + (size_t(y + j) * w + x + i) * 4, t[bit & 7], 4);\n'
     '                }\n'
     '              }\n'
     '            }\n'
     '          }\n'
     '        }\n'
     '      }\n'
     '      datos_subida = temporal_conv_.data();\n'
     '      break;\n'
     '    case ConvCpu::Dxt3a:\n      temporal_conv_.resize(bytes_datos_host);\n'),
    ('        niveles = s + 1;\n      }\n',
     '        niveles = s + 1;\n      }\n      // FM4: new faces with the mip levels of an earlier picture: only the faces are used.\n      if (ancho == 512 && alto == 512 && niveles > 1) {\n        const auto quando = [&](uint64_t indirizzo) -> uint64_t {\n          const auto it = resueltas_.find(uint32_t(indirizzo & 0x1FFFFFFF));\n          return it == resueltas_.end() || it->second.fotograma_resolucion == UINT64_MAX ? 0 : it->second.fotograma_resolucion;\n        };\n        uint64_t facce = UINT64_MAX, ridotti = 0;\n        for (uint32_t c = 0; c < 6; ++c) {\n          facce = std::min(facce, quando(dir_base + c * zancada_cara));\n          ridotti = std::max(ridotti, quando(dir_mips + regiones[1].desplazamiento + c * regiones[1].zancada));\n        }\n        if (facce > ridotti + 1) {\n          niveles = 1;\n          static uint32_t righe = 0;\n          static uint64_t ultima = 0;\n          if (ultima != facce && righe++ < 40) {\n            REXLOG_INFO("CUBE {:08X}: faces of frame {}, mip levels of {}: dropped", base, facce, ridotti);\n          }\n          ultima = facce;\n        }\n      }\n'),
    ('for (uint32_t s = 0; refrescar && s < niveles; ++s) {',
     'for (uint32_t s = 0; (refrescar || ancho == 512) && s < niveles; ++s) {'),
    ('    if (const ImagenDk* resuelta = TexturaResuelta(base_phys)) {\n      es_resuelta_out = true;\n',
     '    const auto vigente_fm4 = [&]() -> const ImagenDk* {\n'
     '      const ImagenDk* copia = TexturaResuelta(base_phys);\n'
     '      if (!copia || copia->profundidad || unidimensional || (formato_fetch != 6 && formato_fetch != 50)) {\n'
     '        return copia;\n'
     '      }\n'
     '      const uint32_t ancho_f = (f[2] & 0x1FFF) + 1, alto_f = ((f[2] >> 13) & 0x1FFF) + 1, pitch_f = ((f[0] >> 22) & 0x1FF) << 5;\n'
     '      struct Vista { uint64_t version = UINT64_MAX, fotogramma = 0, impronta = 0; bool cpu = false; };\n'
     '      static std::unordered_map<uint32_t, Vista> viste;\n'
     '      Vista& v = viste[base_phys];\n'
     '      const bool nuova = v.version != copia->version;\n'
     '      if (nuova || (!v.cpu && v.fotogramma != fotograma_)) {\n'
     '        const uint32_t byte = std::min(pitch_f * ((alto_f + 31) & ~31u) * 4u, 4u << 20);\n'
     '        uint64_t impronta = 0;\n'
     '        if (byte >= 4096 && uint64_t(base_phys) + byte <= kMemoriaFisica) {\n'
     '          const uint8_t* m = memoria_->TranslatePhysical(base_phys);\n'
     '          for (uint32_t k = 0; k < 24; ++k) {\n'
     '            uint64_t w[2];\n'
     '            std::memcpy(w, m + uint64_t(byte - 16) * k / 23 / 16 * 16, 16);\n'
     '            impronta = (impronta ^ w[0]) * 0x9E3779B97F4A7C15ull;\n'
     '            impronta = (impronta ^ (impronta >> 29) ^ w[1]) * 0xBF58476D1CE4E5B9ull;\n'
     '          }\n'
     '        }\n'
     '        const bool altra = ancho_f > ((copia->ancho + 31) & ~31u) && pitch_f != ((copia->ancho + 31) & ~31u);\n'
     '        const bool altra_forma = pitch_f != ((copia->ancho + 31) & ~31u) && alto_f > copia->alto;\n'
     '        v.cpu = altra || altra_forma || (!nuova && impronta != v.impronta);\n'
     '        v.version = copia->version;\n'
     '        v.impronta = impronta;\n'
     '        v.fotogramma = fotograma_;\n'
     '        static uint32_t righe = 0;\n'
     '        if (v.cpu && righe++ < 60) {\n'
     '          REXLOG_INFO("REWRITTEN {:08X}: asked {}x{} pitch {}, copy {}x{}: read from memory", base_phys, ancho_f, alto_f, pitch_f,\n'
     '                      copia->ancho, copia->alto);\n'
     '        }\n'
     '      }\n'
     '      return v.cpu ? nullptr : copia;\n'
     '    };\n'
     '    if (const ImagenDk* resuelta = vigente_fm4()) {\n      es_resuelta_out = true;\n'
     '      // FM4: with the file no-shadow.txt next to the game, the shadow map of the car is fully lit.\n'
     '      static const bool senza_ombra = [] {\n'
     '        std::error_code error;\n'
     '        const bool si = std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-shadow.txt", error);\n'
     '        REXLOG_INFO("SHADOW: {}", si ? "removed (no-shadow.txt)" : "on");\n'
     '        return si;\n'
     '      }();\n'
     '      if (senza_ombra && !unidimensional && formato_fetch == 6 && (f[5] & 0x3) == 1 && resuelta->ancho == 256 &&\n'
     '          resuelta->alto == 256 && !resuelta->profundidad) {\n'
     '        ancho_out = resuelta->ancho;\n        alto_out = resuelta->alto;\n        prueba(true);\n        return 3u;\n      }\n')):
    assert s.count(a) == 1, a
    s = s.replace(a, b)
d = pathlib.Path(sys.argv[2])
if not d.exists() or d.read_text() != s:
    d.write_text(s)
PY
python3 -I - "$fh1src/src/renderer/fh1_dk_dibujos.cpp" "$app/switch2/dk/fh1_dk_dibujos.cpp" <<'PY' || { echo "Cannot patch the renderer"; exit 1; }
import pathlib, sys
s = pathlib.Path(sys.argv[1]).read_text()
# The screen rectangles are often drawn only once: their vertices are always checked in full.
DEF = 'void RenderDk::RefrescarCalientes() {\n'
assert s.count(DEF) == 1
s = s.replace(DEF, DEF + """  struct AllaFine {
    RenderDk* r;
    ~AllaFine() {
      auto& h = r->hot_;
      switch (g_prova_fm4.load(std::memory_order_relaxed)) {
        case 1: h.especializar_vs = 0; h.especializar_entradas = 0; break;
        case 2: h.salidas_vs = 0; break;
        case 3: h.solo_posicion = 0; break;
        case 4: h.enlace_parcial = 0; break;
        case 5: h.por_diferencias = 0; h.por_sucias = 0; break;
        case 8: h.anticipar_geometria = 0; break;
        default: break;
      }
      static int prima = 0;
      if (const int ora = g_prova_fm4.load(std::memory_order_relaxed); ora != prima) {
        prima = ora;
        ++r->generacion_shaders_;
        r->dvs_mru_ = {};
        r->dps_mru_ = {};
        r->dvs_mru_orden_ = {0, 1, 2, 3};
        r->dps_mru_orden_ = {0, 1, 2, 3};
        r->ultimo_dvs_ = {};
        r->previo_dvs_ = {};
        r->ultimo_dps_ = {};
        r->previo_dps_ = {};
        r->ultimo_dps_rapido_valido_ = false;
        r->OlvidarEstado();
      }
    }
  } alla_fine{this};
""")
INC = '#include <rex/cvar.h>\n'
assert s.count(INC) == 1
s = s.replace(INC, '#include <atomic>\n' + INC + 'std::atomic<int> g_prova_fm4{0};  // test-auto.txt: which shortcut is off now\n')
FR = "exigir_frescas_ = ((r[gr::XE_GPU_REG_RB_COLOR_INFO] >> 16) & 0xF) == 10;"
assert s.count(FR) == 1
s = s.replace(FR, FR[:-1] + " || g_prova_fm4.load(std::memory_order_relaxed) == 7;")
a = 'CopiarVertices(TrabajoCopia{origen.datos, destino, origen.bytes / 4, origen.orden});\n          }, exigir_frescas_);'
assert s.count(a) == 1
s = s.replace(a, a.replace('exigir_frescas_', 'exigir_frescas_ || tipo == 8'))
# The tires: the shader reads the squashed shape from memory with the vertex number. With the first vertex at zero
# that number is the same as in the game, however the GPU counts it.
a = """  if (vmax - vmin >= kMaxVerticesPorDibujo) {
    return Rechazar(8, "vertex range too large");
"""
assert s.count(a) == 1
s = s.replace(a, """  if (con_indices && vmin) {
    const auto& uso_fm4 = InfoDe(*p.vs).uso;
    if (((uso_fm4.ssbos >> 15) & 0x1) && (uso_fm4.lee_atados || (r[kRegConstantesVs + 127 * 4] << 1))) {
      static std::atomic<uint32_t> avisos_fm4{0};
      if (avisos_fm4.fetch_add(1, std::memory_order_relaxed) < 12) {
        REXLOG_INFO("TIRE vertices from zero: VS {:016X}, first {}, last {}", p.vs->huella, vmin, vmax);
      }
      vmin = 0;
    }
  }
""" + a)
d = pathlib.Path(sys.argv[2])
if not d.exists() or d.read_text() != s:
    d.write_text(s)
PY
cat > "$app/switch2/dk/dk_vuoti.cpp" <<'VUOTI'
// Parts of FH1 that the renderer calls and that FM4 does not need (or does not have yet).
#include <atomic>
#include <cstdint>

#include <rex/cvar.h>

#include "fh1_perfil.h"
#include "live/switch_keyboard.h"

REXCVAR_DEFINE_BOOL(pinyon_shift_fh1_shadows, true, "FM4", "Ombre");
REXCVAR_DEFINE_UINT32(pinyon_shift_fh1_render_fps_limit, 30, "FM4", "Frame limit");

std::atomic<uint64_t> g_fh1_fence_wait_calls{0}, g_fh1_fence_wait_blocks{0}, g_fh1_fence_wait_ns{0};

void Fh1NotificarDibujosFotograma(uint32_t) {}

namespace fh1::perfil {
void Detalle(double, double, double) {}
void AlSwap(double, double, double, double, double, uint64_t) {}
}  // namespace fh1::perfil

namespace fh1::video_nativo {
void AlSwap(uint64_t) {}
}  // namespace fh1::video_nativo

namespace forza::kbd {
bool IsKeyboardActive() { return false; }
}  // namespace forza::kbd

namespace fh1::nativo {
bool Activo() { return true; }  // the renderer is the native one
}  // namespace fh1::nativo
VUOTI
# The FPS counter and the PERFORMANCE menu. The letters: Poppins Medium, only the 95 basic characters (LICENSE-FONT).
cat > "$app/switch2/dk/fm4_menu.h" <<'MENU_H'
// The FPS counter and the PERFORMANCE menu of FM4 (L + R + Minus).
#pragma once
#include <array>
#include <cstdint>
#include <functional>
#include <string>

namespace fm4::menu {

struct Pad {  // Xbox 360 layout
  uint16_t buttons = 0;
  int16_t lx = 0, ly = 0;
};

// Once, after the text files next to the game have set the options: reads the choices saved by the menu and applies them.
void Prepara(const std::string& file, bool fsr, bool smaa, bool sopra_720, const std::string& budget, const std::string& scaler,
             bool italiano);
// Every time the game reads the controller. True: the game must not see it.
bool Comandi(const Pad& pad, uint64_t ora_ms);

// What to do when EXIT is chosen and confirmed (true: hbmenu, false: the HOME menu). Called on the game's thread.
void AllUscita(std::function<void(bool hbmenu)> cosa);
// The language of the console, as given to Prepara.
bool Italiano();

// What the console says about itself, for the DETAILED counter. Below zero: not known.
struct Misure {
  float gradi_cpu = -1.0f, gradi_gpu = -1.0f;  // degrees Celsius; only gradi_cpu when the chip has one reading for everything
  std::array<int, 8> core{-1, -1, -1, -1, -1, -1, -1, -1};  // how busy each core is, 0-100
};
bool ServonoMisure();
void Aggiorna(const Misure& misure);

}  // namespace fm4::menu
MENU_H
cat > "$app/switch2/dk/fm4_menu.cpp" <<'MENU_CPP'
// The FPS counter and the PERFORMANCE menu of FM4. The renderer of FH1-nx draws what PrepararCuadro returns with one draw, over
// the finished picture; the numbers and the shapes come from its fh1_fps_overlay_core.h.
#include "fm4_menu.h"

#include <algorithm>
#include <array>
#include <atomic>
#include <cmath>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <functional>
#include <map>
#include <mutex>
#include <string>
#include <vector>

#include <rex/cvar.h>
#include <rex/logging.h>

#include "fh1_fps_overlay.h"
#include "fm4_menu_font.h"

#define STBTT_STATIC
#define STB_TRUETYPE_IMPLEMENTATION
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wunused-function"
#include "imstb_truetype.h"
#pragma GCC diagnostic pop

namespace fm4::menu {
namespace {
using namespace fh1::fps_overlay;

constexpr int kContatore = 0, kFsr = 1, kBordi = 2, kLimite = 3, kRipristina = 4, kEsci = 5, kRighe = 6;
struct Voce {
  const char* chiave;
  const char* nome[2];
  int quante;
  const char* valori[5];
  const char* testo[2][5];
  const char* aiuto[2];
};
constexpr Voce kVoci[kRighe] = {
    {"counter", {"FPS COUNTER", "CONTATORE FPS"}, 3, {"off", "on", "detailed"},
     {{"OFF", "ON", "DETAILED"}, {"SPENTO", "ACCESO", "COMPLETO"}},
     {"DETAILED: also GPU, temperatures and the load of each core.", "COMPLETO: anche GPU, gradi e lavoro di ogni core."}},
    {"fsr", {"FSR, LOWEST RESOLUTION", "FSR, RISOLUZIONE MINIMA"}, 5, {"off", "85", "75", "65", "50"},
     {{"OFF", "85%", "75%", "65%", "50%"}, {"SPENTO", "85%", "75%", "65%", "50%"}},
     {"Goes down only when the GPU is late. 50%: fast but blurred.", "Scende solo se la GPU non ce la fa. 50%: veloce ma sfocata."}},
    {"antialiasing", {"ANTI-ALIASING", "BORDI (ANTIALIASING)"}, 3, {"off", "fxaa", "smaa"},
     {{"OFF", "FXAA", "SMAA"}, {"SPENTO", "FXAA", "SMAA"}},
     {"Smooths the jagged edges. The best: SMAA.", "Toglie i bordi a scaletta. Il migliore: SMAA."}},
    {"limit", {"FRAME RATE LIMIT", "LIMITE FPS"}, 2, {"30", "60"}, {{"30", "60"}, {"30", "60"}},
     {"30 uses less battery.", "30 consuma meno batteria."}},
    {"", {"RESET", "RIPRISTINA"}, 1, {""}, {{"PRESS A"}, {"PREMI A"}},
     {"Back to the text files next to the game.", "Torna ai file di testo accanto al gioco."}},
    {"", {"EXIT TO", "ESCI VERSO"}, 2, {"hbmenu", "home"}, {{"HBMENU", "HOME"}, {"HBMENU", "HOME"}},
     {"A twice: closes the game. Anything not saved is lost.", "A due volte: chiude il gioco. Quello non salvato si perde."}},
};

std::mutex g_mutex;
std::string g_file, g_budget, g_scaler;
bool g_sopra_720 = false, g_pronto = false;
int g_lingua = 0;
std::array<int, kRighe> g_base{}, g_scelta{};
std::array<bool, kRighe> g_salva{};
std::map<std::string, std::string> g_da_applicare;  // applied by the thread that draws, between two frames
std::atomic<bool> g_aperto{false}, g_contatore{false};
int g_riga = 0;
bool g_cambiato = false, g_conferma = false;
std::function<void(bool)> g_uscita;
std::atomic<bool> g_completo{false};
Misure g_misure;

void Opzioni(int riga, std::map<std::string, std::string>& o) {
  const std::string v = kVoci[riga].valori[g_scelta[riga]];
  if (riga == kFsr) {
    const bool acceso = v != "off";
    o["fh1_dk_dr_min"] = acceso ? "0." + v : "1.0";
    o["fh1_dk_dr_ms"] = acceso ? "15.5" : g_budget;
    o["fh1_upscale"] = acceso ? "fsr_lite" : g_scaler;
    o["fh1_dk_dr"] = acceso || g_sopra_720 ? "true" : "false";
  } else if (riga == kBordi) {
    o["fh1_antialiasing"] = v;
  } else if (riga == kLimite) {
    o["fh1_limite_fps"] = v;
  } else if (riga == kContatore) {
    g_contatore.store(v != "off");
    g_completo.store(v == "detailed");
  }
}

void Applica(std::map<std::string, std::string>& o) {
  for (const auto& [nome, valore] : o) {
    if (!rex::cvar::SetFlagByName(nome, valore)) REXLOG_WARN("MENU: {} = {} refused", nome, valore);
  }
  o.clear();
}

void Salva() {
  std::string testo;
  for (int i = 0; i < kRipristina; ++i) {
    if (g_salva[i]) testo += std::string(kVoci[i].chiave) + "=" + kVoci[i].valori[g_scelta[i]] + "\n";
  }
  if (testo.empty()) {
    std::remove(g_file.c_str());
  } else if (FILE* f = std::fopen(g_file.c_str(), "wb")) {
    const bool scritto = std::fwrite(testo.data(), 1, testo.size(), f) == testo.size();
    if (std::fclose(f) != 0 || !scritto) REXLOG_WARN("MENU: choices not saved");
  } else {
    REXLOG_WARN("MENU: choices not saved");
  }
  for (char& c : testo) {
    if (c == '\n') c = ' ';
  }
  REXLOG_INFO("MENU: {}", testo.empty() ? "back to the text files" : testo);
}

void Cambia(int riga, int passo) {
  if (riga == kRipristina) return;
  const int n = kVoci[riga].quante;
  g_scelta[riga] = (g_scelta[riga] + passo + n) % n;
  if (riga == kEsci) return;
  g_salva[riga] = true;
  g_cambiato = true;
  Opzioni(riga, g_da_applicare);
}
}  // namespace

void Prepara(const std::string& file, bool fsr, bool smaa, bool sopra_720, const std::string& budget, const std::string& scaler,
             bool italiano) {
  std::lock_guard lock(g_mutex);
  g_file = file;
  g_budget = budget;
  g_scaler = scaler;
  g_sopra_720 = sopra_720;
  g_lingua = italiano ? 1 : 0;
  g_base = {0, fsr ? 2 : 0, smaa ? 2 : 0, 1, 0, 0};
  g_scelta = g_base;
  std::string letto;
  if (FILE* f = std::fopen(file.c_str(), "rb")) {
    char riga[64];
    while (std::fgets(riga, sizeof(riga), f)) {
      riga[std::strcspn(riga, "\r\n")] = 0;
      for (int i = 0; i < kRipristina; ++i) {
        const size_t n = std::strlen(kVoci[i].chiave);
        if (std::strncmp(riga, kVoci[i].chiave, n) != 0 || riga[n] != '=') continue;
        for (int v = 0; v < kVoci[i].quante; ++v) {
          if (std::strcmp(riga + n + 1, kVoci[i].valori[v]) != 0) continue;
          g_scelta[i] = v;
          g_salva[i] = true;
          letto += std::string(riga) + " ";
        }
      }
    }
    std::fclose(f);
  }
  std::map<std::string, std::string> o;
  for (int i = 0; i < kRipristina; ++i) {
    if (g_salva[i]) Opzioni(i, o);
  }
  Applica(o);
  g_pronto = true;
  REXLOG_INFO("MENU: L + R + Minus; saved choices: {}", letto.empty() ? "none" : letto);
}

bool Comandi(const Pad& pad, uint64_t ora_ms) {
  constexpr uint16_t kSu = 1, kGiu = 2, kSinistra = 4, kDestra = 8, kMeno = 0x20, kL = 0x100, kR = 0x200, kA = 0x1000, kB = 0x2000;
  constexpr uint16_t kApri = kL | kR | kMeno;
  static uint16_t prima = 0;
  static bool attendi = false;  // the buttons that opened or closed the menu stay hidden until they are released
  static uint64_t ripeti = 0;
  std::unique_lock lock(g_mutex);
  if (!g_pronto) return false;
  uint16_t visti = pad.buttons;
  if (g_aperto) {  // the stick: only the direction it leans to the most
    const int x = pad.lx, y = pad.ly;
    if (std::abs(y) >= std::abs(x)) {
      if (y > 20000) visti |= kSu;
      if (y < -20000) visti |= kGiu;
    } else {
      if (x < -20000) visti |= kSinistra;
      if (x > 20000) visti |= kDestra;
    }
  }
  // A button counts as released only after 80 ms: a stick that trembles, or a second controller at rest, is not a new press.
  static std::array<uint64_t, 16> visto{};
  uint16_t ora = 0;
  for (int i = 0; i < 16; ++i) {
    if (visti >> i & 1) visto[size_t(i)] = ora_ms;
    if (visto[size_t(i)] && ora_ms - visto[size_t(i)] < 80) ora |= uint16_t(1u << i);
  }
  uint16_t premuti = uint16_t(ora & ~prima);
  constexpr uint16_t kFrecce = kSu | kGiu | kSinistra | kDestra;
  if (premuti & kFrecce) {
    ripeti = ora_ms + 600;
  } else if ((ora & kFrecce) && ora_ms >= ripeti) {
    premuti |= ora & kFrecce;
    ripeti = ora_ms + 350;
  }
  const bool combinazione = (ora & kApri) == kApri && (prima & kApri) != kApri;
  prima = ora;
  if (!g_aperto) {
    if (combinazione) {
      g_aperto = true;
      g_riga = 0;
      g_cambiato = g_conferma = false;
      attendi = true;
      return true;
    }
    if (attendi && ora) return true;
    attendi = false;
    return false;
  }
  if (combinazione || (premuti & kB)) {
    g_aperto = false;
    attendi = true;
    if (g_cambiato) Salva();
    return true;
  }
  if (premuti & kFrecce) g_conferma = false;
  if (premuti & kSu) g_riga = (g_riga + kRighe - 1) % kRighe;
  if (premuti & kGiu) g_riga = (g_riga + 1) % kRighe;
  if (premuti & kSinistra) Cambia(g_riga, -1);
  if (premuti & kDestra) Cambia(g_riga, 1);
  if (premuti & kA) {
    if (g_riga == kRipristina) {
      g_scelta = g_base;
      g_salva = {};
      g_cambiato = true;
      for (int i = 0; i < kRipristina; ++i) Opzioni(i, g_da_applicare);
    } else if (g_riga == kEsci) {
      if (!g_conferma) {
        g_conferma = true;
        return true;
      }
      if (g_cambiato) Salva();
      g_aperto = false;
      attendi = true;
      const bool hbmenu = g_scelta[kEsci] == 0;
      const auto uscita = g_uscita;
      lock.unlock();
      if (uscita) uscita(hbmenu);
    } else {
      Cambia(g_riga, 1);
    }
  }
  return true;
}

void AllUscita(std::function<void(bool hbmenu)> cosa) {
  std::lock_guard lock(g_mutex);
  g_uscita = std::move(cosa);
}
bool Italiano() { return g_lingua == 1; }
bool ServonoMisure() { return g_completo.load(std::memory_order_relaxed); }
void Aggiorna(const Misure& misure) {
  std::lock_guard lock(g_mutex);
  g_misure = misure;
}
}  // namespace fm4::menu

namespace fh1::fps_overlay {
namespace {
using namespace fm4::menu;

VentanaFps g_finestra;
float g_gpu = 0.0f, g_scala = 1.0f;
uint64_t g_ultimo_ns = 0, g_testo_ns = 0;
ResumenFps g_letto;  // refreshed four times a second

struct Atlante {
  AtlasMetricas m;
  std::vector<uint8_t> rgba;
  uint64_t versione = 0;
  float scala = 0.0f;
};
constexpr uint32_t kLato = 512;

bool Carattere(Atlante& a, const stbtt_fontinfo& font, FuenteHorneada& f, float px, int& x, int& y, int& alta) {
  const float s = stbtt_ScaleForMappingEmToPixels(&font, px);
  int su = 0, giu = 0, spazio = 0;
  stbtt_GetFontVMetrics(&font, &su, &giu, &spazio);
  f = {};
  f.ascent = float(su) * s;
  f.descent = float(giu) * s;
  f.pixels_per_em = px;
  std::vector<uint8_t> punti;
  for (int c = 32; c < 127; ++c) {
    GlifoAscii& g = f.glifos[size_t(c)];
    int avanti = 0, sinistra = 0, x0 = 0, y0 = 0, x1 = 0, y1 = 0;
    stbtt_GetCodepointHMetrics(&font, c, &avanti, &sinistra);
    stbtt_GetCodepointBitmapBox(&font, c, s, s, &x0, &y0, &x1, &y1);
    g.advance = float(avanti) * s;
    g.valido = true;
    const int w = x1 - x0, h = y1 - y0;
    if (w <= 0 || h <= 0) continue;
    if (x + w + 2 > int(kLato)) {
      x = 2;
      y += alta + 2;
      alta = 0;
    }
    if (y + h + 2 > int(kLato)) return false;
    punti.assign(size_t(w) * size_t(h), 0);
    stbtt_MakeCodepointBitmap(&font, punti.data(), w, h, w, s, s, c);
    for (int j = 0; j < h; ++j) {
      for (int i = 0; i < w; ++i) a.rgba[(size_t(y + j) * kLato + size_t(x + i)) * 4 + 3] = punti[size_t(j) * size_t(w) + size_t(i)];
    }
    g.width = float(w);
    g.height = float(h);
    g.left = float(x0);
    g.top = float(y0);
    g.u0 = float(x) / kLato;
    g.v0 = float(y) / kLato;
    g.u1 = float(x + w) / kLato;
    g.v1 = float(y + h) / kLato;
    x += w + 2;
    alta = std::max(alta, h);
  }
  return true;
}

bool PreparaAtlante(Atlante& a, float scala) {
  if (a.versione && std::fabs(a.scala - scala) < 0.001f) return true;
  stbtt_fontinfo font;
  if (!stbtt_InitFont(&font, kFm4Font, 0)) return false;
  // Any size of screen: if the letters do not fit, smaller ones.
  for (float ridotto = 1.0f; ridotto > 0.3f; ridotto *= 0.8f) {
    a.rgba.assign(size_t(kLato) * kLato * 4, 255);
    for (size_t i = 3; i < a.rgba.size(); i += 4) a.rgba[i] = 0;
    for (int j = 0; j < 6; ++j) {
      for (int i = 0; i < 6; ++i) a.rgba[(size_t(j) * kLato + size_t(i)) * 4 + 3] = 255;  // white, for the plain shapes
    }
    a.m.white_u = a.m.white_v = 3.0f / kLato;
    int x = 10, y = 2, alta = 6;
    if (Carattere(a, font, a.m.display, std::round(27.0f * scala * ridotto), x, y, alta) &&
        Carattere(a, font, a.m.label, std::round(18.0f * scala * ridotto), x, y, alta)) {
      a.m.scale = scala;
      a.scala = scala;
      ++a.versione;
      return true;
    }
  }
  return false;
}

constexpr uint32_t kBianco = Rgba(255, 255, 255), kGrigio = Rgba(176, 182, 190), kRosso = Rgba(214, 24, 40);

void DisegnaContatore(ConstructorQuads& q, const AtlasMetricas& m, bool completo) {
  char t[96];
  const float w = completo ? 236.0f : 112.0f, h = completo ? 168.0f : 38.0f, x = 1280.0f - 20.0f - w, y = 208.0f;  // under the laps and the times, above the speedometer
  q.Rectangulo(x, y, w, h, Rgba(10, 12, 16, 190), Rgba(10, 12, 16, 190));
  const float fps = g_letto.fps;
  // Green at 58 or more, yellow from 50, red below.
  const uint32_t colore = !g_letto.valid ? kGrigio : fps >= 58.0f ? Rgba(92, 220, 120) : fps >= 50.0f ? Rgba(250, 204, 60) : Rgba(255, 92, 80);
  q.Rectangulo(x, y, 4.0f, h, colore, colore);
  std::snprintf(t, sizeof(t), "%.0f", g_letto.valid ? fps : 0.0f);
  q.Texto(m.display, t, x + 62.0f, y + 28.0f, colore, 1.0f, false);
  q.Texto(m.label, "FPS", x + 70.0f, y + 27.0f, kGrigio, 0.0f, false);
  if (!completo) return;
  std::snprintf(t, sizeof(t), "min %.0f", g_letto.fps_1pct_low);
  q.Texto(m.label, t, x + w - 12.0f, y + 27.0f, kGrigio, 1.0f, false);
  std::snprintf(t, sizeof(t), "GPU %.1f / 16.7 ms", g_letto.gpu_ms);
  q.Texto(m.label, t, x + 14.0f, y + 52.0f, g_letto.gpu_ms > 16.7f ? Rgba(255, 92, 80) : kBianco, 0.0f, false);
  std::snprintf(t, sizeof(t), "3D %dx%d", int(1280.0f * g_letto.dr_scale + 0.5f), int(720.0f * g_letto.dr_scale + 0.5f));
  q.Texto(m.label, t, x + 14.0f, y + 75.0f, kBianco, 0.0f, false);
  // Temperatures: white, yellow from 75 degrees, red from 85.
  const auto gradi = [&](const char* nome, float valore, float dove) {
    if (valore < 0.0f) {
      std::snprintf(t, sizeof(t), "%s --", nome);
    } else {
      std::snprintf(t, sizeof(t), "%s %.0f C", nome, valore);
    }
    q.Texto(m.label, t, dove, y + 98.0f, valore < 0.0f ? kGrigio : valore >= 85.0f ? Rgba(255, 92, 80) : valore >= 75.0f ? Rgba(250, 204, 60) : kBianco,
            0.0f, false);
  };
  const bool uno = g_misure.gradi_cpu >= 0.0f && g_misure.gradi_gpu < 0.0f;
  gradi(uno ? "CHIP" : "CPU", g_misure.gradi_cpu, x + 14.0f);
  if (!uno) gradi("GPU", g_misure.gradi_gpu, x + 124.0f);
  // The cores the game can use: a bar each, with the number under it.
  int quanti = 0;
  for (const int c : g_misure.core) quanti += c >= 0;
  if (!quanti) {
    q.Texto(m.label, "CORE --", x + 14.0f, y + 124.0f, kGrigio, 0.0f, false);
    return;
  }
  const float largo = (w - 24.0f) / float(quanti);
  float bx = x + 14.0f;
  for (const int c : g_misure.core) {
    if (c < 0) continue;
    const float alta = 34.0f * float(std::min(c, 100)) / 100.0f, bw = largo - 6.0f;
    const uint32_t tinta = c >= 95 ? Rgba(255, 92, 80) : c >= 80 ? Rgba(250, 204, 60) : Rgba(92, 220, 120);
    q.Rectangulo(bx, y + 108.0f, bw, 34.0f, Rgba(255, 255, 255, 36), Rgba(255, 255, 255, 36));
    if (alta >= 1.0f) q.Rectangulo(bx, y + 142.0f - alta, bw, alta, tinta, tinta);
    std::snprintf(t, sizeof(t), "%d", c);
    q.Texto(m.label, t, bx + bw * 0.5f, y + 161.0f, kBianco, 0.5f, false);
    bx += largo;
  }
}

void DisegnaMenu(ConstructorQuads& q, const AtlasMetricas& m) {
  constexpr float w = 660.0f, x = (1280.0f - w) / 2.0f, y = 145.0f, passo = 46.0f, h = 86.0f + passo * kRighe + 84.0f;
  const int l = g_lingua;
  q.Rectangulo(x, y, w, h, Rgba(12, 14, 18, 236), Rgba(20, 23, 29, 236));
  q.Rectangulo(x, y, w, 5.0f, kRosso, Rgba(120, 10, 22));
  q.Texto(m.display, l ? "PRESTAZIONI" : "PERFORMANCE", x + 28.0f, y + 50.0f, kBianco, 0.0f, false);
  for (int i = 0; i < kRighe; ++i) {
    const float ry = y + 76.0f + passo * float(i);
    const bool scelta = i == g_riga;
    if (scelta) q.Rectangulo(x + 14.0f, ry, w - 28.0f, passo - 4.0f, kRosso, Rgba(150, 14, 28));
    const float base = ry + 28.0f;
    q.Texto(m.label, kVoci[i].nome[l], x + 28.0f, base, scelta ? kBianco : kGrigio, 0.0f, false);
    const char* valore = kVoci[i].testo[l][g_scelta[size_t(i)]];
    if (i == kEsci && g_conferma) valore = l ? "ANCORA A" : "A AGAIN";
    const bool frecce = scelta && i != kRipristina;
    q.Texto(m.label, valore, x + w - 58.0f, base, kBianco, 1.0f, false);
    if (frecce) {
      q.Texto(m.label, "<", x + w - 58.0f - 128.0f, base, kBianco, 0.0f, false);
      q.Texto(m.label, ">", x + w - 44.0f, base, kBianco, 0.0f, false);
    }
  }
  const float fondo = y + 76.0f + passo * kRighe;
  q.Texto(m.label, kVoci[g_riga].aiuto[l], x + 28.0f, fondo + 32.0f, kBianco, 0.0f, false);
  q.Texto(m.label, l ? "B  chiudi e salva      Il gioco non si ferma: metti prima in pausa" : "B  close and save      The game does not stop: pause it first",
          x + 28.0f, fondo + 66.0f, kGrigio, 0.0f, false);
}
}  // namespace

bool Activo() { return g_aperto.load(std::memory_order_relaxed) || g_contatore.load(std::memory_order_relaxed); }

// Once per frame, on the thread that records the drawing: the choices of the menu change here, never in the middle of a frame.
void AlSwap(uint64_t ora_ns, float gpu_ms, float, float, float, float scala, uint32_t) {
  std::lock_guard lock(g_mutex);
  if (!g_da_applicare.empty()) Applica(g_da_applicare);
  g_finestra.RegistrarSwap(ora_ns);
  if (gpu_ms > 0.0f && gpu_ms < 200.0f) g_gpu = g_gpu == 0.0f ? gpu_ms : g_gpu * 0.9f + gpu_ms * 0.1f;
  g_scala = scala;
  g_ultimo_ns = ora_ns;
}

CuadroOverlay PrepararCuadro(uint32_t rt_w, uint32_t rt_h, int32_t gx, int32_t gy, uint32_t gw, uint32_t gh, bool) {
  static Atlante atlante;
  static ConstructorQuads q;
  CuadroOverlay out;
  if (!rt_w || !rt_h) return out;
  if (!gw || !gh) {
    gx = gy = 0;
    gw = rt_w;
    gh = rt_h;
  }
  const float scala = std::min(float(gw) / 1280.0f, float(gh) / 720.0f);
  std::lock_guard lock(g_mutex);
  if (!PreparaAtlante(atlante, scala)) return out;
  if (g_ultimo_ns - g_testo_ns >= 250'000'000ull) {
    g_testo_ns = g_ultimo_ns;
    g_finestra.Calcular(0, g_letto.fps, g_letto.frame_ms, g_letto.fps_1pct_low, g_letto.valid);
    g_letto.gpu_ms = g_gpu;
    g_letto.dr_scale = g_scala;
  }
  q.Reiniciar(float(gx) + (float(gw) - 1280.0f * scala) * 0.5f, float(gy) + (float(gh) - 720.0f * scala) * 0.5f, scala, atlante.m);
  if (g_scelta[kContatore]) DisegnaContatore(q, atlante.m, g_scelta[kContatore] == 2);
  if (g_aperto) DisegnaMenu(q, atlante.m);
  out.dibujar = q.index_count() > 0;
  out.atlas_rgba = atlante.rgba.data();
  out.atlas_w = out.atlas_h = kLato;
  out.atlas_version = atlante.versione;
  out.vertices = q.vertices();
  out.vertex_count = q.vertex_count();
  out.indices = q.indices();
  out.index_count = q.index_count();
  return out;
}
}  // namespace fh1::fps_overlay
MENU_CPP
python3 -I - "$app/switch2/dk/fm4_menu_font.h" <<'FONT' || { echo "Cannot write the font"; exit 1; }
import base64, pathlib, sys
b = base64.b64decode("""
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
GmQ6QmU5N2xMZ3UvAQJkcwpptlVPRz9JR0UCXi55jCwwOWxLRm4/W6Z8AW5sT61JRUVRTkFEUQAA
AQAoAAACCgLWAAYAAAEBIwEhNSECCv7qcwEZ/o4B4gKB/X8CdWEAAAMAPf/uAkIC5gAaACYAMgAA
EjU0NjYzMhYWFRQGBxYWFRQGBiMiJiY1NDY3JCYjIgYVFBYzMjY1BgYVFBYzMjY1NCYjTzZsTk1t
NjkvOUJCdktLdUJCOAELRj08Rkk5OUrFU1BFRE9RQgGxcDZaNTVaNjhVFxVfQEFkNjZkQUFeFc48
PDkyP0AyyEE9OUdIODxCAAACAE0AAQI6AuoAGgAmAAA2FjMyNjUGBiMiJiY1NDYzMhYVFAYGIyIm
JzM2NjU0JiMiBhUUFjPUQjhHQhhXM0FqPYFxiHMral5rdAdpu0VJPz9JR0iUNHCHIiU1aUtug7W7
gaRUcFWqSz5FTU9APU///wAw//kAwQIvACIADwAAAAcADwAAAaT//wAg/3UA4wIvACcADwAWAaQA
AgANGwAAAQBiAIYB2AJMAAUAACUnNzMHFwFI5uaQ5+eG4+Pj4wACAHkAyAKNAgsAAwAHAAABFSE1
BRUhNQKN/ewCFP3sAgtgYONgYAAAAQBwAIYB5gJMAAUAABMzFwcjN3CQ5uaQ5wJM4+PjAAACACj/
+QHnAsEAFwAjAAAAFhUUBiMHIyczMjY1NCYjIgYVIzQ2NjMCJjU0NjMyFhUUBiMBbHuAagRjBSFh
Zz02Nj5rNmVDXyoqHx4qKh4CwXBhZWZPnTRJNTw6NDxeNP04Kh8fKiofHyoAAgBG/zUDuwKGADkA
RwAAABYWFRQGBiMiJicGBiMiJjU0NjYzMhc3MwMGFRQWMzI2NjU0JiMiBgYVFBYzMjcXBiMiJiY1
NDY2MwI2NjU0JiMiBgYVFBYzAr6mVzdnRjM6Bx9eM01XP3JHVyMJYzIDFRsmNhuUjXa7apiNX0cP
W3FtpFqF7JVMRSg1MCtBIy4vAoZUl2RQklwtKSguXVBMhE87Mv7iFRAaGktuNH+GcMR4gIYjTCdS
l2SP7In9yzFRLjA9NVQuLzcAAAIAIgAAApgCuAAHAAoAACUhByMTMxMjJwMDAe7+3TJ3+YT5eFJx
co6OArj9SOsBQ/69AAADAEsAAAJFArcAEAAZACIAAAAWFRQGBiMhESEyFhYVFAYHJTMyNjU0JiMj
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
soF3cHeysoF3cHcBF/7pu7sBDwEYu7sAAAEACv79AjsCJwAHAAABASMTAzMTEwI7/q52cNl/m6EC
J/zWAQwCHv5cAaQAAQAsAAABqgInAAkAADczFSE1EyM1IRWw+v6C+/sBfl1dXQFtXV0AAAEAfv9E
AaoDqAAxAAATNjY1NCcmNTQ2MzMVIyIGFRQWFxYVFAYHFRYWFRQHBgYVFBYzMxUjIiY1NDc2NTQm
J34wMwgJU0RDLCAfBgEJMzU1MwkBBh8gLENEUwkIMzABoQUwJyRgWjZHUGMdIBhQEVw6M0QLAgtE
MzpcEVAYIB1jUEc2WmAkJzAFAAEAaf+PANsDIQADAAAXIxEz23JycQOSAAEAWv9EAYYDqAAxAAAA
BhUUFxYVFAYjIzUzMjY1NCYnJjU0Njc1JiY1NDc2NjU0JiMjNTMyFhUUBwYVFBYXFQFWMwgJU0RD
LCAfBgEJMzU1MwkBBh8gLENEUwkIMzABRjAnJGBaNkdQYx0gGFARXDozRAsCC0QzOlwRUBggHWNQ
RzZaYCQnMAVWAAEAJADsAgUBkwAZAAASNjMyFhcWFjMyNjczBgYjIiYnJiYjIgYHIzNSPhwrHBkd
EhknBFMPUz4cKhwWIBIaJwRSAUJREhIPDiEeVFESEg8OIR4AAAEAVwE6AfIBmgADAAABFSE1AfL+
ZQGaYGAAAAABAAAAYQCQAAwAdQAGAAEAAAAAAAAAAAAAAAAAAwACAAAAJgAmAEQAVwCHANQBGQFg
AW0BigGoAcoB3wHtAfUCCwIbAkcCVgKAAr4C2QMLA0YDWgOkA9wD6AP0BAQEGAQoBF0EwgTcBRMF
QQVkBXoFjgXCBdsF6AYEBh4GLQZJBl8GkAazBusHEwdUB2YHhwecB7oH1AfqB/8IEQggCDEIQwhQ
CF0IkwjJCPMJKQlbCXgJvgnhCf4KJAo7CkgKfgqhCtALBgs8C1MLkwuxC9QL5gwEDB4MNAxIDI0M
mQzeDQgNFQABAAAABAEGZSvBql8PPPUAAwPoAAAAANikqcIAAAAA2xY2zP3n/boJ7AQ1AAAABwAC
AAAAAAAAAfQAAAEEAAABQQBYAUMAIgNoAB8CigA8AxoAKgL5ACMArAAiAewAfAHsABsB+AA/AsoA
ZgDhAAUCSQBXAPEAMAICAD0CgQA8AV4ALQJBADICUgAwAocALgJ/AEoCggBKAjAAKAJ+AD0CewBN
APUAMAEwACACZABiAwYAeQJOAHACGgAoBAEARgK5ACICdgBLAwUAJQLFAEsCDABLAgMASwMFACUC
wQBLAQgASwI0ACwCeQBLAbwASwNyAEsC0QBLAxAAJQJTAEsDEwAlAngASwJcADoCNAAnArIASgK2
ABMD5wATApQAMgJdAA8CLgAyAeUAlALNAKQB5ACAAo4AJAMeAH4A/gAKAqYAJQKmAEsCWAAlAqYA
JQJpACUBTAAYAqYAJQKJAEsBCAA8AQj/5AIqAEsBCABLBA8ASwKJAEsCfgAmAqYASwKmACUBgABL
AhYALQF0ABwCiQBGAkAACgM5AAoB8wAKAkYACgHXACwCBAB+AUQAaQIEAFoCKQAkAkkAVwABAAAE
Gv6iAGQJ1v3n+VUJ7AABAAAAAAAAAAAAAAAAAAAAYQAEA1sB9AAFAAACigJYAAAASwKKAlgAAAFe
ADIBSgAAAAAGAAAAAAAAAAAAAAEAAAAAAAAAAAAAAABJVEZPAMAAIAB+BBr+ogBkBG8CcwAAAAEA
AAAAAicCuQAAACAABAAAAAIAAAADAAAAFAADAAEAAAAUAAQAIAAAAAQABAABAAAAfv//AAAAIP//
/+EAAQAAAAAAAAAPALoAAwABBAkAAACiAAAAAwABBAkAAQAcAKIAAwABBAkAAgAOAL4AAwABBAkA
AwA6AMwAAwABBAkABAAcAKIAAwABBAkABQAKAQYAAwABBAkABgAcARAAAwABBAkACAAmASwAAwAB
BAkACQBcAVIAAwABBAkACwA6Aa4AAwABBAkADQEiAegAAwABBAkADgA2AwoAAwABBAkAEAAOA0AA
AwABBAkAEQAMA04AAwABBAkAEwCuA1oAQwBvAHAAeQByAGkAZwBoAHQAIAAyADAAMgAwACAAVABo
AGUAIABQAG8AcABwAGkAbgBzACAAUAByAG8AagBlAGMAdAAgAEEAdQB0AGgAbwByAHMAIAAoAGgA
dAB0AHAAcwA6AC8ALwBnAGkAdABoAHUAYgAuAGMAbwBtAC8AaQB0AGYAbwB1AG4AZAByAHkALwBQ
AG8AcABwAGkAbgBzACkAUABvAHAAcABpAG4AcwAgAE0AZQBkAGkAdQBtAFIAZQBnAHUAbABhAHIA
SQBUAEYATwA7ACAAUABvAHAAcABpAG4AcwAgAE0AZQBkAGkAdQBtADsAIAA0AC4AMAAwADQAYgA4
ADQALgAwADAANABQAG8AcABwAGkAbgBzAC0ATQBlAGQAaQB1AG0ASQBuAGQAaQBhAG4AIABUAHkA
cABlACAARgBvAHUAbgBkAHIAeQBOAGkAbgBhAGQAIABLAGEAbABlACAAKABEAGUAdgBhAG4AYQBn
AGEAcgBpACkALAAgAEoAbwBuAG4AeQAgAFAAaQBuAGgAbwByAG4AIAAoAEwAYQB0AGkAbgApAGgA
dAB0AHAAcwA6AC8ALwBpAG4AZABpAGEAbgB0AHkAcABlAGYAbwB1AG4AZAByAHkALgBjAG8AbQBU
AGgAaQBzACAARgBvAG4AdAAgAFMAbwBmAHQAdwBhAHIAZQAgAGkAcwAgAGwAaQBjAGUAbgBzAGUA
ZAAgAHUAbgBkAGUAcgAgAHQAaABlACAAUwBJAEwAIABPAHAAZQBuACAARgBvAG4AdAAgAEwAaQBj
AGUAbgBzAGUALAAgAFYAZQByAHMAaQBvAG4AIAAxAC4AMQAuACAAVABoAGkAcwAgAGwAaQBjAGUA
bgBzAGUAIABpAHMAIABhAHYAYQBpAGwAYQBiAGwAZQAgAHcAaQB0AGgAIABhACAARgBBAFEAIABh
AHQAOgAgAGgAdAB0AHAAcwA6AC8ALwBzAGMAcgBpAHAAdABzAC4AcwBpAGwALgBvAHIAZwAvAE8A
RgBMAGgAdAB0AHAAcwA6AC8ALwBzAGMAcgBpAHAAdABzAC4AcwBpAGwALgBvAHIAZwAvAE8ARgBM
AFAAbwBwAHAAaQBuAHMATQBlAGQAaQB1AG0JOAktCUAAIAkuCSgJQQk3CU0JLwlLCQIAIAkVCUsA
IAkXCUwJMAk1ACAJFAkwACAJBQknCT8JFQk+CTAJSwkCACAJFQlHACAJLgk+CS4JMglHACAJLglH
CQIAIAkcCSgJTQkuCRwJPgkkACAJOAlNCTUJJAkoCU0JJAlNCTAJJAk+ACAJFAkwACAJOAkuCT4J
KAkkCT4AIAkqCU0JMAk+CSoJTQkkACAJOQlICWQAAAADAAAAAAAA/7UAMgAAAAAAAAAAAAAAAAAA
AAAAAAAAAAEAAAAKABwAHgABREZMVAAIAAQAAAAA//8AAAAAAAAAAQAAAAoALAAuAANERkxUABRk
ZXYyAB5kZXZhAB4ABAAAAAD//wAAAAAAAAAAAAA=
""")
righe = [','.join(map(str, b[i:i + 32])) + ',' for i in range(0, len(b), 32)]
pathlib.Path(sys.argv[1]).write_text('#pragma once\ninline constexpr unsigned char kFm4Font[] = {\n' + '\n'.join(righe) + '\n};\n')
FONT

mkdir -p "$app/switch2"
cat > "$app/switch2/CMakeLists.txt" <<'CMAKE'
cmake_minimum_required(VERSION 3.25)
project(fm4sw2 LANGUAGES C CXX)
set(CMAKE_CXX_STANDARD 23)
set(CMAKE_CXX_STANDARD_REQUIRED ON)
add_compile_options(-mearly-ra=none -mno-outline-atomics)
set(REXGLUE_SWITCH_NO_NVK ON CACHE BOOL "" FORCE)
add_subdirectory("${REXSDK_DIR}" rexglue-sdk EXCLUDE_FROM_ALL)

set(APP "${CMAKE_CURRENT_SOURCE_DIR}/..")
include("${APP}/.local/generated/code-image.cmake")
set(IMAGE_DIR "${FM4_GEN}/${FM4_CODE_IMAGE}")

foreach(tree IN ITEMS default speech xmedia)
    set(dir "${IMAGE_DIR}/${tree}")
    include("${dir}/sources.cmake")
    set(sources ${GENERATED_SOURCES})
    set(register "${dir}/fm4_static_recomp_register.cpp")
    if(tree STREQUAL "default")
        list(FILTER sources EXCLUDE REGEX "/fm4_static_recomp_register\\.cpp$")
    else()
        set_source_files_properties("${register}" PROPERTIES COMPILE_OPTIONS -O0 SKIP_PRECOMPILE_HEADERS ON)
    endif()
    add_library(fm4_${tree} STATIC ${sources})
    target_include_directories(fm4_${tree} PRIVATE "${dir}" "${IMAGE_DIR}" "${APP}" "${APP}/src")
    target_link_libraries(fm4_${tree} PRIVATE rex::runtime)
    rexglue_apply_target_settings(fm4_${tree})
    target_precompile_headers(fm4_${tree} PRIVATE "${dir}/fm4_static_recomp_pch.h")
    target_compile_options(fm4_${tree} PRIVATE -fno-strict-aliasing -ffp-contract=off -fomit-frame-pointer -g0)
    if(NOT tree STREQUAL "default")
        set_target_properties(fm4_${tree} PROPERTIES CXX_VISIBILITY_PRESET hidden)
    endif()
endforeach()

# --- step 3: the NRO ---
add_executable(fm4nx main.cpp ritorno_hbmenu.cpp static_modules.cpp "${CMAKE_CURRENT_BINARY_DIR}/hook_vuoti.cpp")
set_source_files_properties(ritorno_hbmenu.cpp PROPERTIES COMPILE_OPTIONS -fno-lto SKIP_PRECOMPILE_HEADERS ON)
target_link_options(fm4nx PRIVATE "-Wl,--wrap=__nx_exit" "-Wl,--wrap=dkDeviceCreate" "-Wl,--wrap=dkQueueCreate"
                    "-Wl,--wrap=dkSwapchainCreate" "-Wl,--wrap=atexit"
                    "-Wl,--wrap=dkMemBlockCreate" "-Wl,--wrap=dkMemBlockDestroy")
add_custom_command(OUTPUT "${CMAKE_CURRENT_BINARY_DIR}/hook_vuoti.cpp"
    COMMAND "${Python3_EXECUTABLE}" "${CMAKE_CURRENT_SOURCE_DIR}/hook_vuoti.py"
            "${IMAGE_DIR}" "${CMAKE_CURRENT_BINARY_DIR}/hook_vuoti.cpp"
    DEPENDS "${CMAKE_CURRENT_SOURCE_DIR}/hook_vuoti.py"
    VERBATIM)
target_include_directories(fm4nx PRIVATE "${IMAGE_DIR}/default" "${IMAGE_DIR}" "${APP}" "${APP}/src")
target_link_libraries(fm4nx PRIVATE fm4_default rex::runtime)
rexglue_configure_target(fm4nx GPU_PLUGINS fh1)

get_filename_component(_bin "${CMAKE_CXX_COMPILER}" DIRECTORY)
foreach(_facade IN ITEMS SpeechFacade:fm4_speech XMediaFacade:fm4_xmedia)
    string(REPLACE ":" ";" _parts "${_facade}")
    list(GET _parts 0 _name)
    list(GET _parts 1 _lib)
    set(_object "${CMAKE_CURRENT_BINARY_DIR}/${_lib}_linked.o")
    add_custom_command(OUTPUT "${_object}"
        COMMAND "${_bin}/aarch64-none-elf-ld" -r --force-group-allocation -o "${_object}.tmp"
                --whole-archive $<TARGET_FILE:${_lib}> --no-whole-archive
        COMMAND "${CMAKE_OBJCOPY}" --localize-hidden
                --redefine-sym ReXModule_Register=ReXModule_Register_${_name}
                --redefine-sym ReXModule_GetImageInfo=ReXModule_GetImageInfo_${_name}
                "${_object}.tmp" "${_object}"
        DEPENDS ${_lib}
        VERBATIM)
    set_source_files_properties("${_object}" PROPERTIES EXTERNAL_OBJECT TRUE GENERATED TRUE)
    target_sources(fm4nx PRIVATE "${_object}")
endforeach()
# --- FH1 renderer ---
set(LSFG "${FH1SRC}/thirdparty/lsfg-deko3d")
set(GPU_INCLUDES "${FH1SRC}/tools/switch2/include" "${DRAKO_INC}")
file(GLOB LSFG_SOURCES "${LSFG}/src/*.cpp")
add_library(lsfg_deko3d STATIC ${LSFG_SOURCES})
target_include_directories(lsfg_deko3d PUBLIC "${LSFG}/include")
target_include_directories(lsfg_deko3d BEFORE PRIVATE ${GPU_INCLUDES})
target_compile_features(lsfg_deko3d PUBLIC cxx_std_20)
file(GLOB DK_SOURCES "${FH1SRC}/src/renderer/*.cpp")
list(FILTER DK_SOURCES EXCLUDE REGEX "/(fh1_dk_glsl|fh1_dk_destinos|fh1_dk_dibujos|fh1_dk_texturas|fh1_nativo_shaders|fh1_dk_shaders)\\.cpp$")
target_sources(fm4nx PRIVATE ${DK_SOURCES} dk/fh1_dk_graphics.cpp dk/dk_vuoti.cpp dk/fm4_menu.cpp
    dk/fh1_dk_destinos.cpp dk/fh1_dk_dibujos.cpp dk/fh1_dk_texturas.cpp dk/fh1_nativo_shaders.cpp dk/fh1_dk_shaders.cpp
    "${FH1SRC}/app/src/fh1_dk_apoyo.cpp" "${FH1SRC}/app/src/live/readback_wait.cpp")
target_include_directories(fm4nx PRIVATE "${FH1SRC}/src/renderer" "${FH1SRC}/app/src" "${FH1SRC}/app/pinyon/src"
    "${FH1SRC}/app/pinyon/include" "${FH1SRC}/thirdparty/uam" "${REXSDK_DIR}" "${REXSDK_DIR}/thirdparty/imgui")
target_include_directories(fm4nx BEFORE PRIVATE ${GPU_INCLUDES})
target_include_directories(fm4nx SYSTEM PRIVATE "${UAM2RT}/include")
target_link_libraries(fm4nx PRIVATE lsfg_deko3d "${UAM2RT}/lib/libuam2rt.a" "${DRAKO_LIB}" zstd z)
# Link-time optimization (LTO), as in the Forza Horizon port: the game code and ours together, without the SDK.
option(FM4_LTO "LTO on the code of the game and of the renderer" OFF)
target_compile_definitions(fm4nx PRIVATE FM4_SPINTA=$<BOOL:${FM4_LTO}>)
if(FM4_LTO)
    target_compile_options(fm4_default PRIVATE -flto -fno-fat-lto-objects)
    target_compile_options(fm4nx PRIVATE -flto -fno-fat-lto-objects)
    target_compile_definitions(fm4nx PRIVATE XXH_FORCE_MEMORY_ACCESS=0)
    target_link_options(fm4nx PRIVATE "-flto=${FM4_LTO_JOBS}" -flto-partition=balanced -O3 -fno-strict-aliasing
        -ffp-contract=off -mearly-ra=none -mno-outline-atomics)
endif()
rexglue_switch_add_nro(fm4nx NAME "Forza Motorsport 4" AUTHOR "paskale - Thanks to: i2kiselev, HDErick, KazekiKitten, arcanite24, Tom Clay" VERSION "0.0.68" ICON "${ICONA}")
CMAKE
cat > "$app/switch2/main.cpp" <<'MAINCPP'
// FM4 for Switch 2: starts the game and writes the log.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <set>
#include <string>
#include <memory>
#include <mutex>
#include <stop_token>
#include <string_view>
#include <system_error>
#include <thread>

#include <rex/filesystem.h>
#include <rex/logging.h>
#include <filesystem>
#include <rex/cvar.h>
#include <rex/filesystem.h>
#include <rex/rex_app.h>
#include <rex/runtime.h>
#include <rex/system/kernel_state.h>
#include <rex/filesystem/vfs.h>
#include <rex/system/thread_state.h>
#include <rex/system/util/object_table.h>
#include <rex/system/xmemory.h>
#include <rex/system/xthread.h>

#include "fm4_static_recomp_init.h"
#include "fh1_dk_graphics.h"
#include "live/readback_wait.h"
#include "dk/fm4_menu.h"
#include "ritorno_hbmenu.h"
#include <rex/input/input_system.h>
#include <rex/kernel/xboxkrnl/io.h>
#include <switch.h>
#include <pthread.h>
#include <algorithm>
#include <map>
#include <vector>
extern "C" uint32_t RexSwitchHandleFor(pthread_t thread);  // SDK, src/core/threading_switch.h
#include <cctype>

extern std::atomic<int> g_prova_fm4;
extern std::atomic<int> g_righe_fm4;  // fh1_dk_destinos.cpp
extern std::atomic<uint32_t> g_foto_scritte_fm4;  // fh1_dk_destinos.cpp
extern std::atomic<uint32_t> g_cara_fm4;

// Car thumbnails, as in the PC version (src/game_hooks.cpp): from the start of the drawing to the save, every copy
// goes back to the game's memory, and the drawing waits for the light on the car to be updated.
namespace {
std::atomic<bool> g_miniatura_disegno{false};
std::atomic<int> g_miniatura_attesa{0};      // 0 nothing, 1 to be saved
std::atomic<int> g_miniatura_battiti{0};
std::atomic<uint32_t> g_miniatura_scritte{0};
std::atomic<int64_t> g_miniatura_fine_ms{0};
std::jthread g_ricerca_fm4;
int64_t AdessoMs() {
  return std::chrono::duration_cast<std::chrono::milliseconds>(std::chrono::steady_clock::now().time_since_epoch()).count();
}
void ChiudiMiniatura(const char* motivo) {
  if (g_miniatura_attesa.exchange(0) == 1) {
    forza::readback_wait::Request(forza::readback_wait::Owner::kThumbnail, 0);
    REXLOG_INFO("THUMBNAIL: {}", motivo);
  }
}
void FileAperto(std::string_view percorso) {
  std::string p(percorso);
  for (char& c : p) c = char(std::tolower(static_cast<unsigned char>(c)));
  // A new scene: the light on the car is no longer computed from the surroundings of the previous one (blue tires and rims in the
  // pictures and in the paint room). If the scene draws its own, the new faces turn it on again; if not, its file is used.
  if (p.ends_with(".pvs") && g_cara_fm4.exchange(0)) REXLOG_INFO("LIGHT: new scene, previous surroundings forgotten");
  if (p.find("\\audio\\") == std::string::npos && p.find("\\shaders\\") == std::string::npos) {
    auto* kernel = rex::system::kernel_state();
    const bool manca = kernel && kernel->file_system() && !kernel->file_system()->ResolvePath(percorso);
    static std::mutex chiave;
    static std::set<std::string> visti;
    const std::lock_guard blocco(chiave);
    if (visti.size() < 3000 && visti.insert(p + (manca ? "|" : "")).second) {
      REXLOG_INFO("FILE{}: {}", manca ? " MISSING" : "", p);
    }
  }
  if (g_miniatura_disegno.load() || g_miniatura_attesa.load() != 1) return;
  if (p.find("\\thumbnails\\thumbnail_") != std::string::npos) ChiudiMiniatura("saved");
}
}  // namespace
void Fm4ThumbnailRenderStart() {
  g_miniatura_battiti = 0;
  g_miniatura_disegno = true;
  g_miniatura_attesa = 1;
  forza::readback_wait::Request(forza::readback_wait::Owner::kThumbnail, forza::readback_wait::kAllPhysical);
  REXLOG_INFO("THUMBNAIL: drawing started");
}
void Fm4ThumbnailSettle(PPCRegister& r3) {
  if (g_miniatura_battiti.fetch_add(1) < 12) r3.u64 = 0;
  if (r3.u32) g_miniatura_scritte = g_foto_scritte_fm4.load(std::memory_order_acquire);
}
void Fm4ThumbnailRenderDone() {
  // The game takes the picture as ready as soon as it asks for it, but the copy lands a few milliseconds later: read at once, the
  // lower part was missing. Here it waits until the picture is completely written.
  const int64_t inizio = AdessoMs();
  while (g_foto_scritte_fm4.load(std::memory_order_acquire) == g_miniatura_scritte.load() && AdessoMs() - inizio < 1500) {
    std::this_thread::sleep_for(std::chrono::microseconds(500));
  }
  REXLOG_INFO("THUMBNAIL: picture {} after {} ms", g_foto_scritte_fm4.load() != g_miniatura_scritte.load() ? "written" : "NOT written",
              AdessoMs() - inizio);
  g_miniatura_fine_ms = AdessoMs();
  g_miniatura_disegno = false;
  REXLOG_INFO("THUMBNAIL: drawing finished");
}

// One turn of the game's main loop (r30 = milliseconds since the last one).
std::atomic<uint32_t> g_giri_fm4{0};
namespace {
std::atomic<uint32_t> g_ms_showroom{0}, g_ms_menu{0};
}  // namespace
void Fm4MainLoopStep(PPCRegister& r30, PPCRegister&) {
  g_giri_fm4.fetch_add(1, std::memory_order_relaxed);
  g_ms_showroom.fetch_add(r30.u32, std::memory_order_relaxed);
  g_ms_menu.fetch_add(r30.u32, std::memory_order_relaxed);
}

// The game waits for the GPU by polling, with a delay hint that on the Xbox 360 left the core to its other thread. Here the hint does
// nothing, so one of the six cores ran at 100 % all the time. As in the PC version (i2kiselev, src/fence_wait.h, BSD 3-Clause; issue
// 111): a wait polls for 50 microseconds, then sleeps 100 at a time until the game's own check ends it. With the file
// no-wait-sleep.txt next to the game: as before.
void Fm4GuestFenceWait() {
  static const bool attivo = [] {
    std::error_code error;
    const bool si = !std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-wait-sleep.txt", error);
    REXLOG_INFO("GPU WAIT: {}", si ? "sleeps" : "polls (no-wait-sleep.txt)");
    return si;
  }();
  static const u64 al_secondo = armGetSystemTickFreq();
  thread_local u64 inizio = 0, ultimo = 0;
  u64 ora = armGetSystemTick();
  if (ora - ultimo > al_secondo / 50'000) inizio = ora;  // more than 20 microseconds since the last turn: a new wait
  ultimo = ora;
  if (!attivo || ora - inizio <= al_secondo / 20'000) return;
  svcSleepThread(100'000);
  ultimo = armGetSystemTick();
  thread_local u64 dormito = 0, dal = 0;
  dormito += ultimo - ora;
  if (!dal) dal = ora;
  if (ultimo - dal > al_secondo * 10) {
    REXLOG_INFO("GPU WAIT: {:.0f} % of the last {:.0f} s asleep instead of polling", 100.0 * double(dormito) / double(ultimo - dal),
                double(ultimo - dal) / double(al_secondo));
    dormito = 0;
    dal = ultimo;
  }
}

// The showroom, photo mode, Autovista and the pre-race screen ask for every second frame (30 fps): here all of them (60), as in the
// PC version. With the file scenes-30.txt next to the game the Xbox 360 pace stays.
void Fm4PresentInterval(PPCRegister& r4) {
  static const bool piene = [] {
    std::error_code error;
    const bool lente = std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "scenes-30.txt", error);
    REXLOG_INFO("SCENES: {}", lente ? "at 30 (scenes-30.txt)" : "at 60");
    return !lente;
  }();
  static std::atomic<uint32_t> ultimo{0};
  if (ultimo.exchange(r4.u32, std::memory_order_relaxed) != r4.u32) REXLOG_INFO("SCENES: the game asks for interval {}", r4.u32);
  if (piene && r4.u32 > 1) r4.u64 = 1;
}
// The showroom camera and the menu animations moved by a fixed 1/60 s each turn: now by the real time,
// so their speed is right even when the frames are not 60.
void Fm4ShowroomCameraStep(PPCRegister& f1) {
  f1.f64 = std::min(g_ms_showroom.exchange(0, std::memory_order_relaxed), 100u) / 1000.0;
}
void Fm4UiSceneStep(PPCRegister& f31) {
  f31.f64 = std::min(g_ms_menu.exchange(0, std::memory_order_relaxed), 100u) / 1000.0;
}

// With the file no-intro-videos.txt next to the game the start skips the notice and the studio videos (the game option
// disablesplashintro, as in the PC version).
void Fm4SplashIntroOption(PPCRegister& r23) {
  std::error_code error;
  const bool video = !std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-intro-videos.txt", error);
  REXLOG_INFO("INTRO VIDEOS: {}", video ? "on" : "skipped (no-intro-videos.txt)");
  if (!video) {
    *rex::system::kernel_state()->memory()->TranslateVirtual<uint8_t*>(r23.u32 + 0xB5C) = 1;
  }
}

// EXIT GAME in the main menu, in the place of MARKETPLACE (the Xbox shop, which needs its servers). The way of the PC version's
// "EXIT TO DESKTOP" (i2kiselev, src/main_menu.cpp): the game's own labels and its own YES / NO box.
namespace esci {
namespace {
// Addresses of the game, from config/rexglue/guest-addresses.toml and the translated code.
constexpr uint32_t kMenuScelta = 0x82611520;  // the main menu's screen: "an item was chosen" (screen, 2, sender, action)
constexpr uint32_t kFaiStringa = 0x822B1AE8, kFaiEtichetta = 0x82971220, kFaiRisposta = 0x824EDDE8, kMostraSiNo = 0x824EF660;
constexpr uint32_t kCercaTesto = 0x823A4780, kTabella = 0x8200A364, kSuono = 0x82E025D4, kVtable = 0x8204649C;
constexpr uint32_t kAzioneMarketplace = 2, kEventoScelta = 2;
constexpr uint32_t kChiaveTitolo = 0x7159, kChiaveDomanda = 0x715A;  // free keys, those of the PC version
constexpr uint32_t kFinestra = 0x7E570000, kSi = 0x7E570001, kNo = 0x7E570002;

std::atomic<uint32_t> g_chiesto{0};    // the screen that asked for the box: shown at the next turn of the interface
std::atomic<uint32_t> g_schermata{0};  // the screen the box is on
std::atomic<PPCFunc*> g_originale{nullptr};
std::function<void()> g_chiudi;  // set before the game starts

bool Valido(uint32_t p) { return p >= 0x10000 && p < 0x9F000000 && (p & 3) == 0; }
uint32_t Leggi(const uint8_t* base, uint32_t a) {
  uint32_t v;
  std::memcpy(&v, base + a, 4);
  return __builtin_bswap32(v);
}
void Scrivi(uint8_t* base, uint32_t a, uint32_t v) {
  v = __builtin_bswap32(v);
  std::memcpy(base + a, &v, 4);
}
// Calls a function of the game from a hook: on a copy of the registers and below the given stack.
template <typename Prepara>
uint32_t Chiama(PPCContext& ctx, uint8_t* base, uint32_t pila, uint32_t indirizzo, Prepara prepara) {
  PPCFunc* const funzione = rex::runtime::ResolveIndirectFunction(indirizzo);
  const uint32_t csr = ctx.fpscr.csr;
  PPCContext copia = ctx;
  copia.dispatch_address = 0;
  copia.lr = 0;
  copia.r1.u32 = pila - 0x100;
  prepara(copia);
  funzione(copia, base);
  ctx.fpscr.csr = csr;
  ctx.fpscr.setcsr(csr);
  return copia.r3.u32;
}
// Lets go of the object whose address is in this word.
void Lascia(PPCContext& ctx, uint8_t* base, uint32_t pila, uint32_t parola) {
  const uint32_t oggetto = Leggi(base, parola);
  if (!Valido(oggetto)) return;
  const uint32_t vtable = Leggi(base, oggetto);
  const uint32_t funzione = vtable >= 0x82000000 && vtable < 0x83000000 ? Leggi(base, vtable + 8) : 0;
  if (funzione < 0x82000000 || funzione >= 0x83000000) return;
  Chiama(ctx, base, pila, funzione, [&](PPCContext& c) { c.r3.u64 = oggetto, c.r4.u64 = 0; });
}
// The label with one of our texts, in the word `etichetta` (`stringa`: a word for the string it is made from).
void Etichetta(PPCContext& ctx, uint8_t* base, uint32_t pila, uint32_t stringa, uint32_t etichetta, uint32_t chiave) {
  Scrivi(base, stringa, 0);
  Scrivi(base, etichetta, 0);
  Chiama(ctx, base, pila, kFaiStringa, [&](PPCContext& c) { c.r3.u64 = stringa, c.r4.u64 = kTabella, c.r5.u64 = chiave; });
  Chiama(ctx, base, pila, kFaiEtichetta, [&](PPCContext& c) { c.r3.u64 = etichetta, c.r4.u64 = stringa; });
}
uint32_t Testo(std::u16string_view testo) {  // in the game's memory, for good
  auto* const memoria = rex::system::kernel_state()->memory();
  const uint32_t indirizzo = memoria->SystemHeapAlloc(uint32_t(2 * (testo.size() + 1)));
  uint8_t* const host = memoria->virtual_membase() + indirizzo;
  for (size_t i = 0; i <= testo.size(); ++i) {
    const char16_t c = i < testo.size() ? testo[i] : u'\0';
    host[2 * i] = uint8_t(c >> 8);
    host[2 * i + 1] = uint8_t(c);
  }
  return indirizzo;
}

// Stands in for the game's function in its table: only our item is taken, the rest goes on as before.
void Scelta(PPCContext& __restrict ctx, uint8_t* base) {
  if (ctx.r4.u32 == kEventoScelta && ctx.r6.u32 == kAzioneMarketplace && Valido(ctx.r3.u32) && Leggi(base, ctx.r3.u32) == kVtable) {
    REXLOG_INFO("EXIT ITEM: chosen");
    g_chiesto = ctx.r3.u32;
    return;
  }
  g_originale.load()(ctx, base);
}

void Domanda(PPCContext& ctx, uint8_t* base, uint32_t pila, uint32_t schermata) {
  const uint32_t s = pila - 0x1C0;
  std::memset(base + s, 0, 0x60);
  const uint32_t si = s, no = s + 0x20, dati_si = s + 0x40, dati_no = s + 0x48, titolo = s + 0x50, domanda = s + 0x58;
  Scrivi(base, dati_si, schermata);
  Scrivi(base, dati_si + 4, kSi);
  Scrivi(base, dati_no, schermata);
  Scrivi(base, dati_no + 4, kNo);
  Etichetta(ctx, base, s, titolo, titolo + 4, kChiaveTitolo);
  Etichetta(ctx, base, s, domanda, domanda + 4, kChiaveDomanda);
  Chiama(ctx, base, s, kFaiRisposta, [&](PPCContext& c) { c.r3.u64 = si, c.r4.u64 = dati_si; });
  Chiama(ctx, base, s, kFaiRisposta, [&](PPCContext& c) { c.r3.u64 = no, c.r4.u64 = dati_no; });
  Chiama(ctx, base, s, kMostraSiNo, [&](PPCContext& c) {
    c.r3.u64 = schermata, c.r4.u64 = domanda + 4, c.r5.u64 = titolo + 4, c.r6.u64 = si, c.r7.u64 = no;
    c.r8.u64 = Leggi(base, kSuono), c.r9.u64 = 0;
  });
  // With the number 0 the screen would take the answer for a sign-in and build the menu again.
  if (const uint32_t finestra = Leggi(base, schermata + 0xBC); Valido(finestra)) Scrivi(base, finestra + 4, kFinestra);
  for (const uint32_t parola : {titolo + 4, titolo, domanda + 4, domanda, si + 0x1C, no + 0x1C}) Lascia(ctx, base, s, parola);
}
}  // namespace

// Before the game starts, once its functions are in the table.
void Collega(std::function<void()> chiudi) {
  g_chiudi = std::move(chiudi);
  auto* const tabella = rex::system::kernel_state()->function_dispatcher();
  PPCFunc* const originale = tabella->GetFunction(kMenuScelta);
  g_originale = originale;
  const bool ok = originale && tabella->SetFunction(kMenuScelta, &Scelta);
  if (!ok) g_originale = nullptr;
  REXLOG_INFO("EXIT ITEM: {}", ok ? "ready" : "not available, the menu keeps MARKETPLACE");
}
}  // namespace esci

// The main menu is adding MARKETPLACE: its label (in r1 + 120) becomes ours. False: the item goes in.
bool Fm4MainMenuMarketplaceItem(PPCContext& ctx, uint8_t* base, PPCRegister& r1) {
  if (!esci::g_originale.load()) return false;
  const uint32_t etichetta = r1.u32 + 120, pila = r1.u32 - 0x140;
  esci::Lascia(ctx, base, pila, etichetta);
  esci::Etichetta(ctx, base, pila, pila, etichetta, esci::kChiaveTitolo);
  esci::Lascia(ctx, base, pila, pila);
  REXLOG_INFO("EXIT ITEM: in the menu");
  return false;
}
// The game looks for a text by its key.
bool Fm4GraphicsOptionText(PPCContext& ctx, uint8_t* base, PPCRegister& r1, PPCRegister& r3, PPCRegister& r4) {
  const uint32_t chiave = r4.u32 & 0xFFFF;
  if (chiave != esci::kChiaveTitolo && chiave != esci::kChiaveDomanda) return false;
  thread_local bool dentro = false;  // the search below comes back here
  if (dentro) return false;
  dentro = true;
  const uint32_t suo = esci::Chiama(ctx, base, r1.u32, esci::kCercaTesto, [&](PPCContext& c) { c.r3.u64 = r3.u32, c.r4.u64 = r4.u32; });
  dentro = false;
  if (suo && (base[suo] || base[suo + 1])) {  // the game has a text of its own under this key
    r3.u64 = suo;
    return true;
  }
  static const uint32_t titolo = esci::Testo(fm4::menu::Italiano() ? u"ESCI DAL GIOCO" : u"EXIT GAME");
  static const uint32_t domanda = esci::Testo(fm4::menu::Italiano() ? u"Vuoi uscire dal gioco e tornare alla Home?" : u"Do you want to quit to the HOME Menu?");
  r3.u64 = chiave == esci::kChiaveTitolo ? titolo : domanda;
  return true;
}
// Once per turn of the interface, on the game's thread.
void Fm4MainMenuFrame(PPCContext& ctx, uint8_t* base, PPCRegister& r1) {
  if (!esci::g_chiesto.load(std::memory_order_relaxed)) return;
  const uint32_t schermata = esci::g_chiesto.exchange(0);
  // Only with the menu still there and nothing on top of it.
  if (!esci::Valido(schermata) || esci::Leggi(base, schermata) != esci::kVtable || base[schermata + 0x239] != 0 || base[schermata + 272] != 0 ||
      esci::Leggi(base, schermata + 0xB4) != 0) {
    REXLOG_INFO("EXIT ITEM: the menu is busy, no question");
    return;
  }
  esci::g_schermata = schermata;
  esci::Domanda(ctx, base, r1.u32, schermata);
  REXLOG_INFO("EXIT ITEM: question shown");
}
// A button of a box was pressed: true for ours, that the screen must not see.
bool Fm4ScreenAnswer(PPCRegister& r3, PPCRegister& r4) {
  if ((r4.u32 != esci::kSi && r4.u32 != esci::kNo) || r3.u32 != esci::g_schermata.load()) return false;
  REXLOG_INFO("EXIT ITEM: {}", r4.u32 == esci::kSi ? "yes" : "no");
  if (r4.u32 == esci::kSi && esci::g_chiudi) esci::g_chiudi();
  return true;
}

// Steps logged by the translated code (see FM4NULL in the script).
extern "C" void fm4_dice(unsigned punto, unsigned r3, unsigned r30) {
  static std::atomic<int> righe{0};
  if (righe++ < 400) REXLOG_INFO("STEP {:08X} r3 {:08X} r30 {:08X}", punto, r3, r30);
}

namespace {

class Fm4NxApp : public rex::ReXApp {
 public:
  using rex::ReXApp::ReXApp;

  static std::unique_ptr<rex::ui::WindowedApp> Create(rex::ui::WindowedAppContext& ctx) {
    return std::unique_ptr<Fm4NxApp>(new Fm4NxApp(ctx, "fm4nx", PPCImageConfig));
  }

  std::string_view BuiltInConfig() const override {
    return "gpu_plugin = \"fh1\"\n"
           "gpu_backend = \"null\"\n"
           "log_level = \"info\"\n"
           "log_to_file = true\n"
           "asset_pack_build = false\n"
           // Values the PC version of FM4 was tested with (src/built_in_defaults.cpp).
           "rtl_critical_section_pcr_thread = false\n"
           "guest_reservation_sections_unlocked = false\n"
           "xma_direct_decode = false\n"
           "xma_lazy_decoder_state = false\n"
           "xma_decode_kicks_inline = true\n"
           "clear_memory_page_state = false\n"
           "wait_reg_mem_yield_us = 2000\n"
           "gpu_record_thread = true\n"
           // While a track loads, seven threads of the game keep all six cores busy. At the same priority the threads that draw
           // (824608D0, 823F44D8) and play the audio hardly ran: the picture froze and the sound crackled. They go first.
           "switch_guest_priority_entries = \"824608D0:39,823F44D8:3A,826EDFA8:38,82C532E0:38,823992E0:38,827A3520:38,828B9BF0:38\"\n"
           "input_xbox_layout = false\n"  // buttons by letter: A on the Switch = A in the game
           // FH1 renderer (drako3d).
           "fh1_renderer = \"deko3d\"\n"
           "fh1_limite_fps = \"60\"\n"
           "audio_switch_frames_in_queue = 16\n"
           "banjo_xma_frame_cache_mb = 48\n"
           "fh1_dk_dr = false\n"
           "fh1_dk_geometria_mb = 256\n"
           "fh1_dk_perfil_gpu_s = 0\n"
           "fh1_dk_imagenes_max_mb = 1536\n"
           "fh1_dk_subida_mb = 64\n"
           "fh1_nativo_anisotropico = 8\n"
           "fh1_untile_height = 0\n"
           "fh1_dk_copias_union = false\n"
           "fh1_dk_conservar_resueltas = true\n"
           "fh1_dk_compiled_chunks = false\n"
           "fh1_saltar_buffers_mosaico = false\n"
           "gpu_d3d_shader_cache = 0\n"
           "gpu_d3d_list_watch = 2\n"
           "switch_system_core = 0\n";
  }

  void OnPreSetup(rex::RuntimeConfig& config) override {
    const std::string budget = rex::cvar::GetFlagByName("fh1_dk_dr_ms"), scaler = rex::cvar::GetFlagByName("fh1_upscale");
    // With the file fsr.txt next to the game: variable 3D resolution (75-100 %) and FSR 1 upscaling.
    std::error_code errore_fsr;
    const bool fsr = std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "fsr.txt", errore_fsr);
    // With the file no-smaa.txt: no anti-aliasing.
    if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-smaa.txt", errore_fsr)) {
      REXLOG_INFO("SMAA: {}", rex::cvar::SetFlagByName("fh1_antialiasing", "off") ? "off (no-smaa.txt)" : "option refused");
    }
    // Docked: 1920x1080 instead of 1280x720, going down by itself if needed. With 720p.txt it stays 1280x720, with 1440p.txt it is drawn
    // at 2560x1440 and shrunk. In handheld always 1280x720.
    const auto c_e = [&](const char* nome) { return std::filesystem::exists(rex::filesystem::GetExecutableFolder() / nome, errore_fsr); };
    int righe = c_e("720p.txt") ? 720 : c_e("1440p.txt") ? 1440 : 1080;
    if (righe > 720 && !(rex::cvar::SetFlagByName("fh1_dk_dr_min", "1.0") && rex::cvar::SetFlagByName("fh1_dk_dr", "true"))) righe = 720;
    g_righe_fm4 = righe;
    REXLOG_INFO("RESOLUTION: {} rows when docked", righe);
    if (fsr) {
      const bool ok = rex::cvar::SetFlagByName("fh1_dk_dr_ms", "15.5") && rex::cvar::SetFlagByName("fh1_dk_dr_min", "0.75") &&
                      rex::cvar::SetFlagByName("fh1_upscale", "fsr_lite") && rex::cvar::SetFlagByName("fh1_dk_dr", "true");
      REXLOG_INFO("FSR: {}", ok ? "on (fsr.txt)" : "options rejected");
    } else {
      REXLOG_INFO("FSR: off");
    }
    // The choices made in the menu (L + R + Minus) win over the files.
    // The menus are in English. With true: in Italian on a console set to Italian.
    constexpr bool kConsoleLanguage = false;
    bool italiano = false;
    if (u64 lingua = 0; kConsoleLanguage && R_SUCCEEDED(setInitialize())) {
      if (R_SUCCEEDED(setGetSystemLanguage(&lingua))) italiano = std::strncmp(reinterpret_cast<const char*>(&lingua), "it", 2) == 0;
      setExit();
    }
    fm4::menu::Prepara((rex::filesystem::GetExecutableFolder() / "menu-choices.txt").string(), fsr, !c_e("no-smaa.txt"), righe > 720, budget,
                       scaler, italiano);
    // With the file safe-mode.txt: no shortcuts on shaders, constants and geometry (slower, only for debugging).
    if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "safe-mode.txt", errore_fsr)) {
      for (const char* nome : {"fh1_dk_vs_especializar", "fh1_dk_vs_especializar_entradas", "fh1_dk_vs_salidas",
                               "fh1_dk_vs_solo_posicion", "fh1_dk_enlace_parcial", "fh1_dk_constantes_sucias",
                               "fh1_dk_constantes_por_diferencias", "fh1_dk_geometria_muestreo",
                               "fh1_dk_geometria_anticipar", "gpu_depth1_tile_tape"}) {
        const bool ok = rex::cvar::SetFlagByName(nome, "false");
        REXLOG_INFO("SAFE MODE: {} {}", nome, ok ? "off" : "rejected");
      }
      REXLOG_INFO("SAFE MODE: shader {}", rex::cvar::SetFlagByName("fh1_cargas_por_bytes", "0"));
    }
    if (fh1nx::Deko3dActivo()) {
      config.graphics = std::make_unique<fh1nx::Deko3dGraphicsSystem>();
      REXLOG_INFO("graphics: FH1 renderer, FM4 version 68");
      {
        // A second start from hbmenu finds the threads that the first left parked in this process: fewer free threads.
        // svcGetInfo only, as hbloader does: the resource limit calls are not allowed to this process and end it.
        u64 liberi = 0, usata = 0;
        svcGetInfo(&liberi, InfoType_FreeThreadCount, CUR_PROCESS_HANDLE, 0);
        svcGetInfo(&usata, InfoType_UsedMemorySize, CUR_PROCESS_HANDLE, 0);
        REXLOG_INFO("START: {} free threads in the process, memory used {} MB", liberi, usata >> 20);
      }
      REXLOG_INFO("link-time optimization: {}", FM4_SPINTA ? "yes" : "no");
      if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-log.txt", errore_fsr)) {
        REXLOG_INFO("LOG: only errors from here on (no-log.txt)");
        rex::cvar::SetFlagByName("log_level", "error");
      }
    }
  }

  // Every 5 seconds logs that the app is alive and where each thread of the game is.
  // EXIT in our menu and in the game's. To hbmenu: ritorno_hbmenu.cpp.
  void Esci(bool hbmenu) {
    app_context().CallInUIThreadDeferred([this, hbmenu] {
      REXLOG_INFO("EXIT: {}", hbmenu ? "hbmenu" : "HOME menu");
      rex::FlushLogging();
      if (hbmenu) {
        fm4::ritorno::Guardia();
        OnShutdown();
        runtime()->kernel_state()->TerminateTitle();
        std::this_thread::sleep_for(std::chrono::milliseconds(300));
        const int vivi = fm4::ritorno::Vivi();
        const bool pochi = vivi <= fm4::ritorno::kMassimo;
        REXLOG_INFO("EXIT: {} threads still alive, {}", vivi, pochi ? "back to hbmenu" : "too many for hbmenu: to the HOME menu");
        rex::FlushLogging();
        if (pochi) fm4::ritorno::Torna();
        fm4::ritorno::Chiudi();
      }
      // The console is asked to end the application while everything is still running. Closing the window first, as the SDK does, takes
      // the GPU and the services away from threads that are still using them: black screen, then "an error occurred".
      const Result esito = serviceDispatch(appletGetServiceSession_SelfController(), 0);  // ISelfController::Exit
      if (R_SUCCEEDED(esito)) svcSleepThread(15'000'000'000);  // the console closes the game here
      REXLOG_WARN("EXIT: the console did not close the application (0x{:X})", esito);
      if (window()) window()->RequestClose();
    });
  }

  // Temperatures and load of the cores, once a second and only while the DETAILED counter is on.
  static void Sensori(std::stop_token stop) {
    svcSetThreadPriority(CUR_THREAD_HANDLE, 0x2B);  // it works for microseconds: ahead of the game, or a full core would never answer
    s32 preferito = 0;
    u64 maschera = 0, permessi = 0;
    svcGetThreadCoreMask(&preferito, &maschera, CUR_THREAD_HANDLE);
    svcGetInfo(&permessi, InfoType_CoreMask, CUR_PROCESS_HANDLE, 0);
    TsSession cpu{}, gpu{}, chip{};  // 0x41000401 and 0x41000402: the CPU and GPU groups of the Switch 2 (older libraries have no name for them)
    bool provato = false, c_cpu = false, c_gpu = false, c_chip = false;
    const auto leggi = [](bool c_e, TsSession& s) {
      float v = -1.0f;
      return c_e && R_SUCCEEDED(tsSessionGetTemperature(&s, &v)) && v > 0.0f && v < 130.0f ? v : -1.0f;
    };
    std::array<u64, 8> fermo{}, quando{};
    bool detto = false;
    while (!stop.stop_requested()) {
      if (!fm4::menu::ServonoMisure()) {
        quando = {};
        for (int i = 0; i < 5 && !stop.stop_requested(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(100));
        continue;
      }
      if (!provato) {
        provato = true;
        if (const Result esito = tsInitialize(); R_SUCCEEDED(esito)) {
          c_cpu = R_SUCCEEDED(tsOpenSession(&cpu, 0x41000401u));
          c_gpu = R_SUCCEEDED(tsOpenSession(&gpu, 0x41000402u));
          c_chip = R_SUCCEEDED(tsOpenSession(&chip, TsDeviceCode_LocationExternal));
        } else {
          REXLOG_WARN("SENSORS: no temperatures (0x{:X})", esito);
        }
      }
      fm4::menu::Misure m;
      m.gradi_cpu = leggi(c_cpu, cpu);
      m.gradi_gpu = leggi(c_gpu, gpu);
      if (m.gradi_cpu < 0.0f) {
        m.gradi_cpu = m.gradi_gpu >= 0.0f ? m.gradi_gpu : leggi(c_chip, chip);
        m.gradi_gpu = -1.0f;
      }
      // The console tells the idle time only of the core that asks: this thread visits them one by one.
      for (int core = 0; core < 8; ++core) {
        if (!(permessi >> core & 1) || R_FAILED(svcSetThreadCoreMask(CUR_THREAD_HANDLE, core, u64(1) << core))) continue;
        u64 ora_fermo = 0;
        if (R_FAILED(svcGetInfo(&ora_fermo, InfoType_IdleTickCount, INVALID_HANDLE, UINT64_MAX))) continue;
        const u64 ora = armGetSystemTick();
        if (quando[size_t(core)] && ora > quando[size_t(core)] && ora_fermo >= fermo[size_t(core)]) {
          const double libero = double(ora_fermo - fermo[size_t(core)]) / double(ora - quando[size_t(core)]);
          m.core[size_t(core)] = int(std::clamp(100.0 - 100.0 * libero, 0.0, 100.0) + 0.5);
        }
        fermo[size_t(core)] = ora_fermo;
        quando[size_t(core)] = ora;
      }
      svcSetThreadCoreMask(CUR_THREAD_HANDLE, preferito, maschera);
      if (!detto && m.core != fm4::menu::Misure{}.core) {
        detto = true;
        REXLOG_INFO("SENSORS: cpu {:.1f} gpu {:.1f} degrees (sessions {} {} {}), cores {} {} {} {} {} {} {} {}, allowed 0x{:X}", m.gradi_cpu, m.gradi_gpu,
                    c_cpu, c_gpu, c_chip, m.core[0], m.core[1], m.core[2], m.core[3], m.core[4], m.core[5], m.core[6], m.core[7], permessi);
      }
      fm4::menu::Aggiorna(m);
      for (int i = 0; i < 10 && !stop.stop_requested(); ++i) std::this_thread::sleep_for(std::chrono::milliseconds(100));
    }
    if (c_cpu) tsSessionClose(&cpu);
    if (c_gpu) tsSessionClose(&gpu);
    if (c_chip) tsSessionClose(&chip);
    if (provato) tsExit();
  }

  void OnPostSetup() override {
    std::error_code errore_ricerca;
    sensori_ = std::jthread([](std::stop_token stop) { Sensori(stop); });
    if (auto* controller = static_cast<rex::input::InputSystem*>(runtime()->input_system())) {
      controller->SetPadStateFilter([](uint32_t user, rex::input::X_INPUT_GAMEPAD& pad) {
        if (user != 0) return;
        if (fm4::menu::Comandi({pad.buttons, pad.thumb_lx, pad.thumb_ly}, armTicksToNs(armGetSystemTick()) / 1000000)) pad = {};
      });
    }
    if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "test-auto.txt", errore_ricerca)) {
      g_ricerca_fm4 = std::jthread([](std::stop_token stop) {
        static constexpr const char* kNomi[10] = {"all on", "shader variants", "shader outputs", "position only",
                                                  "partial linking", "constants", "reused shaders", "sampled geometry",
                                                  "geometry ahead", "command tape"};
        for (int giro = 0; !stop.stop_requested(); ++giro) {
          for (int passo = 0; passo < 10 && !stop.stop_requested(); ++passo) {
            rex::cvar::SetFlagByName("gpu_depth1_tile_tape", passo == 9 ? "false" : "true");
            g_prova_fm4 = passo;
            REXLOG_INFO("SEARCH round {} step {}: {}{}", giro, passo, passo ? "off: " : "", kNomi[passo]);
            for (int k = 0; k < 60 && !stop.stop_requested(); ++k) std::this_thread::sleep_for(std::chrono::milliseconds(100));
          }
        }
      });
    }
    if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "measure.txt", errore_ricerca)) {
      REXLOG_INFO("MEASURE: on (measure.txt)");
      misura_ = std::jthread([this](std::stop_token stop) { Misura(stop); });
    }
    if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "stall-log.txt", errore_ricerca)) {
      REXLOG_INFO("STALL: on (stall-log.txt)");
      blocchi_ = std::jthread([this](std::stop_token stop) { Blocchi(stop); });
    }
    fm4::menu::AllUscita([this](bool hbmenu) { Esci(hbmenu); });
    // To the HOME Menu: the console ends the whole process. Back in hbmenu, 15 of the game's threads stay parked in their waits,
    // and a second start of the game in that hbmenu gets stuck on the same addresses (see fm4::ritorno).
    esci::Collega([this] { Esci(false); });
    rex::kernel::xboxkrnl::SetGuestFileOpenObserver([](std::string_view percorso) { FileAperto(percorso); });
    heartbeat_ = std::jthread([this](std::stop_token stop) {
      for (int seconds = 10; !stop.stop_requested(); seconds += 10) {
        for (int i = 0; i < 100 && !stop.stop_requested(); ++i) {
          std::this_thread::sleep_for(std::chrono::milliseconds(100));
        }
        if (stop.stop_requested()) break;
        if (g_miniatura_attesa == 1 && !g_miniatura_disegno && AdessoMs() - g_miniatura_fine_ms > 15000) {
          ChiudiMiniatura("never saved, closed after 15 seconds");
        }
        auto* kernel = runtime()->kernel_state();
        constexpr bool diagnosi = false;
        if (!kernel || !diagnosi) continue;
        auto threads = kernel->object_table()->GetObjectsByType<rex::system::XThread>();
        REXLOG_INFO("ALIVE {} s", seconds);
        std::set<uint32_t> visti;
        for (auto& thread : threads) {
          if (!thread->is_guest_thread() || !thread->is_running()) continue;
          if (!visti.insert(thread->thread_id()).second) continue;  // the same thread with two handles
          auto* state = thread->thread_state();
          auto* ctx = state ? state->context() : nullptr;
          if (!ctx) continue;
          const std::string catena = Catena(kernel, ctx->r1.u32);
          REXLOG_INFO("ALIVE   thread {:X} lr {:08X} chain{}", thread->thread_id(),
                      static_cast<uint32_t>(ctx->lr), catena);
          // 8275B138: insertion of a free block in the game's memory. If the list is damaged it loops forever.
          if (static_cast<uint32_t>(ctx->lr) == 0x8275B138) Lista(kernel, ctx);
        }
      }
    });
  }

  void OnShutdown() override { watcher_ = {}; heartbeat_ = {}; misura_ = {}; blocchi_ = {}; sensori_ = {}; }

  void OnConfigurePaths(rex::PathConfig& paths) override {
    const auto folder = rex::filesystem::GetExecutableFolder();
    std::error_code ec;
    if (paths.game_data_root.empty() && !folder.empty() &&
        std::filesystem::is_regular_file(folder / "game_root" / "default.xex", ec)) {
      paths.game_data_root = folder / "game_root";
    }
  }

 private:
  // Walks up the game's stack: each frame points to the previous one, with the return address 8 bytes below.
  static std::string Catena(rex::system::KernelState* kernel, uint32_t sp) {
    std::string catena;
    for (int livello = 0; livello < 16 && sp >= 0x10000 && !(sp & 7); ++livello) {
      const uint32_t prima = Leggi(kernel, sp);
      if (prima <= sp || prima - sp > 0x10000 || (prima & 7)) break;
      const uint32_t ritorno = Leggi(kernel, prima - 8);
      if (ritorno >= 0x82000000 && ritorno < 0x8A000000) {
        char testo[12];
        std::snprintf(testo, sizeof(testo), " %08X", ritorno);
        catena += testo;
      }
      sp = prima;
    }
    return catena;
  }

  // With stall-log.txt: when the game's main loop stops for more than 120 ms, logs which threads work and where they are.
  std::jthread blocchi_;
  std::jthread sensori_;
  void Blocchi(std::stop_token stop) {
    struct Filo {
      rex::system::object_ref<rex::system::XThread> filo;
      uint64_t inizio = 0;
      std::map<std::string, uint32_t> catene;
      uint32_t campioni = 0;
    };
    const auto cpu = [](rex::system::XThread* t) -> uint64_t {
      u64 ticks = 0;
      if (!t->thread()) return 0;
      const auto h = RexSwitchHandleFor(reinterpret_cast<pthread_t>(t->thread()->native_handle()));
      if (!h || R_FAILED(svcGetInfo(&ticks, InfoType_ThreadTickCount, h, UINT64_MAX))) return 0;
      return ticks;
    };
    const double al_ms = 1000.0 / double(armGetSystemTickFreq());
    uint32_t giri = g_giri_fm4.load();
    uint64_t ultimo = armGetSystemTick();
    for (int trovati = 0; !stop.stop_requested() && trovati < 40;) {
      std::this_thread::sleep_for(std::chrono::milliseconds(8));
      const uint32_t ora = g_giri_fm4.load();
      if (ora != giri || !ora) {
        giri = ora;
        ultimo = armGetSystemTick();
        continue;
      }
      auto* kernel = runtime()->kernel_state();
      if (!kernel || double(armGetSystemTick() - ultimo) * al_ms < 120.0) continue;
      ++trovati;
      std::map<uint32_t, Filo> fili;
      for (auto& t : kernel->object_table()->GetObjectsByType<rex::system::XThread>()) {
        if (!t->is_running() || fili.count(t->thread_id())) continue;
        Filo& f = fili[t->thread_id()];
        f.inizio = cpu(t.get());
        f.filo = t;
      }
      const uint64_t da = armGetSystemTick();
      while (!stop.stop_requested() && g_giri_fm4.load() == giri && double(armGetSystemTick() - da) * al_ms < 10000.0) {
        for (auto& [id, f] : fili) {
          if (!f.filo->is_guest_thread() || !f.filo->is_running()) continue;
          auto* stato = f.filo->thread_state();
          auto* ctx = stato ? stato->context() : nullptr;
          if (!ctx) continue;
          char lr[12];
          std::snprintf(lr, sizeof(lr), "%08X", uint32_t(ctx->lr));
          ++f.catene[lr + Catena(kernel, ctx->r1.u32)];
          ++f.campioni;
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(8));
      }
      const uint64_t fine = armGetSystemTick();
      const double misurati = std::max(double(fine - da) * al_ms, 1.0);
      REXLOG_INFO("STALL {}: the main loop stopped for {:.0f} ms (watched for {:.0f})", trovati, double(fine - ultimo) * al_ms, misurati);
      std::vector<std::pair<double, Filo*>> ordine;
      for (auto& [id, f] : fili) {
        const uint64_t adesso = cpu(f.filo.get());
        ordine.push_back({adesso > f.inizio ? double(adesso - f.inizio) * al_ms / misurati * 100.0 : 0.0, &f});
      }
      std::sort(ordine.begin(), ordine.end(), [](const auto& a, const auto& b) { return a.first > b.first; });
      for (size_t i = 0; i < ordine.size() && i < 24; ++i) {
        Filo& f = *ordine[i].second;
        std::vector<std::pair<uint32_t, std::string>> v;
        for (const auto& [c, n] : f.catene) v.push_back({n, c});
        std::sort(v.rbegin(), v.rend());
        REXLOG_INFO("STALL   thread {:X} '{}' {:.0f} % of a core", f.filo->thread_id(), f.filo->name(), ordine[i].first);
        for (size_t k = 0; k < v.size() && k < (ordine[i].first >= 5.0 ? 4u : 1u); ++k) {
          REXLOG_INFO("STALL     {:.0f} % {}", 100.0 * v[k].first / std::max(f.campioni, 1u), v[k].second);
        }
      }
      ultimo = armGetSystemTick();
    }
  }

  // With measure.txt: every 15 seconds changes the game's rate and logs how busy each thread is and in which functions.
  std::jthread misura_;
  void Misura(std::stop_token stop) {
    static constexpr const char* kRitmi[3] = {"0", "60", "240"};
    static constexpr const char* kNomiRitmi[3] = {"120 (normal)", "60", "240"};
    struct Conto {
      uint64_t tick = 0;
      std::map<uint32_t, uint32_t> foglia, dentro;
      uint32_t campioni = 0;
    };
    for (int giro = 0; !stop.stop_requested(); ++giro) {
      const int r = giro % 3;
      rex::cvar::SetFlagByName("fh1_guest_vblank_hz", kRitmi[r]);
      auto* kernel = runtime()->kernel_state();
      if (!kernel) {
        std::this_thread::sleep_for(std::chrono::seconds(1));
        continue;
      }
      std::map<uint32_t, Conto> conti;
      const uint32_t giri = g_giri_fm4.load();
      const uint64_t inizio = armGetSystemTick(), durata = armGetSystemTickFreq() * 15;
      std::vector<rex::system::object_ref<rex::system::XThread>> vivi;
      const auto cpu = [](rex::system::XThread* t) -> uint64_t {
        u64 ticks = 0;
        if (!t->thread()) return 0;
        const auto h = RexSwitchHandleFor(reinterpret_cast<pthread_t>(t->thread()->native_handle()));
        if (!h || R_FAILED(svcGetInfo(&ticks, InfoType_ThreadTickCount, h, UINT64_MAX))) return 0;
        return ticks;
      };
      uint32_t passi = 0;
      while (!stop.stop_requested() && armGetSystemTick() - inizio < durata) {
        if (passi++ % 256 == 0) {
          vivi.clear();
          std::set<uint32_t> visti;
          for (auto& t : kernel->object_table()->GetObjectsByType<rex::system::XThread>()) {
            if (t->is_running() && visti.insert(t->thread_id()).second) {
              if (!conti.count(t->thread_id())) conti[t->thread_id()].tick = cpu(t.get());
              vivi.push_back(t);
            }
          }
        }
        for (auto& t : vivi) {
          if (!t->is_guest_thread() || !t->is_running()) continue;
          auto* stato = t->thread_state();
          auto* ctx = stato ? stato->context() : nullptr;
          if (!ctx) continue;
          Conto& c = conti[t->thread_id()];
          ++c.campioni;
          const uint32_t lr = uint32_t(ctx->lr);
          ++c.foglia[lr];
          uint32_t sp = ctx->r1.u32, prima_volta[16], n = 0;
          for (int livello = 0; livello < 16 && sp >= 0x10000 && !(sp & 7); ++livello) {
            const uint32_t prima = Leggi(kernel, sp);
            if (prima <= sp || prima - sp > 0x10000 || (prima & 7)) break;
            const uint32_t ritorno = Leggi(kernel, prima - 8);
            if (ritorno >= 0x82000000 && ritorno < 0x8A000000 && std::find(prima_volta, prima_volta + n, ritorno) == prima_volta + n) {
              prima_volta[n++] = ritorno;
              ++c.dentro[ritorno];
            }
            sp = prima;
          }
        }
        std::this_thread::sleep_for(std::chrono::milliseconds(3));
      }
      const double secondi = double(armGetSystemTick() - inizio) / double(armGetSystemTickFreq());
      REXLOG_INFO("MEASURE rate {}: {:.1f} game turns per second, in {:.1f} s", kNomiRitmi[r],
                  double(g_giri_fm4.load() - giri) / secondi, secondi);
      std::vector<std::pair<double, rex::system::XThread*>> carico;
      for (auto& t : vivi) {
        const uint64_t ora = cpu(t.get()), prima = conti[t->thread_id()].tick;
        carico.push_back({ora > prima ? double(ora - prima) / double(armGetSystemTickFreq()) / secondi * 100.0 : 0.0, t.get()});
      }
      std::sort(carico.begin(), carico.end(), [](const auto& a, const auto& b) { return a.first > b.first; });
      for (size_t i = 0; i < carico.size() && i < 12 && carico[i].first >= 1.0; ++i) {
        auto* t = carico[i].second;
        Conto& c = conti[t->thread_id()];
        REXLOG_INFO("MEASURE   thread {:X} '{}' {:.1f} % of a core, start {:08X}", t->thread_id(), t->name(), carico[i].first,
                    t->creation_params() ? t->creation_params()->start_address : 0u);
        if (i >= 5 || !c.campioni) continue;
        const auto elenco = [&](const char* nome, const std::map<uint32_t, uint32_t>& m, size_t quanti) {
          std::vector<std::pair<uint32_t, uint32_t>> v;
          for (const auto& [a, n] : m) v.push_back({n, a});
          std::sort(v.rbegin(), v.rend());
          std::string riga;
          for (size_t k = 0; k < v.size() && k < quanti; ++k) {
            char testo[24];
            std::snprintf(testo, sizeof(testo), " %08X:%.1f", v[k].second, 100.0 * v[k].first / c.campioni);
            riga += testo;
          }
          REXLOG_INFO("MEASURE     {}{}", nome, riga);
        };
        elenco("now", c.foglia, 24);
        elenco("inside", c.dentro, 48);
      }
    }
  }

  // Watches the block that was damaged in an earlier test and logs who is there when it changes.
  void Sorveglia(std::stop_token stop) {
    constexpr uint32_t kBlocco = 0x40690040;
    uint32_t prima[4] = {};
    bool leggibile = false;
    int righe = 0;
    while (!stop.stop_requested() && righe < 80) {
      std::this_thread::sleep_for(std::chrono::microseconds(leggibile ? 100 : 2000));
      auto* kernel = runtime()->kernel_state();
      if (!kernel) continue;
      if (!leggibile && !(leggibile = Leggibile(kernel, kBlocco))) continue;
      uint32_t ora[4];
      for (int i = 0; i < 4; ++i) ora[i] = Leggi(kernel, kBlocco + i * 4);
      if (std::equal(ora, ora + 4, prima)) continue;
      std::copy(ora, ora + 4, prima);
      ++righe;
      REXLOG_INFO("WATCH {:08X}: {:08X} {:08X} {:08X} {:08X}", kBlocco, ora[0], ora[1], ora[2], ora[3]);
      if (ora[2] != 0 || ora[3] != 0 || (ora[0] >> 16) != 0) continue;
      Zeri(kernel, kBlocco + 8);
      for (uint32_t a = 0x40670000; a <= 0x40670030; a += 16) {
        REXLOG_INFO("WATCH   {:08X}: {:08X} {:08X} {:08X} {:08X}", a, Leggi(kernel, a), Leggi(kernel, a + 4),
                    Leggi(kernel, a + 8), Leggi(kernel, a + 12));
      }
      auto threads = kernel->object_table()->GetObjectsByType<rex::system::XThread>();
      std::set<uint32_t> visti;
      for (auto& thread : threads) {
        if (!thread->is_guest_thread() || !thread->is_running()) continue;
        if (!visti.insert(thread->thread_id()).second) continue;
        auto* state = thread->thread_state();
        auto* ctx = state ? state->context() : nullptr;
        if (!ctx) continue;
        REXLOG_INFO("WATCH   thread {:X} lr {:08X} r3 {:08X} r4 {:08X} r5 {:08X} chain{}", thread->thread_id(),
                    static_cast<uint32_t>(ctx->lr), ctx->r3.u32, ctx->r4.u32, ctx->r5.u32,
                    Catena(kernel, ctx->r1.u32));
      }
    }
  }

  // How large the area of zeros around an address is.
  static void Zeri(rex::system::KernelState* kernel, uint32_t indirizzo) {
    uint32_t inizio = indirizzo, fine = indirizzo;
    while (inizio > indirizzo - 0x100000 && Leggibile(kernel, inizio - 4) && Leggi(kernel, inizio - 4) == 0) inizio -= 4;
    while (fine < indirizzo + 0x100000 && Leggibile(kernel, fine) && Leggi(kernel, fine) == 0) fine += 4;
    REXLOG_INFO("ALIVE     zeros from {:08X} to {:08X} ({:X} bytes)", inizio, fine, fine - inizio);
  }

  static bool Leggibile(rex::system::KernelState* kernel, uint32_t indirizzo) {
    if (indirizzo < 0x10000 || (indirizzo & 3)) return false;
    auto* heap = kernel->memory()->LookupHeap(indirizzo);
    uint32_t protezione = 0;
    return heap && heap->QueryProtect(indirizzo, &protezione) &&
           (protezione & rex::memory::kMemoryProtectRead);
  }

  // Walks the list of the large free blocks (head at heap+384) and says where it goes wrong.
  static void Lista(rex::system::KernelState* kernel, const PPCContext* ctx) {
    REXLOG_INFO("ALIVE     r3 {:08X} r4 {:08X} r5 {:X} r9 {:08X} r10 {:X} r11 {:08X}", ctx->r3.u32,
                ctx->r4.u32, ctx->r5.u32, ctx->r9.u32, ctx->r10.u32, ctx->r11.u32);
    const uint32_t testa = ctx->r3.u32 + 384;
    if (!Leggibile(kernel, testa)) return;
    std::set<uint32_t> nodi;
    uint32_t prima = testa;
    uint32_t nodo = Leggi(kernel, testa);
    const char* esito = "back to the head (list is fine)";
    while (nodo != testa) {
      if (!Leggibile(kernel, nodo) || !Leggibile(kernel, nodo - 8)) { esito = "invalid address"; break; }
      if (!nodi.insert(nodo).second) { esito = "loop without the head"; break; }
      if (nodi.size() > 20000) { esito = "too many nodes"; break; }
      prima = nodo;
      nodo = Leggi(kernel, nodo);
    }
    REXLOG_INFO("ALIVE     list: {} nodes, last good {:08X}, then {:08X}: {}", nodi.size(), prima, nodo, esito);
    if (nodo != testa && Leggibile(kernel, prima - 8)) {
      Zeri(kernel, prima);
      for (int i = -8; i < 24; i += 8) {
        REXLOG_INFO("ALIVE     {:08X}: {:08X} {:08X}", prima + i, Leggi(kernel, prima + i), Leggi(kernel, prima + i + 4));
      }
    }
  }

  static uint32_t Leggi(rex::system::KernelState* kernel, uint32_t indirizzo) {
    const auto* p = kernel->memory()->TranslateVirtual<const uint8_t*>(indirizzo);
    return uint32_t(p[0]) << 24 | uint32_t(p[1]) << 16 | uint32_t(p[2]) << 8 | p[3];
  }

  std::jthread heartbeat_;
  std::jthread watcher_;
};

}  // namespace

REX_DEFINE_APP(fm4nx, Fm4NxApp::Create)
MAINCPP
cat > "$app/switch2/static_modules.cpp" <<'MODS'
#include <rex/system/static_modules.h>

extern "C" void ReXModule_Register_SpeechFacade(rex::runtime::IModuleRegistrar* registrar);
extern "C" const rex::PPCImageInfo* ReXModule_GetImageInfo_SpeechFacade();
extern "C" void ReXModule_Register_XMediaFacade(rex::runtime::IModuleRegistrar* registrar);
extern "C" const rex::PPCImageInfo* ReXModule_GetImageInfo_XMediaFacade();

namespace {

const bool g_registered = [] {
  rex::system::RegisterStaticModule("fm4_static_recomp_SpeechFacade_default",
                                    ReXModule_Register_SpeechFacade,
                                    ReXModule_GetImageInfo_SpeechFacade);
  rex::system::RegisterStaticModule("fm4_static_recomp_XMediaFacade_default",
                                    ReXModule_Register_XMediaFacade,
                                    ReXModule_GetImageInfo_XMediaFacade);
  return true;
}();

}  // namespace
MODS
cat > "$app/switch2/ritorno_hbmenu.h" <<'RITORNO_H'
// Back to the homebrew menu in the same process (kaiHEN's hbloader).
#pragma once
namespace fm4::ritorno {
// First, before anything is stopped: after 15 seconds the console is asked to close the application anyway.
void Guardia();
// The threads of this program that are still alive, without the caller's and the guard's.
int Vivi();
// From the main thread. Pauses every other thread and returns to hbloader.
[[noreturn]] void Torna();
// Asks the console to close the application (to the HOME menu).
[[noreturn]] void Chiudi();
constexpr int kMassimo = 32;  // hbloader ends the process, with an error on the screen, if a program leaves more than this
}  // namespace fm4::ritorno
RITORNO_H
cat > "$app/switch2/ritorno_hbmenu.cpp" <<'RITORNO_CPP'
// Back to the homebrew menu in the same process. The game cannot stop all of its threads, and hbmenu crashes if they go on running over
// its memory. ounce-hbloader (kaiHEN) can park what a program leaves behind, up to 32 threads, so here:
//  - the threads still alive are paused (the memory of the Xbox 360 is a plain block of the heap here: nothing to unmap);
//  - libounce closes its services and the window;
//  - at the very last step the threads are made runnable again, at the lowest priority of this core, where none can run before
//    hbloader parks them (it only parks threads that are not paused).
// Adapted from Dusklight's platforms/switch/source/switch_startup.cpp, which adapts it from hl2_nx, source/nx2_platform.c:
//   MIT License, Copyright (C) 2021 Andy Nguyen, fgsfds. https://github.com/NaGaa95/hl2_nx/blob/master/LICENSE
//   Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files
//   (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge,
//   publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do
//   so, subject to the following conditions: the above copyright notice and this permission notice shall be included in all copies or
//   substantial portions of the Software. THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED,
//   INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT
//   SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT
//   OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
// This file is compiled without link-time optimization: the linker replaces __nx_exit with the one below (-Wl,--wrap=__nx_exit).
#include "ritorno_hbmenu.h"

#include <switch.h>

#include <deko3d.h>

#include <cstdio>
#include <cstring>

extern "C" {
// The one device, queue and swapchain of the renderer: remembered when they are created, to close them at the end.
DkDevice __real_dkDeviceCreate(DkDeviceMaker const* m);
DkQueue __real_dkQueueCreate(DkQueueMaker const* m);
DkSwapchain __real_dkSwapchainCreate(DkSwapchainMaker const* m);
DkDevice __wrap_dkDeviceCreate(DkDeviceMaker const* m);
DkQueue __wrap_dkQueueCreate(DkQueueMaker const* m);
DkSwapchain __wrap_dkSwapchainCreate(DkSwapchainMaker const* m);
// Every block of memory lent to the GPU: until it is given back the next program of this process cannot use those pages.
DkMemBlock __real_dkMemBlockCreate(DkMemBlockMaker const* m);
void __real_dkMemBlockDestroy(DkMemBlock b);
DkMemBlock __wrap_dkMemBlockCreate(DkMemBlockMaker const* m);
void __wrap_dkMemBlockDestroy(DkMemBlock b);
int __real_atexit(void (*f)(void));
int __wrap_atexit(void (*f)(void));
extern u32 __nx_applet_exit_mode;
NX_NORETURN void __libnx_exit(int rc);
NX_NORETURN void __real___nx_exit(Result rc, LoaderReturnFn ritorno);
NX_NORETURN void __wrap___nx_exit(Result rc, LoaderReturnFn ritorno);
}

namespace {
struct VariabiliThread {  // libounce source/internal.h, ThreadVars: the last 0x20 bytes of the thread's 0x200
  u32 magic;
  Handle handle;
  void* thread;
  void* reent;
  void* tls;
};
static_assert(sizeof(VariabiliThread) == 0x20);
constexpr u32 kMagic = 0x21545624;  // "!TV$"
DkDevice g_dispositivi[4];
DkQueue g_code[8];
DkSwapchain g_catena = nullptr;
int g_n_dispositivi = 0, g_n_code = 0;
constexpr int kBlocchi = 8192;
DkMemBlock g_blocchi[kBlocchi];
int g_n_blocchi = 0, g_blocchi_persi = 0;
Mutex g_serratura;
bool g_nasce = false;                 // a device is being created
void (*g_libera_gpu)(void) = nullptr;  // what drako3d asks to run at the end of the program: it gives the GPU back
Handle g_fermi[256];
int g_quanti = 0;
bool g_torna = false, g_guardia_accesa = false;
Thread g_guardia;
UEvent g_finito;
FsFileSystem* g_sd = nullptr;
s64 g_scritti = 0;
constexpr const char* kDiario = "/switch/fm4-nx/fm4nx/exit.txt";

// Straight to the file system: a paused thread may hold the locks of the log and of the C library.
void Scrivi(const char* riga) {
  if (!g_sd) return;
  FsFile f;
  if (R_FAILED(fsFsOpenFile(g_sd, kDiario, FsOpenMode_Write | FsOpenMode_Append, &f))) return;
  const size_t n = std::strlen(riga);
  if (R_SUCCEEDED(fsFileWrite(&f, g_scritti, riga, n, FsWriteOption_Flush))) g_scritti += s64(n);
  fsFileClose(&f);
}

// What is not plain memory in the heap, just before leaving: hbmenu is loaded in that same heap.
void Controlla() {
  u64 inizio = 0, fine = 0;
  if (envHasHeapOverride()) {
    inizio = reinterpret_cast<u64>(envGetHeapOverrideAddr());
    fine = inizio + envGetHeapOverrideSize();
  } else {
    u64 quanto = 0;
    svcGetInfo(&inizio, InfoType_HeapRegionAddress, CUR_PROCESS_HANDLE, 0);
    svcGetInfo(&quanto, InfoType_HeapRegionSize, CUR_PROCESS_HANDLE, 0);
    fine = inizio + quanto;
  }
  int strani = 0;
  u64 byte = 0;
  char riga[160];
  for (u64 a = inizio; a < fine;) {
    MemoryInfo info{};
    u32 pagina = 0;
    if (R_FAILED(svcQueryMemory(&info, &pagina, a)) || info.addr + info.size <= a) break;
    if (info.type == MemType_Unmapped) break;
    if ((info.type & 0xFF) != MemType_Heap || info.attr || info.perm != Perm_Rw) {
      byte += info.size;
      if (++strani <= 20) {
        std::snprintf(riga, sizeof(riga), "  +0x%llx size 0x%llx type 0x%x attributes 0x%x permission %u ipc %u device %u\n",
                      static_cast<unsigned long long>(info.addr - inizio), static_cast<unsigned long long>(info.size), info.type, info.attr,
                      info.perm, info.ipc_refcount, info.device_refcount);
        Scrivi(riga);
      }
    }
    a = info.addr + info.size;
  }
  std::snprintf(riga, sizeof(riga), "heap: %d blocks not plain, %llu KiB\n", strani, static_cast<unsigned long long>(byte >> 10));
  Scrivi(riga);
}

// What each paused thread was doing: the call it waits in (svc number) and its first registers, where a wait's address is.
// The image is where this file's code is; the heap is what the program received.
void Racconta() {
  MemoryInfo codice{};
  u32 pagina = 0;
  svcQueryMemory(&codice, &pagina, reinterpret_cast<u64>(&Racconta));
  u64 heap = 0, quanto = 0;
  if (envHasHeapOverride()) {
    heap = reinterpret_cast<u64>(envGetHeapOverrideAddr());
    quanto = envGetHeapOverrideSize();
  } else {
    svcGetInfo(&heap, InfoType_HeapRegionAddress, CUR_PROCESS_HANDLE, 0);
    svcGetInfo(&quanto, InfoType_HeapRegionSize, CUR_PROCESS_HANDLE, 0);
  }
  char riga[256];
  std::snprintf(riga, sizeof(riga), "image 0x%llx, heap 0x%llx size 0x%llx\n",
                static_cast<unsigned long long>(codice.addr), static_cast<unsigned long long>(heap), static_cast<unsigned long long>(quanto));
  Scrivi(riga);
  const auto dove = [&](u64 a) -> const char* {
    if (a >= codice.addr && a < codice.addr + codice.size) return "image";
    if (a >= heap && a < heap + quanto) return "heap";
    return "-";
  };
  for (int i = 0; i < g_quanti; ++i) {
    ThreadContext ctx{};
    u64 id = 0;
    svcGetThreadId(&id, g_fermi[i]);
    if (R_FAILED(svcGetThreadContext3(&ctx, g_fermi[i]))) {
      std::snprintf(riga, sizeof(riga), "thread %llu: no context\n", static_cast<unsigned long long>(id));
      Scrivi(riga);
      continue;
    }
    const u64 pc = ctx.pc.x;
    int chiamata = -1;
    MemoryInfo info{};
    if (pc >= 4 && R_SUCCEEDED(svcQueryMemory(&info, &pagina, pc - 4)) && (info.perm & Perm_R)) {
      u32 istruzione = 0;
      std::memcpy(&istruzione, reinterpret_cast<const void*>(pc - 4), 4);
      if ((istruzione & 0xFFE0001Fu) == 0xD4000001u) chiamata = int((istruzione >> 5) & 0xFFFF);
    }
    std::snprintf(riga, sizeof(riga),
                  "thread %llu: svc 0x%x pc %s+0x%llx lr %s+0x%llx x0 0x%llx (%s) x1 0x%llx (%s) x2 0x%llx x3 0x%llx\n",
                  static_cast<unsigned long long>(id), chiamata, dove(pc), static_cast<unsigned long long>(pc - codice.addr), dove(ctx.lr),
                  static_cast<unsigned long long>(ctx.lr - codice.addr), static_cast<unsigned long long>(ctx.cpu_gprs[0].x),
                  dove(ctx.cpu_gprs[0].x), static_cast<unsigned long long>(ctx.cpu_gprs[1].x), dove(ctx.cpu_gprs[1].x),
                  static_cast<unsigned long long>(ctx.cpu_gprs[2].x), static_cast<unsigned long long>(ctx.cpu_gprs[3].x));
    Scrivi(riga);
  }
}

template <typename Cosa>
void OgniThread(Cosa cosa) {
  const u64 mio = reinterpret_cast<u64>(armGetTls()) & ~u64(0x1FF);
  for (u64 a = 0;;) {
    MemoryInfo info{};
    u32 pagina = 0;
    if (R_FAILED(svcQueryMemory(&info, &pagina, a))) break;
    if (info.type == MemType_ThreadLocal && (info.perm & Perm_R)) {
      for (u64 posto = info.addr; posto + 0x200 <= info.addr + info.size; posto += 0x200) {
        VariabiliThread v;
        std::memcpy(&v, reinterpret_cast<const void*>(posto + 0x200 - sizeof(v)), sizeof(v));
        u64 id = 0;
        s32 indice = -1;
        if (posto == mio || v.magic != kMagic || v.handle == INVALID_HANDLE || v.handle == envGetMainThreadHandle() ||
            (g_guardia_accesa && v.handle == g_guardia.handle) || R_FAILED(svcGetThreadId(&id, v.handle)) ||
            R_SUCCEEDED(svcWaitSynchronization(&indice, &v.handle, 1, 0))) {
          continue;  // ours, the guard's, not a thread of this library, or already ended
        }
        cosa(v.handle);
      }
    }
    const u64 dopo = info.addr + info.size;
    if (dopo <= a) break;
    a = dopo;
  }
}

void Sorveglia(void*) {
  if (R_FAILED(waitSingle(waiterForUEvent(&g_finito), 15'000'000'000ull))) fm4::ritorno::Chiudi();
}
}  // namespace

namespace fm4::ritorno {
void Chiudi() {
  Service* const io = appletGetServiceSession_SelfController();
  if (io && serviceIsActive(io) && R_SUCCEEDED(serviceDispatch(io, 0))) svcSleepThread(15'000'000'000);  // ISelfController::Exit
  svcExitProcess();
  __builtin_unreachable();
}

void Guardia() {
  g_sd = fsdevGetDeviceFileSystem("sdmc");
  if (g_sd) {
    fsFsDeleteFile(g_sd, kDiario);
    fsFsCreateFile(g_sd, kDiario, 0, 0);
  }
  ueventCreate(&g_finito, false);
  if (R_SUCCEEDED(threadCreate(&g_guardia, Sorveglia, nullptr, nullptr, 0x4000, 0x2B, -2))) {
    g_guardia_accesa = R_SUCCEEDED(threadStart(&g_guardia));
  }
  Scrivi(g_guardia_accesa ? "guard on\n" : "no guard\n");
}

int Vivi() {
  int n = 0;
  OgniThread([&](Handle) { ++n; });
  char riga[64];
  std::snprintf(riga, sizeof(riga), "threads still alive: %d\n", n);
  Scrivi(riga);
  return n;
}

void Torna() {
  if (threadGetCurHandle() != envGetMainThreadHandle()) Chiudi();
  OgniThread([](Handle h) {
    if (R_SUCCEEDED(svcSetThreadActivity(h, ThreadActivity_Paused)) && g_quanti < 256) g_fermi[g_quanti++] = h;
  });
  char riga[64];
  std::snprintf(riga, sizeof(riga), "paused: %d\n", g_quanti);
  Scrivi(riga);
  Racconta();
  svcSleepThread(100'000'000);  // the GPU finishes what it was given
  // The console gives the GPU to a process once, and the window's layer holds it: hbmenu, that runs in this same process, found it
  // taken and its screen stayed black. So the swapchain, the queues and the devices are closed, then the layer is released.
  if (g_catena) dkSwapchainDestroy(g_catena);
  Scrivi("swapchain closed\n");
  for (int i = 0; i < g_n_code; ++i) {
    if (!dkQueueIsInErrorState(g_code[i])) dkQueueWaitIdle(g_code[i]);
    dkQueueDestroy(g_code[i]);
  }
  Scrivi("queue closed\n");
  mutexTryLock(&g_serratura);  // the other threads are paused: one of them may hold it for ever
  const int blocchi = g_n_blocchi;
  while (g_n_blocchi > 0) __real_dkMemBlockDestroy(g_blocchi[--g_n_blocchi]);
  std::snprintf(riga, sizeof(riga), "GPU memory given back: %d blocks, %d not known\n", blocchi, g_blocchi_persi);
  Scrivi(riga);
  for (int i = 0; i < g_n_dispositivi; ++i) dkDeviceDestroy(g_dispositivi[i]);
  Scrivi(g_libera_gpu ? "device closed\n" : "device closed, no way to give the GPU back\n");
  if (g_libera_gpu) g_libera_gpu();
  Scrivi("GPU given back\n");
  const Result strato = nwindowReleaseVi2Layer(nwindowGetDefault());
  std::snprintf(riga, sizeof(riga), "window released: 0x%x\n", strato);
  Scrivi(riga);
  Controlla();
  Scrivi("closing the services\n");
  g_sd = nullptr;
  g_torna = true;
  __nx_applet_exit_mode = 0;  // to hbloader, not to the HOME menu
  __libnx_exit(0);
}
}  // namespace fm4::ritorno

DkDevice __wrap_dkDeviceCreate(DkDeviceMaker const* m) {
  g_nasce = true;
  const DkDevice d = __real_dkDeviceCreate(m);
  g_nasce = false;
  if (d && g_n_dispositivi < 4) g_dispositivi[g_n_dispositivi++] = d;
  return d;
}
int __wrap_atexit(void (*f)(void)) {
  if (g_nasce) g_libera_gpu = f;
  return __real_atexit(f);
}
DkMemBlock __wrap_dkMemBlockCreate(DkMemBlockMaker const* m) {
  const DkMemBlock b = __real_dkMemBlockCreate(m);
  if (b) {
    mutexLock(&g_serratura);
    if (g_n_blocchi < kBlocchi) {
      g_blocchi[g_n_blocchi++] = b;
    } else {
      ++g_blocchi_persi;
    }
    mutexUnlock(&g_serratura);
  }
  return b;
}
void __wrap_dkMemBlockDestroy(DkMemBlock b) {
  mutexLock(&g_serratura);
  for (int i = g_n_blocchi; i-- > 0;) {
    if (g_blocchi[i] == b) {
      g_blocchi[i] = g_blocchi[--g_n_blocchi];
      break;
    }
  }
  mutexUnlock(&g_serratura);
  __real_dkMemBlockDestroy(b);
}
DkQueue __wrap_dkQueueCreate(DkQueueMaker const* m) {
  const DkQueue q = __real_dkQueueCreate(m);
  if (q && g_n_code < 8) g_code[g_n_code++] = q;
  return q;
}
DkSwapchain __wrap_dkSwapchainCreate(DkSwapchainMaker const* m) { return g_catena = __real_dkSwapchainCreate(m); }

void __wrap___nx_exit(Result rc, LoaderReturnFn ritorno) {
  if (g_torna) {
    if (g_guardia_accesa) {
      ueventSignal(&g_finito);
      threadWaitForExit(&g_guardia);
      threadClose(&g_guardia);
    }
    u64 maschera = 0;
    svcGetInfo(&maschera, InfoType_PriorityMask, CUR_PROCESS_HANDLE, 0);
    const s32 ultima = maschera ? 63 - __builtin_clzll(maschera) : 0x3B;
    const s32 core = s32(svcGetCurrentProcessorNumber());
    svcSetThreadCoreMask(CUR_THREAD_HANDLE, core, 1u << core);
    for (int i = 0; i < g_quanti; ++i) {
      if (R_SUCCEEDED(svcSetThreadPriority(g_fermi[i], ultima)) && R_SUCCEEDED(svcSetThreadCoreMask(g_fermi[i], core, 1u << core))) {
        svcSetThreadActivity(g_fermi[i], ThreadActivity_Runnable);
      }
    }
  }
  __real___nx_exit(rc, ritorno);
}
RITORNO_CPP

cat > "$app/switch2/hook_vuoti.py" <<'PY'
#!/usr/bin/env python3
"""Writes empty versions of the hooks that the translated code calls and that do not exist here. An empty hook returns
what leaves the game as it was on the Xbox 360."""
import pathlib
import re
import sys

found = {}
pattern = re.compile(r'^\s*extern (bool|void) (\w+)\((.*?)\);', re.M)
for path in sorted(pathlib.Path(sys.argv[1], 'default').glob('*.cpp')):
    for kind, name, args in pattern.findall(path.read_text(encoding='utf-8', errors='replace')):
        found[name] = (kind, args)
if not found.pop('Fm4SplashIntroOption', None):  # written in main.cpp
    print('WARNING: the translated code does not call Fm4SplashIntroOption')
for mio in ('Fm4ThumbnailRenderStart', 'Fm4ThumbnailSettle', 'Fm4ThumbnailRenderDone', 'Fm4MainLoopStep',
            'Fm4PresentInterval', 'Fm4ShowroomCameraStep', 'Fm4UiSceneStep', 'Fm4MainMenuMarketplaceItem',
            'Fm4GraphicsOptionText', 'Fm4MainMenuFrame', 'Fm4ScreenAnswer', 'Fm4GuestFenceWait'):  # written in main.cpp
    print(mio, 'linked' if found.pop(mio, None) else 'WARNING: not called')
out = ['#include "fm4_static_recomp_init.h"', '']
for name, (kind, args) in sorted(found.items()):
    args = re.sub(r'(&\s*)\w+', r'\1', args)  # without the names: no warnings
    out.append(f'{kind} {name}({args}) {{' + (' return false; ' if kind == 'bool' else '') + '}')
pathlib.Path(sys.argv[2]).write_text('\n'.join(out) + '\n', encoding='utf-8')
print(f'{len(found)} empty hooks')
PY

# The hbmenu icon: 256x256. If my-icon.jpg or my-icon.png is next to build.sh, that one is used.
base64 -d > "$icona.nuova" <<'ICONA_FINE'
/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAMCAgMCAgMDAwMEAwMEBQgFBQQEBQoHBwYIDAoMDAsK
CwsNDhIQDQ4RDgsLEBYQERMUFRUVDA8XGBYUGBIUFRT/2wBDAQMEBAUEBQkFBQkUDQsNFBQUFBQU
FBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBT/wAARCAEAAQADASIA
AhEBAxEB/8QAHwAAAQUBAQEBAQEAAAAAAAAAAAECAwQFBgcICQoL/8QAtRAAAgEDAwIEAwUFBAQA
AAF9AQIDAAQRBRIhMUEGE1FhByJxFDKBkaEII0KxwRVS0fAkM2JyggkKFhcYGRolJicoKSo0NTY3
ODk6Q0RFRkdISUpTVFVWV1hZWmNkZWZnaGlqc3R1dnd4eXqDhIWGh4iJipKTlJWWl5iZmqKjpKWm
p6ipqrKztLW2t7i5usLDxMXGx8jJytLT1NXW19jZ2uHi4+Tl5ufo6erx8vP09fb3+Pn6/8QAHwEA
AwEBAQEBAQEBAQAAAAAAAAECAwQFBgcICQoL/8QAtREAAgECBAQDBAcFBAQAAQJ3AAECAxEEBSEx
BhJBUQdhcRMiMoEIFEKRobHBCSMzUvAVYnLRChYkNOEl8RcYGRomJygpKjU2Nzg5OkNERUZHSElK
U1RVVldYWVpjZGVmZ2hpanN0dXZ3eHl6goOEhYaHiImKkpOUlZaXmJmaoqOkpaanqKmqsrO0tba3
uLm6wsPExcbHyMnK0tPU1dbX2Nna4uPk5ebn6Onq8vP09fb3+Pn6/9oADAMBAAIRAxEAPwD896KK
K9C5zhRRRRcAoooouAUUUUXAKKKKLgFFFFFwCiiii4BRRRRcAoooouAUUUUXAKKKKLgFFFFFwCii
ii4BRRRRcAoooouAUUUUXAZRRRSuFwoooouFwoooouFwoooouFwoopQCaLjEpakSEt2q1FYM/aoc
0ilFso7TThETW1Doztj5avw+HnYD5TWEsRFdTeNCTOYEDHtTvs7eldjH4Zc/wfpU6+F3I+7+lYPG
QXU2WFmzh/s7elNMDDtXdt4Xcfw/pUEnhlx/B+lCxkH1B4SaOJMRHamlSK6ubw865+U1Qn0Z0z8t
bxxEZGMqE4mHSVflsGTsRVV4Cvat1NMwcWiKilKkUlXckKKKKLiuFFFFFwuFFFFFwuFFFFFwuNoo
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
ICONA_FINE
for mia in "$FM4_KIT/my-icon.jpg" "$FM4_KIT/my-icon.png"; do
  [ -f "$mia" ] || continue
  if python3 - "$mia" "$icona.mia" <<'PY' 2>/dev/null
import sys
from PIL import Image, ImageOps
i = ImageOps.exif_transpose(Image.open(sys.argv[1])).convert('RGB')
ImageOps.fit(i, (256, 256), Image.LANCZOS).save(sys.argv[2], 'JPEG', quality=88, progressive=False)
PY
  then mv "$icona.mia" "$icona.nuova"; echo "Icon: using $mia"; else echo "Icon: cannot read $mia, using the default one"; fi
  break
done
if cmp -s "$icona.nuova" "$icona"; then rm -f "$icona.nuova"; else mv "$icona.nuova" "$icona"; fi
echo "Compiling the NRO... log: $log"
fine() {
  grep -E -A6 "error:|CMake Error|undefined reference|multiple definition|ld returned|Killed|out of memory|memory exhausted|signal 9" "$log" | head -400 > "$base/errors-nro.txt" || true
  echo "ERROR. See $base/errors-nro.txt and $log."
  if grep -qiE "Killed|signal 9|out of memory|virtual memory exhausted" "$log"; then echo "Out of memory ($memoria GB): try FM4_JOBS=2, or FM4_LTO=0."; fi
  tail -15 "$log"
  exit 1
}
memoria=$(awk '/^MemTotal|^SwapTotal/{t+=$2} END{print int(t/1048576)}' /proc/meminfo)
lavori=2; [ "$memoria" -ge 18 ] || lavori=1
if [ "$FM4_LTO" = 1 ]; then uscita="$app/out-lto"; spinta=ON; else uscita="$app/out-sw2"; spinta=OFF; fi
echo "Link-time optimization: $spinta"
cmake -G Ninja -S "$app/switch2" -B "$uscita" -DFM4_GEN="$gen" -DFM4_LTO="$spinta" -DFM4_LTO_JOBS="$lavori" -DCMAKE_BUILD_TYPE=Release \
  -DCMAKE_TOOLCHAIN_FILE="$toolchain" -DDEVKITPRO="$DEVKITPRO" -DREXSDK_DIR="$sdk" \
  -DICONA="$icona" -DFH1SRC="$fh1src" -DDRAKO_INC="$drako_inc" -DDRAKO_LIB="$drako_lib" -DUAM2RT="$uam2" -DPython3_EXECUTABLE="$(command -v python3)" -DPYTHON_EXECUTABLE="$(command -v python3)" > "$log" 2>&1 || fine
# The compiled pieces of the previous translation are no longer needed and take space.
ninja -C "$uscita" -t cleandead >> "$log" 2>&1 || true
cmake --build "$uscita" --target fm4nx -j "$FM4_JOBS" -- -k 0 >> "$log" 2>&1 || fine
pacco="$app/package/switch/fm4-nx"
mkdir -p "$pacco/game_root"
nro="$(find "$uscita" -name fm4nx.nro -print -quit)"
cp "$nro" "$pacco/"
for f in deko3d_glsl.bin fh1_shaders.nfsspv; do
  [ -f "$pacco/$f" ] || echo "WARNING: missing $pacco/$f (run: ./build.sh shaders)"
done
if grep -q "FM4 version 68" "$pacco/fm4nx.nro"; then echo "DONE: $pacco/fm4nx.nro"; else echo "ERROR: unexpected file version"; exit 1; fi
