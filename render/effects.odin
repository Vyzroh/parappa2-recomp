package render

// Stage 5d native post-processing & special effects:
// - PrSceneObject::ApplyDepthOfField (0x0014f9b8): multi-pass 4-tap supersampled
//   downsample + Z-gated bilinear composite onto the scene color buffer.

import "core:math"
import cpu "ps:ps2/cpu"

PR_APPLY_DOF :: 0x0014f9b8 // PrSceneObject::ApplyDepthOfField(PrSceneObject*)

// Title Menderer, AwfulBackground, FadeFrameImage, and Noodle hooks (15 addresses)
MENDERER_CTRL_TITLE_DISP :: 0x00115468 // MendererCtrlTitleDisp()
PR_CREATE_MENDERER_TEX :: 0x00153400 // PrCreateMendererTexture()
CREATE_MENDERER_TEX :: 0x001531c0 // CreateMendererTexture(f32)
PR_RENDER_MENDERER :: 0x00152458 // PrRenderMenderer()
DRAW_MENDERER :: 0x00151dd0 // DrawMenderer()
PR_DRAW_AWFUL_BG :: 0x00153910 // PrDrawAwfulBackground(sceGsFrame)
PR_UPDATE_AWFUL_MENDERER :: 0x00153d50 // PrUpdateAwfulMenderer()
PR_WAIT_MENDERER_TEX :: 0x001534e8 // PrWaitMendererTexture(sceGsDrawEnv1*, sceGsFrame*, sceGsXyoffset*)
PR_FADE_FRAME_IMAGE :: 0x001536c8 // PrFadeFrameImage(f32 ratio)
PR_CREATE_ALPHA_MOD :: 0x00154058 // PrCreateAlphaModulation()
PR_BLEND_NOODLE_IMAGE :: 0x001541a8 // PrBlendNoodleImage(mode)
DRAW_NOODLE_STRIP :: 0x00150fb0 // DrawNoodleStrip(...)
DRAW_NOODLE_STRIP_INIT :: 0x001519a0 // DrawNoodleStrip copy/setup
DRAW_NOODLE_STRIP_WRAP :: 0x00151a40 // DrawNoodleStrip wrapper

// Contour blur trail hooks (3 addresses)
PR_SET_CONTOUR_BLUR_ALPHA :: 0x00145018 // PrSetContourBlurAlpha(f32)
PR_MODEL_SAVE_CONTOUR :: 0x00156f50 // PrModelObject::SaveContour
SPM_NODE_SAVE_CONTOUR :: 0x00156ff8 // SpmComplexNode::SaveContour

@(private)
fx_state: struct {
	contour_blur_alpha: f32,
	menderer_phase:     f32,
}

@(private)
register_effects_hooks :: proc() {
	hook_register(PR_APPLY_DOF, hook_apply_dof)
	hook_register(MENDERER_CTRL_TITLE_DISP, proc() {scene_call(.Title, MENDERER_CTRL_TITLE_DISP)})
	hook_register(PR_CREATE_MENDERER_TEX, proc() {call_orig(PR_CREATE_MENDERER_TEX)})
	hook_register(CREATE_MENDERER_TEX, hook_create_menderer_tex)
	hook_register(PR_RENDER_MENDERER, proc() {call_orig(PR_RENDER_MENDERER)})
	hook_register(DRAW_MENDERER, proc() {call_orig(DRAW_MENDERER)})
	hook_register(PR_DRAW_AWFUL_BG, hook_draw_awful_bg)
	hook_register(PR_UPDATE_AWFUL_MENDERER, proc() {call_orig(PR_UPDATE_AWFUL_MENDERER)})
	hook_register(PR_WAIT_MENDERER_TEX, hook_wait_menderer_tex)
	hook_register(PR_FADE_FRAME_IMAGE, hook_fade_frame_image)
	hook_register(PR_CREATE_ALPHA_MOD, hook_create_alpha_mod)
	hook_register(PR_BLEND_NOODLE_IMAGE, hook_blend_noodle_image)
	hook_register(DRAW_NOODLE_STRIP, hook_draw_noodle_strip)
	hook_register(DRAW_NOODLE_STRIP_INIT, hook_draw_noodle_strip_init)
	hook_register(DRAW_NOODLE_STRIP_WRAP, proc() {call_orig(DRAW_NOODLE_STRIP_WRAP)})
	hook_register(PR_SET_CONTOUR_BLUR_ALPHA, hook_set_contour_blur_alpha)
	hook_register(PR_MODEL_SAVE_CONTOUR, proc() {call_orig(PR_MODEL_SAVE_CONTOUR)})
	hook_register(SPM_NODE_SAVE_CONTOUR, proc() {call_orig(SPM_NODE_SAVE_CONTOUR)})
}

