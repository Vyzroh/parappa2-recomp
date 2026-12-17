package render

// Stage 5d wipes, wave distortion, and subtitle hooks (10 addresses):
// - Wipes (6): WipeLoadInDisp, WipeLoadInDispNR, WipeLoadOutDispNR,
//   WipeLoadOutDisp, WipeLoadInDispSame, WipeBoxyInDisp. These run as
//   blocking frame loops between scenes (outside MNScene_Draw / DrawCtrlMain),
//   so we activate scene_call when any native scene is enabled so their
//   PrSceneObject::Render / SprDispAlp / DrawVramClear calls render natively.
// - Wave distortion (2): UG_WaveDisp, CG_WaveDisp — sinusoidal strip quads
//   sampling the offscreen/display target via use_target = true.
// - Subtitles (2): SubtCtrlPrint, SubtCtrlPrintBoxyWipe — f_0010fbf0 writes
//   raw GIF glyph sprites bypassing Pk*; we emit native sprite() calls from
//   the parsed line/glyph buffers after call_orig.

import "core:math"
import cpu "ps:ps2/cpu"

// Wipes (p00)
WIPE_LOAD_IN_DISP      :: 0x0011d128 // WipeLoadInDisp()
WIPE_LOAD_IN_DISP_NR   :: 0x0011d298 // WipeLoadInDispNR()
WIPE_LOAD_OUT_DISP_NR  :: 0x0011d428 // WipeLoadOutDispNR()
WIPE_LOAD_OUT_DISP     :: 0x0011d5c0 // WipeLoadOutDisp()
WIPE_LOAD_IN_DISP_SAME :: 0x0011d778 // WipeLoadInDispSame()
WIPE_BOXY_IN_DISP      :: 0x0011e5a8 // WipeBoxyInDisp(f32, f32)

// Wave distortion (p02)
UG_WAVE_DISP :: 0x00154ff0 // UG_WaveDisp(WAVE_STR*, sceGsFrame*, pkt*)
CG_WAVE_DISP :: 0x001552e8 // CG_WaveDisp(WAVE_STR*, sceGsFrame*)

// Subtitles (p00)
SUBT_CTRL_PRINT           :: 0x00110008 // SubtCtrlPrint(table, idx, time, lang)
SUBT_CTRL_PRINT_BOXY_WIPE :: 0x00110460 // SubtCtrlPrintBoxyWipe(table, idx, time, lang, ?)
SUBT_TAP_PRINT            :: 0x001100d0 // SubtTapPrint(msg, lang): in-stage rhythm subtitles
CMN_GIF_FLUSH             :: 0x00103938 // CmnGifFlush(): sends the queued common packets

// Subtitle globals populated by f_0010fbf0 in p00
@(private) SUBT_LINE_BUF  :: u32(0x01c5bbb0) // 16 * {count: i32, width: i32}
@(private) SUBT_GLYPH_BUF :: u32(0x01c5bc30) // array of glyph pointers (u32)
@(private) SUBT_TEX0_TBL  :: u32(0x00192810) // u64 TEX0[3] indexed by box_flag
@(private) SUBT_PKT       :: u32(0x01c5bba0) // the subtitle sceGifPacket (+4: buffer start)
@(private) CMN_GIF_QUEUE  :: u32(0x003c7e50) // {u32 buffer, i32 priority}[64], count at gp-0x75d4

wipes_init :: proc() {
	hook_register(WIPE_LOAD_IN_DISP, proc() {wipe_scene_call(WIPE_LOAD_IN_DISP)})
	hook_register(WIPE_LOAD_IN_DISP_NR, proc() {wipe_scene_call(WIPE_LOAD_IN_DISP_NR)})
	hook_register(WIPE_LOAD_OUT_DISP_NR, proc() {wipe_scene_call(WIPE_LOAD_OUT_DISP_NR)})
	hook_register(WIPE_LOAD_OUT_DISP, proc() {wipe_scene_call(WIPE_LOAD_OUT_DISP)})
	hook_register(WIPE_LOAD_IN_DISP_SAME, proc() {wipe_scene_call(WIPE_LOAD_IN_DISP_SAME)})
	hook_register(WIPE_BOXY_IN_DISP, proc() {wipe_scene_call(WIPE_BOXY_IN_DISP)})

	hook_register(UG_WAVE_DISP, hook_ug_wave_disp)
	hook_register(CG_WAVE_DISP, hook_cg_wave_disp)

	hook_register(SUBT_CTRL_PRINT, hook_subt_ctrl_print)
	hook_register(SUBT_CTRL_PRINT_BOXY_WIPE, hook_subt_ctrl_print_boxy_wipe)
	hook_register(SUBT_TAP_PRINT, hook_subt_tap_print)
	hook_register(CMN_GIF_FLUSH, hook_cmn_gif_flush)
}

