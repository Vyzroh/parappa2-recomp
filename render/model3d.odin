package render

// Stage 5c 3D model / scene hooks (prlib): tracks PrSceneObject / PrSPRAM_DATA
// transforms & constants, submits static Ctx1/Ctx2/Screen nodes via mesh3d.vert,
// Z-sorts Ctx2 transparent draws at MergeRender, and hooks dynamic/EE-core nodes.

import "core:fmt"
import "core:slice"
import "core:strings"
import cpu "ps:ps2/cpu"

// Stage 5c prlib & 3D scene hooks (17 addresses)
SPM_NODE_CHANGE_PTR :: 0x00145238 // SpmNode::ChangePointer
PR_SCENE_RENDER :: 0x001458f0 // PrSceneObject::Render
PR_SCENE_INIT_VU1 :: 0x00145ce8 // PrSceneObject::InitializeVu1
PR_START_RENDER :: 0x00144388 // PrRenderStuff::StartRender
PR_MERGE_RENDER :: 0x00144608 // PrRenderStuff::MergeRender
PR_WAIT_RENDER :: 0x001443c0 // PrRenderStuff::WaitRender
SPM_RENDER_CTX1_NODE :: 0x00148608 // SpmNode::RenderContext1Node
SPM_RENDER_SCREEN_NODE :: 0x00148810 // SpmNode::RenderScreenModelNode
SPM_RENDER_BG_SCREEN :: 0x001489e0 // SpmNode::RenderBackgroundScreenModel
SPM_RENDER_CTX2_NODE :: 0x00148bb0 // SpmNode::RenderContext2Node
SPM_RENDER_CLUSTER :: 0x0014eac8 // SpmClusterGeometryNode::RenderClusterNode
SPM_RENDER_SHAPE :: 0x0014ee90 // SpmShapeNode::RenderShapeNode
PR_RENDER_NODE_EE :: 0x00149498 // PrRenderStuff::RenderNodeEECore
SPM_RENDER_CONTOUR :: 0x00157180 // SpmComplexNode::RenderContour
MN_SCENE_DRAW :: 0x00124130 // MNScene_Draw (Menu3D scene gate)
TS_MENU_DRAW :: 0x00127998 // TsMenu_Draw (Menu3D HUD/text scene gate)
P3_STR_DISP_DS :: 0x00121cc0 // p3StrDispDs (Intro3D scene gate)
DRAW_CTRL_MAIN :: 0x00115630 // DrawCtrlMain (Intro3D/Stage1 top-level draw gate)
MBAR_DISP_SCENE :: 0x0011afb0 // MbarDispScene (Stage1 rhythm/exam HUD scene gate)
MBAR_DISP_GUI_SCENE :: 0x0011b610 // MbarDispGuiScene (Stage1 rhythm bar 3D HUD gate)

@(private)
Ctx2_Item :: struct {
	z_key:   f32,
	prio:    u32,
	seq:     int,
	fbp:     Target_Id,
	mat:     Material,
	ubo:     Mesh_UBO,
	count:   int,
	cull:    u8,
	screen:  bool,
	z_fixed: bool,
}

@(private)
m3d: struct {
	scene_fbp:      Target_Id,
	scene_scissor:  [4]i32,
	mat_screen:     [16]f32,
	mat_clip:       [16]f32, // VU1 4..7: the guard band programs 0x378/0xa58/0xd88/0x1388 drop triangles by
	mat_clip_box:   [16]f32, // VU1 13..16 (spram+0x160): the screen box program 0x6d8 cuts triangles at
	screen_mat:     [16]f32,
	eye_pos:        [3]f32,
	global_opacity: f32,
	z_inv_max:      f32,
	ofs_y:          f32, // scene XYOFFSET OFY/16 - (2048 - FRAME_H/2): the field half-line offset the 3D draws use
	ofs_valid:      bool, // inside PrSceneObject::Render, where ofs_y is the scene's own offset
	ctx2_queue:           [dynamic]Ctx2_Item,
	ctx2_seq:             int,
	mbar_depth:           int,
	screen_depth_cleared: bool,
}