// Evaluate a prlib SpcTrack<float> at `time` (matching 0x0014c718 / 0x0014b660).
@(private)
eval_spc_track :: proc(track_addr: u32, time: f32, clamp_pos: bool) -> f32 {
	if track_addr == 0 {return 0}
	hdr := guest_read(track_addr, 0x14, "dof_track")
	if len(hdr) < 0x14 {return 0}
	interp := hdr[0]
	flags := rd16(hdr, 2)
	count := int(rd32(hdr, 4))
	times_ptr := rd32(hdr, 0x0c)
	if count <= 0 {return 0}
	val_base := track_addr + 0x10
	if count == 1 || times_ptr == 0 {
		v := rdf32(hdr, 0x10)
		return clamp_pos && v <= 0 ? 1e-7 : v
	}
	ts := guest_read(times_ptr, count * 4, "dof_track_t")
	if len(ts) < count * 4 {return rdf32(hdr, 0x10)}
	t := time
	t_last := rdf32(ts, (count - 1) * 4)
	if (flags & 1) != 0 && t_last > 0 {
		t = math.mod(t, t_last)
		if t < 0 {t += t_last}
	}
	val_stride := interp == 0 ? 12 : 4
	t_first := rdf32(ts, 0)
	if t <= t_first {
		v := rdf32(hdr, 0x10)
		return clamp_pos && v <= 0 ? 1e-7 : v
	}
	if t >= t_last {
		vb := guest_read(val_base + u32((count - 1) * val_stride), 4, "dof_track_v")
		v := len(vb) >= 4 ? rdf32(vb, 0) : 0
		return clamp_pos && v <= 0 ? 1e-7 : v
	}
	// Binary search for segment [lo, lo+1] containing t.
	lo, hi := 0, count - 1
	for lo + 1 < hi {
		mid := (lo + hi) >> 1
		if rdf32(ts, mid * 4) <= t {lo = mid} else {hi = mid}
	}
	t0 := rdf32(ts, lo * 4)
	t1 := rdf32(ts, (lo + 1) * 4)
	dt := t1 - t0
	u := dt > 0 ? clamp((t - t0) / dt, 0, 1) : 0
	seg := guest_read(val_base + u32(lo * val_stride), val_stride * 2, "dof_track_v")
	if len(seg) < val_stride * 2 {return 0}
	v0 := rdf32(seg, 0)
	v1 := rdf32(seg, val_stride)
	res: f32
	switch interp {
	case 0: // cubic Hermite
		out0 := rdf32(seg, 8)
		in1 := rdf32(seg, val_stride + 4)
		u2 := u * u
		u3 := u2 * u
		res = (2 * u3 - 3 * u2 + 1) * v0 + (u3 - 2 * u2 + u) * dt * out0 + (-2 * u3 + 3 * u2) * v1 + (u3 - u2) * dt * in1
	case 1: // linear
		res = v0 + (v1 - v0) * u
	case: // constant
		res = v0
	}
	if clamp_pos && res <= 0 {return 1e-7}
	return res
}

