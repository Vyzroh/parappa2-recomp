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

## The Native Release

The release build (`./setup.sh launcher`, `-define:NATIVE_ONLY=true`) links no Graphics Synthesizer, DMA, VIF, VU1, IOP or SPU2 code. The port's own code takes the game's calls instead:

- **Renderer (`render/`):** hooks `prlib`'s draw functions and draws with Vulkan 1.3. Models are decoded from the game's SPM data once, at load time, and cached; per-frame work reads only the game's live state (matrices, skinned vertices, texture uploads).
- **Sound (`sound/`):** replaces `WP2Ctrl` (streams) and `TapCt` (sample banks) with a native 48 kHz mixer.
- **Timing:** the vblank is an event that fires where the game waits for it, so a frame is never shorter than one NTSC frame and a late frame does not shift the game's clock.

## Rhythm Timing and Audio Latency

The game judges each tap against the music stream's reported position (`WP2Ctrl(WP2_GETTIME)`, 187.5 units a second; see `src/main/cdctrl.c` in the decompilation). That position is the sound being mixed, and the speakers play it later by the length of the host's audio queue. With the runtime's Windows default of 80 ms, the judge ran 60–95 ms ahead of what the player heard, so taps had to be pressed early.

The port now queues 40 ms (`PS_AUDIO_LATENCY`) and, whenever an audio device is open, reports the position `PS_AUDIO_LATENCY + PS_AUDIO_OFFSET` ms behind the mix (`sound/stream.odin`). Headless test runs open no device and are unchanged.

`PS_AUTOPLAY=<frames>` (`port/src/autoplay.odin`) plays PaRappa's part from the chart in memory (`mbar_req_str` at `0x1c5e110`, `mbar_ctrl_time` at `gp - 0x756c`), with every press shifted by that many frames. Stage 8 final scores: −3 frames 0 (stage failed), −1 2120, 0 2413, **+1 9357**, +2 5391, +3 1551, no input 0. The judge rewards presses read slightly after the cue and punishes early ones. On a PS2 and TV the sound reached the player a little after that position, too. So the default offset is `0`: a tap on the beat as heard lands about 15 ms after the cue, where it scores best.

## Stage 8 Performance

Stage 8 needed 15–18.5 ms of CPU work a frame and dipped to 54 FPS. Three causes, all fixed with screenshots byte-identical:

1. A background effect (the menderer copy, `render/title.odin`) uploaded a 256×128 CT32 picture each frame but writes only rows 16–95. The lyric font is stored in the page row after them (`dbp + 0x180`), so the whole-picture upload made the font stale and it was decoded again every frame. Only rows 0–95 are stored now.
2. Odin checks every array index with a call. The guest memory reader (`rd32`) now does one range check for its four bytes, and loops whose indices are in range by construction use `#no_bounds_check`.
3. The effect's bilinear blend is integer math. With 4-bit weights, every step of the float form is a multiple of 1/256, so the integer result is exact.

## Integrated AMD GPUs

A Ryzen 5 5625U (Radeon Vega 7) ran at 4–5 FPS: 213 ms of every 217 ms frame was spent in present. The renderer's vertex, texture and frame buffers were in the first memory type that is host-visible and host-coherent, which is system memory. AMD's driver maps that memory uncached for the GPU, so every vertex and texel read crossed the bus without caching.

`render/bufpool.odin` (`gpu_buf`) now puts these buffers in device-local, host-visible memory when the device has a heap of at least 1 GB of it (resizable BAR on discrete cards, the carve-out on APUs). It uses up to half of that heap and falls back to system memory beyond it. `PS_VK_HOSTMEM=1` forces system memory. The same tester's APU exposes only a 256 MB device-local host-visible heap (the BAR window), so v0.2.2 still used system memory there. From v0.2.3 a heap of 64 MB–1 GB holds the buffers read every frame (vertex buffer, per-frame arena, menderer alpha buffers; 87 MB at peak in the Stage 1 golden run) within 75% of the heap, and textures stay in system memory. `PS_VK_HOSTMEM=hot` runs this mode on any GPU for testing. `runner.log` lists every memory heap and type, and at exit the device-local peak and how many buffers did not fit. The CPU only writes this memory: reads from it are slow too. So decoded textures keep a CPU copy (`Tex.host`, `render/tim2.odin`), and the menderer effect reads that copy instead of the mapped buffer. With that change, Stage 8 CPU work fell from 12–13 ms to about 7.5 ms a frame on the test machine. Screenshots and audio stay byte-identical.

`runner.log` now names the memory the buffers went to, the present mode and swapchain size, the OS, CPU and RAM. When the game closes it adds a session summary (frame-time percentiles, slow frames, present time, audio underruns).

### v0.2.4: GPU-only memory and fewer copies

A read-only review of the renderer found two more costs on this class of GPU. Static mesh vertex and index buffers, as well as textures, still sat in uncached system memory when the host-visible device-local heap was small. Every barrier is also a full pipeline drain on AMD, so redundant copies cost more than their bytes.

