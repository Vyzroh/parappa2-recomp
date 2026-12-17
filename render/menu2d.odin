package render

// Menu 2D & font packet builders (Pk*_Add): hooks the upstream builders
// rather than TsDrawUPacket so no GS packets are parsed at runtime. Covers
// MenuMemCardCheck, _PKFontPut, MENUFontPutL/S/R, _PADArrow_Put, and all
// menu sprites, quads, and meshes.

import "core:math"
import cpu "ps:ps2/cpu"

PK_SPR_PKT_SET_DEFAULT  :: u32(0x0013dec8)
PK_SPR_PKT_SET_DRAW_ENV :: u32(0x0013dc50)
PK_SPR_PKT_SET_TEX_VRAM :: u32(0x0013ddc0)
PK_TEX0_ADD             :: u32(0x0013d648)
PK_TEX1_ADD             :: u32(0x0013d680)
PK_CLAMP_ADD            :: u32(0x0013d6b8)
PK_ALPHA_ADD            :: u32(0x0013d6f0)
PK_TEST_ADD             :: u32(0x0013d728)
PK_SCISSOR_ADD          :: u32(0x0013d760)
PK_DEF_SCISSOR_ADD      :: u32(0x0013d7d0)
PK_ZBUF_MASK_ADD        :: u32(0x0013dd48)
PK_NSPRITE_ADD          :: u32(0x0013dff0)
PK_NSPRITE_ADD2         :: u32(0x0013e100)
PK_NSPRITE_ADD_ADJ      :: u32(0x0013e210)
PK_CRECT_ADD            :: u32(0x0013e320)
PK_RSPRITE_ADD          :: u32(0x0013e5d0)
PK_POLYF4_ADD           :: u32(0x0013eb30)
PK_POLYFT4_ADD          :: u32(0x0013ec20)
PK_FTMESH_ADD           :: u32(0x0013f198)

// The Pk*_Add calls' state, converted to native terms as each call is made.
@(private)
pk_state: struct {
	tex:         Tex_Key,
	bilinear:    bool,
	blend:       Blend,
	fix:         u8,
	test:        Gs_Test,
	wrap:        u32,
	region:      [4]i32,
	zmask:       bool,
	use_target:  bool,
	src_fbp:     Target_Id,
	scissor:     [4]i32,
	def_scissor: [4]i32,
} = {
	tex = {ta1 = 0x80}, // tex_key of an unset TEX0
}

@(private)
arg64 :: proc(n: u32) -> u64 {
	return cpu.reg(&cpu.state.r, 4 + n).d[0]
}

@(private)
pk_material :: proc(tme: bool) -> Material {
	t := pk_state.test
	m := Material {
		tme        = tme,
		fst        = true,
		blend      = pk_state.blend,
		fix        = pk_state.fix,
		ztest      = t.zte ? t.ztest : .Off,
		zwrite     = !pk_state.zmask && t.zte && !t.fail_no_z,
		atest      = t.atest,
		wrap       = pk_state.wrap,
		region     = pk_state.region,
		rgb_only   = t.rgb_only,
		use_target = tme && pk_state.use_target,
		src_fbp    = pk_state.src_fbp,
		scissor    = pk_state.scissor,
	}
	if tme && !pk_state.use_target {
		m.tex = pk_state.tex
		m.tex.bilinear = pk_state.bilinear
	}
	return m
}

@(private)
pk_apply_env :: proc(env_addr: u32) {
	if env_addr == 0 {return}
	env := guest_read(env_addr, 0x40, "pk_draw_env")
	if env == nil {return}
	frame := rd64(env, 0x00)
	zbuf := rd64(env, 0x10)
	sc := rd64(env, 0x30)
	r.draw_fbp = target_of_frame(frame)
	pk_state.zmask = zbuf_masked(zbuf)
	pk_state.def_scissor, _ = decode_scissor(sc)
	pk_state.scissor = pk_state.def_scissor
}

@(private)
hook_pk_set_default :: proc() {
	if drawing() {
		pk_state.blend, pk_state.fix = decode_alpha(0x44)
		pk_state.test = decode_test(0x30000)
		pk_state.wrap, pk_state.region = decode_clamp(0)
		pk_state.bilinear = true // TEX1 0x2020
		pk_state.use_target = false
		pk_state.zmask = false
		pk_state.def_scissor = {0, 0, FRAME_W, FRAME_H}
		pk_state.scissor = pk_state.def_scissor
		if arg(2) != 0 {
			env := guest_read(arg(2), 0x40, "pk_draw_env")
			if env != nil {
				pk_state.def_scissor, _ = decode_scissor(rd64(env, 0x30))
				pk_state.scissor = pk_state.def_scissor
			}
		}
	}
	call_orig(PK_SPR_PKT_SET_DEFAULT)
}