// PrSceneObject::ApplyDepthOfField(PrSceneObject* scene)
@(private)
hook_apply_dof :: proc() {
	scene := arg(0)
	if drawing() && scene != 0 {
		sc := guest_read(scene, 0x98, "dof_scene")
		if len(sc) >= 0x98 {
			cam := rd32(sc, 0x6c)
			cm: []u8
			cam_has_dof := false
			if cam != 0 {
				cm = guest_read(cam, 0xa4, "dof_cam")
				cam_has_dof = len(cm) >= 0xa4 && (rd16(cm, 6) & 8) != 0
			}
			blur_level := cam_has_dof ? rd32(cm, 0x98) : rd32(sc, 0x8c)
			work_pages := i32(rd32(sc, 0x94))
			if blur_level > 0 && work_pages != -1 {
				time := rdf32(sc, 0x7c)
				focal_z := cam_has_dof ? eval_spc_track(rd32(cm, 0x9c), time, true) : rdf32(sc, 0x84)
				defocus_z := cam_has_dof ? eval_spc_track(rd32(cm, 0xa0), time, false) : rdf32(sc, 0x88)
				if focal_z > 0 && defocus_z > focal_z {
					scene_fbp := target_of_frame(rd64(sc, 0x50))
					work_fbp := target_of_pages(u32(work_pages))
					w := i32(rd32(sc, 0x74))
					h := i32(rd32(sc, 0x78))
					if w <= 0 {w = FRAME_W}
					if h <= 0 {h = FRAME_H}

					// Read Z projection coefficients from PrSPRAM_DATA (*(gp - 0x76e4) + 0x1c8..0x1dc).
					gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
					sp_ptr := guest_read(gp - 0x76e4, 4, "dof_spram_ptr")
					if len(sp_ptr) == 4 && rd32(sp_ptr, 0) != 0 {
						zp := guest_read(rd32(sp_ptr, 0) + 0x1c8, 0x18, "dof_zproj")
						if len(zp) >= 0x18 {
							m22 := rdf32(zp, 0x00)
							m23 := rdf32(zp, 0x04)
							m32 := rdf32(zp, 0x10)
							m33 := rdf32(zp, 0x14)
							z_span := defocus_z - focal_z
							prev_fbp := r.draw_fbp

							dw, dh := w / 2, h
							for pass := u32(1); pass <= blur_level; pass += 1 {
								// Pass A: the game's 4-sprite supersampled downsample scene_fbp -> work_fbp (dw x dh)
								// (PrAddSpriteDefinitionSuperSampled 0x150308). Every tap is Cs*FIX with FIX 0x21,
								// the first written alone and the other three added. Tap offsets in 1/16 texel:
								// U 8-3*rx and 8+5*rx with rx = w/dw, V 8 and 8+2*ry with ry = 2*h/dh; the start
								// coordinate is clamped at 0, the end is not.
								rx := (u32(w) * 4 / u32(max(i32(1), dw))) >> 2
								ry := u32(h) * 2 / u32(max(i32(1), dh))
								uoff := [2]i32{8 - 3 * i32(rx), 8 + 5 * i32(rx)}
								voff := [2]i32{8, 8 + 2 * i32(ry)}
								r.draw_fbp = work_fbp
								for tap in 0 ..< 4 {
									dm := Material {
										tme        = true,
										fst        = true,
										use_target = true,
										src_fbp    = scene_fbp,
										tex        = {bilinear = true, tcc = 1},
										blend      = tap == 0 ? .Mul_Fix : .Add_Fix,
										fix        = 0x80, // FIX 0x21 is applied in the vertex colour so the shader floors Cs*FIX>>7 per tap
										ztest      = .Off,
										zwrite     = false,
										wrap       = 0xa, // region clamp
										region     = {0, w - 1, 0, h - 1},
										scissor    = {0, 0, dw, dh},
									}
									uo, vo := uoff[tap & 1], voff[tap >> 1]
									u0 := f32(max(i32(0), uo)) / 16
									v0 := f32(max(i32(0), vo)) / 16
									u1 := f32(w * 16 + uo) / 16
									v1 := f32(h * 16 + vo) / 16
									sprite(dm, {0, 0}, {f32(dw), f32(dh)}, {u0, v0}, {u1, v1}, 0x80212121)
								}

								// Pass B: Z-gated bilinear upsample work_fbp -> scene_fbp (w x h).
								d := focal_z + z_span * f32(pass) * 0.25
								denom := m23 * d + m33
								z_raw := denom != 0 ? (m22 * d + m32) / denom : 0
								// The game converts with fptoui and the sprite writes it to XYZ2 shifted left by 4
								// (PrAddSpriteDefinition 0x150150), wrapping in 32 bits.
								z_u := z_raw > 0 ? u32(min(z_raw, 4294967040.0)) : 0
								// The scene's GS Z is the projected z in 1/16 units (the 3D path's ftoi4), while
								// the native mesh depth is the projected z itself. GEQUAL passes where
								// floor(16*zs) <= (z_u << 4), i.e. zs < (z_u << 4 + 1) / 16 in mesh units.
								z_ndc := f32(clamp((f64(z_u << 4) + 1) / 16 * f64(m3d.z_inv_max), 0, 1))
								r.draw_fbp = scene_fbp
								cm_mat := Material {
									tme        = true,
									fst        = true,
									use_target = true,
									src_fbp    = work_fbp,
									tex        = {bilinear = true, tcc = 1},
									blend      = .Lerp_Fix,
									fix        = 0x60,
									ztest      = .Gequal,
									zwrite     = false,
									wrap       = 0xa, // region clamp
									region     = {0, dw - 1, 0, dh - 1},
									scissor    = {0, 0, w, h}, // PrAddDrawAreaDefinition on the scene rect
								}
								sprite(cm_mat, {0, 0}, {f32(w), f32(h)}, {0.5, 0.5}, {f32(dw) + 0.5, f32(dh) + 0.5}, 0x80808080, z_ndc)

								// After pass 1, shrink work area to w/4 x h/2 for wider blur kernel.
								if pass == 1 {
									dw = max(i32(1), w / 4)
									dh = max(i32(1), h / 2)
								}
							}
							r.draw_fbp = prev_fbp
						}
					}
				}
			}
		}
	}
	call_orig(PR_APPLY_DOF)
}