@(private)
register_model3d_hooks :: proc() {
	m3d.global_opacity = 1
	m3d.z_inv_max = 1.0 / 4294967296.0
	hook_register(SPM_NODE_CHANGE_PTR, hook_spm_change_ptr)
	hook_register(PR_SCENE_RENDER, hook_pr_scene_render)
	hook_register(PR_SCENE_INIT_VU1, hook_pr_scene_init_vu1)
	hook_register(PR_START_RENDER, hook_pr_start_render)
	hook_register(PR_MERGE_RENDER, hook_pr_merge_render)
	hook_register(PR_WAIT_RENDER, hook_pr_wait_render)
	hook_register(SPM_RENDER_CTX1_NODE, hook_spm_render_ctx1)
	hook_register(SPM_RENDER_SCREEN_NODE, hook_spm_render_screen)
	hook_register(SPM_RENDER_BG_SCREEN, hook_spm_render_bg_screen)
	hook_register(SPM_RENDER_CTX2_NODE, hook_spm_render_ctx2)
	hook_register(SPM_RENDER_CLUSTER, hook_spm_render_cluster)
	hook_register(SPM_RENDER_SHAPE, hook_spm_render_shape)
	hook_register(PR_RENDER_NODE_EE, hook_pr_render_node_ee)
	hook_register(SPM_RENDER_CONTOUR, hook_spm_render_contour)
	hook_register(MN_SCENE_DRAW, proc() {scene_call(.Menu3D, MN_SCENE_DRAW)})
	hook_register(TS_MENU_DRAW, proc() {scene_call(.Menu3D, TS_MENU_DRAW)})
	hook_register(P3_STR_DISP_DS, proc() {scene_call(.Intro3D, P3_STR_DISP_DS)})
	hook_register(DRAW_CTRL_MAIN, proc() {
		sc: Scene = .Intro3D in r.native ? .Intro3D : .Stage1
		scene_call(sc, DRAW_CTRL_MAIN)
	})
	hook_register(MBAR_DISP_SCENE, proc() {
		m3d.mbar_depth += 1
		defer m3d.mbar_depth -= 1
		scene_call(mbar_scene(), MBAR_DISP_SCENE)
	})
	hook_register(MBAR_DISP_GUI_SCENE, proc() {
		m3d.mbar_depth += 1
		defer m3d.mbar_depth -= 1
		scene_call(mbar_scene(), MBAR_DISP_GUI_SCENE)
	})
}

// The rhythm bar belongs to whichever scene DrawCtrlMain runs under: Stage1 in
// gameplay, Intro3D in the attract demo.
@(private)
mbar_scene :: proc() -> Scene {return r.scene == .Intro3D ? .Intro3D : .Stage1}

@(private)
mat4_read :: proc(addr: u32, what: string) -> (m: [16]f32) {
	b := guest_read(addr, 64, what)
	if len(b) < 64 {return}
	for i in 0 ..< 16 {m[i] = rdf32(b, i * 4)}
	return
}

// Column-major 4x4 matrix multiply: out = a * b.
@(private)
mat4_mul :: proc(a, b: [16]f32) -> (out: [16]f32) #no_bounds_check { // indices < 16 by construction
	for col in 0 ..< 4 {
		bx, by, bz, bw := b[col * 4 + 0], b[col * 4 + 1], b[col * 4 + 2], b[col * 4 + 3]
		for row in 0 ..< 4 {
			out[col * 4 + row] = a[0 * 4 + row] * bx + a[1 * 4 + row] * by + a[2 * 4 + row] * bz + a[3 * 4 + row] * bw
		}
	}
	return
}

@(private)
mat4_mul_vec4 :: proc(m: [16]f32, v: [4]f32) -> [4]f32 {
	return {
		m[0] * v[0] + m[4] * v[1] + m[8] * v[2] + m[12] * v[3],
		m[1] * v[0] + m[5] * v[1] + m[9] * v[2] + m[13] * v[3],
		m[2] * v[0] + m[6] * v[1] + m[10] * v[2] + m[14] * v[3],
		m[3] * v[0] + m[7] * v[1] + m[11] * v[2] + m[15] * v[3],
	}
}

// ------------------------------------------------------------ load & scene hooks

@(private)
hook_spm_change_ptr :: proc() {
	node := arg(0)
	call_orig(SPM_NODE_CHANGE_PTR)
	if r.mode != .Gs && node != 0 {
		spm_extract_node(node)
	}
}

