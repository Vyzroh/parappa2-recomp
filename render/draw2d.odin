package render

// Game-side 2D drawers, fades, clears, draw-area switches, local copies,
// and HUD hooks (Phase 5b). Every hook reads only its arguments and game
// structures via guest_read and delegates to the original function so the
// GS path remains unchanged.

import "ps:core"
import cpu "ps:ps2/cpu"

// Sprite state & alpha-blended sprite hooks
SPR_DISP_ALP :: 0x0010f540 // SprDispAlp(SPR_PRIM*)
SPR_DISP_ZABNCLR :: 0x0010f6c0 // SprDispZABnclr()
SPR_DISP_ZBNCLR :: 0x0010f6d8 // SprDispZBnclr()
SPR_DISP_ACHECK :: 0x0010f708 // SprDispAcheck(on)
SPR_DISP_ALPHA_SET :: 0x0010f738 // SprDispAlphaSet()

// Fade hooks
UG_FADE_DISP :: 0x001173a0 // UG_FadeDisp(FADE_MAKE_STR*, pkt*, sceGsFrame*)
UG_FADE_DISP2 :: 0x001175d8 // UG_FadeDisp2(FADE_MAKE_STR*, pkt*, sceGsFrame*, f32 scale)

// Clear, draw-area & copy hooks
DRAW_VRAM_CLEAR :: 0x001140b8 // DrawVramClear(u8* rgba, ?, mode, ?, buf_id)
BUF_COMPOSITE :: 0x00114210 // offscreen-to-screen keyframed buffer composite(param*, time, mode, src_id, dst_id)
CLR_COLOR_BUFFER :: 0x001182b0 // clrColorBuffer(idx)
CHANGE_DRAW_AREA :: 0x001023f8 // ChangeDrawArea(sceGsDrawEnv1*)
CHANGE_DRAW_AREA2 :: 0x001025b0 // ChangeDrawArea2(sceGsDrawEnv1*)
CMN_GIF_AD_MAKE :: 0x00103d30 // CmnGifADPacketMake(pkt*, sceGsFrame*)
CMN_GIF_AD_MAKE2 :: 0x00103e30 // CmnGifADPacketMake2(pkt*, sceGsFrame*)
GGS_SET_LOCAL_MOVE :: 0x001027f8 // GGsSetLocalMoveImage(p, dbp, dbw, dpsm, dx, dy, sbp, sbw, spsm, sx, sy, w, h)
GGS_EXEC_LOCAL_MOVE :: 0x00102ab0 // GGsExecLocalMoveImage(p)

// HUD leaf hooks
MBAR_NIKO_DISP :: 0x00118628 // MbarNikoDisp(pkt*)
EXAM_DISP_ON :: 0x00119158 // ExamDispOn(...)
EXAM_CHAR_SET :: 0x00118000 // examCharSet(EXAM_CHAR*, pkt*)
MBAR_CHAR_SET :: 0x00119c50 // MbarCharSet(MBAR_CHAR*): centred rhythm-bar sprite
MBAR_CHAR_SET2 :: 0x00119e98 // MbarCharSet2(MBAR_CHAR*): corner rhythm-bar sprite
LESSON_ROUND_DISP :: 0x0010ede0 // LessonRoundDisp(n): the "LESSON n" title
BALL_THROW_POLL :: 0x00110de8 // BallThrowPoll(): the thrown items of stage 6

@(private) MBAR_CHAR_TBL :: u32(0x00193f20) // {tex*, f32 sx, f32 sy}[], 12 bytes each
@(private) NIKO_TEX_A :: u32(0x00193d98) // MbarNikoDisp face textures (TEX0, TEX1, .., w@0x18, h@0x1a)
@(private) NIKO_TEX_B :: u32(0x00193db8)
@(private) LESSON_TEX :: u32(0x00193cb8) // lessonTim2InfoGet: TEX0, TEX1
@(private) LESSON_CL2_IDX :: u32(0x0037fc08) // lessonCl2InfoGet: u16 index per n
@(private) LESSON_CL2 :: u32(0x00193658) // 32-byte records, TEX0 at +0 (its CBP is used)
@(private) LESSON_PARTS :: u32(0x00191018) // per n: 2 x {u32 rect, i16 x @4, i16 y @8}, 12 bytes
@(private) LESSON_RECTS :: u32(0x00190fc0) // 12 bytes: u0, v0, u1, v1, w, h (u16)

@(private)
Local_Move :: struct {
	dst_tbp: u32, // the game's bases as passed (GGsSetLocalMoveImage dbp, sbp)
	dx, dy:  i32,
	src_tbp: u32,
	sx, sy:  i32,
	w, h:    i32,
}

@(private)
local_moves: map[u32]Local_Move

@(private)
last_ad_make_fbp: Target_Id

