// The native renderer (Phase 5): the game's drawing calls drawn by the
// host's GPU, without the GS model. Development switch:
//   PS_RENDER=gs       (default) the GS path only; this package does nothing.
//   PS_RENDER=native   scenes in PS_RENDER_NATIVE are drawn natively and
//                      their picture replaces the GS path's on screen;
//                      other scenes stay on the GS path.
//   PS_RENDER=compare  the GS path is shown; the native renderer draws the
//                      native scenes too and writes native_<vblank>.ppm at
//                      each PS_SHOT vblank in a native scene, beside the
//                      GS path's shot_<vblank>.ppm.
//   PS_RENDER_NATIVE=<scene>[,<scene>...]: the native scenes (default: all
//                      that are done: logos,memcheck).
// The hooked functions still run their originals, so what the game sees
// is unchanged; the native side reads only the functions' arguments and
// the game structures they point at (guest_read, counted by kind), never a
// GS packet, register or GS memory. With PS_RENDER=native and
// PS_RENDER_NATIVE=all the DMA/GS library sinks are replaced (sink.odin):
// the game still builds its packets, but nothing reaches the GS path.
package render

import "base:intrinsics"
import "core:fmt"
import "core:strconv"
import "core:strings"
import "ps:core"
import cpu "ps:ps2/cpu"
import gs "ps:ps2/gs"
import host "ps:ps2/host"
import mem "ps:ps2/mem"
import vk "vendor:vulkan"

Mode :: enum {
	Gs,
	Native,
	Compare,
}

Scene :: enum {
	None,
	Logos, // logoDispOne: the start-up logos
	MemCheck, // MenuMemCardCheck: memory card check screen
	Menu3D, // MNScene_Draw + TsMenu_Draw: menu 3D & HUD
	Intro3D, // p3StrDispDs + DrawCtrlMain: attract 3D intro / story scenes
	Title, // MendererCtrlTitleDisp: title screen menderer & noodles
	Stage1, // DrawCtrlMain: Stage 1 gameplay
}

SCENE_NAMES := [Scene]string {
	.None     = "none",
	.Logos    = "logos",
	.MemCheck = "memcheck",
	.Menu3D   = "menu3d",
	.Intro3D  = "intro3d",
	.Title    = "title",
	.Stage1   = "stage1",
}

// Core scene / sprite / double-buffer hook addresses.
LOGO_DISP_ONE :: 0x0011feb0 // logoDispOne(): the logos
MENU_MEMCARD_CHECK :: 0x001231a0 // MenuMemCardCheck(): memory card check
SPR_CLEAR :: 0x0010efd0 // SprClear(): starts the sprite packet
SPR_PACK_SET :: 0x0010f090 // SprPackSet(SPR_DAT*): texture of the next sprites
SPR_SET_COLOR :: 0x0010f1e0 // SprSetColor(r, g, b, a)
SPR_DISP :: 0x0010f3c0 // SprDisp(SPR_PRIM*): one sprite
SPR_FLASH :: 0x0010f140 // SprFlash(): sends the sprite packet
TIM2_LOAD_SET :: 0x00104a90 // Tim2LoadSet(TIM2INFO*)
TIM2_LOAD_SET_X :: 0x00104d28 // Tim2LoadSetX(TIM2INFO*, TIM2INFO*)
SWAP_DBUFF :: 0x00159588 // sceGsSwapDBuffDc(dbuf, id)
SET_HALF_OFFSET :: 0x00159190 // sceGsSetHalfOffset(drawenv, x, y, half)

// The game's frame: 640 x 224 per field, its two display buffers one after
// the other from block 0 (640 * 224 * 4 bytes is 70 pages of 8 KiB).
FRAME_W :: 640
FRAME_H :: 224
FRAME_BLOCKS :: 70 * 32

