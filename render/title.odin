package render

// Stage 5d Title screen effects: AwfulBackground, Menderer procedural texture,
// AlphaModulation, and Noodle strips (disassembled from 0x150b10..0x154340).

import "core:math"
import "ps:core"
import cpu "ps:ps2/cpu"

@(private)
title_state: struct {
	awful_pending:    bool,
	awful_frame:      u64,
	menderer_tex_fbp: Target_Id,
	menderer_tex_set: bool,
	menderer_pending: bool,
	menderer_cfg:     [5 * 0xf0]u8,
	alpha_bufs:       [RING]core.Vk_Buf,
	alpha_ring:       int,
}

// Emits the rotated repeating swirl quad of PrDrawAwfulBackground (0x153910)
// using the exact 12.4 UV math at 0x153a40..0x153cc4 and packet 0x377ff0.
// Called after Tim2LoadPicture has uploaded the swirl texture/CLUT and written
// *(hdr + 0x18), and immediately before WaveCtrlDisp / CG_WaveDisp runs.
@(private)
emit_awful_bg_quad :: proc(frame: u64) {
	gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
	hdr_b := guest_read(gp - 0x741c, 4, "awful_hdr")
	if len(hdr_b) < 4 {return}
	hdr_addr := rd32(hdr_b, 0)
	if hdr_addr == 0 {return}
	t0_b := guest_read(hdr_addr + 0x18, 8, "awful_tex0")
	al_b := guest_read(gp - 0x76bc, 4, "awful_alpha")
	th_b := guest_read(gp - 0x7670, 4, "awful_theta")
	if len(t0_b) < 8 || len(al_b) < 4 || len(th_b) < 4 {return}

	tex0 := rd64(t0_b, 0)
	dst_fbp := target_of_frame(frame)
	alpha_f := rdf32(al_b, 0)
	fix_u := alpha_f > 0 ? u32(alpha_f * 128.0) : 0
	fix := u8(min(fix_u, 255))

	// Exact rotation matrix M = [[cos(-t), sin(-t)], [-sin(-t), cos(-t)]]
	// applied to (2730, 2048) and (-2730, 2048) in 1/16-texel units, centered
	// at (8192, 8192) = (512.0, 512.0) texels (0x153a40..0x153cc4).
	theta := -rdf32(th_b, 0)
	cs, sn := math.cos(theta), math.sin(theta)
	v0x := cs * 2730.0 + sn * 2048.0
	v0y := -sn * 2730.0 + cs * 2048.0
	v1x := cs * (-2730.0) + sn * 2048.0
	v1y := -sn * (-2730.0) + cs * 2048.0

	f16 :: proc(x: f32) -> f32 {
		return f32(x > 0 ? u32(x) : 0) / 16.0
	}
	uvs := [4][2]f32 {
		{f16(v0x + 8192.0), f16(v0y + 8192.0)}, // (0, 0)
		{f16(v1x + 8192.0), f16(v1y + 8192.0)}, // (640, 0)
		{f16(8192.0 - v1x), f16(8192.0 - v1y)}, // (0, 224)
		{f16(8192.0 - v0x), f16(8192.0 - v0y)}, // (640, 224)
	}

	p0 := screen_xy(0x6c00, 0x7900)
	p1 := screen_xy(0x9400, 0x8700)

	prev_fbp := r.draw_fbp
	r.draw_fbp = dst_fbp
	m := Material {
		tme     = true,
		fst     = true,
		tex     = tex_key(tex0, 0x60, 0x00800000),
		blend   = .Lerp_Fix,
		fix     = fix,
		ztest   = .Always,
		zwrite  = false,
		wrap    = 0, // REPEAT
		scissor = m3d.scene_scissor,
	}
	quad(m, {{p0.x, p0.y}, {p1.x, p0.y}, {p0.x, p1.y}, {p1.x, p1.y}}, uvs, {0x80ffffff, 0x80ffffff, 0x80ffffff, 0x80ffffff})
	r.draw_fbp = prev_fbp
}

