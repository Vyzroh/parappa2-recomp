# Technical Notes — PaRappa the Rapper 2 (`SCUS-97167`)

## Disc & Executable Profile

- **Title:** PaRappa the Rapper 2 (USA) (En,Ja)
- **Serial:** `SCUS-97167` (`BOOT2 = cdrom0:\SCUS_971.67;1`)
- **Main ELF:** `SCUS_971.67` (2,731,632 bytes)
  - `SHA-1`: `ffd4c9ff3ab9fec6e74a5d9fa2609ab69593d971`
  - `SHA-256`: `f5ed5f7a76d998b28ab0e9aee4567d3afc144b2253d42bdb19461fad66a37a6e`
  - Entry point: `0x00100008`
  - `.text`: `0x00100000` (size `0x00085394`)
  - `.vutext`: `0x001853a0` (size `0x00002850`)
  - `.mfifo`: `0x01c90000` (size `0x00010000`)
- **IOP Modules (`IRX/`):** `MCMAN.IRX`, `MODHSYN.IRX`, `MODMIDI.IRX`, `SDRDRV.IRX`, `TAPCTRL.IRX`, `WAVE2PS2.IRX`

## PS2 Hardware Fixes Required

All five fixes live in `patches/ps-recomp-parappa2.patch` against `ps-recomp` commit `f2b19bfe247f2da5611dd342209f8622df1d9ab1`:

### 1. IOP `cdvdman` Streaming API (`WAVE2PS2.IRX`)
*PaRappa the Rapper 2*'s custom IOP audio streamer (`WAVE2PS2.IRX`) reads `.WP2` music and voice tracks using the PS2 `cdvdman` streaming exports (`sceCdStInit`, `sceCdStRead`, `sceCdStSeek`, `sceCdStSeekF`, `sceCdStStart`, `sceCdStStat`, `sceCdStStop`, `sceCdStPause`, `sceCdStResume`). Implementing these in `ps2/iop/cdvdman.odin` enables full 48 kHz stereo music and vocals through SPU2.

### 2. DMAC Stall Control (`PrDmaQueue`)
As documented in [`parappadev/parappa2`](https://github.com/parappadev/parappa2) (`src/prlib/dmaqueue.cpp`), `prlib` queues VIF1 `refs` (tag ID 4) packets with DMAC stall drain enabled (`D_CTRL.STD == 1`) and updates `D_STADR` from the EE as packets are appended. Without `D_CTRL.STD` checking in `vif_walk` and `stall_resume()` on `D_STADR`/`D_CTRL`/`fromSPR` updates, VIF1 ran ahead of uninitialized queue entries.

### 3. GS `TEX0.CPSM == PSMCT24` CLUT Format
Several 3D character textures (PaRappa, Sunny Funny, and NPCs) specify `TEX0.CPSM = 1` (`PSMCT24`), an undocumented CLUT pixel format that real PS2 GS hardware treats identically to `PSMCT32` (`0`). Mapping `PSMCT24 -> PSMCT32` in `ps2/gs/mem.odin` (`clut_load`) and `ps2/gs/draw.odin` (`decode_ctx`) restores exact palette colors.

### 4. PATH1 / PATH3 `XYOFFSET_1` Z-Buffer Clear Race Condition
Every frame, the engine kicks a non-MFIFO, non-stall-drain VIF1 (PATH1) DMA to render a procedural `256×64` wave/noodle texture (`tbp = 0x3ded`) into `fbp = 0x1180` (the Z-buffer) with `XYOFFSET_1 = (0, 0)`, immediately followed by a GIF (PATH3) transfer that sets `XYOFFSET_1 = (1728, 1936)`, and then syncs via `sceGsSyncPath(0, 0)` before issuing a Z-buffer clear sprite expecting `XYOFFSET_1 = (0, 0)`.

Running `D1_CHCR` synchronously caused PATH1 to complete *before* PATH3, allowing PATH3 to overwrite `XYOFFSET_1` and clip the Z-buffer clear sprite off-screen, leaving stale depth values in the top-left `256×64` region (known from PCSX2 #1610 and `exoteric33/ps2-native-recomp` #196). Deferring non-MFIFO, non-stall-drain to-VIF1 transfers until EE sync (`D1_*`, `VIF1_*`, `D_STAT`, `GIF_STAT`, `D_CTRL`, `D_STADR`, `VIF1_FIFO`) restores real hardware ordering and eliminates the artifact completely.

### 5. High-Resolution Rendered-Framebuffer Sampling (`F_HIRES` — Depth-of-Field Fix)
*PaRappa the Rapper 2*'s depth-of-field post-processor (`ApplyDepthOfField()` in [`parappadev/parappa2`](https://github.com/parappadev/parappa2), `src/prlib/renderstuff.cpp`) runs an iterative multi-pass blur over the rendered framebuffer: iteration 1 downsamples `2×1` and upsamples `0.5×1`, and iterations 2–4 downsample `4×2` and upsample `0.25×0.5` with `ZTST=GEQUAL` depth-gated feedback blending back onto the scene.

In `ps-recomp`'s upscaled GPU renderer (`scale > 1`), local memory stores `scale²` subpixel layers where fragment `(px*s + sx, py*s + sy)` evaluates at continuous GS coordinate `(px + sx/s, py + sy/s)` and writes layer `sy*s + sx`. Sampling only from the fragment's own layer double-counted `sx/s` on every downsample/upsample pass, accumulating up to ~3.7 GS px horizontal / ~2.25 GS px vertical inter-layer drift across the 4 DoF iterations (manifesting as `scale×scale` striping on blurred backgrounds and a foreground ghost halo around Z-tested silhouettes such as PaRappa's beanie at City Hall).

Tracking GPU-rendered VRAM blocks (`rendered_blk` in `ps2/gs/gpu.odin`) and flagging non-pack, non-`PSMT8`/`PSMT4` rendered textures at `scale > 1` with `F_HIRES` (`1 << 21`) lets `ps2/gs/shaders/prim.frag` sample rendered framebuffers across all `scale²` layers as a unified `(W*scale)×(H*scale)` image (with per-primitive UV phase alignment for level-0 nearest passes and `uv_clamp` gated off for `F_HIRES` bilinear passes). `scale == 1` remains 100% bit-identical while `scale > 1` renders smooth, drift-free high-resolution depth of field.