@(private)
hook_pr_scene_render :: proc() {
	scene := arg(0)
	if r.mode != .Gs && scene != 0 {
		sc := guest_read(scene + 0x50, 0x28, "pr_scene")
		if len(sc) >= 0x28 {
			frame := rd64(sc, 0)
			// scene+0x58 is XYOFFSET; the ZBUF the 3D path draws with is the global at 0x377b08
			// (ApplyDepthOfField 0x14f9b8 loads it to set and restore ZBUF_1).
			zg := guest_read(0x00377b08, 8, "pr_zbuf")
			zbuf := len(zg) == 8 ? rd64(zg, 0) : 0
			m3d.scene_fbp = target_of_frame(frame)
			// scene+0x58 is the XYOFFSET_1 the scene draws with (0x7908 on half-offset fields).
			m3d.ofs_y = decode_xyoffset(rd64(sc, 8)).y - (2048 - FRAME_H / 2)
			switch zbuf_psm(zbuf) {
			case 0: m3d.z_inv_max = 1.0 / 4294967296.0 // PSMZ32 (GetZbufBits == 32)
			case 1: m3d.z_inv_max = 1.0 / 16777216.0 // PSMZ24 (GetZbufBits == 24)
			case 2, 0xa: m3d.z_inv_max = 1.0 / 65536.0 // PSMZ16/16S (GetZbufBits == 16)
			case: m3d.z_inv_max = 1.0 / 4294967296.0
			}
			env_addr := rd32(sc, 0x20)
			if env_addr != 0 {
				e := guest_read(env_addr + 0x30, 8, "pr_scissor")
				if len(e) >= 8 {
					rect, ok := decode_scissor(rd64(e, 0))
					m3d.scene_scissor = ok ? rect : {}
				}
			}
		}
		if drawing() {
			clear_depth(m3d.scene_fbp)
		}
	}
	prev_valid := m3d.ofs_valid
	m3d.ofs_valid = r.mode != .Gs && scene != 0
	call_orig(PR_SCENE_RENDER)
	m3d.ofs_valid = prev_valid
}

@(private)
hook_pr_scene_init_vu1 :: proc() {
	call_orig(PR_SCENE_INIT_VU1)
	if r.mode != .Gs {
		gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
		spram_ptr_b := guest_read(gp - 0x773c, 4, "pr_spram_ptr")
		if len(spram_ptr_b) == 4 {
			spram := rd32(spram_ptr_b, 0)
			if spram != 0 {
				m3d.mat_screen = mat4_read(spram + 0x0e0, "pr_mat_screen")
				m3d.mat_clip = mat4_read(spram + 0x120, "pr_mat_clip")
				m3d.mat_clip_box = mat4_read(spram + 0x160, "pr_mat_clip")
				eye := guest_read(spram + 0x050, 12, "pr_eye")
				if len(eye) == 12 {m3d.eye_pos = {rdf32(eye, 0), rdf32(eye, 4), rdf32(eye, 8)}}
				op := guest_read(spram + 0x68c, 4, "pr_opacity")
				if len(op) == 4 {m3d.global_opacity = rdf32(op, 0)}
			}
		}
		// Screen model matrix lives at static 0x01c76220 (uploaded to VU1 0x16..0x19 by SendDisplayHeader).
		m3d.screen_mat = mat4_read(0x01c76220, "pr_screen_mat")
	}
}

@(private)
hook_pr_start_render :: proc() {
	if drawing() {
		clear_dynamic_array(&m3d.ctx2_queue)
		m3d.ctx2_seq = 0
		m3d.screen_depth_cleared = false
	}
	call_orig(PR_START_RENDER)
}

@(private)
hook_pr_merge_render :: proc() {
	if drawing() && len(m3d.ctx2_queue) > 0 {
		slice.sort_by(m3d.ctx2_queue[:], proc(a, b: Ctx2_Item) -> bool {
			if a.prio != b.prio {return a.prio < b.prio}
			if a.z_key != b.z_key {return a.z_key < b.z_key}
			// Equal screen keys (all of them on the LOADING screen: z 0): the game's sort
			// puts the later-appended entry first, so the glow layers stack in reverse.
			if a.screen && b.screen {return a.seq > b.seq}
			return a.seq < b.seq
		})
		for item in m3d.ctx2_queue {
			draw_mesh3d(item.fbp, item.mat, item.ubo, item.count, false, item.cull, item.z_fixed)
		}
		clear_dynamic_array(&m3d.ctx2_queue)
	}
	call_orig(PR_MERGE_RENDER)
}

