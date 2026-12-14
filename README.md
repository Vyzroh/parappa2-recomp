<p align="center">
  <img src="assets/logo.png" alt="PaRappa the Rapper 2 Recompiled" width="480">
</p>

# PaRappa the Rapper 2 Recompiled (`SCUS-97167`)

<a href="https://recomplauncher.com"><picture><source media="(prefers-color-scheme: dark)" srcset="https://recomplauncher.com/assets/press/launcher/badge-light.svg"><img alt="Get it on RecompLauncher" src="https://recomplauncher.com/assets/press/launcher/badge-dark.svg" height="48"></picture></a>

A native PC static recompilation port of ***PaRappa the Rapper 2 (USA) (En,Ja)*** (`SCUS_971.67`), built on [`ps-recomp`](https://github.com/plaught-armor/ps-recomp) (Odin + Vulkan + SDL2).

> **Legal / No Game Files Notice**
> This repository and its release archives contain **zero Sony / NanaOn-Sha game files, disc images, executables, assets, or generated game code**. You must supply your own legally dumped copy of *PaRappa the Rapper 2* (USA, `SCUS-97167`, `.iso` / `.bin`+`.cue`). All static recompilation happens locally on your machine.

## RecompLauncher Integration

This project ships a full [**RecompLauncher**](https://recomplauncher.com) integration (`recomplauncher.json`):

- **Windowless Easy Setup (`PaRappa2Prepare`):** Validates your `SCUS-97167` disc image and statically recompiles all 2,766 EE functions + VU1 microcode locally into `{data}/Recomp/native.bin` in under a second — **no external compiler required** and **no 4.3 GB ISO duplication**.
- **In-Launcher & Big Picture Settings:** Configure Internal Resolution (`Auto`, `1×`–`6×`), Graphics Backend (`Vulkan` / `Software`), Upscaler (`Linear` / `AMD FSR 1`), Display Mode (`Windowed` / `Fullscreen`, or press `F11` / `Alt+Enter` anytime), Audio Output (`Enabled` / `Muted`), and Master Volume (`0`–`100%`) directly inside RecompLauncher.
- **Recomp Achievements:** Integrates the [RecompAchievements](https://github.com/elripalda/RecompAchievements) SDK (`ps2` EE RAM reader, 60 Hz vblank polling) for achievements, Beaten/Mastered tracking, leaderboards, and rich presence. Acts as a zero-overhead no-op outside RecompLauncher.
- **Portable Data Layout:** All saves (`{data}/Cards`), settings (`{data}/config.ini`), recompiled binaries (`{data}/Recomp`), diagnostic logs (`{data}/Logs/prepare.log` & `{data}/Logs/runner.log`), screenshots, and cache live strictly under `{data}` so updates never wipe your saves or recompiled setup.

### Easy Setup & Troubleshooting (RecompLauncher Users)

1. Install **PaRappa the Rapper 2 Recompiled** in [RecompLauncher](https://recomplauncher.com) (or download the latest archive from **Releases**).
2. Run **Easy Setup** and select your legally dumped USA (`SCUS-97167`) `.iso` (or `.bin`/`.cue`) file directly (do not select a `.zip`/`.7z`/`.chd` archive or a mounted virtual drive folder). Keep your disc image in place afterward, as audio/video streams from it during gameplay.
3. **Troubleshooting:**
   - Diagnostic logs are written automatically to `recompdata/Logs/prepare.log` (Easy Setup) and `recompdata/Logs/runner.log` (Game Launch).
   - **Low frame rate or crackling audio (integrated / older AMD Radeon graphics):** set **Internal Resolution** to **Auto** (or `1×` / `2×`) in the game's settings, and update your graphics driver (AMD Adrenalin `24.12.1` or newer adds the Vulkan pixel-interlock feature the renderer runs fastest with). `runner.log` names the GPU, its driver, and the resolution scale in use. Audio slows down with the frame rate, so restoring full speed also clears the distortion.
   - If Play fails with *"disc image not found"* after Easy Setup already finished, open the game's **Manage → Launch Options** in RecompLauncher and clear any saved `--disc ...` folder argument, then press **Play**.
   - To test manually from Command Prompt inside the installed game folder (Windows), quote paths and point `--user-dir` at `recompdata`:
     ```bat
     PaRappa2Runner.exe --user-dir=recompdata --disc="C:\path\to\PaRappa the Rapper 2 (USA) (En,Ja).iso"
     ```

## Verified Status

- **Static Recompilation:** Full `SCUS_971.67` EE `.text` (`0x00100000`–`0x00185394`) and VU `.vutext` (`0x001853a0`–`0x00187bf0`) compiled to native x86-64 via Odin.
- **Graphics:** Vulkan hardware renderer (default `3×` internal resolution, `1920×1344` / `4K` capable; **Auto** drops to `2×` / `1×` on integrated graphics) and multi-threaded software fallback (`PS_SW=1`), with accurate CLUT palettes, depth-of-field blur, and clean Z-buffer handling.
- **Audio:** Full 48 kHz stereo SPU2 output via native IOP emulation of `WAVE2PS2.IRX`, `TAPCTRL.IRX`, `SDRDRV.IRX`, `MODHSYN.IRX`, and `MODMIDI.IRX` streaming `.WP2`/`.INT` audio directly from the disc image.
- **Gameplay:** Verified through boot/logos, Title Screen, Save System File / Memory Card creation, City Hall overworld, Mode Select, Stage 1 intro cutscene, and Boxy Boy's rhythm tutorial & Beard Burger stage with zero unimplemented calls (`unimplemented: []`) and zero fatal errors.

## Prerequisites

- **Git** (Git Bash / MSYS2 on Windows)
- **[Odin](https://odin-lang.org/)** (`dev-2026-12` or newer; either in `PATH` or extracted under `.tools/odin/dist/odin.exe`)
- **Vulkan-capable GPU** (or set `PS_SW=1` for software GS rendering)
- Your own dumped ***PaRappa the Rapper 2 (USA)*** PS2 `.iso` (`SCUS_971.67`)

## Quick Start

1. Clone this repository:
   ```bash
   git clone https://github.com/Vyzroh/parappa2-recomp.git
   cd parappa2-recomp
   ```
2. Place your own PS2 ISO dump (`PaRappa the Rapper 2 (USA) (En,Ja).iso`) in the repository root.
3. Run the build script (Git Bash / MSYS2):
   ```bash
   ./setup.sh
   ```
   This fetches the pinned `ps-recomp` runtime, applies `patches/ps-recomp-parappa2.patch`, statically recompiles `SCUS_971.67` locally into `port/src/rec/`, and builds `build/PaRappa2.exe` + `build/SDL2.dll`.
4. Launch the game by double-clicking **`play.bat`** or running:
   ```bash
   ./build/PaRappa2.exe
   ```

### Optional Runtime Settings

Override defaults in `settings.tsv` or via environment variables:

| Variable | Default | Description |
|---|---|---|
| `PS_SCALE` | `3` | Internal resolution multiplier (`1`–`8`, Vulkan); unset picks automatically (`3×`, or lower on integrated graphics) |
| `PS_UPSCALER` | *(linear)* | Set `fsr1` for AMD FidelityFX Super Resolution 1 |
| `PS_SW` | `0` | Set `1` to use the software GS renderer |
| `PS_BANDS` | *(auto)* | Software GS worker threads (default: one per CPU core, up to four) |
| `PS_OVERLAP` | `1` | Set `0` to turn off the exact primitive-overlap test on GPUs without pixel interlock (diagnostic) |
| `PS_DISC` | *(auto)* | Explicit path to your PS2 ISO dump |

Memory card saves are stored locally in `.local/cards/`.

## Controls

### Gamepad (Xbox / PlayStation / Switch — SDL2)

| Controller | PlayStation 2 |
|---|---|
| A / B / X / Y | Cross / Circle / Square / Triangle |
| LB / RB | L1 / R1 |
| LT / RT | L2 / R2 |
| D-Pad / Left Stick | D-Pad / Left Stick |
| Start / Back | Start / Select |

### Keyboard

| Key | PlayStation 2 |
|---|---|
| Arrow Keys | D-Pad |
| `Z` / `X` / `A` / `S` | Cross / Circle / Square / Triangle |
| `Q` / `W` | L1 / R1 |
| `1` / `2` | L2 / R2 |
| `Enter` / `Right Shift` | Start / Select |
| `F9` | Save PNG screenshot (`screenshots/` or `{data}/Screenshots`) |
| `F11` / `Alt+Enter` | Toggle borderless fullscreen |

## Verification

Run the automated 4,900-frame headless smoke test (checks title screen, overworld, Stage 1 rhythm tutorial, `unimplemented: []`, and SPU2 audio RMS):

```bash
./tests/smoke.sh
```

## Framework Patches (`patches/ps-recomp-parappa2.patch`)

Four targeted PS2 hardware accuracy fixes are applied cleanly on top of `ps-recomp` (`f2b19bfe`):

1. **IOP `cdvdman` streaming functions (`ps2/iop/cdvdman.odin`)** — Implemented `sceCdStInit` (#56), `sceCdStRead` (#57), `sceCdStSeek`/`sceCdStSeekF` (#58/#77), `sceCdStStart` (#59), `sceCdStStat` (#60), `sceCdStStop` (#61), `sceCdStPause`/`sceCdStResume` (#67/#68) required by `WAVE2PS2.IRX`.
2. **DMAC stall control (`ps2/dma/dma.odin`, `ps2/bus.odin`)** — Implemented `D_CTRL.STD == 1` (`VIF1` drain stall on `refs` ID 4 against `D_STADR`, setting `D_STAT.SIS` bit 13) and `stall_resume()` on `fromSPR` `D_STADR` updates and EE writes to `D_STADR`/`D_CTRL`, required by `prlib`'s `PrDmaQueue`.
3. **GS `TEX0.CPSM == PSMCT24` (`ps2/gs/mem.odin`, `ps2/gs/draw.odin`)** — Treated undocumented `CPSM = PSMCT24` (`1`) as `PSMCT32` (`0`), matching real PS2 GS hardware and fixing palette corruption on character models.
4. **Deferred non-MFIFO, non-stall-drain VIF1 DMA (`ps2/dma/dma.odin`, `ps2/bus.odin`)** — Deferred to-VIF1 transfers until EE sync (`D1_*`, `VIF1_*`, `D_STAT`, `GIF_STAT`, `D_CTRL`, `D_STADR`, `VIF1_FIFO`), resolving the PATH1/PATH3 `XYOFFSET_1` Z-buffer clear race condition (top-left white/black box artifact).

See [`docs/technical-notes.md`](docs/technical-notes.md) for details.

## Credits & Acknowledgments

- **[parappadev/parappa2](https://github.com/parappadev/parappa2)** — The *PaRappa the Rapper 2* decompilation project, which served as an invaluable reverse-engineering reference for `prlib` (`PrDmaQueue`, `gifreg.cpp`, `renderstuff.cpp`, `wave.cpp`, and `menderer.cpp`).
- **[plaught-armor/ps-recomp](https://github.com/plaught-armor/ps-recomp)** — The PlayStation / PlayStation 2 static recompiler and Odin runtime powering this port.
- **[exoteric33/ps2-native-recomp #196](https://github.com/exoteric33/ps2-native-recomp/issues/196)** & **[PCSX2 #1610](https://github.com/PCSX2/pcsx2/issues/1610)** — Hardware timing analysis of *PaRappa the Rapper 2*'s PATH1 vs. PATH3 `XYOFFSET_1` Z-buffer clear race condition.
