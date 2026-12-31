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
    ('resuelta->imagen.sesgo = flotante ? SesgoDeCopia(info_destino) : 0;', 'resuelta->imagen.sesgo = flotante ? SesgoDeCopia(info_destino) + sesgo_bersaglio_fm4 : 0;'),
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
    ('#include "live/readback_wait.h"\n', '#include "live/readback_wait.h"\n#include <cstdio>\n#include <filesystem>\n#include <rex/filesystem.h>\n#include <rex/graphics/fm4_resolve_readbacks.h>\nREXCVAR_DECLARE(int32_t, fh1_untile_height);\n'),
    # 5. The brightness limit of the Xbox's 7e3 targets (31.875; alpha 0-1; no NaN), applied to the copy.
    ('constexpr const char* kFsCopiaColor = R"(#version 460\n', 'static float g_limite_fm4 = 0.0f;\nstatic bool g_foto_fm4 = false;\nconstexpr const char* kFsCopiaColor = R"(#version 460\n'),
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
     '    c = clamp(c, vec4(0.0), vec4(31.875, 31.875, 31.875, 1.0));\n'
     '  }\n  color = c * copia.escala;\n'),
    ('  vec4 escala;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  const vec2 uv',
     '  vec4 escala;\n  vec4 limite;\n} copia;\nlayout(location = 0) out vec4 color;\nvoid main() {\n  const vec2 uv'),
    ('  color = textureLod(origen, uv, 0.0) * copia.escala;\n',
     '  vec4 c = textureLod(origen, uv, 0.0);\n'
     '  if (copia.limite.x > 0.0) {\n'
     '    c = mix(c, vec4(0.0), isnan(c));\n'
     '    c = clamp(c, vec4(0.0), vec4(31.875, 31.875, 31.875, 1.0));\n'
     '  }\n  color = c * copia.escala;\n'),
    ('int32_t(sy_h) - int32_t(dy_h), 0, 0};\n', 'int32_t(sy_h) - int32_t(dy_h), fs && g_foto_fm4 ? int32_t(alto_h) : g_limite_fm4 > 0.0f ? 1 : 0, g_foto_fm4 && dx_h == 0 ? int32_t(ancho_h) : 0};\n'),
    ('    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(params), escalas, sizeof(escalas));\n',
     '    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(params), escalas, sizeof(escalas));\n'
     '    const float limites[4] = {g_limite_fm4, 0.0f, 0.0f, 0.0f};\n'
     '    std::memcpy(static_cast<uint8_t*>(ubo.cpu) + sizeof(params) + sizeof(escalas), limites, sizeof(limites));\n'),
    ('    const uint32_t info_destino = reg.rb_copy_dest_info;\n    const uint32_t formato_destino',
     '    const uint32_t info_destino = reg.rb_copy_dest_info;\n'
     '    struct LimiteFm4 {\n'
     '      LimiteFm4(bool si, bool foto) { g_limite_fm4 = si ? 31.875f : 0.0f; g_foto_fm4 = foto; }\n'
     '      ~LimiteFm4() { g_limite_fm4 = 0.0f; g_foto_fm4 = false; }\n'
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
     '  const uint32_t copy_h = std::min(alto, rect.height);\n  static uint32_t piccole_fm4 = 0;\n  if (copy_w <= 32 && copy_h <= 16 && piccole_fm4 < 48) {  // the smallest copies of the light: empty = pink cars\n    ++piccole_fm4;\n    uint32_t vuoti = 0;\n    const uint32_t passo = medio ? 8 : 4;\n    const uint32_t n_ancho = std::min(copy_w, copy_h);\n    for (uint32_t y = 0; y < copy_h; ++y) {\n      for (uint32_t x = 0; x < n_ancho; ++x) {\n        uint32_t v = 0;\n        std::memcpy(&v, cpu + y * bytes_fila + x * passo, 4);\n        vuoti += v == 0;\n      }\n    }\n    uint32_t v0 = 0, v1 = 0;\n    std::memcpy(&v0, cpu, 4);\n    std::memcpy(&v1, cpu + (copy_h - 1) * bytes_fila, 4);\n    REXLOG_INFO("SMALL {:08X} {}x{}: empty {}, first {:08X}, last {:08X}", base_resuelta, copy_w, copy_h, vuoti, v0, v1);\n  }\n'),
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
    ('      // The emulation\'s copy swaps channels in memory (copy_dest_swap) and the fetch swizzle undoes it; here the copy\n',
     '      // FM4: the mip levels too (asphalt, paint): the game copies them one by one after the base. Without them, far surfaces look grainy.\n      if (!unidimensional && ajuste + resuelta->sesgo == 0 && !resuelta->comprimido && resuelta->escala == 1.0f &&\n          resuelta->ancho == (f[2] & 0x1FFF) + 1 && resuelta->alto == ((f[2] >> 13) & 0x1FFF) + 1 && (f[5] >> 12) != 0 &&\n          ((f[4] >> 6) & 0xF) != 0 && ((f[4] >> 2) & 0xF) == 0 && resuelta == TexturaResuelta(base_phys)) {\n        const uint32_t w0 = resuelta->ancho, h0 = resuelta->alto;\n        const auto it_base = resueltas_.find(base_phys);\n        const uint32_t fg = it_base != resueltas_.end() ? it_base->second.formato_guest : 6;\n        const uint32_t byte = fg == 26 || fg == 32 || fg == 37 ? 8 : fg == 2 ? 1 : fg == 10 || fg == 24 || fg == 30 || fg == 4 ? 2 : 4;\n        uint32_t ultimo = std::min({(f[4] >> 6) & 0xFu, Log2Suelo(std::max(w0, h0)), 11u});\n        if ((f[5] >> 11) & 0x1) ultimo = std::min(ultimo, std::max(NivelEmpaquetado(w0, h0), 1u) - 1u);\n        std::array<const ImagenDk*, 12> livelli{};\n        livelli[0] = resuelta;\n        uint32_t n = 1, dir = ((f[5] >> 12) & 0x1FFFF) << 12;\n        const auto quando = [&](uint32_t d) -> uint64_t {\n          const auto it = resueltas_.find(d);\n          return it == resueltas_.end() || it->second.fotograma_resolucion == UINT64_MAX ? 0 : it->second.fotograma_resolucion;\n        };\n        if (quando(base_phys) + 2 > fotograma_) ultimo = 0;  // just rewritten: only the base\n        for (uint32_t k = 1; k <= ultimo; ++k) {\n          const uint32_t w = std::max(w0 >> k, 1u), h = std::max(h0 >> k, 1u);\n          const ImagenDk* m = TexturaResuelta(dir & 0x1FFFFFFF);\n          if (!m || m->profundidad || m->comprimido || m->formato != resuelta->formato || m->escala != 1.0f || m->ancho < w ||\n              m->alto < h || m->ancho > ((w + 31) & ~31u) || m->alto > ((h + 31) & ~31u) ||\n              quando(base_phys) > quando(dir & 0x1FFFFFFF) + 1) {\n            break;\n          }\n          livelli[k] = m;\n          n = k + 1;\n          dir += (((std::max(std::bit_ceil(w0) >> k, 1u) + 31) & ~31u) * ((std::max(std::bit_ceil(h0) >> k, 1u) + 31) & ~31u) * byte +\n                  4095) & ~4095u;\n        }\n        if (n > 1) {\n          struct Catena { ImagenDk imagen; std::array<uint64_t, 12> versioni{}; uint64_t uso = 0; };\n          static std::unordered_map<uint32_t, Catena> catene;\n          if (catene.size() >= 96 && !catene.count(base_phys)) {\n            for (auto it = catene.begin(); it != catene.end();) {\n              if (it->second.uso + 300 < fotograma_) {\n                if (it->second.imagen.viva) DestruirImagen(it->second.imagen);\n                it = catene.erase(it);\n              } else {\n                ++it;\n              }\n            }\n          }\n          if (catene.size() < 256 || catene.count(base_phys)) {\n            Catena& c = catene[base_phys];\n            c.uso = fotograma_;\n            if (c.imagen.viva && (c.imagen.ancho != w0 || c.imagen.alto != h0 || c.imagen.formato != resuelta->formato ||\n                                  c.imagen.niveles != n)) {\n              DestruirImagen(c.imagen);\n              c.imagen = ImagenDk{};\n              c.versioni = {};\n            }\n            if (!c.imagen.viva) {\n              CrearImagen(c.imagen, DkImageType_2D, resuelta->formato, w0, h0, 1, n,\n                          DkImageFlags_UsageRender | DkImageFlags_Usage2DEngine, "FM4 mip chain");\n              static uint32_t righe = 0;\n              if (righe++ < 60) {\n                REXLOG_INFO("LEVELS {:08X} {}x{} format {}: {} levels of {}, created {}", base_phys, w0, h0, fg, n, ultimo + 1,\n                            c.imagen.viva);\n              }\n            }\n            if (c.imagen.viva) {\n              bool sporca = false;\n              for (uint32_t k = 0; k < n; ++k) sporca |= c.versioni[k] != livelli[k]->version + 1;\n              if (sporca) {\n                AsegurarTrabajo();\n                DkCmdBuf cmd = nucleo_.comandos();\n                DesactivarTiledCache(true);\n                pase_admite_tiled_cache_ = false;\n                const bool tenia_pase = g_.pase_valido;\n                const uint32_t cat_previa = categoria_pase_;\n                MarcarGpu(kGpuCopias);\n                AntesDeTransferir();\n                for (uint32_t k = 0; k < n; ++k) {\n                  if (c.versioni[k] == livelli[k]->version + 1) continue;\n                  c.versioni[k] = livelli[k]->version + 1;\n                  const uint32_t w = std::max(w0 >> k, 1u), h = std::max(h0 >> k, 1u);\n                  DkImageView da, verso;\n                  dkImageViewDefaults(&da, &livelli[k]->imagen);\n                  dkImageViewDefaults(&verso, &c.imagen.imagen);\n                  verso.mipLevelOffset = uint8_t(k);\n                  verso.mipLevelCount = 1;\n                  const DkImageRect r = {0, 0, 0, w, h, 1};\n                  dkCmdBufCopyImage(cmd, &da, &r, &verso, &r, 0);\n                  MarcarTransferencia(7, livelli[k], &c.imagen, w, h);\n                }\n                trabajo_3d_sin_barrera_ = false;\n                rop_sin_barrera_ = false;\n                copia3d_pendiente_ = false;\n                n_copias_cadena_ = 0;\n                Escribio(c.imagen);\n                OlvidarEstado();\n                copia_epoca_enlazada_ = copia_epoca_;\n                if (tenia_pase) MarcarGpu(cat_previa);\n              }\n              prueba(true);\n              return VistaDe(c.imagen, swizzle, resuelta->intercambio_rb ? kSwizzleBGRA : kSwizzleRGBA);\n            }\n          }\n        }\n      }\n      // The emulation\'s copy swaps channels in memory (copy_dest_swap) and the fetch swizzle undoes it; here the copy\n'),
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