@(private)
register_draw2d_hooks :: proc() {
	hook_register(SPR_DISP_ALP, hook_spr_disp_alp)
	hook_register(SPR_DISP_ZABNCLR, hook_spr_disp_zabnclr)
	hook_register(SPR_DISP_ZBNCLR, hook_spr_disp_zbnclr)
	hook_register(SPR_DISP_ACHECK, hook_spr_disp_acheck)
	hook_register(SPR_DISP_ALPHA_SET, hook_spr_disp_alpha_set)
	hook_register(UG_FADE_DISP, hook_fade_disp)
	hook_register(UG_FADE_DISP2, hook_fade_disp2)
	hook_register(DRAW_VRAM_CLEAR, hook_draw_vram_clear)
	hook_register(BUF_COMPOSITE, hook_buf_composite)
	hook_register(CLR_COLOR_BUFFER, hook_clr_color_buffer)
	hook_register(CHANGE_DRAW_AREA, hook_change_draw_area)
	hook_register(CHANGE_DRAW_AREA2, hook_change_draw_area2)
	hook_register(CMN_GIF_AD_MAKE, hook_cmn_gif_ad_make)
	hook_register(CMN_GIF_AD_MAKE2, hook_cmn_gif_ad_make2)
	hook_register(GGS_SET_LOCAL_MOVE, hook_ggs_set_local_move)
	hook_register(GGS_EXEC_LOCAL_MOVE, hook_ggs_exec_local_move)
	hook_register(MBAR_NIKO_DISP, hook_mbar_niko_disp)
	hook_register(EXAM_DISP_ON, hook_exam_disp_on)
	hook_register(EXAM_CHAR_SET, hook_exam_char_set)
	hook_register(MBAR_CHAR_SET, hook_mbar_char_set)
	hook_register(MBAR_CHAR_SET2, hook_mbar_char_set2)
	hook_register(LESSON_ROUND_DISP, hook_lesson_round_disp)
	hook_register(BALL_THROW_POLL, hook_ball_throw_poll)
}

// ------------------------------------------------------------ sprites

@(private)
hook_spr_disp_alp :: proc() {
	if drawing() && r.spr.on {
		emit_spr_prim(arg(0), r.spr.alpha)
	}
	call_orig(SPR_DISP_ALP)
}

@(private)
hook_spr_disp_zabnclr :: proc() {
	if drawing() {
		r.spr.atest = 0x3001 // ATE=1, ATST=NEVER, AFAIL=RGB_ONLY
		r.spr.rgb_only = true
		r.spr.zwrite = false
	}
	call_orig(SPR_DISP_ZABNCLR)
}

@(private)
hook_spr_disp_zbnclr :: proc() {
	if drawing() {
		r.spr.atest = 0x1001 // ATE=1, ATST=NEVER, AFAIL=FB_ONLY
		r.spr.rgb_only = false
		r.spr.zwrite = false
	}
	call_orig(SPR_DISP_ZBNCLR)
}

@(private)
hook_spr_disp_acheck :: proc() {
	if drawing() {
		r.spr.atest = arg(0) != 0 ? 0x0d : 0x07 // GREATER 0 : LEQUAL 0, AFAIL=KEEP
		r.spr.rgb_only = false
	}
	call_orig(SPR_DISP_ACHECK)
}

@(private)
hook_spr_disp_alpha_set :: proc() {
	if drawing() {
		r.spr.alpha = .Lerp_As
	}
	call_orig(SPR_DISP_ALPHA_SET)
}

// ------------------------------------------------------------ fades

// UG_FadeDisp(FADE_MAKE_STR*, packet, sceGsFrame*): untextured colour fade
// (arg(2)==0) or textured fade sampling a rendered target frame (arg(2)!=0).
@(private)
hook_fade_disp :: proc() {
	if drawing() {
		f := guest_read(arg(0), 4, "fade")
		if arg(2) == 0 {
			c := u32(f[0]) | u32(f[1]) << 8 | u32(f[2]) << 16 | u32(f[3]) << 24
			m := Material {
				blend   = .Lerp_As,
				zwrite  = false,
				scissor = r.scissor,
			}
			sprite(m, {0, 0}, {FRAME_W, FRAME_H}, {}, {}, c)
		} else {
			fr := guest_read(arg(2), 8, "gs_frame")
			src_fbp := target_of_frame(rd64(fr, 0))
			c := u32(0x80) | u32(0x80) << 8 | u32(0x80) << 16 | u32(f[3]) << 24
			m := Material {
				tme        = true,
				fst        = true,
				use_target = true,
				src_fbp    = src_fbp,
				blend      = .Lerp_As,
				atest      = 0x0d, // ATE=1, GREATER 0, KEEP
				wrap       = 5, // CLAMP
				scissor    = r.scissor,
			}
			sprite(m, {0, 0}, {FRAME_W, FRAME_H}, {0, 0}, {FRAME_W, FRAME_H}, c)
		}
	}
	call_orig(UG_FADE_DISP)
}