// ------------------------------------------------------------ wipes

@(private)
wipe_depth: int

wipes_active :: proc() -> bool {
	return wipe_depth > 0
}

// Wipes run as blocking coroutine loops on their own EE thread, yielding
// via f_001017f0(1) while MNScene_Draw / DrawCtrlMain may run and reset
// r.scene = .None on return. Keep wipe_depth > 0 across the full loop and
// promote r.scene via scene_call when r.scene == .None.
@(private)
wipe_scene_call :: proc(addr: u32) {
	wipe_depth += 1
	defer wipe_depth -= 1
	if r.scene != .None {
		call_orig(addr)
		return
	}
	for s in Scene {
		if s != .None && s in r.native {
			scene_call(s, addr)
			return
		}
	}
	call_orig(addr)
}

// ------------------------------------------------------------ wave distortion

@(private)
in_cg_wave: int

@(private)
hook_ug_wave_disp :: proc() {
	if drawing() && in_cg_wave == 0 {
		emit_wave_strips(arg(0), arg(1))
	}
	call_orig(UG_WAVE_DISP)
}

@(private)
hook_cg_wave_disp :: proc() {
	if drawing() {
		if title_state.awful_pending {
			title_state.awful_pending = false
			emit_awful_bg_quad(title_state.awful_frame)
		}
		emit_wave_strips(arg(0), arg(1))
	}
	in_cg_wave += 1
	call_orig(CG_WAVE_DISP)
	in_cg_wave -= 1
}

// Reproduces UG_WaveDisp (0x154ff0) exactly:
//   +0x08/+0x0a: screen XYZ2 start (ox, oy) in 2048-centered pixels
//   +0x0c/+0x0e: strip size (sw, sh)
//   +0x10/+0x12: screen XYZ2 step (dx, dy)
//   +0x14/+0x16: texture UV start (u0, v0)
//   +0x18/+0x1a: texture UV step (du, dv)
//   sin(phase)*amp + amp shifts UV (not XY), with UV span shrunk by 2*int(amp).
// Batched into one Draw so snapshot_target_tex runs once per call instead of n times.
@(private)
emit_wave_strips :: proc(wave_addr, frame_addr: u32) {
	if wave_addr == 0 || frame_addr == 0 {return}
	w := guest_read(wave_addr, 0x2c, "wave_str")
	if w == nil {return}
	n := i32(rd32(w, 0x04))
	if n <= 0 {return}

	f := guest_read(frame_addr, 8, "wave_frame")
	if f == nil {return}
	src_fbp := target_of_frame(rd64(f, 0))

	dir := i32(rd32(w, 0x00))
	ox := rd16(w, 0x08)
	oy := rd16(w, 0x0a)
	sw := rd16(w, 0x0c)
	sh := rd16(w, 0x0e)
	dx := rd16(w, 0x10)
	dy := rd16(w, 0x12)
	u0 := rd16(w, 0x14)
	v0 := rd16(w, 0x16)
	du := rd16(w, 0x18)
	dv := rd16(w, 0x1a)
	amp := rdf32(w, 0x1c)
	dphase := rdf32(w, 0x20)
	phase := rdf32(w, 0x28)

	uv_w := sw
	uv_h := sh
	if dir == 0 {
		uv_w -= i32(amp) * 2
	} else {
		uv_h -= i32(amp) * 2
	}

	prev_fbp := r.draw_fbp
	r.draw_fbp = src_fbp
	m := Material{
		tme        = true,
		fst        = true,
		tex        = {bilinear = false, tcc = 0, tfx = 0},
		blend      = .Opaque,
		ztest      = .Always,
		zwrite     = false,
		use_target = true,
		src_fbp    = src_fbp,
		wrap       = 0,
		scissor    = m3d.scene_scissor,
	}

	first := len(g.verts)
	for i in 0 ..< n {
		off16 := i32((math.sin(phase) * amp + amp) * 16.0)
		wx := f32(dir == 0 ? off16 : 0) / 16.0
		wy := f32(dir != 0 ? off16 : 0) / 16.0

		p0 := screen_xy((ox + dx * i) << 4, (oy + dy * i) << 4)
		p1 := screen_xy((ox + dx * i + sw) << 4, (oy + dy * i + sh) << 4)

		su0 := f32(u0 + du * i) + wx
		sv0 := f32(v0 + dv * i) + wy
		su1 := f32(u0 + du * i + uv_w) + wx
		sv1 := f32(v0 + dv * i + uv_h) + wy

		v0v := Vert{p = {p0.x, p0.y}, z = 0, q = 1, st = {su0, sv0}, c = 0x80808080}
		v1v := Vert{p = {p1.x, p0.y}, z = 0, q = 1, st = {su1, sv0}, c = 0x80808080}
		v2v := Vert{p = {p0.x, p1.y}, z = 0, q = 1, st = {su0, sv1}, c = 0x80808080}
		v3v := Vert{p = {p1.x, p1.y}, z = 0, q = 1, st = {su1, sv1}, c = 0x80808080}
		append(&g.verts, v0v, v1v, v2v, v1v, v3v, v2v)
		phase += dphase
	}
	append(&g.draws, Draw{
		kind  = .Tri,
		fbp   = r.draw_fbp,
		mat   = m,
		tsize = {TARGET_TEX_W, TARGET_TEX_H},
		first = first,
		count = int(n) * 6,
	})
	mark_fbp_native(r.draw_fbp, true)
	touch_target(r.draw_fbp)
	stats.draws += 1
	r.draw_fbp = prev_fbp
}