// Host port of VU1 MENDERER_CREATE_TEXTURE (0x15d8), called after
// CreateMendererTexture (0x1531c0) has updated the 5 strip configs at
// 0x01c765f0 + s*0xf0. Renders 5 animated 256x16 strips into work_fbp
// (y = 0..79) from the static 256x16 base TIM2 texture in TEX0_1.
//
// CreateMendererTexture only starts the VIF1 DMA (0x1533d0..0x1533f4, no
// wait); the strips reach the GS when VU1 has run the job, and the game syncs
// on it in PrWaitMendererTexture (0x1534e8, sceGsSyncPath). Work the game
// queues on the GIF meanwhile lands first: in gameplay DrawScenectrlReq
// (0x1150ec) clears work buffer 1 with DrawVramClear right after the call.
// So the config is kept here and the strips are drawn when their first
// reader (emit_noodle_strips) runs, or before the next texture is queued.
@(private)
emit_menderer_texture :: proc() {
	raw := guest_read(0x01c765f0, 5 * 0xf0, "menderer_tex_cfg")
	if len(raw) < 5 * 0xf0 {return}
	tex0 := rd64(raw, 0xc0)
	if tex0 == 0 {return}
	flush_menderer_texture()
	copy(title_state.menderer_cfg[:], raw)
	title_state.menderer_tex_fbp = target_of_frame(rd64(raw, 0x60))
	title_state.menderer_tex_set = true
	title_state.menderer_pending = true
}

// The menderer texture after PrWaitMendererTexture's move: rows 16..95 of
// the 256 x 128 CT32 picture at dbp (TBW 4) take the strips as the GS draws
// them into the work frame (one sprite per column, STQ, T from T0 at the top
// row to T0 + 1 at the bottom, the base texture's TEX1 0x60 bilinear with
// region clamp 0..255 x 0..15, colour 0x80808080, attributes taken at the
// pixel's own coordinates); the other rows keep what was there.
@(private)
store_menderer_copy :: proc(dbp: u32) {
	raw := guest_read(0x01c765f0, 5 * 0xf0, "menderer_tex_cfg")
	if len(raw) < 5 * 0xf0 {return}
	tex0 := rd64(raw, 0xc0)
	if tex0 == 0 {return}
	base, ok := tex_resolve(tex_key(tex0, 0x60, 0x00800000))
	if !ok {return}
	bw, bh := base.w, base.h
	bt := ([^]u32)(base.buf.ptr)[:bw * bh]
	tcc := (tex0 >> 34) & 1 != 0
	W, H :: 256, 128
	px := make([]u32, W * H, context.temp_allocator)
	if dt, dok := tex_resolve(tex_key(u64(dbp) | 4 << 14 | 8 << 26 | 7 << 30, 0, 0)); dok && dt.w == W && dt.h == H {
		copy(px, ([^]u32)(dt.buf.ptr)[:W * H])
	}
	// The GS's bilinear filter with 4-bit weights. In integers it is exact:
	// with weights k/16 every step of the float form (lerp along U, then V)
	// is a multiple of 1/256 below 256, so 256 * c is the integer below and
	// truncating c is >> 8. The U side depends on x only.
	cx := min(255, bw - 1)
	cy := min(15, bh - 1)
	iu0, iu1, ku: [256]int
	for x in 0 ..< 256 {
		u := f32(x) / 256 * f32(bw) - 0.5
		fu := math.floor(u)
		iu0[x], iu1[x] = clamp(int(fu), 0, cx), clamp(int(fu) + 1, 0, cx)
		ku[x] = int(math.floor((u - fu) * 16))
	}
	// Every index is in range: iu*, the row clamps and x < 256 keep reads in
	// bt (bw * bh), and 16 <= 16 + y < 96 keeps writes in px.
	#no_bounds_check for s in 0 ..< 5 {
		ts: [256]f32
		y0, sok := menderer_strip_t(raw, s, &ts)
		if !sok {continue}
		for k in 0 ..< 16 {
			y := int(y0) + k
			if y < 0 || y >= 80 {continue}
			row := px[(16 + y) * W:][:W]
			for x in 0 ..< 256 {
				v := (ts[x] + f32(k) / 16) * f32(bh) - 0.5
				fv := math.floor(v)
				iv := int(fv)
				kv := int(math.floor((v - fv) * 16))
				r0, r1 := clamp(iv, 0, cy) * bw, clamp(iv + 1, 0, cy) * bw
				p00, p10 := bt[r0 + iu0[x]], bt[r0 + iu1[x]]
				p01, p11 := bt[r1 + iu0[x]], bt[r1 + iu1[x]]
				wu := ku[x]
				out: u32
				for sh in u32(0) ..< 4 {
					sh := sh * 8
					c00, c10 := int((p00 >> sh) & 0xff), int((p10 >> sh) & 0xff)
					c01, c11 := int((p01 >> sh) & 0xff), int((p11 >> sh) & 0xff)
					t16 := c00 * 16 + (c10 - c00) * wu
					b16 := c01 * 16 + (c11 - c01) * wu
					out |= u32((t16 * 16 + (b16 - t16) * kv) >> 8) << sh
				}
				if !tcc {out = out & 0xffffff | 0x80 << 24}
				row[x] = out
			}
		}
	}
	// Only rows 0..95 (three CT32 page rows) are stored: the strips write
	// rows 16..95, and the page row after them holds other pictures (Stage 8's
	// lyric font at dbp + 0x180), which an upload over all 128 rows would mark
	// stale every frame and so decode again every frame.
	ROWS :: 96
	store_rect(0, dbp, 4, W, ROWS, ([^]u8)(raw_data(px))[:W * ROWS * 4])
}