@(private)
hook_pr_wait_render :: proc() {
	call_orig(PR_WAIT_RENDER)
}

// ------------------------------------------------------------ node submission

@(private)
submit_node_packet :: proc(node_addr, pkt_addr: u32, is_ctx2, is_screen: bool, z_key: f32, prio: u32, is_bg_screen := false) {
	if pkt_addr == 0 {return}
	nm, ok := spm_extract_packet(pkt_addr)
	if !ok || len(nm.chunks) == 0 {return}

	mat1 := mat4_read(pkt_addr + 0x10, "spm_mat")
	base_mat := is_screen ? m3d.screen_mat : m3d.mat_screen
	mvp := mat4_mul(base_mat, mat1)

	// Read VU1 0x2c (z_off, rgb_mul at pkt+0x50/0x54), 0x2d.w (REFMAP eye override at pkt+0x6c), and UV scroll (pkt+0x70/0x74).
	hdr_dyn := guest_read(pkt_addr + 0x50, 0x28, "spm_dyn")
	z_off: f32 = 0
	rgb_mul: f32 = 1
	alpha_mul: f32 = 1
	alpha_mul_odd: f32 = 1
	refmap_eye_z: bool = false
	du, dv: f32 = 0, 0
	if len(hdr_dyn) >= 0x28 {
		z_off = rdf32(hdr_dyn, 0x00)
		rgb_mul = rdf32(hdr_dyn, 0x04)
		alpha_mul = rdf32(hdr_dyn, 0x08)
		alpha_mul_odd = rdf32(hdr_dyn, 0x0c)
		refmap_eye_z = (rd32(hdr_dyn, 0x1c) & 0xffff) != 0
		du = rdf32(hdr_dyn, 0x20)
		dv = rdf32(hdr_dyn, 0x24)
	}
	mode := nm.mode
	if is_screen {mode = 1}
	if mode > 1.5 && mode < 2.5 {
		// CONTOUR (VU1 0xa78) copies VU 0x2c to a vector, scales it by .y, then multiplies
		// each vertex's alpha by its .x and rotates it: in the packet's vertex order, even
		// vertices take .z * .y and odd ones .w * .y (pkt+0x58/0x5c, PrSetContourBlurAlpha's
		// two values written by RenderContour, times pkt+0x54).
		alpha_mul *= rgb_mul
		alpha_mul_odd *= rgb_mul
	} else {
		alpha_mul, alpha_mul_odd = 1, 1
	}
	eye := refmap_eye_z ? [3]f32{0, 0, 1} : m3d.eye_pos
	if rgb_mul == 0 {rgb_mul = 1}
	fbp := m3d.scene_fbp

	for ch in nm.chunks {
		mat := ch.mat
		// SCREEN draws have no perspective Q; the rest sample as their LOD says.
		if !is_screen && nm.mode != 1 {mat.tex.bilinear = ch.persp_bilinear}
		mat.scissor = m3d.scene_scissor
		if is_screen {
			if is_bg_screen {
				// Mode 4 (PrInitializeDmaStripGifRegister 0x1433c8): TEST_1=0x3000d (ZTST=ALWAYS), ZMSK=1.
				mat.ztest = .Off
				mat.zwrite = false
			} else if is_ctx2 {
				// Mode 1 (0x1434fc): ZMSK=1, TEST_1 stays 0x5000d (ZTST=GEQUAL) unless chunk overrides.
				mat.zwrite = false
			}
			// Mode 3 (0x1436b8): Z-clear to 0, then TEST_1=0x5000d (ZTST=GEQUAL), ZMSK=0.
			// ch.mat already defaults to ztest=.Gequal, zwrite=true and honours chunk TEST_1/CLAMP_1.
		} else if is_ctx2 {
			mat.ztest = .Gequal
			mat.zwrite = false
		} else {
			mat.ztest = .Gequal
			mat.zwrite = true
		}
		ubo := Mesh_UBO {
			verts     = ch.vbuf.addr,
			indices   = ch.ibuf.addr,
			mvp       = mvp,
			params    = {z_off, rgb_mul, alpha_mul, !is_screen && m3d.ofs_valid ? m3d.ofs_y : r.half_y},
			uv_scroll = {du, dv, m3d.z_inv_max, mode},
			pad       = mode > 3.5 ? [4]f32{eye[0], eye[1], eye[2], 0} : [4]f32{alpha_mul_odd, 0, 0, 0},
			mat1      = mat1,
			// What VU1 tests the triangle's corners against (CLIP, then FCAND over the three):
			// setup 0x0 loads the guard band (VU 4..7) and a flagged triangle is dropped (ADC);
			// program 0x6d8's setup 0x128 loads the screen box (VU 13..16) and its clipper
			// (0x23a0) cuts the triangle there (pad.w 1).
			clip      = is_screen ? {} : mat4_mul(nm.vu1_pc == 0x6d8 ? m3d.mat_clip_box : m3d.mat_clip, mat1),
		}
		if !is_screen && nm.vu1_pc == 0x6d8 {ubo.pad.w = 1}
		if mat.tme && !is_screen && nm.mode != 1 {mesh_mip_levels(&ubo, ch.mat.tex, ch.tex1, ch.miptbp)}
		cull: u8 = 0
		if (nm.vu1_pc == 0x378 || nm.vu1_pc == 0xd88) && !is_screen {
			cull = ch.cull_sign < 0 ? 1 : 2
		}
		// A line (ANTILINE) is the GS's one-pixel quad, six corners per index pair, drawn
		// with the triangle pipeline: Vulkan's line rules pick other pixels.
		count := ch.idx_count
		if ch.is_line {
			ubo.uv_scroll.w = 3
			count = ch.idx_count / 2 * 6
			cull = 0
		}
		z_fixed := z_in_range(&ubo, ch.box)
		if is_ctx2 {
			m3d.ctx2_seq += 1
			append(&m3d.ctx2_queue, Ctx2_Item {
				z_key   = z_key,
				prio    = prio,
				seq     = m3d.ctx2_seq,
				fbp     = fbp,
				mat     = mat,
				ubo     = ubo,
				count   = count,
				cull    = cull,
				screen  = is_screen,
				z_fixed = z_fixed,
			})
		} else {
			draw_mesh3d(fbp, mat, ubo, count, false, cull, z_fixed)
		}
	}
}