// UG_FadeDisp2(FADE_MAKE_STR*, packet, sceGsFrame*, f32 scale)
@(private)
hook_fade_disp2 :: proc() {
	if drawing() {
		f := guest_read(arg(0), 4, "fade")
		if arg(2) == 0 {
			c := u32(f[0]) | u32(f[1]) << 8 | u32(f[2]) << 16 | u32(f[3]) << 24
			m := Material {
				blend   = .Lerp_As,
				zwrite  = false,
				scissor = r.scissor,
			}
			sprite(m, {0, 0}, {FRAME_W, FRAME_H}, {}, {}, c)
		} else {
			fr := guest_read(arg(2), 8, "gs_frame")
			src_fbp := target_of_frame(rd64(fr, 0))
			sc := farg(0)
			if sc <= 0 {sc = 1}
			hw := f32(FRAME_W) * 0.5 * sc
			hh := f32(FRAME_H) * 0.5 * sc
			cx, cy := f32(FRAME_W) * 0.5, f32(FRAME_H) * 0.5
			c := u32(0x80) | u32(0x80) << 8 | u32(0x80) << 16 | u32(f[3]) << 24
			m := Material {
				tme        = true,
				fst        = true,
				use_target = true,
				src_fbp    = src_fbp,
				blend      = .Lerp_As,
				atest      = 0x0d,
				wrap       = 0xa, // region clamp (2 | 2<<2)
				region     = {0, FRAME_W - 1, 0, FRAME_H - 1},
				scissor    = r.scissor,
			}
			sprite(m, {cx - hw, cy - hh}, {cx + hw, cy + hh}, {0, 0}, {FRAME_W, FRAME_H}, c)
		}
	}
	call_orig(UG_FADE_DISP2)
}

// ------------------------------------------------------------ draw area, clears & copies

@(private)
apply_draw_env :: proc(env_addr: u32) {
	if env_addr == 0 {return}
	e := guest_read(env_addr, 0x38, "draw_env")
	frame := rd64(e, 0)
	xy := rd64(e, 0x20)
	sc := rd64(e, 0x30)
	r.draw_fbp = target_of_frame(frame)
	r.xy_off = decode_xyoffset(xy)
	rect, ok := decode_scissor(sc)
	r.scissor = ok ? rect : {}
}

@(private)
hook_change_draw_area :: proc() {
	if r.mode != .Gs {apply_draw_env(arg(0))}
	call_orig(CHANGE_DRAW_AREA)
}

@(private)
hook_change_draw_area2 :: proc() {
	if r.mode != .Gs {apply_draw_env(arg(0))}
	call_orig(CHANGE_DRAW_AREA2)
}

@(private)
hook_cmn_gif_ad_make :: proc() {
	if r.mode != .Gs && arg(1) != 0 {
		fr := guest_read(arg(1), 8, "gs_frame")
		r.draw_fbp = target_of_frame(rd64(fr, 0))
		last_ad_make_fbp = r.draw_fbp
	}
	call_orig(CMN_GIF_AD_MAKE)
}

@(private)
hook_cmn_gif_ad_make2 :: proc() {
	if r.mode != .Gs && arg(1) != 0 {
		fr := guest_read(arg(1), 8, "gs_frame")
		r.draw_fbp = target_of_frame(rd64(fr, 0))
		last_ad_make_fbp = r.draw_fbp
	}
	call_orig(CMN_GIF_AD_MAKE2)
}

// DrawVramClear(u8* rgba, ?, mode, ?, buf_id): skips if mode == -1/-2;
// otherwise calls CmnGifADPacketMake2 (which sets last_ad_make_fbp), fills the
// target with rgba (no depth write), and restores draw area via ChangeDrawArea2.
@(private)
hook_draw_vram_clear :: proc() {
	mode := i32(arg(2))
	rgba_addr := arg(0)
	if drawing() && mode != -1 && mode != -2 && rgba_addr != 0 {
		c := guest_read(rgba_addr, 4, "vram_clear")
		rgba := u32(c[0]) | u32(c[1]) << 8 | u32(c[2]) << 16 | u32(c[3]) << 24
		call_orig(DRAW_VRAM_CLEAR)
		clear_color(last_ad_make_fbp, rgba, false)
		return
	}
	call_orig(DRAW_VRAM_CLEAR)
}

// Resolve a game buffer bitmask ID (1=disp, 2=draw, 4=db0, 8=db1, 16/32/64=work0..2)
// to its GS FBP in blocks via the game's frame table at 0x001892a0 (matching 0x00102f78).
@(private)
resolve_buf_fbp :: proc(buf_id: u32) -> (fbp: Target_Id, ok: bool) {
	idx: u32 = 0xffffffff
	switch buf_id {
	case 1:
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		b := guest_read(gp - 0x7bb4, 4, "buf_flip")
		if len(b) == 4 {idx = rd32(b, 0) > 0 ? 1 : 0}
	case 2:
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		b := guest_read(gp - 0x7bb4, 4, "buf_flip")
		if len(b) == 4 {idx = rd32(b, 0) < 1 ? 1 : 0}
	case 4: idx = 0
	case 8: idx = 1
	case 16: idx = 2
	case 32: idx = 3
	case 64: idx = 4
	}
	if idx > 4 {return .Display_0, false}
	tp := guest_read(0x001892a0 + idx * 4, 4, "buf_frame_ptr")
	if len(tp) < 4 {return .Display_0, false}
	fptr := rd32(tp, 0)
	if fptr == 0 {return .Display_0, false}
	fr := guest_read(fptr, 8, "gs_frame")
	if len(fr) < 8 {return .Display_0, false}
	return target_of_frame(rd64(fr, 0)), true
}

