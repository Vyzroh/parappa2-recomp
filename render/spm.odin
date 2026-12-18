package render

// One-time static SPM model asset extraction (Stage 5c): at
// SpmNode::ChangePointer (model load time only, never at draw time),
// extracts each node's static Ctx1 (+0x16c) and Ctx2 (+0x170) geometry
// chunks and GS material registers into native GPU Mesh_Vert / index
// buffers keyed by packet address.

import "core:fmt"
import "ps:core"

Node_Chunk :: struct {
	mat:        Material,
	vbuf:       core.Vk_Buf, // what draws read: the load-time buffer, or this frame's arena slice once refreshed
	vbuf0:      core.Vk_Buf, // the load-time buffer, owned by this chunk (freed with the node's mesh)
	ibuf:       core.Vk_Buf,
	vert_count: int,
	idx_count:  int,
	is_line:    bool,
	cull_sign:  f32,
	v_guest:    u32, // guest RAM address of interleaved vertices (for skinned/morphed refresh)
	v_stride:   int, // 32 (contour) or 48 (standard)
	persp_bilinear: bool, // the filter a perspective draw samples with (TEX1 MMIN when its LOD > 0)
	tex1:       u64, // TEX1 as the chunk sets it (mipmapping when MXL > 0)
	miptbp:     [2]u64, // MIPTBP1 / MIPTBP2: the bases and widths of levels 1..3 and 4..6
	dbg_hash:   u64,
	box:        Pos_Box, // what vbuf's positions span (model3d.odin's z_in_range)
}

// The box a chunk's vertex positions (x, y, z and w) lie in; ok is false when
// there are none or one is not finite, and then nothing is concluded from it.
Pos_Box :: struct {
	lo, hi: [4]f32,
	ok:     bool,
}

@(private)
pos_box :: proc(verts: []Mesh_Vert) -> (b: Pos_Box) {
	if len(verts) == 0 {return}
	b.lo, b.hi, b.ok = verts[0].pos, verts[0].pos, true
	for v in verts {
		for j in 0 ..< 4 {
			x := v.pos[j]
			if x - x != 0 {b.ok = false} // NaN or infinite
			b.lo[j] = min(b.lo[j], x)
			b.hi[j] = max(b.hi[j], x)
		}
	}
	return
}

@(private)
dbg_fnv :: proc(b: []u8) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for x in b {h = (h ~ u64(x)) * 0x100000001b3}
	return h
}

@(private)
spm_stale_check :: proc() {
	@(static) on, checked: bool
	if !checked {checked = true; _, on = core.env_lookup("SPMSTALE")}
	if !on || stats.frames % 250 != 0 {return}
	for pkt, &nm in node_meshes {
		for &ch, i in nm.chunks {
			raw := guest_read(ch.v_guest, ch.vert_count * ch.v_stride, "dbg")
			h := dbg_fnv(raw)
			if h != ch.dbg_hash {
				fmt.eprintfln("spmstale: frame %d pkt %x chunk %d vu1 %x nv %d tex1 %x", stats.frames, pkt, i, nm.vu1_pc, ch.vert_count, ch.tex1)
				ch.dbg_hash = h
			}
		}
	}
}

Node_Mesh :: struct {
	vu1_pc: u32,
	mode:   f32, // 0=persp, 1=SCREEN, 2=CONTOUR
	z_off:  f32,
	chunks: [dynamic]Node_Chunk,
}

@(private)
node_meshes: map[u32]Node_Mesh

SPM_CHUNK_WALK_MAX :: 65536

@(private)
spm_walk_max_logged: bool

// Live load-time mesh buffers (two per chunk), for the PS_MESHSTAT dev log.
@(private)
spm_live_bufs: int
@(private)
spm_made_bufs: int // all ever created: what the live count would be if they were never freed

// Retire the node's GPU buffers and drop its chunk list. Buffers are freed by
// retire_due once the frames in flight have passed; vbuf is not freed itself
// (after a refresh it is a slice of the frame arena, which is not the chunk's).
@(private)
spm_release_mesh :: proc(nm: Node_Mesh) {
	for ch in nm.chunks {
		if ch.vbuf0.buf != 0 {retire(ch.vbuf0); spm_live_bufs -= 1}
		if ch.ibuf.buf != 0 {retire(ch.ibuf); spm_live_bufs -= 1}
	}
	delete(nm.chunks)
}

