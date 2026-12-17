package render

// The game's API passes, and its structures hold, PS2 GS register values
// (sceGsFrame, ZBUF, XYOFFSET, SCISSOR, ALPHA, TEST, CLAMP, TEX0/TEX1/TEXA).
// These pure procs are the one place their bit layout is known: each call
// site converts the value it was given to native state here, once.

import "core:fmt"

// The render targets, by name. The game sets its buffers up once at init in
// its frame table (0x001892a0: the two display buffers, then three work
// buffers, each entry a pointer to the draw environment's FRAME); the
// renderer names them from it. Every FRAME, TEX0 or move-image base the game
// passes later is mapped to one of these names here, once per call, and
// nothing outside this file compares block addresses.
Target_Id :: enum u8 {
	Display_0, // the double buffer's first frame (what a swap id 1 shows)
	Display_1, // the second
	Menderer_Work, // the title's menderer strips (work buffer 1)
	Dof_Work, // depth of field and noodle work (work buffer 0)
	Depth_Color, // the third work buffer (the depth area the game clears as a colour buffer)
	Extra_0, // a base the game used that no entry above names (logged once)
	Extra_1,
	Extra_2,
	Extra_3,
	Extra_4,
	Extra_5,
	Extra_6,
	Extra_7,
}

@(private)
target_names: struct {
	blocks:     [Target_Id]u32, // the game's base of each name (blocks, 32 per page)
	bound:      [Target_Id]bool,
	started:    bool,
	table_read: bool,
	extras:     int,
}

// The frame table's entries: the name each takes.
@(private)
TABLE_TARGETS :: [5]Target_Id{.Display_0, .Display_1, .Dof_Work, .Menderer_Work, .Depth_Color}
@(private)
FRAME_TABLE :: 0x001892a0

@(private)
target_names_start :: proc() {
	if target_names.started {return}
	target_names.started = true
	// Until the game's table is readable the two display buffers are the
	// double buffer's two frames (sceGsSwapDBuffDc).
	target_names.blocks[.Display_0], target_names.bound[.Display_0] = 0, true
	target_names.blocks[.Display_1], target_names.bound[.Display_1] = FRAME_BLOCKS, true
}

// Bind the names from the game's frame table, once its entries are set.
@(private)
target_names_read_table :: proc() {
	if target_names.table_read {return}
	ids := TABLE_TARGETS
	blocks: [5]u32
	for i in 0 ..< 5 {
		tp := guest_read(FRAME_TABLE + u32(i) * 4, 4, "buf_frame_ptr")
		if len(tp) < 4 {return}
		fptr := rd32(tp, 0)
		if fptr == 0 {return}
		fr := guest_read(fptr, 8, "gs_frame")
		if len(fr) < 8 {return}
		blocks[i] = frame_fbp(rd64(fr, 0))
	}
	for id, i in ids {
		target_names.blocks[id] = blocks[i]
		target_names.bound[id] = true
	}
	target_names.table_read = true
}

// The target the game's base `bp` (blocks) names, if any.
known_target :: proc(bp: u32) -> (id: Target_Id, ok: bool) {
	target_names_start()
	for i in Target_Id {
		if target_names.bound[i] && target_names.blocks[i] == bp {return i, true}
	}
	if !target_names.table_read {
		target_names_read_table()
		for i in Target_Id {
			if target_names.bound[i] && target_names.blocks[i] == bp {return i, true}
		}
	}
	return
}

// The same, falling back to a spare name for a base the game never set up in
// its table (logged once).
target_of_blocks :: proc(bp: u32) -> Target_Id {
	if id, ok := known_target(bp); ok {return id}
	e := target_names.extras
	if e >= 8 {
		fmt.eprintfln("render: no spare target for base %d, sharing the last", bp)
		e = 7
	} else {
		fmt.eprintfln("render: target at base %d is not in the game's frame table", bp)
		target_names.extras += 1
	}
	id := Target_Id(int(Target_Id.Extra_0) + e)
	target_names.blocks[id] = bp
	target_names.bound[id] = true
	return id
}