// Offscreen-to-screen keyframed buffer composite (0x00114210): draws a textured
// sprite from src_buf_id onto dst_buf_id with keyframed (x, y) offset and (u, v, w, h).
@(private)
hook_buf_composite :: proc() {
	param := arg(0)
	cur_time := i32(arg(1))
	mode := i32(arg(2))
	src_id := arg(3)
	dst_id := u32(cpu.reg(&cpu.state.r, 8).d[0]) // $t0
	if drawing() && mode != -1 && mode != -2 && param != 0 {
		src_fbp, ok_s := resolve_buf_fbp(src_id)
		dst_fbp, ok_d := resolve_buf_fbp(dst_id)
		if ok_s && ok_d {
			p := guest_read(param, 16, "buf_comp_param")
			if len(p) >= 16 {
				u0 := f32(i16(rd16(p, 0)))
				v0 := f32(i16(rd16(p, 2)))
				w := f32(i16(rd16(p, 4)))
				h := f32(i16(rd16(p, 6)))
				n_keys := i32(rd32(p, 8))
				keys_ptr := rd32(p, 12)
				x16, y16: i32 = 0, 0
				if n_keys > 0 && keys_ptr != 0 {
					ks := guest_read(keys_ptr, int(n_keys) * 12, "buf_comp_keys")
					if len(ks) >= int(n_keys) * 12 {
						i0: i32 = 0
						i1: i32 = -1
						for k in 0 ..< n_keys {
							kt := i32(rd32(ks, int(k) * 12))
							if kt == cur_time {
								i0, i1 = k, k
								break
							}
							if kt < cur_time {
								i0 = k
							} else {
								i1 = k
								break
							}
						}
						if i1 < 0 {i1 = i0}
						t0 := i32(rd32(ks, int(i0) * 12))
						x0_k := i32(rd32(ks, int(i0) * 12 + 4))
						y0_k := i32(rd32(ks, int(i0) * 12 + 8))
						t1 := i32(rd32(ks, int(i1) * 12))
						x1_k := i32(rd32(ks, int(i1) * 12 + 4))
						y1_k := i32(rd32(ks, int(i1) * 12 + 8))
						dt := t1 - t0
						if dt != 0 {
							el := cur_time - t0
							x16 = (x0_k << 4) + (((x1_k - x0_k) * el) << 4) / dt
							y16 = (y0_k << 4) + (((y1_k - y0_k) * el) << 4) / dt
						} else {
							x16 = x0_k << 4
							y16 = y0_k << 4
						}
					}
				}
				x0 := f32(x16) / 16.0
				y0 := f32(y16) / 16.0
				prev_fbp := r.draw_fbp
				r.draw_fbp = dst_fbp
				m := Material {
					tme        = true,
					fst        = true,
					use_target = true,
					src_fbp    = src_fbp,
					blend      = .Opaque,
					ztest      = .Always,
					zwrite     = true,
					scissor    = r.scissor,
				}
				sprite(m, {x0, y0}, {x0 + w, y0 + h}, {u0, v0}, {u0 + w, v0 + h}, 0x80808080)
				r.draw_fbp = prev_fbp
			}
		}
	}
	call_orig(BUF_COMPOSITE)
}

// clrColorBuffer(idx): uploads an 8x2 zeroed CLUT to CBP from TEX0 at 0x00193658 + idx*32.
@(private)
hook_clr_color_buffer :: proc() {
	if r.mode != .Gs {
		idx := arg(0)
		d := guest_read(0x00193658 + idx * 32, 8, "clut_clear")
		tex0 := rd64(d, 0)
		zeros: [64]u8
		store_rect(tex0_cpsm(tex0), tex0_cbp(tex0), 1, 8, 2, zeros[:])
	}
	call_orig(CLR_COLOR_BUFFER)
}

// GGsSetLocalMoveImage(p, dbp, dbw, dpsm, dx, dy, sbp, sbw, spsm, sx, sy, w, h)
@(private)
hook_ggs_set_local_move :: proc() {
	if r.mode != .Gs {
		sp := u32(cpu.reg(&cpu.state.r, 29).d[0])
		stk := guest_read(sp, 0x28, "local_move_args")
		p := arg(0)
		dbp := arg(1)
		dx := i32(i16(arg(4)))
		dy := i32(i16(arg(5)))
		sbp := arg(6)
		sx := rd16(stk, 0x08)
		sy := rd16(stk, 0x10)
		w := rd16(stk, 0x18)
		h := rd16(stk, 0x20)
		local_moves[p] = {
			dst_tbp = dbp,
			dx      = dx,
			dy      = dy,
			src_tbp = sbp,
			sx      = sx,
			sy      = sy,
			w       = w,
			h       = h,
		}
	}
	call_orig(GGS_SET_LOCAL_MOVE)
}