// ------------------------------------------------------------ Menderer, AwfulBG & Noodles

// CreateMendererTexture(f32): runs original to update strip wave timers at
// 0x01c765f0+s*0xf0, then renders the 5 animated 256x16 noodle strips natively.
@(private)
hook_create_menderer_tex :: proc() {
	call_orig(CREATE_MENDERER_TEX)
	if drawing() {
		emit_menderer_texture()
	}
}

// PrWaitMendererTexture (0x1534e8): when CreateMendererTexture has queued
// strips (gp-0x7678 set; cleared here), it moves the 256 x 80 strip block
// from the work frame to the menderer texture: DBP *(gp-0x7688) (the TBP
// PrInitializeMenderer 0x152378 was given), DBW 4, DSA (0, 16)
// (PrInitializeTextureCreation 0x153088..0x153154). The texture store gets
// the same block (store_menderer_copy).
@(private)
hook_wait_menderer_tex :: proc() {
	if r.mode != .Gs {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		f := guest_read(gp - 0x7688, 0x14, "menderer_wait")
		if rd32(f, 0x10) != 0 {store_menderer_copy(rd32(f, 0) & 0x3fff)}
	}
	call_orig(PR_WAIT_MENDERER_TEX)
}

// PrDrawAwfulBackground(sceGsFrame): arms title_state.awful_pending so that
// after Tim2LoadPicture uploads the swirl TIM2 texture/CLUT inside call_orig
// and right before WaveCtrlDisp/CG_WaveDisp waves the buffer, emit_awful_bg_quad
// draws the rotated repeating swirl quad in exact hardware order.
@(private)
hook_draw_awful_bg :: proc() {
	frame := u64(cpu.reg(&cpu.state.r, 4).d[0])
	if drawing() {
		title_state.awful_pending = true
		title_state.awful_frame = frame
	}
	call_orig(PR_DRAW_AWFUL_BG)
	if title_state.awful_pending {
		title_state.awful_pending = false
		if drawing() {
			emit_awful_bg_quad(frame)
		}
	}
}

// PrFadeFrameImage(f32 ratio): fullscreen untextured fade onto r.draw_fbp.
@(private)
hook_fade_frame_image :: proc() {
	ratio := farg(0)
	if drawing() && ratio != 0 {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		cb := guest_read(gp - 0x7418, 4, "fade_frame_col")
		if len(cb) == 4 {
			rgb := rd32(cb, 0) & 0xffffff
			a := u32(clamp(i32(ratio * 128.0 + 0.5), 0, 255))
			m := Material {
				blend   = .Lerp_As,
				ztest   = .Off,
				zwrite  = false,
				scissor = r.scissor,
			}
			sprite(m, {0, 0}, {FRAME_W, FRAME_H}, {}, {}, rgb | (a << 24))
		}
	}
	call_orig(PR_FADE_FRAME_IMAGE)
}