// PS_MESHSTAT=1: every 1000 frames, the live mesh buffers and retire backlog.
@(private)
spm_stat_frame :: proc() {
	@(static) on, checked: bool
	if !checked {
		checked = true
		_, on = core.env_lookup("MESHSTAT")
	}
	spm_stale_check()
	if on && stats.frames % 1000 == 0 {
		fmt.eprintfln("meshstat: frame %d live_mesh_bufs %d made_mesh_bufs %d nodes %d retired %d", stats.frames, spm_live_bufs, spm_made_bufs, len(node_meshes), len(retired))
	}
}

@(private)
spm_apply_test :: proc(m: ^Material, test: u64) {
	t := decode_test(test)
	m.atest = t.atest
	if t.fail_no_z {
		m.rgb_only = t.rgb_only
		m.zwrite = false
	}
	if t.zte {m.ztest = t.ztest}
}

// `reload` drops a mesh cached at this address: ChangePointer runs once per model
// load, and a model loaded later can reuse the memory of one freed before it (in
// Stage 1 the fryer robot's REFMAP body packet sits where an earlier 0x6d8 model was).
// The replaced buffers are retired (freed once no frame in flight can still read
// them), as a draw already recorded can still point at them.
@(private)
spm_extract_packet :: proc(pkt_addr: u32, reload := false) -> (m: ^Node_Mesh, ok: bool) {
	if pkt_addr == 0 {return nil, false}
	if reload {
		if old, found := node_meshes[pkt_addr]; found {
			spm_release_mesh(old)
			delete_key(&node_meshes, pkt_addr)
		}
	}
	if pkt_addr in node_meshes {return &node_meshes[pkt_addr], true}
	hdr := guest_read(pkt_addr, 0x1a0, "spm_hdr")
	if len(hdr) < 0x1a0 {return nil, false}
	vu1_pc := (rd32(hdr, 0x194) & 0xffff) << 3
	nm := Node_Mesh {
		chunks = make([dynamic]Node_Chunk, core.long_allocator()), // host memory (host_containers)
		vu1_pc = vu1_pc,
		z_off  = rdf32(hdr, 0x50),
	}
	if vu1_pc == 0x11e8 {
		nm.mode = 1
	} else if vu1_pc == 0xa58 {
		nm.mode = 2
	} else if vu1_pc == 0xd88 {
		nm.mode = 4
	}
	is_contour := vu1_pc == 0xa58
	is_line := vu1_pc == 0x1388
	is_refmap := vu1_pc == 0xd88

	chunk_addr := pkt_addr + 0x1a0
	// A packet ends at its DMA end tag; the bound only stops a walk through bad data
	// (a street packet has over 1200 chunks).
	walked := 0
	for ; walked < SPM_CHUNK_WALK_MAX; walked += 1 {
		tag := guest_read(chunk_addr, 16, "spm_chunk_tag")
		if len(tag) < 16 {break}
		qwc := int(u16(tag[0]) | u16(tag[1]) << 8)
		id := tag[3] & 0x70
		if qwc == 0 && (id == 0x60 || id == 0x70) {break}
		total_bytes := (qwc + 1) * 16
		if total_bytes < 0x60 {
			if id == 0x60 || id == 0x70 {break}
			chunk_addr += u32(total_bytes)
			continue
		}
		ch := guest_read(chunk_addr, total_bytes, "spm_chunk")
		if len(ch) < 0x60 {break}
		n_pre_regs := int(rd32(ch, 0x10))
		cull_sign := rdf32(ch, 0x18)
		n_verts := int(rd32(ch, 0x1c))

		mat := Material {
			blend  = .Opaque,
			ztest  = .Gequal,
			zwrite = true,
			atest  = 0x000d, // prlib default: ATE=1, GREATER 0, AFAIL=KEEP
			wrap   = 0,
		}
		tex0: u64
		tex1: u64 = 0x61 // prlib default: bilinear (MMAG=1)
		texa: u32 = 0x00800000 // TA0=0, TA1=0x80 default
		have_tex0 := false
		abe := false
		blend_eq: Blend = .Lerp_As
		blend_fix: u8 = 0x80
		miptbp: [2]u64

		// Walk the n_pre_regs * 3 QWs of pre-register GIF packets at +0x50 using
		// each GIFtag's real NLOOP/NREG/REGS (a single A+D GIFtag can span > 2
		// pairs, e.g. CLAMP_1 at QW 3, which a fixed 3-QW stride would skip).
		pre_qws := max(0, min(n_pre_regs * 3, (len(ch) - 0x50) / 16))
		q := 0
		for q < pre_qws {
			goff := 0x50 + q * 16
			gt := rd64(ch, goff)
			regs := rd64(ch, goff + 8)
			if gt == 0 && regs == 0 {break}
			nloop := int(gt & 0x7fff)
			flg := (gt >> 58) & 3
			nreg := int((gt >> 60) & 0xf)
			if nreg == 0 {nreg = 16}
			q += 1
			if nloop == 0 {continue}
			if flg != 0 {
				data_qws := flg == 1 ? (nloop * nreg + 1) / 2 : nloop
				if q + data_qws > pre_qws {break}
				q += data_qws
				continue
			}
			data_qws := nloop * nreg
			if q + data_qws > pre_qws {break}
			for _ in 0 ..< nloop {
				for ri in 0 ..< nreg {
					po := 0x50 + q * 16
					q += 1
					if ((regs >> u32(ri * 4)) & 0xf) != 0xe {continue} // A+D only
					val := rd64(ch, po)
					reg := rd64(ch, po + 8) & 0xff
					switch reg {
					case 0x7f: // NOP
					case 0x00: // PRIM
						mat.tme = (val & 0x10) != 0
						abe = (val & 0x40) != 0
						mat.fst = (val & 0x100) != 0
					case 0x06, 0x07: // TEX0_1 / TEX0_2
						tex0 = val
						have_tex0 = true
					case 0x14, 0x15: // TEX1_1 / TEX1_2
						tex1 = val
					case 0x34, 0x35: // MIPTBP1_1 / MIPTBP1_2
						miptbp[0] = val
					case 0x36, 0x37: // MIPTBP2_1 / MIPTBP2_2
						miptbp[1] = val
					case 0x3b: // TEXA
						texa = decode_texa(val)
					case 0x08, 0x09: // CLAMP_1 / CLAMP_2
						mat.wrap, mat.region = decode_clamp(val)
					case 0x42, 0x43: // ALPHA_1 / ALPHA_2
						blend_eq, blend_fix = decode_alpha(val)
					case 0x47, 0x48: // TEST_1 / TEST_2
						spm_apply_test(&mat, val)
					}
				}
			}
		}

		// Vertex GIFtag sits immediately after the n_pre_regs * 3 QWs at +0x50 + n_pre_regs*48.
		v_gif_off := 0x50 + n_pre_regs * 48
		if v_gif_off + 16 <= len(ch) {
			giftag := rd64(ch, v_gif_off)
			if (giftag & (1 << 46)) != 0 {
				prim := (giftag >> 47) & 0x7ff
				mat.tme = (prim & 0x10) != 0
				abe = (prim & 0x40) != 0
				mat.fst = (prim & 0x100) != 0
			}
		}
		if have_tex0 {
			mat.tex = tex_key(tex0, tex1, texa)
		}
		{
			@(static) tlog_on, tlog_checked: bool
			if !tlog_checked {tlog_checked = true; _, tlog_on = core.env_lookup("SPMTEX")}
			if tlog_on {
				fmt.eprintfln("spmtex: pkt %x chunk %x vu1 %x tex0 %x tex1 %x mip1 %x mip2 %x abe %v nv %d", pkt_addr, chunk_addr, vu1_pc, tex0, tex1, miptbp[0], miptbp[1], abe, n_verts)
			}
		}
		// The GS's LOD is log2(1/|Q|) * 2^L + K, or K alone under TEX1.LCM, and a
		// positive LOD samples with MMIN instead of MMAG. A perspective draw has
		// Q = 1/w from VU1 and the scenes keep w > 1, so with LCM 0 and K >= 0 its
		// pixels are all minified (the Stage 1 fryer basket: TEX1 0x25c, MMAG
		// nearest, MMIN linear). MMIN 1 (LINEAR) and 4/5 (LINEAR_MIPMAP_*) read
		// level 0 bilinearly at MXL 0.
		persp_bilinear := mat.tex.bilinear
		{
			lcm := tex1 & 1 != 0
			k := i32(u32(tex1 >> 32) << 20) >> 20
			if (!lcm && k >= 0) || (lcm && k > 0) {
				mmin := (tex1 >> 6) & 7
				persp_bilinear = mmin == 1 || mmin >= 4
			}
		}
		if abe {
			mat.blend = blend_eq
			mat.fix = blend_fix
		}

		// Read n_verts interleaved QWs right after the vertex GIFtag.
		// Some non-REFMAP (0x378/0x6d8) chunks also store 4 QWs/vert (pos, normal, rgba, st/adc)
		// with VIF STCYCL skipping the normal QW; detect them by chunk payload size.
		v_start := v_gif_off + 16
		has_64 := !is_contour && (is_refmap || (n_verts >= 3 && v_start + n_verts * 64 <= len(ch)))
		stride := 32 if is_contour else (64 if has_64 else 48)
		if n_verts > 0 && v_start + n_verts * stride <= len(ch) {
			verts := make([]Mesh_Vert, n_verts, context.temp_allocator)
			adcs := make([]u32, n_verts, context.temp_allocator)
			for vi in 0 ..< n_verts {
				vo := v_start + vi * stride
				verts[vi].pos = {rdf32(ch, vo + 0), rdf32(ch, vo + 4), rdf32(ch, vo + 8), 1}
				if has_64 {
					// 4 QWs/vert: pos (+0), normal (+16), rgba (+32), st/adc (+48).
					if is_refmap {
						verts[vi].st = {rdf32(ch, vo + 16), rdf32(ch, vo + 20)}
						verts[vi].pad = {rdf32(ch, vo + 24), 0}
					} else {
						verts[vi].st = {rdf32(ch, vo + 48), rdf32(ch, vo + 52)}
					}
					verts[vi].rgba = {rdf32(ch, vo + 32), rdf32(ch, vo + 36), rdf32(ch, vo + 40), rdf32(ch, vo + 44)}
					adcs[vi] = rd32(ch, vo + 60)
				} else {
					verts[vi].rgba = {rdf32(ch, vo + 16), rdf32(ch, vo + 20), rdf32(ch, vo + 24), rdf32(ch, vo + 28)}
					if is_contour {
						adcs[vi] = rd32(ch, vo + 12)
					} else {
						verts[vi].st = {rdf32(ch, vo + 32), rdf32(ch, vo + 36)}
						adcs[vi] = rd32(ch, vo + 44)
					}
				}
			}
			indices := make([dynamic]u32, 0, n_verts * 3, context.temp_allocator)
			if is_line {
				for vi in 1 ..< n_verts {
					if (adcs[vi] & 0xffff) == 0 {
						append(&indices, u32(vi - 1), u32(vi))
					}
				}
			} else {
				for vi in 2 ..< n_verts {
					if (adcs[vi] & 0xffff) == 0 {
						if (vi & 1) == 0 {
							append(&indices, u32(vi - 2), u32(vi - 1), u32(vi))
						} else {
							append(&indices, u32(vi - 1), u32(vi - 2), u32(vi))
						}
					}
				}
			}
			if len(indices) > 0 {
				vbytes := len(verts) * size_of(Mesh_Vert)
				ibytes := len(indices) * size_of(u32)
				vbuf := pool_buf(vbytes)
				ibuf := pool_buf(ibytes)
				gpu_write(vbuf, ([^]u8)(raw_data(verts))[:vbytes])
				gpu_write(ibuf, ([^]u8)(raw_data(indices))[:ibytes])
				spm_live_bufs += 2
				spm_made_bufs += 2
				append(&nm.chunks, Node_Chunk {
					mat        = mat,
					vbuf       = vbuf,
					vbuf0      = vbuf,
					ibuf       = ibuf,
					vert_count = len(verts),
					idx_count  = len(indices),
					is_line    = is_line,
					cull_sign  = cull_sign,
					v_guest    = chunk_addr + u32(v_start),
					v_stride   = stride,
					persp_bilinear = persp_bilinear,
					tex1       = tex1,
					miptbp     = miptbp,
					dbg_hash   = dbg_fnv(ch[v_start:v_start + n_verts * stride]),
					box        = pos_box(verts),
				})
			}
		}
		if id == 0x60 || id == 0x70 {break}
		chunk_addr += u32(total_bytes)
	}

	if walked == SPM_CHUNK_WALK_MAX && !spm_walk_max_logged {
		spm_walk_max_logged = true
		fmt.eprintfln("render: SPM packet %x has more than %d chunks; the rest are not drawn", pkt_addr, SPM_CHUNK_WALK_MAX)
	}
	node_meshes[pkt_addr] = nm
	return &node_meshes[pkt_addr], true
}