#include "fh1_fps_overlay.h"
#include "fh1_perfil.h"
#include "live/switch_keyboard.h"

REXCVAR_DEFINE_BOOL(pinyon_shift_fh1_shadows, true, "FM4", "Ombre");
REXCVAR_DEFINE_UINT32(pinyon_shift_fh1_render_fps_limit, 30, "FM4", "Frame limit");

std::atomic<uint64_t> g_fh1_fence_wait_calls{0}, g_fh1_fence_wait_blocks{0}, g_fh1_fence_wait_ns{0};

void Fh1NotificarDibujosFotograma(uint32_t) {}

namespace fh1::fps_overlay {
bool Activo() { return false; }
void AlSwap(uint64_t, float, float, float, float, float, uint32_t) {}
CuadroOverlay PrepararCuadro(uint32_t, uint32_t, int32_t, int32_t, uint32_t, uint32_t, bool) { return {}; }
}  // namespace fh1::fps_overlay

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
add_executable(fm4nx main.cpp static_modules.cpp "${CMAKE_CURRENT_BINARY_DIR}/hook_vuoti.cpp")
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
target_sources(fm4nx PRIVATE ${DK_SOURCES} dk/fh1_dk_graphics.cpp dk/dk_vuoti.cpp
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
rexglue_switch_add_nro(fm4nx NAME "Forza Motorsport 4" AUTHOR "paskale - Thanks to: i2kiselev, HDErick, KazekiKitten, arcanite24, Tom Clay" VERSION "0.0.50" ICON "${ICONA}")
CMAKE
cat > "$app/switch2/main.cpp" <<'MAINCPP'
// FM4 for Switch 2: starts the game and writes the log.
#include <algorithm>
#include <atomic>
#include <chrono>
#include <cstdint>
#include <cstdio>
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
  if (p.find("\\thumbnails\\thumbnail_") != std::string::npos) ChiudiMiniatura("salvata");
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
      REXLOG_INFO("graphics: FH1 renderer, FM4 version 50");
      REXLOG_INFO("link-time optimization: {}", FM4_SPINTA ? "yes" : "no");
      if (std::filesystem::exists(rex::filesystem::GetExecutableFolder() / "no-log.txt", errore_fsr)) {
        REXLOG_INFO("LOG: only errors from here on (no-log.txt)");
        rex::cvar::SetFlagByName("log_level", "error");
      }
    }
  }

  // Every 5 seconds logs that the app is alive and where each thread of the game is.
  void OnPostSetup() override {
    std::error_code errore_ricerca;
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

  void OnShutdown() override { watcher_ = {}; heartbeat_ = {}; misura_ = {}; blocchi_ = {}; }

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
            'Fm4PresentInterval', 'Fm4ShowroomCameraStep', 'Fm4UiSceneStep'):  # written in main.cpp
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
if grep -q "FM4 version 50" "$pacco/fm4nx.nro"; then echo "DONE: $pacco/fm4nx.nro"; else echo "ERROR: unexpected file version"; exit 1; fi