r: struct {
	mode:         Mode,
	native:       bit_set[Scene],
	scene:        Scene,
	depth:        int, // nesting of the scene's function
	orig:         map[u32]cpu.Func_Proc,
	reads:        map[string]int, // guest_read by kind
	draw_fbp:     Target_Id, // the target the game draws into
	half_y:       f32, // field half-line offset from sceGsSetHalfOffset
	xy_off:       [2]f32, // active XYOFFSET from ChangeDrawArea (default 2048-320, 2048-112)
	scissor:      [4]i32, // active scissor {x, y, w, h} from ChangeDrawArea
	last_shot_vb: int,
	shots:        [dynamic]int,
	// The sprite packet's state as the game set it (SprClear, SprPackSet,
	// SprSetColor, SprDispZABnclr, SprDispAcheck, SprDispAlphaSet).
	spr:          struct {
		tex:      Tex_Key,
		color:    u32,
		on:       bool,
		alpha:    Blend,
		atest:    u32,
		zwrite:   bool,
		rgb_only: bool,
	},
}

// Boot.setup, before the host opens its window: with PS_RENDER=native and
// every scene native (the GS sinks on, sink_enabled), this package presents
// through the host's output layer (host.native_frame, ps2/present) and the
// GS neither draws on the GPU nor presents. Without it (or with the host
// unable to open Vulkan for it), start hooks frame_hook into the GS's frame.
setup :: proc() -> bool {
	configure() or_return
	if sink_enabled() {host.native_frame = frame_hook}
	return true
}

start :: proc() -> bool {
	configure() or_return
	if r.mode == .Gs {return true}
	if host.native_frame != nil && !host.native_on() {
		fmt.eprintln("render: the native renderer needs Vulkan for PS_RENDER=native with every scene; PS_RENDER=gs")
		r.mode = .Gs
		return true
	}
	if host.native_on() && !check_device(max(core.state_scale, 1)) {return false}
	if !wire() {return false}
	// NATIVE_ONLY: the host always presents natively, and no GS is linked.
	when !core.NATIVE_ONLY {
		if !host.native_on() {gs.frame_hook = frame_hook}
	}
	fmt.eprintfln("render: %v, native scenes %v%s", r.mode, r.native, host.native_on() ? ", presented without the GS" : "")
	diag_start()
	return true
}

// PS_RENDER and PS_RENDER_NATIVE, once (setup and start both ask).
@(private)
configure :: proc() -> bool {
	@(static) done, ok: bool
	if done {return ok}
	done = true
	// NATIVE_ONLY (core/flat.odin, -define:NATIVE_ONLY=true): the runtime
	// has no DMA, GIF or VIF to feed the GS, so the only mode is native with
	// every scene (the sinks on); PS_RENDER defaults to it.
	when core.NATIVE_ONLY {
		if v := core.env("RENDER"); v != "" && v != "native" {
			fmt.eprintln("render: this build renders only natively: PS_RENDER=native (or unset), PS_RENDER_NATIVE=all")
			return false
		}
		if v := core.env("RENDER_NATIVE"); v != "" && v != "all" {
			fmt.eprintln("render: this build renders only natively: PS_RENDER_NATIVE=all (or unset)")
			return false
		}
		r.mode = .Native
		host_containers()
		r.native = {.Logos, .MemCheck, .Menu3D, .Intro3D, .Title, .Stage1}
		configure_shots()
		ok = true
		return true
	}
	switch core.env("RENDER") {
	case "", "gs":
		ok = true
		return true
	case "native": r.mode = .Native
	case "compare": r.mode = .Compare
	case:
		fmt.eprintln("render: PS_RENDER is gs, native or compare")
		return false
	}
	host_containers()
	list := core.env("RENDER_NATIVE")
	if list == "" {list = "logos,memcheck"}
	for name in strings.split(list, ",", context.temp_allocator) {
		if name == "all" {
			r.native = {.Logos, .MemCheck, .Menu3D, .Intro3D, .Title, .Stage1}
			continue
		}
		found := false
		for n, s in SCENE_NAMES {
			if n == name && s != .None {r.native += {s}; found = true}
		}
		if !found {
			fmt.eprintln("render: unknown scene", name, "in PS_RENDER_NATIVE")
			return false
		}
	}
	configure_shots()
	ok = true
	return true
}