// Whether mesh3d.vert sets zclamp 1 on none of the triangles of a draw whose
// vertices' positions all lie in box b, so that every pixel's depth is the
// fixed-function one and the draw can take the pipeline without the depth
// export. The shader sets it on a triangle with a corner where w <= 0 or the
// depth d = (z/w + z_off) * z_inv_max is outside [0, 1]. With w > 0, d >= mu
// is z_inv_max * (z + z_off * w) - mu * w >= 0 and d <= 1 - mu is
// (1 - mu) * w - z_inv_max * (z + z_off * w) >= 0: like w, both are linear in
// the position, and a linear function's least value on a box is the sum over
// the axes of its terms' least values at the box's two faces. mu covers the
// shader's float rounding with room to spare: each sum within a few ulps
// (6e-8) of its terms' magnitudes (ez, ew take 1e-5 of them), its division
// within 2.5 ulps, w no less than wmin - ew and |z/w| at most q (az / wmin, or
// what d in [0, 1] allows), so mu is a small fraction of the draw's own depths
// (this game's are often near 0 in its 32-bit Z range). Any doubt (no box, a
// NaN, w near 0, a depth near 0 or 1) answers false: the draw keeps the export.
@(private)
z_in_range :: proc(ubo: ^Mesh_UBO, b: Pos_Box) -> bool {
	if !b.ok {return false}
	m := &ubo.mvp // column-major: z = sum m[j*4 + 2] * pos[j], w = sum m[j*4 + 3] * pos[j]
	z_off, z_inv := f64(ubo.params.x), f64(ubo.uv_scroll.z)
	if !(abs(z_inv) > 1e-30 && abs(z_inv) < 1e30 && abs(z_off) < 1e30) {return false}
	lo, hi: [4]f64
	az, aw, wmin: f64 // the sums of the magnitudes of z's and w's terms, and w's least value
	for j in 0 ..< 4 {
		lo[j], hi[j] = f64(b.lo[j]), f64(b.hi[j])
		mag := max(abs(lo[j]), abs(hi[j]))
		mz, mw := f64(m[j * 4 + 2]), f64(m[j * 4 + 3])
		az += abs(mz) * mag
		aw += abs(mw) * mag
		wmin += min(mw * lo[j], mw * hi[j])
	}
	if !(az < 1e30 && aw < 1e30) {return false} // and no NaN
	ez, ew := 1e-5 * az + 1e-30, 1e-5 * aw + 1e-30 // + flushed denormals
	if !(wmin > 2 * ew) {return false}
	q := min(az / wmin, 1 / abs(z_inv) + abs(z_off)) // |z/w| at most: |z| <= az, w >= wmin; or where d is in [0, 1]
	mu := abs(z_inv) * ((ez + q * ew) / (wmin - ew) + 1e-5 * (q + abs(z_off)))
	if !(mu < 0.25) {return false}
	near, far: f64 // the least values of the two linear functions above
	for j in 0 ..< 4 {
		mz, mw := f64(m[j * 4 + 2]), f64(m[j * 4 + 3])
		a := z_inv * (mz + z_off * mw)
		c0, c1 := a - mu * mw, (1 - mu) * mw - a
		near += min(c0 * lo[j], c0 * hi[j])
		far += min(c1 * lo[j], c1 * hi[j])
	}
	return near >= 0 && far >= 0 // false on a NaN
}