@(private)
hook_ggs_exec_local_move :: proc() {
	if drawing() {
		if lm, ok := local_moves[arg(0)]; ok {
			copy_rect(target_of_tbp(lm.dst_tbp), lm.dx, lm.dy, target_of_tbp(lm.src_tbp), lm.sx, lm.sy, lm.w, lm.h)
		}
	}
	call_orig(GGS_EXEC_LOCAL_MOVE)
}

// ------------------------------------------------------------ HUD leaves

// MbarNikoDisp(pkt*): the rhythm-bar face icons. Per entry of the list at
// *(gp-0x7a28) (count *(gp-0x7a24); {u16 x, u16 y, i32 type}) one or two
// FST SPRITEs (PRIM 0x156, ALPHA 0x44, TEST 0x3000d, CLAMP 5, TEXA TA1 0x80
// AEM, Z 1): type 0 face A, type 1 face A plus face B over its top half
// (UV height h/2, XY height h/4), types 2 and 3 face B. XY height is h/2.
@(private)
hook_mbar_niko_disp :: proc() {
	if drawing() {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		g_ := guest_read(gp - 0x7a28, 8, "niko_list")
		base, n := rd32(g_, 0), i32(rd32(g_, 4))
		if base != 0 && n > 0 && n < 64 {
			lst := guest_read(base, int(n) * 8, "niko_list")
			for k in 0 ..< int(n) {
				x, y := rd16(lst, k * 8) & 0xffff, rd16(lst, k * 8 + 2) & 0xffff
				a, b: u32
				switch rd32(lst, k * 8 + 4) {
				case 0: a = NIKO_TEX_A
				case 1: a, b = NIKO_TEX_A, NIKO_TEX_B
				case 2, 3: a = NIKO_TEX_B
				}
				if a == 0 {continue}
				niko_sprite(a, x, y, 1)
				if b != 0 {niko_sprite(b, x, y, 2)}
			}
		}
	}
	call_orig(MBAR_NIKO_DISP)
}

@(private)
niko_sprite :: proc(t: u32, x, y: i32, div: i32) {
	d := guest_read(t, 0x1c, "niko_tex")
	w, h := rd16(d, 0x18) & 0xffff, rd16(d, 0x1a) & 0xffff
	m := Material {
		tex     = tex_key(rd64(d, 0), rd64(d, 8), 0x00808000),
		tme     = true,
		fst     = true,
		blend   = .Lerp_As,
		atest   = 0xd,
		wrap    = 5,
		scissor = r.scissor,
	}
	// div 1: UV h, XY h/2; div 2: UV h/2, XY h/4 (integer halvings as the game does).
	uh := div == 1 ? h : h >> 1
	xh := div == 1 ? h >> 1 : h >> 2
	sprite(m, screen_xy((x + 0x6c0) << 4, (y + 0x790) << 4), screen_xy((x + w + 0x6c0) << 4, (y + xh + 0x790) << 4), {0, 0}, {f32(w), f32(uh)}, 0x80808080)
}

// BallThrowPoll (0x110de8): two throwers at 0x1c5c230 (0xe14 bytes each):
// +0 a live count (0: the thrower is reset, nothing drawn; decremented after
// drawing), +0xe04 the item count, items from +4 (0x1c bytes: flags byte,
// f32 x @4, y @8, TIM2 file @0x10, frame counter @0x18). In the frame
// DrawGetFrameP(2), after the CmnGifADPacketMake defaults (TEX1 0, CLAMP 0,
// RGBAQ 0x80808080), it sets TEXA 0x80_00008000, ALPHA 0x44, TEST 0x3000d and
// for each item whose flags bit 0 is set (read before the item moves) one
// PRIM 0x156 sprite: TEX0 from the picture header (after GetTim2Info), UV
// (0, 0)..(w, h), XY (x - w, y - h/2)..(x + w, y + h/2) in 1/16 pixel about
// 0x6c00/0x7900, x and y truncated after * 16. CmnGifADPacketMakeTrans sends
// it at once. The flags are read before the original runs, the positions
// and TEX0 after it.
@(private)
BALL_THROWERS :: u32(0x01c5c230)