@(private = "file")
configure_shots :: proc() {
	if v, found := core.env_lookup("SHOT"); found {
		for part in strings.split(v, ",", context.temp_allocator) {
			if n, nok := strconv.parse_int(part); nok {append(&r.shots, n)}
		}
	}
}

// The hooks, once the game's functions are registered (start).
@(private)
wire :: proc() -> bool {
	r.last_shot_vb = -1
	r.xy_off = {2048 - FRAME_W / 2, 2048 - FRAME_H / 2}
	hook_register(LOGO_DISP_ONE, proc() {scene_call(.Logos, LOGO_DISP_ONE)})
	hook_register(MENU_MEMCARD_CHECK, proc() {scene_call(.MemCheck, MENU_MEMCARD_CHECK)})
	hook_register(SPR_CLEAR, hook_spr_clear)
	hook_register(SPR_PACK_SET, hook_spr_pack_set)
	hook_register(SPR_SET_COLOR, hook_spr_set_color)
	hook_register(SPR_DISP, hook_spr_disp)
	hook_register(SPR_FLASH, hook_spr_flash)
	hook_register(TIM2_LOAD_SET, hook_tim2_load_set)
	hook_register(TIM2_LOAD_SET_X, hook_tim2_load_set_x)
	hook_register(SWAP_DBUFF, hook_swap)
	hook_register(SET_HALF_OFFSET, hook_half_offset)
	register_tim2_hooks()
	register_draw2d_hooks()
	register_menu2d_hooks()
	register_model3d_hooks()
	register_effects_hooks()
	register_sink_hooks()
	wipes_init()
	return true
}

// Every container the package keeps, in host memory: the hooks run on the
// game's coroutines, whose context allocator is the emulated heap that save
// states copy and load back, while the containers' headers (package globals)
// and the GPU objects they name are host state that a load leaves alone. A
// container on that heap would come back from a load holding entries from
// before the save (buffers since freed, or heap blocks the restored
// allocator counts as free). Values that own containers of their own
// (Node_Mesh.chunks, Upload.data, the lists in tex_free) set theirs where
// they are made.
@(private)
host_containers :: proc() {
	a := core.long_allocator()
	r.orig = make(map[u32]cpu.Func_Proc, a)
	r.reads = make(map[string]int, a)
	r.shots = make([dynamic]int, a)
	g.pipes = make(map[[4]u8]vk.Pipeline, a)
	g.pipes3d = make(map[[6]u8]vk.Pipeline, a)
	g.verts = make([dynamic]Vert, a)
	g.draws = make([dynamic]Draw, a)
	local_moves = make(map[u32]Local_Move, a)
	m3d.ctx2_queue = make([dynamic]Ctx2_Item, a)
	node_meshes = make(map[u32]Node_Mesh, a)
	uploads = make([dynamic]Upload, a)
	tex_cache = make(map[Tex_Key]Tex, a)
	retired = make(type_of(retired), a)
	tex_retired = make(type_of(tex_retired), a)
	tex_free = make(map[int][dynamic]core.Vk_Buf, a)
}

// This vblank is a PS_SHOT one: the frame being recorded is the picture
// shots_vblank reads back from g.read.
@(private)
shot_due_now :: proc() -> bool {
	if len(r.shots) == 0 {return false}
	vb := host.vblank_count()
	for s in r.shots {if s == vb {return true}}
	return false
}

// Boot.vblank: write due shots at the host vblank count.
vblank :: proc() {
	if r.mode == .Gs {return}
	shots_vblank(host.vblank_count())
	diag_vblank()
}

// Boot.quit: flush any shot due on the final vblank and print the summary.
finish :: proc() {
	if r.mode == .Gs {return}
	shots_vblank(host.vblank_count())
	report()
}

// Whether this frame's draws are kept: a native scene in native or compare
// mode.
@(private)
drawing :: proc() -> bool {return r.mode != .Gs && (r.scene in r.native || (wipes_active() && r.native != {}) || (m3d.mbar_depth > 0 && .Stage1 in r.native))}