// The sort key the game gave a transmit packet: PrRenderStuff::AppendTransmitDmaTag
// (0x144508) appends {z, prio, tag} to prRenderStuff's array (count at +0x10, entries at
// +0x18). RenderShapeNode loads its z and w from the stack before it stores the node
// centre's projection there, so its key is not that depth; reading the entry keeps
// MergeRender's order. The packet's tag is the newest entry or one of the few before it
// (a contour can follow).
PR_RENDER_STUFF :: 0x00377ae8

@(private)
transmit_key :: proc(pkt: u32, z_key: f32, prio: u32) -> (f32, u32) {
	rs := guest_read(PR_RENDER_STUFF + 0x10, 12, "pr_transmit")
	if len(rs) < 12 {return z_key, prio}
	n := rd32(rs, 0)
	arr := rd32(rs, 8)
	if n == 0 || arr == 0 {return z_key, prio}
	for i := n; i > 0 && n - i < 4; i -= 1 {
		e := guest_read(arr + (i - 1) * 12, 12, "pr_transmit")
		if len(e) < 12 {break}
		if (rd32(e, 8) & 0x0fffffff) == (pkt & 0x0fffffff) {return rdf32(e, 0), rd32(e, 4)}
	}
	return z_key, prio
}

// While the menderer ratio is >= 1.5 PrSceneObject::Render (0x145990..0x1459b8)
// stores 1 at gp-0x743c (after drawing PrDrawAwfulBackground), and the node
// renderers (RenderContext1Node 0x148650, RenderBackgroundScreenModel
// 0x148a24, RenderContext2Node 0x148be0) then skip every node whose flags
// (node+0x154) lack 0x400000: only the characters stay in front of it.
@(private)
awful_skip :: proc(flags: u32) -> bool {
	if (flags & 0x400000) != 0 {return false}
	gp := u32(cpu.reg(&cpu.state.r, 28).d[0])
	b := guest_read(gp - 0x743c, 4, "pr_awful_only")
	return len(b) == 4 && rd32(b, 0) != 0
}