// Strip s of the menderer config: its top row and, per column x, the T its
// 16 rows start at (they end at T + 1); false for a strip with no amplitude.
@(private)
menderer_strip_t :: proc(raw: []u8, s: int, t: ^[256]f32) -> (y0: f32, ok: bool) {
	two_pi := f32(6.2831855)
	so := s * 0xf0
	amp := [3]f32{rdf32(raw, so + 0x00), rdf32(raw, so + 0x04), rdf32(raw, so + 0x08)}
	freq := [3]f32{rdf32(raw, so + 0x10), rdf32(raw, so + 0x14), rdf32(raw, so + 0x18)}
	spd := [3]f32{rdf32(raw, so + 0x20), rdf32(raw, so + 0x24), rdf32(raw, so + 0x28)}
	ph := [3]f32{rdf32(raw, so + 0x30), rdf32(raw, so + 0x34), rdf32(raw, so + 0x38)}
	tt := [3]f32{rdf32(raw, so + 0x40), rdf32(raw, so + 0x44), rdf32(raw, so + 0x48)}
	y0 = rdf32(raw, so + 0x4c)

	sum := amp[0] + amp[1] + amp[2]
	if sum == 0 {return}
	sc := f32(0.2734375) / sum
	a := [3]f32{amp[0] * sc, amp[1] * sc, amp[2] * sc}
	d_ang := [3]f32{freq[0] * two_pi / 256.0, freq[1] * two_pi / 256.0, freq[2] * two_pi / 256.0}
	ang := [3]f32 {
		spd[0] * two_pi * tt[0] + ph[0] * two_pi,
		spd[1] * two_pi * tt[1] + ph[1] * two_pi,
		spd[2] * two_pi * tt[2] + ph[2] * two_pi,
	}
	for x in 0 ..< 256 {
		t[x] = a[0] * math.sin(ang[0]) + a[1] * math.sin(ang[1]) + a[2] * math.sin(ang[2])
		ang[0] += d_ang[0]
		ang[1] += d_ang[1]
		ang[2] += d_ang[2]
	}
	return y0, true
}

@(private)
flush_menderer_texture :: proc() {
	if !title_state.menderer_pending {return}
	title_state.menderer_pending = false
	raw := title_state.menderer_cfg[:]
	tex0 := rd64(raw, 0xc0)
	work_fbp := title_state.menderer_tex_fbp

	prev_fbp := r.draw_fbp
	r.draw_fbp = work_fbp
	tk := tex_key(tex0, 0x60, 0x00800000)
	// Vertex alpha 0x80 keeps the texture's PS2 alpha; target reads in
	// DrawNoodleStripChunk convert the stored alpha back to the PS2 scale.
	m := Material {
		tme     = true,
		fst     = false, // STQ (PRIM=0x1e)
		tex     = tk,
		blend   = .Opaque,
		ztest   = .Off,
		zwrite  = false,
		wrap    = 0xa, // REGION_CLAMP [0..255] x [0..15]
		region  = {0, 255, 0, 15},
		scissor = {0, 0, 256, 80},
	}

	first := len(g.verts)
	for s in 0 ..< 5 {
		ts: [256]f32
		y0, ok := menderer_strip_t(raw, s, &ts)
		if !ok {continue}
		y1 := y0 + 16.0
		for x in 0 ..< 256 {
			t0 := ts[x]
			t1 := t0 + 1.0

			x0 := f32(x)
			x1 := f32(x + 1)
			s0 := x0 / 256.0
			s1 := x1 / 256.0
			col := u32(0x80808080)
			v0 := Vert{p = {x0, y0}, z = 0, q = 1, st = {s0, t0}, c = col}
			v1 := Vert{p = {x1, y0}, z = 0, q = 1, st = {s1, t0}, c = col}
			v2 := Vert{p = {x0, y1}, z = 0, q = 1, st = {s0, t1}, c = col}
			v3 := Vert{p = {x1, y1}, z = 0, q = 1, st = {s1, t1}, c = col}
			append(&g.verts, v0, v1, v2, v1, v3, v2)
		}
	}
	cnt := len(g.verts) - first
	if cnt > 0 {
		tex, ok := tex_resolve(tk)
		if ok {
			append(&g.draws, Draw {
				kind  = .Tri,
				fbp   = r.draw_fbp,
				mat   = m,
				tex   = tex.buf.addr,
				tsize = {i32(tex.w), i32(tex.h)},
				first = first,
				count = cnt,
			})
			mark_fbp_native(r.draw_fbp, true)
			touch_target(r.draw_fbp)
			stats.draws += 1
		}
	}
	r.draw_fbp = prev_fbp
}