@(private)
arg :: proc(n: u32) -> u32 {return u32(cpu.reg(&cpu.state.r, 4 + n).d[0])}

@(private)
farg :: proc(n: u32) -> f32 {return cpu.state.f[12 + n].f}

@(private)
call_orig :: proc(a: u32) {r.orig[a]()}

@(private)
hook_register :: proc(addr: u32, fn: cpu.Func_Proc) {
	r.orig[addr] = cpu.lookup(addr)
	cpu.register(addr, fn)
}

@(private)
scene_call :: proc(s: Scene, a: u32) {
	outer := r.scene
	r.scene = s
	call_orig(a)
	r.scene = outer
}

// Every read of guest memory the native side makes, by what it reads.
@(private)
guest_read :: proc(addr: u32, n: int, what: string) -> []u8 {
	if n <= 0 {return nil}
	r.reads[what] += 1
	return mem.ram_slice((addr >> 28 == 7) ? addr : (addr & 0x1ffffff), u32(n))
}

@(private)
rd16 :: proc(b: []u8, o: int) -> i32 {return i32(i16(u16(b[o]) | u16(b[o + 1]) << 8))}
@(private)
// One range check for the four bytes (the slice), not one per byte: these
// reads run per vertex. The host is little-endian, as the guest is.
rd32 :: #force_inline proc(b: []u8, o: int) -> u32 {return intrinsics.unaligned_load((^u32)(raw_data(b[o:][:4])))}
@(private)
rd64 :: proc(b: []u8, o: int) -> u64 {return u64(rd32(b, o)) | u64(rd32(b, o + 4)) << 32}
@(private)
rdf32 :: proc(b: []u8, o: int) -> f32 {return transmute(f32)rd32(b, o)}

// The summary line at exit.
report :: proc() {
	if r.mode == .Gs {return}
	b := strings.builder_make(context.temp_allocator)
	for k, v in r.reads {fmt.sbprintf(&b, " %s %d", k, v)}
	fmt.eprintfln("render: %d draws, %d missing, %d textures; guest reads by kind:%s", stats.draws, stats.missing, len(tex_cache), strings.to_string(b))
	if stats.mesh3d > 0 {fmt.eprintfln("render: 3D draws without depth export %d%% (%d of %d)", stats.mesh3d_z_fixed * 100 / stats.mesh3d, stats.mesh3d_z_fixed, stats.mesh3d)}
	if gpu_mem.local {fmt.eprintfln("render: device-local buffers peaked at %d MB of %d MB, %d went to system memory", gpu_mem.peak >> 20, gpu_mem.budget >> 20, gpu_mem.spilled)}
	stage_report()
	sink_report()
	diag_report()
}

// ------------------------------------------------------------ core hooks

// SprClear: the sprite packet starts with RGBAQ 128,128,128,128, depth
// always, clamp (observed in the function's constants).
@(private)
hook_spr_clear :: proc() {
	if drawing() {
		r.spr = {color = 0x80808080, on = true, alpha = .Lerp_As}
	}
	call_orig(SPR_CLEAR)
}

// SprPackSet(SPR_DAT*): TEX0 and TEX1 values stored in the game's sprite
// data (+0, +8) and TEXA from its register word (+0x10): a material in the
// data, converted at the call.
@(private)
hook_spr_pack_set :: proc() {
	if drawing() {
		d := guest_read(arg(0), 0x18, "spr_dat")
		r.spr.tex = tex_key(rd64(d, 0), rd64(d, 8), rd32(d, 0x10))
	}
	call_orig(SPR_PACK_SET)
}

@(private)
hook_spr_set_color :: proc() {
	if drawing() {r.spr.color = arg(0) & 0xff | (arg(1) & 0xff) << 8 | (arg(2) & 0xff) << 16 | (arg(3) & 0xff) << 24}
	call_orig(SPR_SET_COLOR)
}