@(private)
hook_ball_throw_poll :: proc() {
	if !drawing() {
		call_orig(BALL_THROW_POLL)
		return
	}
	todo: [2][64]bool
	for i in 0 ..< 2 {
		d := BALL_THROWERS + u32(i) * 0xe14
		hd := guest_read(d, 4, "ball_thrower")
		ct := guest_read(d + 0xe04, 4, "ball_thrower")
		n := i32(rd32(ct, 0))
		if rd32(hd, 0) == 0 || n <= 0 {continue}
		for k in 0 ..< min(int(n), 64) {
			f := guest_read(d + 4 + u32(k) * 0x1c, 1, "ball_item")
			todo[i][k] = f[0] & 1 != 0
		}
	}
	call_orig(BALL_THROW_POLL)
	for i in 0 ..< 2 {
		for k in 0 ..< 64 {
			if !todo[i][k] {continue}
			it := guest_read(BALL_THROWERS + u32(i) * 0xe14 + 4 + u32(k) * 0x1c, 0x1c, "ball_item")
			ph, _, _, ok := tim2_parse_file(rd32(it, 0x10))
			if !ok {continue}
			w, h := i32(u16(rd16(ph, 0x14))), i32(u16(rd16(ph, 0x16)))
			x := i32(transmute(f32)rd32(it, 4) * 16)
			y := i32(transmute(f32)rd32(it, 8) * 16)
			x0 := (x - w * 16 + 0x6c00) & 0xffff
			y0 := (y - (h * 16) >> 1 + 0x7900) & 0xffff
			m := Material {
				tex     = tex_key(rd64(ph, 0x18), 0, 0x00808000),
				tme     = true,
				fst     = true,
				blend   = .Lerp_As,
				atest   = 0xd,
				scissor = r.scissor,
			}
			sprite(m, screen_xy(x0, y0), screen_xy(x0 + w * 32, y0 + h * 16), {0, 0}, {f32(w), f32(h)}, 0x80808080)
		}
	}
}

// LessonRoundDisp(n) (0x10ede0, n < 10): the TIM2 record from
// lessonTim2InfoGet (0x193cb8) gets the CBP of lessonCl2InfoGet(n)'s TEX0
// (bits 37..50, 0x10ee1c..0x10ee58, stored back by the game); then, in the
// draw environment DrawGetDrawEnvP(2) (the back buffer, via the frame table
// 0x1892a0), TEST 0x3000d, TEXA 0x80_00008000, CLAMP 5, ALPHA 0x44, PRIM
// 0x156 and two sprites from set_lero_gifset (0x10ece8): UV (u0, v0)..(u1,
// v1) and XY (x, y)..(x + w, y + h) about the 2048 centre, Z 1.
// CmnGifCloseCmnPk(pk, 2) only queues the packet (CmnGifSetData, priority
// 2); CmnGifFlush sends the queue later in priority order, so the sprites
// are kept here and drawn at the queue entry the call added.
@(private)
lesson_pending: struct {
	on:       bool,
	n:        u32,
	env:      u32,
	buf:      u32,
	tex0:     u64,
	tex1:     u64,
}

@(private)
hook_lesson_round_disp :: proc() {
	n := arg(0)
	if !drawing() || n >= 10 {
		call_orig(LESSON_ROUND_DISP)
		return
	}
	gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
	fl := guest_read(gp - 0x7bb4, 4, "buf_flip")
	ep := guest_read(FRAME_TABLE + (rd32(fl, 0) == 0 ? 4 : 0), 4, "lesson_env")
	tim := guest_read(LESSON_TEX, 16, "lesson_tex")
	ci := guest_read(LESSON_CL2_IDX + n * 2, 2, "lesson_cl2_idx")
	cl := guest_read(LESSON_CL2 + u32(rd16(ci, 0) & 0xffff) * 32, 8, "lesson_cl2")
	tex0 := (rd64(tim, 0) & 0xfff8001fffffffff) | (rd64(cl, 0) & (u64(0xfffc) << 35))
	tex1 := rd64(tim, 8)
	before := rd32(guest_read(gp - 0x75d4, 4, "cmn_gif_queue"), 0)
	call_orig(LESSON_ROUND_DISP)
	after := rd32(guest_read(gp - 0x75d4, 4, "cmn_gif_queue"), 0)
	if after != before + 1 || after == 0 || after > 64 {return}
	q := guest_read(CMN_GIF_QUEUE + (after - 1) * 8, 4, "cmn_gif_queue")
	lesson_pending = {true, n, rd32(ep, 0), rd32(q, 0), tex0, tex1}
}

@(private)
emit_lesson :: proc() {
	lp := lesson_pending
	saved_fbp, saved_xy, saved_sc := r.draw_fbp, r.xy_off, r.scissor
	apply_draw_env(lp.env)
	m := Material {
		tex     = tex_key(lp.tex0, lp.tex1, 0x00808000),
		tme     = true,
		fst     = true,
		blend   = .Lerp_As,
		atest   = 0xd,
		wrap    = 5,
		scissor = r.scissor,
	}
	parts := guest_read(LESSON_PARTS + lp.n * 0x18, 0x18, "lesson_parts")
	for k in 0 ..< 2 {
		x, y := rd16(parts, k * 12 + 4), rd16(parts, k * 12 + 8)
		rc := guest_read(LESSON_RECTS + rd32(parts, k * 12) * 12, 12, "lesson_rect")
		u0, v0 := f32(rd16(rc, 0) & 0xffff), f32(rd16(rc, 2) & 0xffff)
		u1, v1 := f32(rd16(rc, 4) & 0xffff), f32(rd16(rc, 6) & 0xffff)
		w, h := rd16(rc, 8) & 0xffff, rd16(rc, 10) & 0xffff
		sprite(m, screen_xy((x + 0x800) << 4, (y + 0x800) << 4), screen_xy((x + w + 0x800) << 4, (y + h + 0x800) << 4), {u0, v0}, {u1, v1}, 0x80808080)
	}
	r.draw_fbp, r.xy_off, r.scissor = saved_fbp, saved_xy, saved_sc
}

