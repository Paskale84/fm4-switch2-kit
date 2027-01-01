# Forza Motorsport 4 for Nintendo Switch 2 (build kit)

Scripts and patches that build an unofficial Switch 2 version of **Forza Motorsport 4** (Xbox 360) from **your own copy**
of the game. Kit by paskale, written with the help of Claude (AI assistant by Anthropic); see [CREDITS.txt](CREDITS.txt) for the projects it is made of.

> Based on FH1-nx (https://github.com/KazekiKitten/fh1-nx), licensed under the GNU GPL v3.
> This is a **modified** version. It is not an official FH1-nx release.

**Nothing of the game is in this kit, and nothing you build with it may be shared.** `fm4nx.nro` contains the game's
translated code, `deko3d_glsl.bin` and `fh1_shaders.nfsspv` contain its shaders. Share the kit, not the result.

## State

The game boots, with picture, sound, controls, career and the Disc 2 cars. The limit is 60 fps. Measured in one race each on
the Alps track, twelve cars:

| Mode | 3D resolution | Speed |
| --- | --- | --- |
| Docked (version 46) | 1920x1080, going down by itself if the GPU cannot keep up | 53-58 fps at the crowded start, then mostly 60, with dips to about 52 |
| Handheld (version 50) | 1280x720 | about 44 fps at the crowded start, then 58-60 |

Version 50 fixes the crackling sound and the frozen picture while a track loads. New in version 68:

- an in-game menu with an FPS counter (L + R + Minus), see [In-game menu](#in-game-menu);
- **EXIT GAME** in the main menu, in place of MARKETPLACE: it asks, then closes the game and goes back to the HOME Menu;
- the sun's glow on the cars is limited as on the Xbox 360 (it was a large white spot);
- the asphalt no longer flickers between smooth and grainy, and it has no more sharp bands where it turns blurred far away;
- the GPU memory is given back when the game closes.

Menus run at about 60. The showroom and photo mode run at up to 60 instead of the console's 30.

`setup-linux.sh` has been run from zero on Ubuntu: every step (`sdk`, `translate`, `shaders`, `nro`, `package`) worked, and
the final compile took about 17 minutes. If a step fails on your PC, please report its log.

## What you need

- A Switch 2 that can run homebrew.
- A PC with **Linux**: Ubuntu, or Bazzite or another distribution with podman. About 60 GB free and 16 GB of memory.
  Windows with WSL is no longer used or tested.
- Forza Motorsport 4, Disc 1 (and Disc 2, optional), from your own discs, **already extracted into folders** (for example
  with extract-xiso). Disc 1 is the folder that holds `default.xex` and `media/`. ISO images are not read directly.

## Quick build (Ubuntu, Bazzite)

One script installs everything and builds the game, inside an Ubuntu 26.04 container (distrobox + podman), so the tools
of your own system are not changed. On Ubuntu it installs podman and distrobox first, and asks for your password.

```bash
git clone https://github.com/Paskale84/fm4-switch2-kit
cd fm4-switch2-kit
bash setup-linux.sh
```

- It looks for your extracted Disc 1 in your home folder and on the mounted drives. If it does not find it:
  `FM4_GAME=/path/to/disc1 bash setup-linux.sh` (the folder that holds `default.xex`). No spaces in the path.
- The work folder is `work/` next to the script (about 60 GB). Elsewhere: `FM4_BASE=/path bash setup-linux.sh`.
- If it stops, run it again: it goes on from where it stopped. Its log is `work/setup.log`.
- `bash setup-linux.sh fast` builds without the final optimization of the whole game: much quicker after the first time,
  the game runs a little slower. Good for tests, not for measuring the speed.
- It writes `config.sh` itself. If you wrote your own `config.sh`, it is kept.

Which disc works: see [The game](#3-the-game). At the end the SD card folder is in `out/sdmc`: go on with
[Install](#install). For the Disc 2 cars, see [Disc 2](#disc-2-optional-more-cars).

## Build by hand (any Linux)

### 1. Tools

```bash
sudo apt install git cmake ninja-build clang gcc g++ make python3-venv python3-pip libx11-xcb-dev libwayland-dev \
  pkg-config zip unzip libasound2-dev libpulse-dev libxext-dev libxrandr-dev libxcursor-dev libxi-dev libxss-dev libxtst-dev \
  libxkbcommon-dev libegl-dev libgl-dev libdbus-1-dev libudev-dev
```

Versions used on the PC where it was made: Ubuntu 26.04.1, clang 21.1.8, CMake 4.2.3, Python 3.14.4. Others are untested.

- **devkitPro** in `/opt/devkitpro`, with `sudo dkp-pacman -S switch-dev switch-zlib switch-libzstd`
  (or its official image, `docker.io/devkitpro/devkita64`, as `setup-linux.sh` does)
- **libounce** (Switch 2 support), in `/opt/devkitpro/libounce`: https://github.com/ouncebrew/libounce
- Python modules, in the work folder:

```bash
python3 -m venv work/venv && work/venv/bin/pip install xxhash pillow
```

If the SDK's configure step asks for another `-dev` package, install it and run the step again.

### 2. GPU libraries

| Library | Where it goes | Source |
| --- | --- | --- |
| drako3d | `work/drako3d` (`include/`, `lib/libdrako3d.a`) | https://github.com/ouncebrew/drako3d, commit `1b8b4bb` |
| uam2rt | `work/uam2rt` (`include/uam2rt.h`, `lib/libuam2rt.a`) | `mesa-26.3.1-switch2-horizon-sdk.zip` from https://github.com/NaGaa95/nagaa95.github.io/releases/tag/mesa-sdk-26.3.1 |

Take the **switch2** zip, not the `switch-unified` one (Switch 1). Copy what is inside its
`opt/devkitpro/portlibs/switch2` folder to `work/uam2rt`:

```bash
unzip -q mesa-26.3.1-switch2-horizon-sdk.zip -d /tmp/mesa-sw2
mkdir -p work/uam2rt && cp -r /tmp/mesa-sw2/opt/devkitpro/portlibs/switch2/. work/uam2rt/
```

The header must declare `uam2rtCompileGlsl` (`./build.sh check` looks for it). The library built from ouncebrew/uam2 has the
same file names but does not work here.

### 3. The game

| | |
| --- | --- |
| Title ID | `4D530910` |
| Disc 1 | 1.0 USA, media ID `26FF1101` |
| SHA-256 of `default.xex` | `3618E85AF83E972DDCC1B0D0DD808E78E29AB4AB3890A15B31C210A6A3E93E09` |

The 1.0 PAL (`61D62D9F`) and 1.0 Asia (`633772A0`) discs run the same code but are untested here. The Rev 1 discs
(`42C67824`, `33E7B39F`) do **not** work. Do not apply title updates.

### 4. Build

```bash
cp config.example.sh config.sh     # then set FM4_GAME to your extracted Disc 1
chmod +x build.sh
./build.sh check                   # tools, libraries and game version
./build.sh all
```

`all` runs these steps, which can also be run one at a time:

| Step | What it does |
| --- | --- |
| `sdk` | downloads fh1-nx2 and the ShiftGlue SDK, applies the patch, builds the code generator |
| `translate` | translates the game's code to C++ |
| `shaders` | converts the game's shaders |
| `nro` | translates the code a second time with more optimizations, patches the renderer, compiles `fm4nx.nro` |
| `package` | gathers the SD card folder in `out/sdmc` |

If the compiler runs out of memory, set `FM4_JOBS=2` in `config.sh`. `FM4_LTO=0` builds much quicker, with a slower game.

## Install

Copy the content of `out/sdmc` to the SD card, then the files of your Disc 1 into `game_root`:

```
switch/fm4-nx/
  fm4nx.nro
  deko3d_glsl.bin
  fh1_shaders.nfsspv
  game_root/        default.xex, media/, ...
```

### After the first run

The game creates a few shaders of its own (texts and gauges), which can only be collected on the console. Texts may be
missing until this is done:

1. Start the game once, reach the menu, close it.
2. Copy the `captures` folder from the SD card (inside `switch/fm4-nx`) next to `build.sh`.
3. Run `./build.sh shaders-extra` and copy the two new shader files to the SD card.

### Disc 2 (optional, more cars)

```bash
./build.sh disc2 /path/to/your/extracted/disc2
```

Copy the content of `out/disc2-for-SD` into `switch/fm4-nx/fm4nx/` on the SD card.

## In-game menu

Press **L + R + Minus** during the game. The game does not stop: pause it first.

| Item | Choices |
| --- | --- |
| FPS COUNTER | off, on, detailed (also GPU, temperatures and the load of each core) |
| FSR, LOWEST RESOLUTION | off, 85 %, 75 %, 65 %, 50 %: the 3D resolution goes down only when the GPU is late |
| ANTI-ALIASING | off, FXAA, SMAA |
| FRAME RATE LIMIT | 30 (less battery) or 60 |
| RESET | back to the option files below |
| EXIT TO | hbmenu or HOME Menu (A twice; anything not saved is lost) |

B closes the menu and saves the choices in `menu-choices.txt` next to `fm4nx.nro`. They win over the option files.

After **EXIT TO hbmenu** you can start other homebrew, but not this game again: some of its threads stay parked inside
hbmenu and the second start gets stuck. Close hbmenu from the HOME Menu and open it again first. EXIT GAME in the main
menu always goes to the HOME Menu, so it has no such problem.

## Options

Empty text files next to `fm4nx.nro`:

| File | Effect |
| --- | --- |
| `720p.txt` | docked: 1280x720 instead of 1920x1080 |
| `1440p.txt` | docked, experimental: drawn at up to 2560x1440 and shrunk to 1080p (smoother thin lines, more GPU work) |
| `game-brightness.txt` | the game's own brightness curve, which lifts the blacks after loading the profile (without it: dark blacks, as in the PC version) |
| `no-smaa.txt` | turns off the anti-aliasing (SMAA) |
| `fsr.txt` | variable 3D resolution (75-100 %) upscaled with FSR 1 |
| `no-intro-videos.txt` | skips the intro screens and videos |
| `scenes-30.txt` | showroom, photo mode, Autovista and pre-race screen at 30 fps, as on the Xbox 360 |
| `no-log.txt` | writes only errors to the log |
| `no-shadow.txt` | hides the shadow under the car |
| `stall-log.txt` | writes to the log what the game is doing whenever it stops for more than 0.12 seconds |
| `safe-mode.txt` | turns off the renderer's shortcuts (slower, only to look into graphics problems) |
| `no-glow-limit.txt` | does not limit the sun's glow on the cars (as in versions up to 58) |
| `no-wait-sleep.txt` | the GPU waits poll instead of sleeping (as in earlier versions) |

`my-icon.jpg` or `my-icon.png` next to `build.sh` becomes the program's icon.

## Licenses

The renderer parts come from FH1-nx and fh1-nx2: GNU GPL v3 ([LICENSE](LICENSE)) with the additional terms in
[NOTICE-FH1-nx.md](NOTICE-FH1-nx.md). The SDK patch keeps the SDK's license ([LICENSE-SDK](LICENSE-SDK)); vendored code in
it keeps its own. The letters of the in-game menu are Poppins, under the SIL Open Font License 1.1
([LICENSE-FONT](LICENSE-FONT)). No warranty. Not affiliated with Microsoft, Turn 10 Studios or Nintendo.