@(private)
hook_spm_render_ctx1 :: proc() {
	node := arg(0)
	call_orig(SPM_RENDER_CTX1_NODE)
	if !drawing() || node == 0 {return}
	meta := guest_read(node + 0x140, 0x50, "spm_node")
	if len(meta) < 0x50 {return}
	flags := rd32(meta, 0x14)
	if (flags & 0x2000) != 0 || (flags & 0x4000) == 0 || awful_skip(flags) {return}
	pkt1 := rd32(meta, 0x2c)
	pkt2 := rd32(meta, 0x30)
	if pkt1 != 0 {
		submit_node_packet(node, pkt1, false, false, 0, 0)
	}
	if pkt2 != 0 {
		center := [4]f32{rdf32(meta, 0), rdf32(meta, 4), rdf32(meta, 8), rdf32(meta, 12)}
		mat1 := mat4_read(node + 0x40, "spm_mat")
		p := mat4_mul_vec4(m3d.mat_screen, mat4_mul_vec4(mat1, center))
		z_key := p[3] != 0 ? p[2] / p[3] : p[2]
		key, prio := transmit_key(pkt2, z_key, rd32(meta, 0x48))
		submit_node_packet(node, pkt2, true, false, key, prio)
	}
}

@(private)
hook_spm_render_screen :: proc() {
	node := arg(0)
	call_orig(SPM_RENDER_SCREEN_NODE)
	if !drawing() || node == 0 {return}
	if !m3d.screen_depth_cleared {
		// PrepareScreenModelRender (0x145d70) emits Mode 3 (0x1436b8), which clears Z to 0
		// via a ZB_ONLY full-screen sprite before any screen model draws.
		clear_depth(m3d.scene_fbp)
		m3d.screen_depth_cleared = true
	}
	meta := guest_read(node + 0x140, 0x50, "spm_screen_node")
	if len(meta) < 0x50 {return}
	flags := rd32(meta, 0x14)
	if (flags & 0x4000) == 0 {return}
	pkt1 := rd32(meta, 0x2c)
	pkt2 := rd32(meta, 0x30)
	if pkt1 != 0 {submit_node_packet(node, pkt1, false, true, 0, 0)}
	if pkt2 != 0 {
		// RenderScreenModelNode (0x1488e4..0x148934): transforms node+0x140 by node+0x40,
		// passes -p.z and prio=node+0x188 to AppendTransmitDmaTag.
		center := [4]f32{rdf32(meta, 0), rdf32(meta, 4), rdf32(meta, 8), rdf32(meta, 12)}
		mat1 := mat4_read(node + 0x40, "spm_mat")
		p := mat4_mul_vec4(mat1, center)
		prio := rd32(meta, 0x48)
		submit_node_packet(node, pkt2, true, true, -p[2], prio)
	}
}

@(private)
hook_spm_render_bg_screen :: proc() {
	node := arg(0)
	call_orig(SPM_RENDER_BG_SCREEN)
	if !drawing() || node == 0 {return}
	meta := guest_read(node + 0x154, 0x20, "spm_bg_node")
	if len(meta) < 0x20 {return}
	flags := rd32(meta, 0)
	if (flags & 0x4000) == 0 || awful_skip(flags) {return}
	pkt1 := rd32(meta, 0x18)
	if pkt1 != 0 {submit_node_packet(node, pkt1, false, true, 0, 0, true)}
}

@(private)
hook_spm_render_ctx2 :: proc() {
	node := arg(0)
	call_orig(SPM_RENDER_CTX2_NODE)
	if !drawing() || node == 0 {return}
	meta := guest_read(node + 0x140, 0x50, "spm_node")
	if len(meta) < 0x50 {return}
	flags := rd32(meta, 0x14)
	if (flags & 0x2000) == 0 || (flags & 0x4000) == 0 || awful_skip(flags) {return}
	if (flags & 0x30) != 0 {return} // 0x10=cluster, 0x20=shape (submitted by their own hooks)
	pkt1 := rd32(meta, 0x2c)
	pkt2 := rd32(meta, 0x30)
	if pkt1 != 0 {
		submit_node_packet(node, pkt1, false, false, 0, 0)
	}
	if pkt2 != 0 {
		center := [4]f32{rdf32(meta, 0), rdf32(meta, 4), rdf32(meta, 8), rdf32(meta, 12)}
		mat1 := mat4_read(node + 0x40, "spm_mat")
		p := mat4_mul_vec4(m3d.mat_screen, mat4_mul_vec4(mat1, center))
		z_key := p[3] != 0 ? p[2] / p[3] : p[2]
		key, prio := transmit_key(pkt2, z_key, rd32(meta, 0x48))
		submit_node_packet(node, pkt2, true, false, key, prio)
	}
}