// ------------------------------------------------------------ subtitles

@(private)
subt_drawing :: proc() -> bool {
	return drawing() || (r.mode != .Gs && (.Intro3D in r.native || .Stage1 in r.native))
}

// SubtCtrlPrint and SubtTapPrint both end in SubtFlash, which only queues the
// one subtitle packet (CmnGifCloseCmnPk(SUBT_PKT, 9)); each SubtClear reopens
// that same buffer. So the GS draws only the frame's last print, once per
// queue entry, when CmnGifFlush sends the queue. The last print is recorded
// here and drawn from the line/glyph buffers at the flush.
@(private)
subt_pending: struct {
	on:        bool,
	x, y:      i32,
	box_flag:  u32,
	max_lines: int,
}

@(private)
subt_record :: proc(box_flag: u32, max_lines: int) {
	gp := u32(cpu.state.r.slot[28].d[0])
	pos := guest_read(gp - 0x7a78, 8, "subt_pos")
	if pos == nil {return}
	subt_pending = {true, i32(rd32(pos, 0)), i32(rd32(pos, 4)), box_flag, max_lines}
}

@(private)
hook_subt_ctrl_print :: proc() {
	table := arg(0)
	idx   := arg(1)
	time  := arg(2)
	lang  := arg(3)

	active := subt_drawing() && has_active_subt(table, idx, time)
	call_orig(SUBT_CTRL_PRINT)
	if active {subt_record(u32(lang == 1 ? 1 : 0), 16)}
}

// CmnGifFlush (0x103938): sorts the queue at 0x3c7e50 ({packet, priority}
// x 64, ended by a 0 packet) by priority with the swaps at 0x103970..0x103a3c
// and sends it in that order. The natively kept packets (the subtitle, the
// lesson title) are drawn at their entries in the same order.
@(private)
hook_cmn_gif_flush :: proc() {
	if (subt_pending.on || lesson_pending.on) && r.mode != .Gs {
		gp := u32(cpu.state.r.slot[28].d[0])
		n := i32(rd32(guest_read(gp - 0x75d4, 4, "cmn_gif_queue"), 0))
		if n > 0 && n <= 64 {
			raw := guest_read(CMN_GIF_QUEUE, 64 * 8, "cmn_gif_queue")
			q: [64][2]i32
			for k in 0 ..< 64 {q[k] = {i32(rd32(raw, k * 8)), i32(rd32(raw, k * 8 + 4))}}
			for i := 0; i < 63 && q[i][0] != 0; i += 1 {
				for j := i + 1; j < 64 && q[j][0] != 0; j += 1 {
					if q[j][1] < q[i][1] {q[i], q[j] = q[j], q[i]}
				}
			}
			subt_buf := rd32(guest_read(SUBT_PKT + 4, 4, "subt_pkt"), 0)
			for k in 0 ..< 64 {
				e := u32(q[k][0])
				if e == 0 {break}
				if subt_pending.on && e == subt_buf {
					emit_subt_glyphs(subt_pending.x, subt_pending.y, subt_pending.box_flag, subt_pending.max_lines)
				}
				if lesson_pending.on && e == lesson_pending.buf {emit_lesson()}
			}
			subt_pending.on = false
			lesson_pending.on = false
		}
	}
	call_orig(CMN_GIF_FLUSH)
}