// Host port of VU1 MENDERER_DRAW_MESH (0x1a90) + bilinear alpha-only upscale
// from PrCreateAlphaModulation (0x154058) and static packet 0x3782b0.
@(private)
emit_alpha_modulation :: proc() {
	gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
	fb_b := guest_read(gp - 0x7680, 4, "alpha_mod_fbp")
	vu_b := guest_read(0x00378170, 0x100, "alpha_mod_vu")
	if len(fb_b) < 4 || len(vu_b) < 0x100 {return}
	dst_fbp := target_of_pages(rd32(fb_b, 0))

	bx, by, kk, ww: [8]f32
	for i in 0 ..< 4 {
		o := i * 4
		k0 := rdf32(vu_b, 0x10 + o)
		k1 := rdf32(vu_b, 0x20 + o)
		ang0 := rdf32(vu_b, 0x30 + o)
		ang1 := rdf32(vu_b, 0x40 + o)
		cx0 := rdf32(vu_b, 0x50 + o)
		cx1 := rdf32(vu_b, 0x60 + o)
		cy0 := rdf32(vu_b, 0x70 + o)
		cy1 := rdf32(vu_b, 0x80 + o)
		rx0 := rdf32(vu_b, 0x90 + o)
		rx1 := rdf32(vu_b, 0xa0 + o)
		ry0 := rdf32(vu_b, 0xb0 + o)
		ry1 := rdf32(vu_b, 0xc0 + o)
		w0 := rdf32(vu_b, 0xd0 + o)
		w1 := rdf32(vu_b, 0xe0 + o)

		s0 := math.sin(ang0)
		c0 := math.sqrt(abs(1.0 - s0 * s0))
		bx[i] = cx0 + 1.0 + s0 * rx0
		by[i] = cy0 + 1.0 + c0 * ry0
		kk[i] = k0
		ww[i] = w0

		s1 := math.sin(ang1)
		c1 := math.sqrt(abs(1.0 - s1 * s1))
		bx[4 + i] = cx1 + 1.0 + s1 * rx1
		by[4 + i] = cy1 + 1.0 + c1 * ry1
		kk[4 + i] = k1
		ww[4 + i] = w1
	}
	base_alpha := rdf32(vu_b, 0xfc)
	min_a := min(base_alpha, f32(24.0))

	// Reuse a fixed ring of RING (8) persistent 32x16 RGBA8 buffers (allocated once,
	// matching core.odin's RING) so we avoid per-frame vkAllocateMemory and GPU read races.
	ALPHA_W :: 32
	ALPHA_H :: 16
	slot := title_state.alpha_ring
	title_state.alpha_ring = (title_state.alpha_ring + 1) % RING
	if title_state.alpha_bufs[slot].buf == 0 {
		title_state.alpha_bufs[slot] = core.vk_buf_create(ALPHA_W * ALPHA_H * 4, {.STORAGE_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
	}
	abuf := title_state.alpha_bufs[slot]
	px := ([^]u32)(abuf.ptr)[:ALPHA_W * ALPHA_H]
	for i in 0 ..< len(px) {px[i] = 0}
	for iy in 0 ..< 16 {
		v := f32(iy + 1) * (f32(1.0) / 12.0)
		for ix in 0 ..< 24 {
			u := f32(ix + 1) * f32(0.0625)
			acc := base_alpha
			for b in 0 ..< 8 {
				dx := bx[b] - u
				dy := by[b] - v
				acc -= ww[b] * math.exp(-kk[b] * (dx * dx + dy * dy))
			}
			a := u32(clamp(i32(max(acc, min_a)), 0, 255))
			px[iy * ALPHA_W + ix] = a << 24
		}
	}

	// Bilinear upscale (0,0)..(24,16) -> (0,0)..(640,224) with REGION_CLAMP [0..23]x[0..15]
	// and alpha-only write mask (FBMSK 0x00ffffff).
	prev_fbp := r.draw_fbp
	r.draw_fbp = dst_fbp
	m := Material {
		tme        = true,
		fst        = true,
		tex        = {bilinear = true, tcc = 1, tfx = 1}, // DECAL: c.a = t.a directly
		blend      = .Opaque,
		ztest      = .Off,
		zwrite     = false,
		wrap       = 0xa, // REGION_CLAMP
		region     = {0, 23, 0, 15},
		alpha_only = true,
		scissor    = {0, 0, FRAME_W, FRAME_H},
	}
	first := len(g.verts)
	v0 := Vert{p = {0, 0}, z = 0, q = 1, st = {0, 0}, c = 0x80808080}
	v1 := Vert{p = {f32(FRAME_W), 0}, z = 0, q = 1, st = {24, 0}, c = 0x80808080}
	v2 := Vert{p = {0, f32(FRAME_H)}, z = 0, q = 1, st = {0, 16}, c = 0x80808080}
	v3 := Vert{p = {f32(FRAME_W), f32(FRAME_H)}, z = 0, q = 1, st = {24, 16}, c = 0x80808080}
	append(&g.verts, v0, v1, v2, v1, v3, v2)
	append(&g.draws, Draw {
		kind  = .Tri,
		fbp   = r.draw_fbp,
		mat   = m,
		tex   = abuf.addr,
		tsize = {ALPHA_W, ALPHA_H},
		first = first,
		count = 6,
	})
	mark_fbp_native(r.draw_fbp, true)
	touch_target(r.draw_fbp)
	stats.draws += 1
	r.draw_fbp = prev_fbp
}

@(private)
noodle_get_random :: proc(seed: ^u32) -> f32 {
	seed^ = seed^ * 0x0019660d + 0x3c6ef35f
	v := (seed^ >> 8) & 0xffff
	return f32(v) * (1.0 / 65536.0)
}

@(private)
noodle_stage_color_idx :: proc(stage: u32) -> u32 {
	if stage == 0x13 {return 0}
	if stage < 10 {return stage}
	return 0
}

// Reproduces PushNoodleColor (0x150c00) using pre-update col_h (*(gp - 0x76a0))
// and col_v (*(gp - 0x769c)).
@(private)
noodle_push_color :: proc(
	seed: ^u32,
	color_on: u32,
	stage: u32,
	mend_ratio: f32,
	col_h, col_v: f32,
	ranges: []u8,
	bases: []u8,
	tint: [3]f32,
) -> u32 {
	if color_on == 0 || stage == 6 {
		return 0x80808080
	}
	si := int(noodle_stage_color_idx(stage))
	r_lo := rdf32(ranges, si * 8 + 0)
	r_hi := rdf32(ranges, si * 8 + 4)
	sat := r_lo + (r_hi - r_lo) * noodle_get_random(seed)

	h := noodle_get_random(seed) * 3.0 + col_h
	if h > 3.0 {h -= 3.0}
	rr, gg, bb: f32
	if h < 1.0 {
		rr = h
	} else if h < 2.0 {
		rr = 2.0 - h
	}
	if h >= 1.0 {
		if h < 2.0 {
			gg = h - 1.0
		} else {
			gg = 3.0 - h
		}
	}
	if h < 1.0 {
		bb = 1.0 - h
	} else if h >= 2.0 {
		bb = h - 2.0
	}
	rr = rdf32(bases, si * 12 + 0) + rr * sat
	gg = rdf32(bases, si * 12 + 4) + gg * sat
	bb = rdf32(bases, si * 12 + 8) + bb * sat

	blend_t: f32 = 0
	if stage != 0x13 {
		if mend_ratio <= 1.0 {
			blend_t = 0
		} else if mend_ratio <= 1.4 {
			blend_t = (mend_ratio - 1.0) * 0.3 / 0.4
		} else if mend_ratio <= 1.6 {
			blend_t = 0.3
		} else if mend_ratio <= 2.0 {
			blend_t = (mend_ratio - 1.6) * 0.7 / 0.4 + 0.3
		} else {
			blend_t = 1.0
		}
	}

	vv := noodle_get_random(seed) * 2.0 + col_v
	if vv >= 2.0 {vv -= 2.0}
	tri := abs(1.0 - vv)
	t_scale := tri * 0.3 + 0.6
	rr = min(rr + (t_scale * tint[0] - rr) * blend_t, 1.0)
	gg = min(gg + (t_scale * tint[1] - gg) * blend_t, 1.0)
	bb = min(bb + (t_scale * tint[2] - bb) * blend_t, 1.0)

	ri := u32(max(rr * 255.99001, 0.0)) & 0xff
	gi := u32(max(gg * 255.99001, 0.0)) & 0xff
	bi := u32(max(bb * 255.99001, 0.0)) & 0xff
	return ri | (gi << 8) | (bi << 16) | (0x80 << 24)
}

// Reproduces DrawNoodleStripChunk (0x150fb0) natively after call_orig has updated
// PrNoodlePositionData[115] at 0x01c76c50.
@(private)
emit_noodle_strips :: proc(mat_addr: u32, col_h, col_v: f32) {
	if mat_addr == 0 || !title_state.menderer_tex_set {return}
	flush_menderer_texture()
	gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
	// Read gp-relative menderer globals (-0x7740 stage, -0x76d0 mend_ratio, -0x76cc sync_str,
	// -0x76c4 color_on, -0x76b8 gx, -0x76b4 gw, -0x76b0 gl, -0x76ac sync_cur, -0x7684 work_fbp).
	st_b := guest_read(gp - 0x7740, 4, "noodle_stage")
	gl_b := guest_read(gp - 0x76d0, 0x50, "noodle_globals")
	mat := mat4_read(mat_addr, "noodle_mat")
	perm_b := guest_read(0x01c77ab0, 115 * 4, "noodle_perm")
	pos_b := guest_read(0x01c76c50, 115 * 0x20, "noodle_pos")
	rng_b := guest_read(0x00377eb0, 10 * 8, "noodle_col_ranges")
	bas_b := guest_read(0x00377f00, 10 * 12, "noodle_col_bases")
	tnt_b := guest_read(0x00377d70, 12, "noodle_col_tint")
	if len(st_b) < 4 || len(gl_b) < 0x50 || len(perm_b) < 115 * 4 || len(pos_b) < 115 * 0x20 || len(rng_b) < 80 || len(bas_b) < 120 || len(tnt_b) < 12 {
		return
	}

	stage := rd32(st_b, 0)
	mend_ratio := rdf32(gl_b, 0x00) // gp - 0x76d0
	sync_str := rdf32(gl_b, 0x04)   // gp - 0x76cc
	color_on := rd32(gl_b, 0x0c)    // gp - 0x76c4
	gx := rdf32(gl_b, 0x18)         // gp - 0x76b8
	gw := rdf32(gl_b, 0x1c)         // gp - 0x76b4
	gl := rdf32(gl_b, 0x20)         // gp - 0x76b0
	sync_cur := rdf32(gl_b, 0x24)   // gp - 0x76ac
	work_fbp := target_of_pages(rd32(gl_b, 0x4c)) // gp - 0x7684
	tint := [3]f32{rdf32(tnt_b, 0), rdf32(tnt_b, 4), rdf32(tnt_b, 8)}

	// Total strips count (0x150fb4..0x1510fc).
	total_strips := 0x73
	if stage == 6 || stage == 0x10 {
		f: f32 = 0
		if mend_ratio <= 1.05 {
			f = 0
		} else if mend_ratio <= 1.4 {
			f = (mend_ratio - 1.0) / 0.4
		} else if mend_ratio <= 1.6 {
			f = 1.0
		} else if mend_ratio < 1.95 {
			f = (2.0 - mend_ratio) / 0.4
		}
		cnt := int(u32(f * f * f * 114.0 + 0.5)) + 1
		total_strips = clamp(cnt, 1, 0x73)
	}
	per_band :: 0x77 / 5 // 23

	prev_fbp := r.draw_fbp
	r.draw_fbp = work_fbp
	seed: u32 = 0
	idx := 0
	x_scale := max(mend_ratio - 0.4, f32(1.0))
	half_h := gw * 0.5 * 0.093755998

	for s in 0 ..< 5 {
		if idx >= total_strips {break}
		v0_tex := f32(s * 16)
		v1_tex := f32((s + 1) * 16)
		m := Material {
			tme        = true,
			fst        = true,
			tex        = {bilinear = true, tcc = 1, tfx = 0},
			use_target = true,
			src_fbp    = title_state.menderer_tex_fbp,
			blend      = .Lerp_As,
			atest      = 0x000d, // ATE=1, GREATER 0, AFAIL=KEEP (TEST_2 = 0x3000d)
			ztest      = .Always,
			zwrite     = false,
			wrap       = 0xa, // REGION_CLAMP
			region     = {0, 255, i32(s * 16), i32(s * 16 + 15)},
			scissor    = {0, 0, FRAME_W, FRAME_H},
		}
		first := len(g.verts)
		for _ in 0 ..< per_band {
			if idx >= total_strips {break}
			k := int(rd32(perm_b, idx * 4))
			idx += 1
			if k < 0 || k >= 115 {continue}
			po := k * 0x20
			sync_ph := rdf32(pos_b, po + 0x00)
			px_off := rdf32(pos_b, po + 0x04)
			py_off := rdf32(pos_b, po + 0x08)
			pa_off := rdf32(pos_b, po + 0x0c)

			// GetSynchronizeRatio (0x154700)
			d := abs(sync_ph - sync_cur)
			d = min(d, 1.0 - d)
			sr := clamp(((1.0 - d) * 3.0 - 1.8) * sync_str, f32(0.0), f32(1.0))
			if mend_ratio >= 1.2 && mend_ratio <= 1.8 {
				t := abs(1.5 - mend_ratio) / 0.3
				sr = sr * t + (1.0 - t)
			}
			inv_sr := 1.0 - sr
			y0 := py_off * inv_sr
			x0 := px_off * inv_sr * x_scale
			ang := f32(k) * 6.2831855 / 115.0 + pa_off * inv_sr
			cs, sn := math.cos(ang), math.sin(ang)

			lx0 := gx + x0
			lx1 := lx0 + gl * 0.5
			ly0 := y0 + half_h
			ly1 := y0 - half_h
			local_pts := [4][2]f32 {
				{cs * lx0 + sn * ly0, -sn * lx0 + cs * ly0},
				{cs * lx1 + sn * ly0, -sn * lx1 + cs * ly0},
				{cs * lx0 + sn * ly1, -sn * lx0 + cs * ly1},
				{cs * lx1 + sn * ly1, -sn * lx1 + cs * ly1},
			}
			scr_pts: [4][2]f32
			for vi in 0 ..< 4 {
				res := mat4_mul_vec4(mat, {local_pts[vi].x, local_pts[vi].y, 0.0, 1.0})
				// XYOFFSET_2 = (2048, 2048) (0x377d80+0x70)
				xi := res.x > 0 ? u32(res.x) : 0
				yi := res.y > 0 ? u32(res.y) : 0
				scr_pts[vi] = {f32(xi) / 16.0 - 2048.0, f32(yi) / 16.0 - 2048.0}
			}

			col := noodle_push_color(&seed, color_on, stage, mend_ratio, col_h, col_v, rng_b, bas_b, tint)
			v0 := Vert{p = scr_pts[0], z = 0, q = 1, st = {0, v0_tex}, c = col}
			v1 := Vert{p = scr_pts[1], z = 0, q = 1, st = {256, v0_tex}, c = col}
			v2 := Vert{p = scr_pts[2], z = 0, q = 1, st = {0, v1_tex}, c = col}
			v3 := Vert{p = scr_pts[3], z = 0, q = 1, st = {256, v1_tex}, c = col}
			append(&g.verts, v0, v1, v2, v1, v3, v2)
		}
		cnt := len(g.verts) - first
		if cnt > 0 {
			append(&g.draws, Draw {
				kind  = .Tri,
				fbp   = r.draw_fbp,
				mat   = m,
				tsize = {TARGET_TEX_W, TARGET_TEX_H},
				first = first,
				count = cnt,
			})
			mark_fbp_native(r.draw_fbp, true)
			touch_target(r.draw_fbp)
			stats.draws += 1
		}
	}
	r.draw_fbp = prev_fbp
}