// SprDisp(SPR_PRIM*): the sprite from its centre x, y (12.4, 2048 at the
// screen's top left plus the frame's offset), scale (256 is 1.0 in x,
// the field halves y), texel rectangle u, v, w, h.
@(private)
hook_spr_disp :: proc() {
	if drawing() && r.spr.on {
		emit_spr_prim(arg(0), .Opaque)
	}
	call_orig(SPR_DISP)
}

@(private)
emit_spr_prim :: proc(ptr: u32, blend: Blend) {
	p := guest_read(ptr, 0x10, "spr_prim")
	x, y, sx, sy := rd16(p, 0), rd16(p, 2), rd16(p, 4), rd16(p, 6)
	u, v, w, h := rd16(p, 8), rd16(p, 0xa), rd16(p, 0xc), rd16(p, 0xe)
	hw_ := ((w * sx) / 2) >> 4
	hh := ((h * sy) / 2) >> 4
	x0, y0 := x * 16 - hw_, y * 16 - hh
	x1, y1 := x * 16 + hw_, y * 16 + hh
	m := Material {
		tex      = r.spr.tex,
		tme      = true,
		fst      = true,
		blend    = blend,
		atest    = r.spr.atest,
		zwrite   = r.spr.zwrite,
		rgb_only = r.spr.rgb_only,
		wrap     = 5, // WMS=1, WMT=1 (CLAMP)
		scissor  = r.scissor,
	}
	sprite(m, screen_xy(x0, y0), screen_xy(x1, y1), {f32(u + 1), f32(v + 1)}, {f32(u + w - 1), f32(v + h - 1)}, r.spr.color)
}

@(private)
hook_spr_flash :: proc() {
	call_orig(SPR_FLASH)
	if drawing() {r.spr.on = false}
}

// Tim2LoadSet(TIM2INFO*): a TIM2 picture's pixels and CLUT go to the
// sparse asset block store, keyed by TBP0 and CBP of its own TEX0.
@(private)
hook_tim2_load_set :: proc() {
	if r.mode != .Gs {tim2_store(arg(0), arg(0))}
	call_orig(TIM2_LOAD_SET)
}

// Tim2LoadSetX(info, infoX): infoX's pixels and CLUT at info's addresses.
@(private)
hook_tim2_load_set_x :: proc() {
	if r.mode != .Gs {tim2_store(arg(0), arg(1))}
	call_orig(TIM2_LOAD_SET_X)
}

// sceGsSwapDBuffDc(dbuf, id): the game swaps its buffers; id & 1 == 0
// displays buffer 0 and draws into buffer 1 (FRAME_BLOCKS), id & 1 == 1
// displays buffer 1 and draws into buffer 0, clearing the draw buffer.
@(private)
hook_swap :: proc() {
	if r.mode != .Gs {
		r.draw_fbp = display_target(arg(1))
		// The env this puts carries the field's half line (sceGsSetHalfOffset just before).
		r.xy_off = {2048 - FRAME_W / 2, 2048 - FRAME_H / 2 + r.half_y}
		r.scissor = {}
		clear(r.draw_fbp)
		mark_fbp_native(r.draw_fbp, drawing())
	}
	call_orig(SWAP_DBUFF)
}

// sceGsSetHalfOffset(drawenv, x, y, half): field half-line Y offset.
@(private)
hook_half_offset :: proc() {
	if r.mode != .Gs {r.half_y = (arg(3) & 0xffff) != 0 ? 0.5 : 0}
	call_orig(SET_HALF_OFFSET)
}

// A sprite's corner from the GS's 12.4 window coordinates: the game's
// draw environments put the frame's top left at 2048 - 320, 2048 - 112.
@(private)
screen_xy :: proc(x, y: i32) -> [2]f32 {
	return {f32(x) / 16 - (2048 - FRAME_W / 2), f32(y) / 16 - (2048 - FRAME_H / 2) - half_line()}
}

// The half-line Y offset of the active draw env's XYOFFSET: the frame's env
// on odd fields, none for the offscreen envs (whole-pixel offsets).
@(private)
half_line :: proc() -> f32 {
	return r.xy_off.y - f32(i32(r.xy_off.y))
}