@(private)
hook_subt_ctrl_print_boxy_wipe :: proc() {
	table := arg(0)
	idx   := arg(1)
	time  := arg(2)
	lang  := arg(3)

	active := subt_drawing() && has_active_subt(table, idx, time)
	call_orig(SUBT_CTRL_PRINT_BOXY_WIPE)
	if !active {return}

	box_flag := u32(lang == 1 ? 2 : 0)
	emit_subt_glyphs(0x800, 0x84a, box_flag)
}

// SubtTapPrint(msg, lang): skipped when msg is null or empty; otherwise
// SubtClear, then SubtMsgPrint(msg, *(gp-0x7a78), *(gp-0x7a74), lang == 1,
// 2 lines at most) and SubtFlash.
@(private)
hook_subt_tap_print :: proc() {
	msg := arg(0)
	lang := arg(1)
	active := false
	if subt_drawing() && msg != 0 {
		b := guest_read(msg, 1, "subt_msg")
		active = len(b) == 1 && b[0] != 0
	}
	call_orig(SUBT_TAP_PRINT)
	if active {subt_record(u32(lang == 1 ? 1 : 0), 2)}
}

@(private)
has_active_subt :: proc(table, idx, time: u32) -> bool {
	if table == 0 {return false}
	hdr := guest_read(table + idx * 8, 8, "subt_hdr")
	if hdr == nil {return false}
	count := i32(rd32(hdr, 0))
	arr   := rd32(hdr, 4)
	if count <= 0 || arr == 0 {return false}
	for i in 0 ..< count {
		item := guest_read(arr + u32(i) * 16, 8, "subt_item")
		if item == nil {break}
		start := rd32(item, 0)
		end   := rd32(item, 4)
		if time >= start && time < end {return true}
	}
	return false
}

@(private)
emit_subt_glyphs :: proc(x_center, y_center: i32, box_flag: u32, max_lines := 16) {
	off := r.xy_off
	tex_b := guest_read(SUBT_TEX0_TBL + box_flag * 8, 8, "subt_tex0")
	if tex_b == nil {return}
	tex0 := rd64(tex_b, 0)
	if tex0 == 0 {return}

	lines := guest_read(SUBT_LINE_BUF, 16 * 8, "subt_lines")
	if lines == nil {return}

	m := Material{
		tex    = tex_key(tex0, 0x240, 0x00808000), // SubtClear 0x10fb08 sets TEX1_1=0x240 (MMAG=0 nearest)
		tme    = true,
		fst    = true,
		blend  = .Lerp_As,
		atest  = 0xd,
		ztest  = .Off,
		zwrite = false,
	}

	glyph_idx := 0
	for line in 0 ..< max_lines {
		cnt := i32(rd32(lines, line * 8))
		if cnt <= 0 {continue}
		width := i32(rd32(lines, line * 8 + 4))

		cur_x := x_center - (width / 2)
		cur_y := y_center + i32(line) * 0xd

		ptrs := guest_read(SUBT_GLYPH_BUF + u32(glyph_idx) * 4, int(cnt) * 4, "subt_gptr")
		if ptrs == nil {break}
		for j in 0 ..< int(cnt) {
			g_addr := rd32(ptrs, j * 4)
			glyph_idx += 1
			if g_addr == 0 {continue}
			g := guest_read(g_addr, 10, "subt_glyph")
			if g == nil {continue}

			u0 := u32(rd16(g, 0)) & 0xffff
			v0 := u32(rd16(g, 2)) & 0xffff
			gw := u32(rd16(g, 4)) & 0xffff
			gh := u32(rd16(g, 6)) & 0xffff
			ox := i32(i8(g[8]))
			oy := i32(i8(g[9]))

			x0 := f32(cur_x + ox) - off.x
			y0 := f32(cur_y + (oy / 2)) - off.y
			x1 := f32(cur_x + ox + i32(gw)) - off.x
			y1 := f32(cur_y + ((i32(gh) + oy) / 2)) - off.y

			sprite(m, {x0, y0}, {x1, y1}, {f32(u0), f32(v0)}, {f32(u0 + gw), f32(v0 + gh)}, 0x80808080)
			cur_x += i32(gw)
		}
	}
}