// The double buffer's draw target after a swap with id `which`: id & 1 == 0
// displays buffer 0 and draws into buffer 1.
display_target :: proc(which: u32) -> Target_Id {
	target_names_start()
	return (which & 1) == 0 ? .Display_1 : .Display_0
}

// The game's FRAME register value (sceGsFrame) -> its target.
target_of_frame :: #force_inline proc(frame: u64) -> Target_Id {
	return target_of_blocks(frame_fbp(frame))
}

// A TEX0 / move-image base (TBP / DBP / SBP: 14 bits, blocks) -> its target.
target_of_tbp :: #force_inline proc(tbp: u32) -> Target_Id {
	return target_of_blocks(tbp & 0x3fff)
}

// A frame base the game keeps in 2048-word pages (FBP) -> its target.
target_of_pages :: #force_inline proc(pages: u32) -> Target_Id {
	return target_of_blocks(pages << 5)
}

// FRAME: the frame base pointer (FBP, in 2048-word pages) as a TBP-unit base.
@(private)
frame_fbp :: #force_inline proc(frame: u64) -> u32 {return u32(frame & 0x1ff) << 5}

// ZBUF: depth writes masked (ZMSK), and the depth format (PSM, 0 Z32, 1 Z24, 2/0xa Z16).
zbuf_masked :: #force_inline proc(zbuf: u64) -> bool {return (zbuf >> 32) & 1 != 0}
zbuf_psm :: #force_inline proc(zbuf: u64) -> u32 {return u32(zbuf >> 24) & 0xf}

// XYOFFSET: the window offset in pixels.
decode_xyoffset :: proc(xy: u64) -> [2]f32 {
	return {f32(xy & 0xffff) / 16, f32((xy >> 32) & 0xffff) / 16}
}

// SCISSOR: {x, y, w, h} in pixels (w, h clamped at 0); ok false when the
// rectangle is empty.
decode_scissor :: proc(sc: u64) -> (rect: [4]i32, ok: bool) {
	x0 := i32(sc & 0x7ff)
	x1 := i32((sc >> 16) & 0x7ff)
	y0 := i32((sc >> 32) & 0x7ff)
	y1 := i32((sc >> 48) & 0x7ff)
	return {x0, y0, max(i32(0), x1 - x0 + 1), max(i32(0), y1 - y0 + 1)}, x1 >= x0 && y1 >= y0
}

// ALPHA: the blend equation (A - B) * C + D as a Blend, and FIX. A, B, D
// select Cs 0, Cd 1, zero 2; C selects As 0, Ad 1, FIX 2.
decode_alpha :: proc(alpha: u64) -> (blend: Blend, fix: u8) {
	fix = u8((alpha >> 32) & 0xff)
	a := (alpha >> 0) & 3
	b := (alpha >> 2) & 3
	c := (alpha >> 4) & 3
	d := (alpha >> 6) & 3
	blend = .Lerp_As
	if a == b {
		blend = .Opaque
		if d == 2 && b == 2 && c == 2 {blend = .Mul_Fix}
	} else if a == 0 && b == 1 && d == 1 {
		switch c {
		case 0: blend = .Lerp_As // 0x44
		case 1: blend = .Lerp_Ad // 0x54
		case 2: blend = .Lerp_Fix // 0x64
		}
	} else if a == 0 && b == 2 && d == 1 {
		blend = .Add_Fix if c == 2 else .Add_As // 0x68, 0x48
	} else if a == 0 && b == 2 && d == 2 && c == 2 {
		blend = .Mul_Fix // 0xa8
	}
	return
}