// MbarCharSet(MBAR_CHAR* c): one FST SPRITE (PRIM 0x116, no blending; TEST
// 0x3000d, CLAMP 5, TEXA TA1 0x80 AEM from MbarGifInit) centred at the
// integer pixel (c+4, c+8). Table entry T = 0x193f20 + 12 * c[0] holds the
// texture record (TEX0, TEX1, w@0x18, h@0x1a) and scale (T+4, T+8); the half
// sizes are T.s * c.s (c+0xc, c+0x10) * w|h / 2, corners truncated to 1/16
// pixel. RGBA at c+0x14, Z 1.
@(private)
hook_mbar_char_set :: proc() {
	if drawing() && arg(0) != 0 {
		c := guest_read(arg(0), 0x18, "mbar_char")
		te := guest_read(MBAR_CHAR_TBL + rd32(c, 0) * 12, 12, "mbar_char_tbl")
		if tp := rd32(te, 0); tp != 0 {
			d := guest_read(tp, 0x1c, "mbar_tex")
			w, h := f32(rd16(d, 0x18) & 0xffff), f32(rd16(d, 0x1a) & 0xffff)
			hw := rdf32(te, 4) * rdf32(c, 0xc) * w * 0.5
			hh := rdf32(te, 8) * rdf32(c, 0x10) * h * 0.5
			cx, cy := f32(i32(rd32(c, 4))), f32(i32(rd32(c, 8)))
			x0, y0 := i32((cx - hw) * 16) + 0x6c00, i32((cy - hh) * 16) + 0x7900
			x1, y1 := i32((cx + hw) * 16) + 0x6c00, i32((cy + hh) * 16) + 0x7900
			sprite(mbar_char_mat(d), screen_xy(x0, y0), screen_xy(x1, y1), {0, 0}, {w, h}, rd32(c, 0x14))
		}
	}
	call_orig(MBAR_CHAR_SET)
}

// MbarCharSet2(MBAR_CHAR2* c): as MbarCharSet but with explicit integer
// pixel corners: (c+4 + c+0x14, c+8 + c+0x18) to (c+0xc + c+0x1c, c+0x10 +
// c+0x20), each shifted to 12.4; RGBA at c+0x24.
@(private)
hook_mbar_char_set2 :: proc() {
	if drawing() && arg(0) != 0 {
		c := guest_read(arg(0), 0x28, "mbar_char")
		te := guest_read(MBAR_CHAR_TBL + rd32(c, 0) * 12, 12, "mbar_char_tbl")
		if tp := rd32(te, 0); tp != 0 {
			d := guest_read(tp, 0x1c, "mbar_tex")
			w, h := f32(rd16(d, 0x18) & 0xffff), f32(rd16(d, 0x1a) & 0xffff)
			ri :: proc(c: []u8, o: int) -> i32 {return i32(rd32(c, o))}
			x0, y0 := (ri(c, 4) + ri(c, 0x14)) * 16 + 0x6c00, (ri(c, 8) + ri(c, 0x18)) * 16 + 0x7900
			x1, y1 := (ri(c, 0xc) + ri(c, 0x1c)) * 16 + 0x6c00, (ri(c, 0x10) + ri(c, 0x20)) * 16 + 0x7900
			sprite(mbar_char_mat(d), screen_xy(x0, y0), screen_xy(x1, y1), {0, 0}, {w, h}, rd32(c, 0x24))
		}
	}
	call_orig(MBAR_CHAR_SET2)
}

@(private)
mbar_char_mat :: proc(d: []u8) -> Material {
	return Material {
		tex     = tex_key(rd64(d, 0), rd64(d, 8), 0x00808000),
		tme     = true,
		fst     = true,
		blend   = .Opaque,
		atest   = 0xd,
		wrap    = 5,
		scissor = r.scissor,
	}
}

// ExamDispOn(...): rhythm grade meter (stage HUD, Stage 5b/5c).
@(private)
hook_exam_disp_on :: proc() {
	call_orig(EXAM_DISP_ON)
}