// PrCreateAlphaModulation(): runs original to update the 8-blob VU1 params at
// 0x00378170, then evaluates MENDERER_DRAW_MESH (0x1a90) and upscales alpha-only
// (FBMSK 0x00ffffff) onto the active display buffer.
@(private)
hook_create_alpha_mod :: proc() {
	call_orig(PR_CREATE_ALPHA_MOD)
	if drawing() {
		emit_alpha_modulation()
	}
}

// DrawNoodleStripChunk(mat): saves pre-update color phases *(gp - 0x76a0/-0x769c),
// runs original so PrNoodlePositionData[115] is updated, then draws all strip quads.
@(private)
hook_draw_noodle_strip :: proc() {
	mat_addr := arg(0)
	col_h, col_v: f32
	if drawing() {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		cb := guest_read(gp - 0x76a0, 8, "noodle_col_phase")
		if len(cb) == 8 {
			col_h = rdf32(cb, 0)
			col_v = rdf32(cb, 4)
		}
	}
	call_orig(DRAW_NOODLE_STRIP)
	if drawing() {
		emit_noodle_strips(mat_addr, col_h, col_v)
	}
}

// DrawNoodleStrip setup (0x001519a0): copies active frame (*(gp - 0x7680)<<5)
// into the noodle work target (*(gp - 0x7684)<<5).
@(private)
hook_draw_noodle_strip_init :: proc() {
	if drawing() {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		sb := guest_read(gp - 0x7684, 8, "noodle_fbps")
		if len(sb) == 8 {
			dst_fbp := target_of_pages(rd32(sb, 0))
			src_fbp := target_of_pages(rd32(sb, 4))
			if src_fbp != dst_fbp {
				copy_rect(dst_fbp, 0, 0, src_fbp, 0, 0, FRAME_W, FRAME_H)
			}
		}
	}
	call_orig(DRAW_NOODLE_STRIP_INIT)
}

// PrBlendNoodleImage(mode): composites noodle work target (*(gp - 0x7684)<<5)
// back onto r.draw_fbp with Lerp_Fix(0x40) (mode != 0) or Lerp_Ad (mode == 0).
// Exact regs from 0x1541a8: TEX1=0 (nearest), CLAMP=5, TEST=0x30000 (Always),
// UV=(0.5, 0.5)..(640.5, 224.5), XYZ2=(0x6c00,0x7900)..(0x9400,0x8700).
@(private)
hook_blend_noodle_image :: proc() {
	mode := arg(0)
	if drawing() {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		sb := guest_read(gp - 0x7684, 8, "noodle_src")
		if len(sb) == 8 {
			src_fbp := target_of_pages(rd32(sb, 0))
			dst_fbp := target_of_pages(rd32(sb, 4))
			prev_fbp := r.draw_fbp
			r.draw_fbp = dst_fbp
			m := Material {
				tme        = true,
				fst        = true,
				tex        = {bilinear = false, tcc = 1, tfx = 0},
				use_target = true,
				src_fbp    = src_fbp,
				blend      = mode != 0 ? .Lerp_Fix : .Lerp_Ad,
				fix        = 0x40,
				ztest      = .Always,
				zwrite     = false,
				wrap       = 5, // CLAMP
				scissor    = {0, 0, FRAME_W, FRAME_H},
			}
			// sprite.vert adds +0.5 so pixel (x,y) samples at v.p=(x,y); UV=(0.5,0.5)..(640.5,224.5)
			// lands at texel centre (x+0.5, y+0.5) on both triangles for nearest sampling.
			sprite(m, {0, 0}, {FRAME_W, FRAME_H}, {0.5, 0.5}, {f32(FRAME_W) + 0.5, f32(FRAME_H) + 0.5}, 0x80808080)
			r.draw_fbp = prev_fbp
		}
	}
	call_orig(PR_BLEND_NOODLE_IMAGE)
}

// PrSetContourBlurAlpha(f32): records contour trail blur alpha.
@(private)
hook_set_contour_blur_alpha :: proc() {
	if r.mode != .Gs {
		fx_state.contour_blur_alpha = farg(0)
	}
	call_orig(PR_SET_CONTOUR_BLUR_ALPHA)
}