@(private)
submit_deformed_node :: proc(node: u32) {
	if !drawing() || node == 0 {return}
	meta := guest_read(node + 0x140, 0x50, "spm_node")
	if len(meta) < 0x50 {return}
	pkt1 := rd32(meta, 0x2c)
	pkt2 := rd32(meta, 0x30)
	if pkt1 != 0 {
		spm_refresh_verts(pkt1)
		submit_node_packet(node, pkt1, false, false, 0, 0)
	}
	if pkt2 != 0 {
		spm_refresh_verts(pkt2)
		center := [4]f32{rdf32(meta, 0), rdf32(meta, 4), rdf32(meta, 8), rdf32(meta, 12)}
		mat1 := mat4_read(pkt2 + 0x10, "spm_mat")
		p := mat4_mul_vec4(m3d.mat_screen, mat4_mul_vec4(mat1, center))
		z_key := p[3] != 0 ? p[2] / p[3] : p[2]
		key, prio := transmit_key(pkt2, z_key, rd32(meta, 0x48))
		submit_node_packet(node, pkt2, true, false, key, prio)
	}
}

@(private)
hook_spm_render_cluster :: proc() {
	node := arg(0)
	call_orig(SPM_RENDER_CLUSTER)
	submit_deformed_node(node)
}

@(private)
hook_spm_render_shape :: proc() {
	node := arg(0)
	call_orig(SPM_RENDER_SHAPE)
	submit_deformed_node(node)
}

@(private)
hook_pr_render_node_ee :: proc() {
	call_orig(PR_RENDER_NODE_EE)
}

@(private)
hook_spm_render_contour :: proc() {
	node := arg(0)
	obj := arg(1)
	call_orig(SPM_RENDER_CONTOUR)
	if !drawing() || node == 0 || obj == 0 {return}
	o := guest_read(obj, 0x9c, "spm_contour_obj")
	if len(o) < 0x9c || (rd32(o, 0x5c) & 2) == 0 {return}
	if rdf32(o, 0x94) == 0 && rdf32(o, 0x98) == 0 {return}
	p := guest_read(node + 0x1a4, 4, "spm_contour_pkt")
	if len(p) < 4 {return}
	pkt := rd32(p, 0)
	if pkt == 0 {return}
	spm_refresh_verts(pkt)
	submit_node_packet(node, pkt, true, false, 0, 0xffffffff)
}

// A chunk's mipmap levels, when its TEX1 has MXL > 0: the texture of each
// level (TEX0 with the level's base and width from MIPTBP1/2, TW and TH one
// smaller per level, the same CLUT) and the LOD parameters mesh3d.frag picks
// a level by. Levels stop at the first one whose pixels were never uploaded.
@(private)
mesh_mip_levels :: proc(ubo: ^Mesh_UBO, base: Tex_Key, tex1: u64, miptbp: [2]u64) {
	mxl := int((tex1 >> 2) & 7)
	if mxl == 0 {return}
	if (tex1 >> 9) & 1 != 0 {
		// MTBA: level bases computed by the GS from TBP0 (not used by this game's models).
		@(static) logged: bool
		if !logged {logged = true; fmt.eprintfln("render: TEX1 %x asks for MTBA level bases; drawn without mipmaps", tex1)}
		return
	}
	mxl = min(mxl, 6, int(min(base.tw, base.th)))
	n := 0
	for lv in 1 ..= mxl {
		m := miptbp[(lv - 1) / 3] >> u32(((lv - 1) % 3) * 20)
		k := base
		k.tbp = u32(m & 0x3fff)
		k.tbw = u32(m >> 14) & 0x3f
		k.tw, k.th = base.tw - u32(lv), base.th - u32(lv)
		t, ok := tex_resolve(k)
		if !ok {break}
		ubo.mip_tex[lv - 1] = t.buf.addr
		n = lv
	}
	if n == 0 {return}
	kf := f32(i32(u32(tex1 >> 32) << 20) >> 20) / 16 // K: signed 1:7:4
	mode := u32((tex1 >> 5) & 1) | u32((tex1 >> 6) & 7) << 1 | u32(tex1 & 1) << 4
	ubo.mip_lod = {f32(u32(1) << u32((tex1 >> 19) & 3)), kf, f32(n), f32(mode)}
}