@(private)
hook_pk_set_draw_env :: proc() {
	if drawing() {pk_apply_env(arg(2))}
	call_orig(PK_SPR_PKT_SET_DRAW_ENV)
}

@(private)
hook_pk_set_tex_vram :: proc() {
	if drawing() && arg(2) != 0 {
		env := guest_read(arg(2), 0x40, "pk_tex_vram_env")
		if env != nil {
			frame := rd64(env, 0x00)
			pk_state.use_target = true
			pk_state.src_fbp = target_of_frame(frame)
		}
	}
	call_orig(PK_SPR_PKT_SET_TEX_VRAM)
}

@(private)
hook_pk_tex0 :: proc() {
	if drawing() {
		pk_state.use_target = false
		pk_state.tex = tex_key(arg64(1), 0, 0x00800000)
	}
	call_orig(PK_TEX0_ADD)
}

@(private)
hook_pk_tex1 :: proc() {
	if drawing() {pk_state.bilinear = tex1_bilinear(arg64(1))}
	call_orig(PK_TEX1_ADD)
}

@(private)
hook_pk_clamp :: proc() {
	if drawing() {pk_state.wrap, pk_state.region = decode_clamp(arg64(1))}
	call_orig(PK_CLAMP_ADD)
}

@(private)
hook_pk_alpha :: proc() {
	if drawing() {pk_state.blend, pk_state.fix = decode_alpha(arg64(1))}
	call_orig(PK_ALPHA_ADD)
}

@(private)
hook_pk_test :: proc() {
	if drawing() {pk_state.test = decode_test(arg64(1))}
	call_orig(PK_TEST_ADD)
}

@(private)
hook_pk_scissor :: proc() {
	if drawing() {
		x := i32(i16(arg(1) & 0xffff))
		y := i32(i16(arg(2) & 0xffff))
		w := i32(i16(arg(3) & 0xffff))
		h := i32(i16(arg(4) & 0xffff))
		pk_state.scissor = {x, y, w, h}
	}
	call_orig(PK_SCISSOR_ADD)
}

@(private)
hook_pk_def_scissor :: proc() {
	if drawing() {pk_state.scissor = pk_state.def_scissor}
	call_orig(PK_DEF_SCISSOR_ADD)
}

@(private)
hook_pk_zbuf_mask :: proc() {
	if drawing() {pk_state.zmask = arg(1) > 0}
	call_orig(PK_ZBUF_MASK_ADD)
}

@(private)
pk_sprite_rect :: proc(spr: []u8, flags: u32) -> (a, b: [2]f32, z: f32, rgba: u32) {
	x := f32(rd32_i(spr, 0x00)) + rdf32(spr, 0x10)
	y := f32(rd32_i(spr, 0x04)) + rdf32(spr, 0x14)
	w := f32(rd32_i(spr, 0x08)) * rdf32(spr, 0x18)
	h := f32(rd32_i(spr, 0x0c)) * rdf32(spr, 0x1c)
	if (flags & 2) != 0 && rd32(spr, 0x80) != 0 {
		cx := rdf32(spr, 0x70)
		cy := rdf32(spr, 0x74)
		sx2 := rdf32(spr, 0x78)
		sy2 := rdf32(spr, 0x7c)
		x = (x - cx) * sx2 + cx
		y = (y - cy) * sy2 + cy
		w *= sx2
		h *= sy2
	}
	if x >= 1024 && y >= 1024 {
		x -= 2048 - FRAME_W / 2
		y -= 2048 - FRAME_H / 2
	}
	a = {x, y - half_line()}
	b = {x + w, y + h - half_line()}
	z = clamp(f32(rd32(spr, 0x3c)) / 4294967296.0, 0, 1)
	rgba = rd32(spr, 0x40)
	return
}

@(private)
rd32_i :: proc(b: []u8, o: int) -> i32 {
	return i32(rd32(b, o))
}