- Everything allocated through `pool_buf` (textures, the movie picture, static SPM meshes) now lives in pure `DEVICE_LOCAL` memory, in 64 MB blocks within half of the heap. The CPU writes into a host-visible staging ring (16 MB chunks). `stage_flush` in the frame hook issues the copies, batched by source and destination, with one transfer-to-shader barrier before the frame's draws. A chunk is reused only after the same 8-frame rule the retire list uses. `PS_VK_STAGING=0` or `PS_VK_HOSTMEM=1` turn this off.
- Render-target snapshots are skipped when the source target has not been written since the last one (Stage 1: 6.0 down to 1.9 a frame). A draw that samples a still-valid snapshot no longer ends the render pass.
- The copy of each frame into CPU-readable memory runs only on frames that take a `PS_SHOT` screenshot.
- The present path skips the scan-buffer fill when the frame's copy covers it, and clears only the letterbox bars.

Screenshots and audio stay byte-identical in every mode (default, `PS_VK_HOSTMEM=hot`, `PS_VK_HOSTMEM=1`, `PS_VK_STAGING=0`).

### v0.2.5: early depth test, merged draws, GPU timing

A survey of AMD's guidance and other PS2 ports pointed at three more costs: shader depth writes, draw count and barriers.

- `mesh3d.frag` wrote `gl_FragDepth` on every pixel, to reproduce the GS clamping Z where Vulkan would clip. Any depth write from the shader turns off AMD's early and hierarchical Z for the whole draw. A second fragment variant (`mesh3d_z_fixed.frag.spv`, built with `-DZ_FIXED`) leaves the write out. `draw_mesh3d` picks it when the draw cannot hold a clamped triangle or its depth cannot matter. The proof is `z_in_range` (`render/model3d.odin`), a conservative test of each chunk's position box (`render/spm.odin`) against the draw's transform. It answers false on NaN, infinity or w near 0. In the regression runs 75–96% of 3D draws use the variant. Per-triangle plane coefficients and `depthClampEnable` were tried and dropped, because they change depth values.
- Each SPM strip chunk was its own `vkCmdDraw`. Stage 1 averaged 4,898 3D draws a frame for about 9,700 triangles. Adjacent 3D draws with the same pipeline, scissor and blend constant now merge into one draw. The per-chunk texture, flags, wrap and alpha-test state moves into a per-draw record that the shaders reach through a per-triangle offset table. Order is unchanged, so blending is exact. Stage 1 now issues 628 3D draws a frame (peak 10,885 down to 1,643).
- `runner.log` gains `gpu:` lines with GPU timestamps per pass (uploads, 3D, 2D, snapshots, copies, final present chain), plus `cpu:` lines that split the frame into guest code, audio, record, submit, acquire, present and pacing. Both give average and 99th percentile every 60 s and at exit. `diag:` lines add the GPU, driver and API version, render scale and formats, `VK_EXT_memory_budget` heap usage, AC/battery and the Windows power plan and power mode, and per-frame draws, triangles, snapshots, staging bytes and full barriers. `PS_GPU_TIMING=0` turns the timestamps off.
- Render targets stay RGBA16F. Alpha above the GS's 0x80 is stored above 1.0 and read back by the `Lerp_Ad` blend (depth of field, wipes), so RGBA8 would change output.

Screenshots and audio stay byte-identical.

### v0.2.6: clipped triangles on AMD, direct present, adaptive audio

- Triangles that VU1 would clip (Program 0x6d8) take their colour from the clipped polygon. `mesh3d.frag` used to clip each triangle against six planes on every pixel, with dynamically indexed arrays. On AMD that spilled registers to memory and cost 40+ ms a frame on menus and the map screen. `mesh3d.vert` now clips once per triangle, on the first vertex, and passes the fan corners and colours flat. The fragment shader only looks up the pixel in the fan.
- On AMD the hardware clipper hands back wrong `noperspective` values for triangles with a vertex behind the camera. The fan lookup missed, the colour fell back to a bad vertex alpha, and large wedges showed up white or dark. When the lookup misses, the shader now retries with weights from perspective-correct clip-space barycentrics. NVIDIA output is unchanged.
- With a window open and no readback due, the native renderer's target is blitted straight to the swapchain (`present.direct_blit`), skipping the copy into the scan buffer and the staging image. Screenshots, compare mode and headless runs keep the old path.
- When the sound device runs dry 3 times in 10 s and no latency was set, latency rises by 20 ms, up to the maximum.
- 99th percentile times in `runner.log` now reach 1000 ms instead of stopping at 100 ms.
- `PS_VK_DEVICE` picks the GPU by index or name.

Screenshots and audio stay byte-identical on NVIDIA.

## PS2 Hardware Fixes Required

These fixes, used by the developer build's emulated path, live in `patches/ps-recomp-parappa2.patch` against `ps-recomp` commit `f2b19bfe247f2da5611dd342209f8622df1d9ab1`:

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