@(private)
spm_refresh_verts :: proc(pkt_addr: u32) {
	nm, ok := spm_extract_packet(pkt_addr)
	if !ok {return}
	for &ch in nm.chunks {
		if ch.vert_count <= 0 || ch.v_guest == 0 {continue}
		raw := guest_read(ch.v_guest, ch.vert_count * ch.v_stride, "spm_dyn_verts")
		if len(raw) < ch.vert_count * ch.v_stride {
			ch.box.ok = false // vbuf may hold an earlier frame's slice: assume nothing of it
			continue
		}
		verts := make([]Mesh_Vert, ch.vert_count, context.temp_allocator)
		for vi in 0 ..< ch.vert_count {
			vo := vi * ch.v_stride
			// Skinned output keeps its w (the sum of the cluster weights, not always 1), which
			// VU1 transforms with the rest; a contour vertex's w is its ADC flag instead.
			verts[vi].pos = {rdf32(raw, vo + 0), rdf32(raw, vo + 4), rdf32(raw, vo + 8), ch.v_stride >= 48 ? rdf32(raw, vo + 12) : 1}
			if ch.v_stride == 64 {
				if nm.vu1_pc == 0xd88 {
					verts[vi].st = {rdf32(raw, vo + 16), rdf32(raw, vo + 20)}
					verts[vi].pad = {rdf32(raw, vo + 24), 0}
				} else {
					verts[vi].st = {rdf32(raw, vo + 48), rdf32(raw, vo + 52)}
				}
				verts[vi].rgba = {rdf32(raw, vo + 32), rdf32(raw, vo + 36), rdf32(raw, vo + 40), rdf32(raw, vo + 44)}
			} else {
				verts[vi].rgba = {rdf32(raw, vo + 16), rdf32(raw, vo + 20), rdf32(raw, vo + 24), rdf32(raw, vo + 28)}
				if ch.v_stride >= 48 {
					verts[vi].st = {rdf32(raw, vo + 32), rdf32(raw, vo + 36)}
				}
			}
		}
		// This frame's vertices go to the frame arena (no allocation per
		// frame). The load-time buffer (vbuf0) stays alive until the node's
		// mesh is released, so it is freed once, with the mesh.
		vbytes := ch.vert_count * size_of(Mesh_Vert)
		addr, dst := frame_arena_alloc(vbytes)
		copy(dst, ([^]u8)(raw_data(verts))[:vbytes])
		ch.vbuf = {addr = addr, ptr = raw_data(dst), size = vbytes}
		ch.box = pos_box(verts)
	}
}

@(private)
spm_extract_node :: proc(node_addr: u32) {
	if node_addr == 0 {return}
	n := guest_read(node_addr + 0x16c, 8, "spm_node_pkts")
	if len(n) < 8 {return}
	pkt1 := rd32(n, 0)
	pkt2 := rd32(n, 4)
	if pkt1 != 0 {spm_extract_packet(pkt1, true)}
	if pkt2 != 0 {spm_extract_packet(pkt2, true)}
}