@(private)
pk_nsprite_common :: proc(uv_bias_end: f32) {
	if drawing() {
		spr := guest_read(arg(1), 0x84, "pk_spr")
		if spr != nil {
			flags := arg(2)
			a, b, z, rgba := pk_sprite_rect(spr, flags)
			u := rd32_i(spr, 0x20)
			v := rd32_i(spr, 0x24)
			uw := rd32_i(spr, 0x28) if (flags & 1) != 0 else rd32_i(spr, 0x08)
			vh := rd32_i(spr, 0x2c) if (flags & 1) != 0 else rd32_i(spr, 0x0c)
			s0 := [2]f32{f32(u) + 0.5, f32(v) + 0.5}
			s1 := [2]f32{f32(u + uw) + uv_bias_end, f32(v + vh) + uv_bias_end}
			sprite(pk_material(true), a, b, s0, s1, rgba, z)
		}
	}
}

@(private)
hook_pk_nsprite :: proc() {
	pk_nsprite_common(-0.375)
	call_orig(PK_NSPRITE_ADD)
}

@(private)
hook_pk_nsprite2 :: proc() {
	pk_nsprite_common(0.25)
	call_orig(PK_NSPRITE_ADD2)
}

@(private)
hook_pk_nsprite_adj :: proc() {
	pk_nsprite_common(0.4375)
	call_orig(PK_NSPRITE_ADD_ADJ)
}

@(private)
hook_pk_crect :: proc() {
	if drawing() {
		spr := guest_read(arg(1), 0x84, "pk_spr")
		if spr != nil {
			a, b, z, rgba := pk_sprite_rect(spr, arg(2))
			sprite(pk_material(false), a, b, {}, {}, rgba, z)
		}
	}
	call_orig(PK_CRECT_ADD)
}

@(private)
hook_pk_rsprite :: proc() {
	if drawing() {
		spr := guest_read(arg(1), 0x84, "pk_spr")
		if spr != nil {
			flags := arg(2)
			x := f32(rd32_i(spr, 0x00)) + rdf32(spr, 0x10)
			y := f32(rd32_i(spr, 0x04)) + rdf32(spr, 0x14)
			w := f32(rd32_i(spr, 0x08)) * rdf32(spr, 0x18)
			h := f32(rd32_i(spr, 0x0c)) * rdf32(spr, 0x1c)
			cx, cy := rdf32(spr, 0x30), rdf32(spr, 0x34)
			if (flags & 2) != 0 && rd32(spr, 0x80) != 0 {
				px, py := rdf32(spr, 0x70), rdf32(spr, 0x74)
				sx2, sy2 := rdf32(spr, 0x78), rdf32(spr, 0x7c)
				x = (x - px) * sx2 + px
				y = (y - py) * sy2 + py
				w *= sx2
				h *= sy2
				cx *= sx2
				cy *= sy2
			}
			pcx := x + cx
			pcy := y + cy
			ang := rdf32(spr, 0x38)
			cs, sn := math.cos(ang), math.sin(ang)
			rot := proc(px, py, ox, oy, cs, sn: f32) -> [2]f32 {
				dx, dy := px - ox, py - oy
				return {ox + dx * cs - dy * sn, oy + dx * sn + dy * cs - half_line()}
			}
			p := [4][2]f32 {
				rot(x, y, pcx, pcy, cs, sn),
				rot(x + w, y, pcx, pcy, cs, sn),
				rot(x, y + h, pcx, pcy, cs, sn),
				rot(x + w, y + h, pcx, pcy, cs, sn),
			}
			u := rd32_i(spr, 0x20)
			v := rd32_i(spr, 0x24)
			uw := rd32_i(spr, 0x28) if (flags & 1) != 0 else rd32_i(spr, 0x08)
			vh := rd32_i(spr, 0x2c) if (flags & 1) != 0 else rd32_i(spr, 0x0c)
			u0, v0 := f32(u) + 0.5, f32(v) + 0.5
			u1, v1 := f32(u + uw) - 0.5, f32(v + vh) - 0.5
			st := [4][2]f32{{u0, v0}, {u1, v0}, {u0, v1}, {u1, v1}}
			rgba := rd32(spr, 0x40)
			z := clamp(f32(rd32(spr, 0x3c)) / 16777216.0, 0, 1)
			quad(pk_material(true), p, st, {rgba, rgba, rgba, rgba}, z)
		}
	}
	call_orig(PK_RSPRITE_ADD)
}