// examCharSet(EXAM_CHAR* c, pkt*): one FST SPRITE. TEX0 c+0, TEX1 c+8,
// ALPHA 0x44, PRIM 0x116 | ABE from c+0x24, CLAMP 5, TEST 0x3000d, TEXA TA1
// 0x80 AEM, RGBA (c+0x30, c+0x31, c+0x32, 0x80). Top left (12.4) is c+0x14 /
// c+0x16 minus trunc(anchor c+0x20|0x22 * scale c+0x28|0x2c), size
// trunc(w|h (c+0x18|0x1a) * scale * 16); UV from (c+0x1c, c+0x1e) to
// (u + w + 0.5, v + h + 0.5).
@(private)
hook_exam_char_set :: proc() {
	if drawing() && arg(0) != 0 {
		c := guest_read(arg(0), 0x34, "exam_char")
		sx, sy := rdf32(c, 0x28), rdf32(c, 0x2c)
		w, h := rd16(c, 0x18) & 0xffff, rd16(c, 0x1a) & 0xffff
		u, v := rd16(c, 0x1c) & 0xffff, rd16(c, 0x1e) & 0xffff
		x0 := (rd16(c, 0x14) & 0xffff) - i32(f32(rd16(c, 0x20) & 0xffff) * sx)
		y0 := (rd16(c, 0x16) & 0xffff) - i32(f32(rd16(c, 0x22) & 0xffff) * sy)
		x1 := x0 + i32(f32(w) * sx * 16)
		y1 := y0 + i32(f32(h) * sy * 16)
		m := Material {
			tex     = tex_key(rd64(c, 0), rd64(c, 8), 0x00808000),
			tme     = true,
			fst     = true,
			blend   = (rd16(c, 0x24) & 1) != 0 ? .Lerp_As : .Opaque,
			atest   = 0xd,
			wrap    = 5,
			scissor = r.scissor,
		}
		col := u32(c[0x30]) | u32(c[0x31]) << 8 | u32(c[0x32]) << 16 | 0x80 << 24
		sprite(m, screen_xy(x0 & 0xffff, y0 & 0xffff), screen_xy(x1 & 0xffff, y1 & 0xffff), {f32(u), f32(v)}, {f32(u + w) + 0.5, f32(v + h) + 0.5}, col)
	}
	call_orig(EXAM_CHAR_SET)
}

// ------------------------------------------------------------ the movie

// Whether the port's movie player (video/) shows its pictures natively:
// the movie is the title screen's attract movie, so it goes with "title".
movie_native :: proc() -> bool {return r.mode != .Gs && .Title in r.native}

// Whether the movie's pictures still go to the GS (the GS path's picture is
// shown or compared).
movie_gs :: proc() -> bool {return r.mode != .Native || !movie_native()}

// sceGsSwapDBuffDc's part for the native picture when the movie player
// does not call it (native mode): which & 1 == 0 draws into buffer 1.
movie_swap :: proc(which: u32) {
	r.draw_fbp = display_target(which)
	r.xy_off = {2048 - FRAME_W / 2, 2048 - FRAME_H / 2 + r.half_y}
	r.scissor = {}
	clear(r.draw_fbp)
}

// The movie's texture: the picture as decoded (RGBA8, 640 x 448), its own
// buffer rather than an upload, since nothing else reads it.
@(private)
movie_tex: core.Vk_Buf

// One field of a movie picture (field 0 with `upload`): the sprite the GS
// path draws (TEX0 0xe_a802_9180 decal, TEX1 linear, UV 0.5 .. 640.5 x
// 448.5 over the 640 x 224 frame, the field's half line).
movie_picture :: proc(rgba: []u32, upload: bool) {
	n := 640 * 448
	if len(rgba) < n {return}
	if upload || movie_tex.buf == 0 {
		if movie_tex.buf != 0 {tex_buf_retire(movie_tex)}
		movie_tex = tex_buf_get(n * 4)
		gpu_write(movie_tex, ([^]u8)(raw_data(rgba))[:n * 4])
	}
	m := Material {
		tme    = true,
		fst    = true,
		tex    = tex_key(0xe_a802_9180, 0x60, 0x00800000),
		blend  = .Opaque,
		ztest  = .Off,
		zwrite = false,
		wrap   = 5, // clamp: the buffer is 640 x 448, not TEX0's 1024 x 1024 (the sprite samples inside it)
	}
	y := -half_line()
	c := u32(0x80808080)
	v := [4]Vert {
		{p = {0, y}, q = 1, st = {0.5, 0.5}, c = c},
		{p = {FRAME_W, y}, q = 1, st = {640.5, 0.5}, c = c},
		{p = {0, FRAME_H + y}, q = 1, st = {0.5, 448.5}, c = c},
		{p = {FRAME_W, FRAME_H + y}, q = 1, st = {640.5, 448.5}, c = c},
	}
	append(&g.draws, Draw{kind = .Tri, fbp = r.draw_fbp, mat = m, tex = movie_tex.addr, tsize = {640, 448}, first = len(g.verts), count = 6})
	append(&g.verts, v[0], v[1], v[2], v[1], v[3], v[2])
	mark_fbp_native(r.draw_fbp, true)
	touch_target(r.draw_fbp)
	stats.draws += 1
}