// TEST: the alpha test (as Material.atest: ATE | ATST << 1 | AREF << 4 |
// AFAIL << 12), what failing pixels keep, and the depth test.
Gs_Test :: struct {
	atest:     u32,
	rgb_only:  bool, // alpha-test failures write RGB only (AFAIL RGB_ONLY)
	fail_no_z: bool, // alpha-test failures write no depth (AFAIL FB_ONLY or RGB_ONLY)
	zte:       bool,
	ztest:     Ztest, // meaningful when zte
}

decode_test :: proc(test: u64) -> (t: Gs_Test) {
	ate := test & 1 != 0
	afail := (test >> 12) & 3
	t.atest = u32(test & 0x3fff)
	t.rgb_only = ate && afail == 3
	t.fail_no_z = ate && (afail == 1 || afail == 3)
	t.zte = (test >> 16) & 1 != 0
	switch (test >> 17) & 3 {
	case 0: t.ztest = .Off
	case 1: t.ztest = .Always
	case 2: t.ztest = .Gequal
	case 3: t.ztest = .Greater
	}
	return
}

// CLAMP: wrap modes (as Material.wrap: WMS | WMT << 2) and the region
// {MINU, MAXU, MINV, MAXV}.
decode_clamp :: proc(clamp: u64) -> (wrap: u32, region: [4]i32) {
	wrap = u32(clamp & 0xf)
	region = {i32((clamp >> 4) & 0x3ff), i32((clamp >> 14) & 0x3ff), i32((clamp >> 24) & 0x3ff), i32((clamp >> 34) & 0x3ff)}
	return
}

// TEXA as the packed TA0 | AEM << 15 | TA1 << 16 word tex_key takes.
decode_texa :: proc(texa: u64) -> u32 {
	return u32(texa & 0xff) | u32((texa >> 15) & 1) << 15 | u32((texa >> 32) & 0xff) << 16
}

// What a draw's texture is (the game's TEX0, TEX1 and TEXA values, as its
// structures hold them).
Tex_Key :: struct {
	tbp, tbw, psm, tw, th, tcc, tfx: u32,
	cbp, cpsm, csa:                  u32,
	bilinear:                        bool,
	ta0, ta1:                        u8,
	aem:                             bool,
}

// TEX0 picture and CLUT placement: TBP0, TBW (at least 1), CBP, CPSM.
tex0_tbp :: #force_inline proc(tex0: u64) -> u32 {return u32(tex0 & 0x3fff)}
tex0_tbw :: #force_inline proc(tex0: u64) -> u32 {return max(u32(1), u32((tex0 >> 14) & 0x3f))}
tex0_cbp :: #force_inline proc(tex0: u64) -> u32 {return u32(tex0 >> 37) & 0x3fff}
tex0_cpsm :: #force_inline proc(tex0: u64) -> u32 {return u32(tex0 >> 51) & 0xf}

// TEX1: bilinear magnification (MMAG).
tex1_bilinear :: #force_inline proc(tex1: u64) -> bool {return (tex1 >> 5) & 1 != 0}

tex_key :: proc(tex0, tex1: u64, regs: u32) -> (k: Tex_Key) {
	k.tbp = u32(tex0 & 0x3fff)
	k.tbw = u32(tex0 >> 14) & 0x3f
	k.psm = u32(tex0 >> 20) & 0x3f
	k.tw = u32(tex0 >> 26) & 0xf
	k.th = u32(tex0 >> 30) & 0xf
	k.tcc = u32(tex0 >> 34) & 1
	k.tfx = u32(tex0 >> 35) & 3
	k.cbp = u32(tex0 >> 37) & 0x3fff
	k.cpsm = u32(tex0 >> 51) & 0xf
	k.csa = u32(tex0 >> 56) & 0x1f
	k.bilinear = tex1_bilinear(tex1)
	k.ta0 = u8(regs)
	k.aem = (regs >> 15) & 1 != 0
	k.ta1 = u8(regs >> 16)
	if k.psm != 0x13 && k.psm != 0x14 {k.cbp, k.cpsm, k.csa = 0, 0, 0}
	return
}