@(private)
pk_poly4_common :: proc(tme: bool) {
	if drawing() {
		spr := guest_read(arg(1), 0x84, "pk_spr")
		if spr != nil {
			flags := arg(2)
			ox, oy := rdf32(spr, 0x10), rdf32(spr, 0x14)
			p := [4][2]f32 {
				{rdf32(spr, 0x50) + ox, rdf32(spr, 0x54) + oy},
				{rdf32(spr, 0x58) + ox, rdf32(spr, 0x5c) + oy},
				{rdf32(spr, 0x60) + ox, rdf32(spr, 0x64) + oy},
				{rdf32(spr, 0x68) + ox, rdf32(spr, 0x6c) + oy},
			}
			if (flags & 2) != 0 && rd32(spr, 0x80) != 0 {
				cx, cy := rdf32(spr, 0x70), rdf32(spr, 0x74)
				sx2, sy2 := rdf32(spr, 0x78), rdf32(spr, 0x7c)
				for &pt in p {
					pt.x = (pt.x - cx) * sx2 + cx
					pt.y = (pt.y - cy) * sy2 + cy
				}
			}
			for &pt in p {
				if pt.x >= 1024 && pt.y >= 1024 {
					pt.x -= 2048 - FRAME_W / 2
					pt.y -= 2048 - FRAME_H / 2
				}
				pt.x = f32(i32(pt.x * 16.0)) / 16.0
				pt.y = f32(i32(pt.y * 16.0)) / 16.0 - half_line()
			}
			st: [4][2]f32
			if tme {
				u := rd32_i(spr, 0x20)
				v := rd32_i(spr, 0x24)
				uw := rd32_i(spr, 0x28)
				vh := rd32_i(spr, 0x2c)
				u0, v0 := f32(u) + 0.5, f32(v) + 0.5
				u1 := u0 if uw <= 0 else f32(u + uw) - 0.5
				v1 := v0 if vh <= 0 else f32(v + vh) - 0.5
				st = {{u0, v0}, {u1, v0}, {u0, v1}, {u1, v1}}
			}
			rgba := rd32(spr, 0x40)
			z := clamp(f32(rd32(spr, 0x3c)) / 16777216.0, 0, 1)
			quad(pk_material(tme), p, st, {rgba, rgba, rgba, rgba}, z)
		}
	}
}

@(private)
hook_pk_polyf4 :: proc() {
	pk_poly4_common(false)
	call_orig(PK_POLYF4_ADD)
}

@(private)
hook_pk_polyft4 :: proc() {
	pk_poly4_common(true)
	call_orig(PK_POLYFT4_ADD)
}

@(private)
hook_pk_ftmesh :: proc() {
	// PkFTMesh_Add internally calls PkPolyFT4_Add for each grid cell,
	// so letting call_orig run handles every cell via hook_pk_polyft4
	// without double-drawing.
	call_orig(PK_FTMESH_ADD)
}

@(private)
register_menu2d_hooks :: proc() {
	hook_register(PK_SPR_PKT_SET_DEFAULT, hook_pk_set_default)
	hook_register(PK_SPR_PKT_SET_DRAW_ENV, hook_pk_set_draw_env)
	hook_register(PK_SPR_PKT_SET_TEX_VRAM, hook_pk_set_tex_vram)
	hook_register(PK_TEX0_ADD, hook_pk_tex0)
	hook_register(PK_TEX1_ADD, hook_pk_tex1)
	hook_register(PK_CLAMP_ADD, hook_pk_clamp)
	hook_register(PK_ALPHA_ADD, hook_pk_alpha)
	hook_register(PK_TEST_ADD, hook_pk_test)
	hook_register(PK_SCISSOR_ADD, hook_pk_scissor)
	hook_register(PK_DEF_SCISSOR_ADD, hook_pk_def_scissor)
	hook_register(PK_ZBUF_MASK_ADD, hook_pk_zbuf_mask)
	hook_register(PK_NSPRITE_ADD, hook_pk_nsprite)
	hook_register(PK_NSPRITE_ADD2, hook_pk_nsprite2)
	hook_register(PK_NSPRITE_ADD_ADJ, hook_pk_nsprite_adj)
	hook_register(PK_CRECT_ADD, hook_pk_crect)
	hook_register(PK_RSPRITE_ADD, hook_pk_rsprite)
	hook_register(PK_POLYF4_ADD, hook_pk_polyf4)
	hook_register(PK_POLYFT4_ADD, hook_pk_polyft4)
	hook_register(PK_FTMESH_ADD, hook_pk_ftmesh)
}
