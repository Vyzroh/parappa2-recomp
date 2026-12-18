package render

// TIM2 textures. Every picture or CLUT the game uploads (Tim2LoadSet and the
// other TIM2 calls hooked below, read from the TIM2 data the game passed) is
// kept as an Upload: its pixels as given, with the format, TBP/CBP and width
// the game gave the call. A draw's TEX0 is turned into an RGBA texture when
// it is first used and again after an upload it reads changes. A TEX0 that
// names an upload itself reads the picture directly. PaRappa 2's archives
// are CT32 TIM2 containers holding pre-swizzled PSMT4/PSMT8 pictures and
// CLUTs that the game addresses only by TBP/CBP inside the container, so a
// TEX0 inside an upload is converted from the container's pixels through
// the PS2 texture page layout (the format those archives are stored in).

import vk "vendor:vulkan"
import "ps:core"

Upload :: struct {
	psm, bp, bw: u32,
	w, h:        int,
	data:        [dynamic]u8, // pixels as the game passed them, row-major
	seq:         u64,
}

@(private)
uploads: [dynamic]Upload // oldest first
@(private)
load_gen: int
@(private)
global_write_seq: u64

@(private)
next_write_seq :: proc() -> u64 {
	global_write_seq += 1
	return global_write_seq
}

// PS2 texture page layout: blocks in a page and elements in a block.
@(private, rodata)
block32 := [4][8]u32 {
	{0, 1, 4, 5, 16, 17, 20, 21},
	{2, 3, 6, 7, 18, 19, 22, 23},
	{8, 9, 12, 13, 24, 25, 28, 29},
	{10, 11, 14, 15, 26, 27, 30, 31},
}

@(private, rodata)
block16 := [8][4]u32 {
	{0, 2, 8, 10},
	{1, 3, 9, 11},
	{4, 6, 12, 14},
	{5, 7, 13, 15},
	{16, 18, 24, 26},
	{17, 19, 25, 27},
	{20, 22, 28, 30},
	{21, 23, 29, 31},
}

@(private, rodata)
block16s := [8][4]u32 {
	{0, 2, 16, 18},
	{1, 3, 17, 19},
	{8, 10, 24, 26},
	{9, 11, 25, 27},
	{4, 6, 20, 22},
	{5, 7, 21, 23},
	{12, 14, 28, 30},
	{13, 15, 29, 31},
}

@(private, rodata)
col32 := [8][8]u32 {
	{0, 1, 4, 5, 8, 9, 12, 13},
	{2, 3, 6, 7, 10, 11, 14, 15},
	{16, 17, 20, 21, 24, 25, 28, 29},
	{18, 19, 22, 23, 26, 27, 30, 31},
	{32, 33, 36, 37, 40, 41, 44, 45},
	{34, 35, 38, 39, 42, 43, 46, 47},
	{48, 49, 52, 53, 56, 57, 60, 61},
	{50, 51, 54, 55, 58, 59, 62, 63},
}

@(private, rodata)
col16 := [8][16]u32 {
	{0, 2, 8, 10, 16, 18, 24, 26, 1, 3, 9, 11, 17, 19, 25, 27},
	{4, 6, 12, 14, 20, 22, 28, 30, 5, 7, 13, 15, 21, 23, 29, 31},
	{32, 34, 40, 42, 48, 50, 56, 58, 33, 35, 41, 43, 49, 51, 57, 59},
	{36, 38, 44, 46, 52, 54, 60, 62, 37, 39, 45, 47, 53, 55, 61, 63},
	{64, 66, 72, 74, 80, 82, 88, 90, 65, 67, 73, 75, 81, 83, 89, 91},
	{68, 70, 76, 78, 84, 86, 92, 94, 69, 71, 77, 79, 85, 87, 93, 95},
	{96, 98, 104, 106, 112, 114, 120, 122, 97, 99, 105, 107, 113, 115, 121, 123},
	{100, 102, 108, 110, 116, 118, 124, 126, 101, 103, 109, 111, 117, 119, 125, 127},
}

@(private, rodata)
col8 := [16][16]u32 {
	{0, 4, 16, 20, 32, 36, 48, 52, 2, 6, 18, 22, 34, 38, 50, 54},
	{8, 12, 24, 28, 40, 44, 56, 60, 10, 14, 26, 30, 42, 46, 58, 62},
	{33, 37, 49, 53, 1, 5, 17, 21, 35, 39, 51, 55, 3, 7, 19, 23},
	{41, 45, 57, 61, 9, 13, 25, 29, 43, 47, 59, 63, 11, 15, 27, 31},
	{96, 100, 112, 116, 64, 68, 80, 84, 98, 102, 114, 118, 66, 70, 82, 86},
	{104, 108, 120, 124, 72, 76, 88, 92, 106, 110, 122, 126, 74, 78, 90, 94},
	{65, 69, 81, 85, 97, 101, 113, 117, 67, 71, 83, 87, 99, 103, 115, 119},
	{73, 77, 89, 93, 105, 109, 121, 125, 75, 79, 91, 95, 107, 111, 123, 127},
	{128, 132, 144, 148, 160, 164, 176, 180, 130, 134, 146, 150, 162, 166, 178, 182},
	{136, 140, 152, 156, 168, 172, 184, 188, 138, 142, 154, 158, 170, 174, 186, 190},
	{161, 165, 177, 181, 129, 133, 145, 149, 163, 167, 179, 183, 131, 135, 147, 151},
	{169, 173, 185, 189, 137, 141, 153, 157, 171, 175, 187, 191, 139, 143, 155, 159},
	{224, 228, 240, 244, 192, 196, 208, 212, 226, 230, 242, 246, 194, 198, 210, 214},
	{232, 236, 248, 252, 200, 204, 216, 220, 234, 238, 250, 254, 202, 206, 218, 222},
	{193, 197, 209, 213, 225, 229, 241, 245, 195, 199, 211, 215, 227, 231, 243, 247},
	{201, 205, 217, 221, 233, 237, 249, 253, 203, 207, 219, 223, 235, 239, 251, 255},
}

@(private, rodata)
col4 := [16][32]u32 {
	{0, 8, 32, 40, 64, 72, 96, 104, 2, 10, 34, 42, 66, 74, 98, 106, 4, 12, 36, 44, 68, 76, 100, 108, 6, 14, 38, 46, 70, 78, 102, 110},
	{16, 24, 48, 56, 80, 88, 112, 120, 18, 26, 50, 58, 82, 90, 114, 122, 20, 28, 52, 60, 84, 92, 116, 124, 22, 30, 54, 62, 86, 94, 118, 126},
	{65, 73, 97, 105, 1, 9, 33, 41, 67, 75, 99, 107, 3, 11, 35, 43, 69, 77, 101, 109, 5, 13, 37, 45, 71, 79, 103, 111, 7, 15, 39, 47},
	{81, 89, 113, 121, 17, 25, 49, 57, 83, 91, 115, 123, 19, 27, 51, 59, 85, 93, 117, 125, 21, 29, 53, 61, 87, 95, 119, 127, 23, 31, 55, 63},
	{192, 200, 224, 232, 128, 136, 160, 168, 194, 202, 226, 234, 130, 138, 162, 170, 196, 204, 228, 236, 132, 140, 164, 172, 198, 206, 230, 238, 134, 142, 166, 174},
	{208, 216, 240, 248, 144, 152, 176, 184, 210, 218, 242, 250, 146, 154, 178, 186, 212, 220, 244, 252, 148, 156, 180, 188, 214, 222, 246, 254, 150, 158, 182, 190},
	{129, 137, 161, 169, 193, 201, 225, 233, 131, 139, 163, 171, 195, 203, 227, 235, 133, 141, 165, 173, 197, 205, 229, 237, 135, 143, 167, 175, 199, 207, 231, 239},
	{145, 153, 177, 185, 209, 217, 241, 249, 147, 155, 179, 187, 211, 219, 243, 251, 149, 157, 181, 189, 213, 221, 245, 253, 151, 159, 183, 191, 215, 223, 247, 255},
	{256, 264, 288, 296, 320, 328, 352, 360, 258, 266, 290, 298, 322, 330, 354, 362, 260, 268, 292, 300, 324, 332, 356, 364, 262, 270, 294, 302, 326, 334, 358, 366},
	{272, 280, 304, 312, 336, 344, 368, 376, 274, 282, 306, 314, 338, 346, 370, 378, 276, 284, 308, 316, 340, 348, 372, 380, 278, 286, 310, 318, 342, 350, 374, 382},
	{321, 329, 353, 361, 257, 265, 289, 297, 323, 331, 355, 363, 259, 267, 291, 299, 325, 333, 357, 365, 261, 269, 293, 301, 327, 335, 359, 367, 263, 271, 295, 303},
	{337, 345, 369, 377, 273, 281, 305, 313, 339, 347, 371, 379, 275, 283, 307, 315, 341, 349, 373, 381, 277, 285, 309, 317, 343, 351, 375, 383, 279, 287, 311, 319},
	{448, 456, 480, 488, 384, 392, 416, 424, 450, 458, 482, 490, 386, 394, 418, 426, 452, 460, 484, 492, 388, 396, 420, 428, 454, 462, 486, 494, 390, 398, 422, 430},
	{464, 472, 496, 504, 400, 408, 432, 440, 466, 474, 498, 506, 402, 410, 434, 442, 468, 476, 500, 508, 404, 412, 436, 444, 470, 478, 502, 510, 406, 414, 438, 446},
	{385, 393, 417, 425, 449, 457, 481, 489, 387, 395, 419, 427, 451, 459, 483, 491, 389, 397, 421, 429, 453, 461, 485, 493, 391, 399, 423, 431, 455, 463, 487, 495},
	{401, 409, 433, 441, 465, 473, 497, 505, 403, 411, 435, 443, 467, 475, 499, 507, 405, 413, 437, 445, 469, 477, 501, 509, 407, 415, 439, 447, 471, 479, 503, 511},
}

// Pixel (x, y) of a picture with format psm, base bp and width bw (in 64s):
// its page block and element index in the block.
@(private)
atlas_addr32 :: #force_inline proc(bp, bw, x, y: u32) -> (blk, off: u32) #no_bounds_check {
	blk = (bp + ((y >> 5) * bw + (x >> 6)) * 32 + block32[(y >> 3) & 3][(x >> 3) & 7]) & 0x3fff
	off = col32[y & 7][x & 7]
	return
}

@(private)
atlas_addr16 :: #force_inline proc(psm, bp, bw, x, y: u32) -> (blk, off: u32) #no_bounds_check {
	b := psm == 0x0a ? block16s[(y >> 3) & 7][(x >> 4) & 3] : block16[(y >> 3) & 7][(x >> 4) & 3]
	blk = (bp + ((y >> 6) * bw + (x >> 6)) * 32 + b) & 0x3fff
	off = col16[y & 7][x & 15]
	return
}

@(private)
atlas_addr8 :: #force_inline proc(bp, bw, x, y: u32) -> (blk, off: u32) #no_bounds_check {
	blk = (bp + ((y >> 6) * (bw >> 1) + (x >> 7)) * 32 + block32[(y >> 4) & 3][(x >> 4) & 7]) & 0x3fff
	off = col8[y & 15][x & 15]
	return
}

@(private)
atlas_addr4 :: #force_inline proc(bp, bw, x, y: u32) -> (blk, off: u32) #no_bounds_check {
	blk = (bp + ((y >> 7) * (bw >> 1) + (x >> 7)) * 32 + block16[(y >> 4) & 7][(x >> 5) & 3]) & 0x3fff
	off = col4[y & 15][x & 31]
	return
}

@(private)
elem_addr :: #force_inline proc(psm, bp, bw, x, y: u32) -> (blk, e: u32) {
	switch psm {
	case 2, 0x0a: return atlas_addr16(psm, bp, bw, x, y)
	case 0x13: return atlas_addr8(bp, bw, x, y)
	case 0x14: return atlas_addr4(bp, bw, x, y)
	}
	return atlas_addr32(bp, bw, x, y)
}

// Page and block size in pixels and bits per element of a format.
@(private)
Layout :: struct {
	pw, ph, bkw, bkh, bits: u32,
}

@(private)
layout :: #force_inline proc(psm: u32) -> Layout {
	switch psm {
	case 2, 0x0a: return {64, 64, 16, 8, 16}
	case 0x13: return {128, 64, 16, 16, 8}
	case 0x14: return {128, 128, 32, 16, 4}
	}
	return {64, 32, 8, 8, 32}
}

@(private)
known_psm :: proc(psm: u32) -> bool {
	switch psm {
	case 0, 1, 2, 0x0a, 0x13, 0x14: return true
	}
	return false
}

@(private)
pages_per_row :: #force_inline proc(psm, bw: u32) -> u32 {
	return max(u32(1), psm == 0x13 || psm == 0x14 ? bw >> 1 : bw)
}

// TBP range [bp, bp + span) that a w x h picture can reach.
@(private)
span :: proc(psm, bw: u32, w, h: int) -> u32 {
	l := layout(psm)
	cols := (u32(w) + l.pw - 1) / l.pw
	rows := (u32(h) + l.ph - 1) / l.ph
	return min(u32(0x4000), rows * max(pages_per_row(psm, bw), cols) * 32)
}

@(private)
overlap :: #force_inline proc(a, an, b, bn: u32) -> bool {
	return (b - a) & 0x3fff < an || (a - b) & 0x3fff < bn
}

// The layout tables inverted: which block of a page and which pixel of a
// block an index names.
@(private)
Inv_Layout :: struct {
	blk32, blk16, blk16s: [32][2]u8,
	c32:                  [64][2]u8,
	c16:                  [128][2]u8,
	c8:                   [256][2]u8,
	c4:                   [512][2]u8,
	ok:                   bool,
}

@(private)
inv: Inv_Layout

@(private)
inv_build :: proc() {
	for r in 0 ..< 4 {for c in 0 ..< 8 {inv.blk32[block32[r][c]] = {u8(c), u8(r)}}}
	for r in 0 ..< 8 {for c in 0 ..< 4 {
			inv.blk16[block16[r][c]] = {u8(c), u8(r)}
			inv.blk16s[block16s[r][c]] = {u8(c), u8(r)}
		}}
	for y in 0 ..< 8 {for x in 0 ..< 8 {inv.c32[col32[y][x]] = {u8(x), u8(y)}}}
	for y in 0 ..< 8 {for x in 0 ..< 16 {inv.c16[col16[y][x]] = {u8(x), u8(y)}}}
	for y in 0 ..< 16 {for x in 0 ..< 16 {inv.c8[col8[y][x]] = {u8(x), u8(y)}}}
	for y in 0 ..< 16 {for x in 0 ..< 32 {inv.c4[col4[y][x]] = {u8(x), u8(y)}}}
	inv.ok = true
}

// The pixel of upload u that holds element e of block blk, if u has one.
@(private)
upload_pixel :: proc(u: ^Upload, blk, e: u32) -> (x, y: int, ok: bool) #no_bounds_check {
	l := layout(u.psm)
	rel := (blk - u.bp) & 0x3fff
	ppr := pages_per_row(u.psm, u.bw)
	page, b := rel >> 5, rel & 31
	bxy, cxy: [2]u8
	switch u.psm {
	case 2, 0x14: bxy = inv.blk16[b]
	case 0x0a: bxy = inv.blk16s[b]
	case: bxy = inv.blk32[b]
	}
	switch l.bits {
	case 16: cxy = inv.c16[e & 127]
	case 8: cxy = inv.c8[e & 255]
	case 4: cxy = inv.c4[e & 511]
	case: cxy = inv.c32[e & 63]
	}
	x = int((page % ppr) * l.pw + u32(bxy[0]) * l.bkw + u32(cxy[0]))
	y = int((page / ppr) * l.ph + u32(bxy[1]) * l.bkh + u32(cxy[1]))
	return x, y, x < u.w && y < u.h
}

// Element (x, y) of upload u as the game passed it.
@(private)
upload_elem :: #force_inline proc(u: ^Upload, x, y: int) -> (v: u32, ok: bool) {
	i := y * u.w + x
	d := u.data[:]
	switch u.psm {
	case 0:
		if i * 4 + 4 > len(d) {return}
		return rd32(d, i * 4), true
	case 1:
		if i * 3 + 3 > len(d) {return}
		return u32(d[i * 3]) | u32(d[i * 3 + 1]) << 8 | u32(d[i * 3 + 2]) << 16, true
	case 2, 0x0a:
		if i * 2 + 2 > len(d) {return}
		return u32(d[i * 2]) | u32(d[i * 2 + 1]) << 8, true
	case 0x13:
		if i >= len(d) {return}
		return u32(d[i]), true
	case 0x14:
		if i / 2 >= len(d) {return}
		return u32(d[i / 2] >> (u32(i & 1) * 4)) & 0xf, true
	}
	return
}

// Bits [bit, bit + n) of word wi of block blk, from the newest of the
// candidate uploads `c` (indices into `uploads`, oldest first) that holds
// them; 0 where none does. CT24 pictures hold the low 24 bits of a word.
@(private)
read_bits :: proc(c: []int, blk, wi, bit, n: u32) -> u32 #no_bounds_check { // c holds indices into uploads (candidates)
	for k := len(c) - 1; k >= 0; k -= 1 {
		u := &uploads[c[k]]
		ub := layout(u.psm).bits
		if ub < n {
			half := n / 2
			return read_bits(c[:k + 1], blk, wi, bit, half) | read_bits(c[:k + 1], blk, wi, bit + half, half) << half
		}
		eb := wi * 32 + bit
		x, y, ok := upload_pixel(u, blk, eb / ub)
		if !ok {continue}
		v, vok := upload_elem(u, x, y)
		if !vok {continue}
		s := eb % ub
		if u.psm == 1 && s + n > 24 {
			if s >= 24 {continue}
			lo_n := 24 - s
			lo := (v >> s) & ((u32(1) << lo_n) - 1)
			return lo | read_bits(c[:k], blk, wi, bit + lo_n, n - lo_n) << lo_n
		}
		return n >= 32 ? v >> s : (v >> s) & ((u32(1) << n) - 1)
	}
	return 0
}

// Element (x, y) of the picture a TEX0 (psm, bp, bw) names.
@(private)
view_elem :: #force_inline proc(c: []int, psm, bp, bw, x, y: u32) -> u32 {
	blk, e := elem_addr(psm, bp, bw, x, y)
	bits := layout(psm).bits
	eb := e * bits
	return read_bits(c, blk, eb >> 5, eb & 31, bits)
}

// Uploads that can hold part of TBP range [lo, lo + n), oldest first.
@(private)
candidates :: proc(lo, n: u32) -> []int {
	c := make([dynamic]int, 0, 8, context.temp_allocator)
	for &u, i in uploads {
		if overlap(u.bp, span(u.psm, u.bw, u.w, u.h), lo, n) {append(&c, i)}
	}
	return c[:]
}

// The newest upload holding any of block blk, or nil.
@(private)
upload_at :: proc(blk: u32) -> ^Upload {
	if !inv.ok {inv_build()}
	for i := len(uploads) - 1; i >= 0; i -= 1 {
		u := &uploads[i]
		if (blk - u.bp) & 0x3fff >= span(u.psm, u.bw, u.w, u.h) {continue}
		if x, y, ok := upload_pixel(u, blk, 0); ok {
			if _, vok := upload_elem(u, x, y); vok {return u}
		}
	}
	return nil
}

// Sequence number of the newest upload into block tbp (0: none).
upload_seq_at :: proc(tbp: u32) -> u64 {
	u := upload_at(tbp & 0x3fff)
	return u != nil ? u.seq : 0
}

// Keep a picture the game uploaded with format psm at bp, width bw. An
// earlier upload of the same shape at the same place, or one this upload
// covers completely, is dropped (its pixels can no longer be read).
@(private)
store_rect :: proc(psm, bp_in, bw: u32, w, h: int, src: []u8) {
	if w <= 0 || h <= 0 || !known_psm(psm) {return}
	bp := bp_in & 0x3fff
	l := layout(psm)
	n := span(psm, bw, w, h)
	dense := psm != 1 && u32(w) == pages_per_row(psm, bw) * l.pw && u32(h) % l.ph == 0
	buf: [dynamic]u8
	for i := 0; i < len(uploads); {
		o := &uploads[i]
		same := o.psm == psm && o.bp == bp && o.bw == bw && o.w == w && o.h == h
		hidden := dense && (o.bp - bp) & 0x3fff + span(o.psm, o.bw, o.w, o.h) <= n
		if same || hidden {
			if cap(buf) == 0 {buf = o.data} else {delete(o.data)}
			ordered_remove(&uploads, i)
		} else {
			i += 1
		}
	}
	if cap(buf) == 0 {buf = make([dynamic]u8, core.long_allocator())} // host memory (host_containers)
	resize(&buf, len(src))
	copy(buf[:], src)
	load_gen += 1
	append(&uploads, Upload{psm = psm, bp = bp, bw = bw, w = w, h = h, data = buf, seq = next_write_seq()})
}

Tex :: struct {
	buf:      core.Vk_Buf,
	w, h:     int,
	seq:      u64, // newest upload sequence when decoded
	seen_gen: int, // last `load_gen` checked (O(1) fast path when unchanged)
	lo, n:    u32, // TBP range of the picture
	clo, cn:  u32, // CBP range of the CLUT (cn 0: none)
	// The decoded pixels on the host, which the CPU reads (buf, possibly in
	// device-local memory, is only written: gpu_write).
	host:     []u32,
}

tex_cache: map[Tex_Key]Tex

TIM2_TYPE_PSM := [6]u32{0, 2, 1, 0, 0x14, 0x13} // ImageType 1 RGB16, 2 RGB24, 3 RGB32, 4 IDTEX4, 5 IDTEX8

// Additional TIM2 upload hooks beyond Tim2LoadSet / Tim2LoadSetX.
TIM2_LOAD :: 0x00104930 // Tim2Load(TIM2INFO*, i16 tbp, i16 cbp)
TIM2_TRANS_TBP_MODE :: 0x00104f78 // Tim2Trans_TBP_MODE(u8* tim2, u16 tbp, u16 mode)
TIM2_TRANS_COLOR_TBP :: 0x001050c0 // Tim2TransColor_TBP(u8* tim2, i16 cbp)
TIM2_LOAD_IMAGE :: 0x00156308 // prlib Tim2LoadImage(TIM2_PICTUREHEADER*)
TIM2_LOAD_CLUT :: 0x00156500 // prlib Tim2LoadClut(TIM2_PICTUREHEADER*)
TIM2_LOAD_TEXTURE :: 0x001567a0 // prlib Tim2LoadTexture(psm, tbp, tbw, w, h, pImage)
TIM2_BLEND_TRANS :: 0x00112f68 // TIM2 image/CLUT cross-fade uploader(t, max_t, tim2_a, tim2_b)

@(private)
register_tim2_hooks :: proc() {
	hook_register(TIM2_LOAD, hook_tim2_load)
	hook_register(TIM2_TRANS_TBP_MODE, hook_tim2_trans_tbp_mode)
	hook_register(TIM2_TRANS_COLOR_TBP, hook_tim2_trans_color_tbp)
	// Tim2LoadImage calls Tim2LoadTexture; Tim2LoadClut uploads 16-color CLUTs
	// directly without Tim2LoadTexture, so hook Tim2LoadClut explicitly.
	hook_register(TIM2_LOAD_IMAGE, proc() {call_orig(TIM2_LOAD_IMAGE)})
	hook_register(TIM2_LOAD_CLUT, hook_tim2_load_clut)
	hook_register(TIM2_LOAD_TEXTURE, hook_tim2_load_texture)
	hook_register(TIM2_BLEND_TRANS, hook_tim2_blend_trans)
}

// The fields of a TIM2 picture header (0x30 bytes) the uploads use.
@(private)
Tim2_Pic :: struct {
	tex0:                                 u64,
	clut_size, image_size, clut_colors:   int,
	hsz, clut_type, image_type:           u32,
	w, h:                                 int,
}

@(private)
tim2_pic :: proc(ph: []u8) -> (p: Tim2_Pic) {
	p.clut_size = int(rd32(ph, 4))
	p.image_size = int(rd32(ph, 8))
	p.hsz = u32(u16(ph[0xc]) | u16(ph[0xd]) << 8)
	p.clut_colors = int(u16(ph[0xe]) | u16(ph[0xf]) << 8)
	p.clut_type = u32(ph[0x12])
	p.image_type = u32(ph[0x13])
	p.w = int(u16(ph[0x14]) | u16(ph[0x15]) << 8)
	p.h = int(u16(ph[0x16]) | u16(ph[0x17]) << 8)
	p.tex0 = rd64(ph, 0x18)
	return
}

@(private)
tim2_tbw :: proc(p: Tim2_Pic) -> u32 {return tex0_tbw(p.tex0)}

// Upload a TIM2 picture's pixels at tbp; false if the header has none.
@(private)
upload_tim2_pixels :: proc(p: Tim2_Pic, px_addr, tbp, tbw: u32) -> bool {
	if p.image_type < 1 || p.image_type > 5 || p.w == 0 || p.h == 0 || p.image_size <= 0 {return false}
	store_rect(TIM2_TYPE_PSM[p.image_type], tbp, tbw, p.w, p.h, guest_read(px_addr, p.image_size, "tim2_pixels"))
	return true
}

// Upload a TIM2 picture's CLUT at cbp: 16 x 16 for 256 colours, 8 x 2 when
// `small`. With `csm1`, a CLUT the TIM2 file holds in linear order (clut type
// bit 7) is put in CSM1 order (index bits 3 and 4 swapped) first, as the
// game's loader does.
@(private)
upload_tim2_clut :: proc(p: Tim2_Pic, clut_addr, cbp: u32, small, csm1: bool) {
	if p.clut_type & 0x1f == 0 || p.clut_size <= 0 || p.clut_colors <= 0 {return}
	src := guest_read(clut_addr, p.clut_size, "tim2_clut")
	cpsm: u32
	switch p.clut_type & 0x1f {
	case 1: cpsm = 2
	case 2: cpsm = 1
	case: cpsm = 0
	}
	cw, ch := 16, 16
	if small {cw, ch = 8, 2}
	if csm1 && p.clut_type & 0x80 != 0 && (p.image_type == 5 || p.clut_colors > 16) {
		bpc := 2 if cpsm == 2 else (3 if cpsm == 1 else 4)
		tmp := make([]u8, cw * ch * bpc, context.temp_allocator)
		for i in 0 ..< min(p.clut_colors, cw * ch) {
			j := (i & ~int(0x18)) | (i & 8) << 1 | (i & 0x10) >> 1
			if j * bpc + bpc <= len(src) {
				copy(tmp[i * bpc:(i + 1) * bpc], src[j * bpc:(j + 1) * bpc])
			}
		}
		store_rect(cpsm, cbp, 1, cw, ch, tmp)
	} else {
		store_rect(cpsm, cbp, 1, cw, ch, src)
	}
}

// Upload the picture TIM2INFO `px` describes (pixels and CLUT) at TBP0/CBP
// tbp/cbp.
@(private)
tim2_info_store :: proc(px, tbp, cbp, tbw: u32, ph: []u8) {
	pi := guest_read(px, 0x18, "tim2info")
	p := tim2_pic(ph)
	if !upload_tim2_pixels(p, rd32(pi, 0x14), tbp, tbw) {
		if p.clut_size <= 0 {
			stats.missing += 1
			return
		}
	}
	upload_tim2_clut(p, rd32(pi, 0x10), cbp, p.image_type != 5 && p.clut_colors <= 16, true)
}

@(private)
hook_tim2_load :: proc() {
	if r.mode != .Gs {
		tbp_ov, cbp_ov := i32(i16(arg(1))), i32(i16(arg(2)))
		pi := guest_read(arg(0), 0x18, "tim2info")
		ph := guest_read(rd32(pi, 4), 0x30, "tim2_header")
		tex0 := rd64(ph, 0x18)
		tbp := tbp_ov >= 0 ? u32(tbp_ov) & 0x3fff : tex0_tbp(tex0)
		cbp := cbp_ov >= 0 ? u32(cbp_ov) & 0x3fff : tex0_cbp(tex0)
		tim2_info_store(arg(0), tbp, cbp, tex0_tbw(tex0), ph)
	}
	call_orig(TIM2_LOAD)
}

@(private)
tim2_parse_file :: proc(addr: u32) -> (ph: []u8, px_addr, clut_addr: u32, ok: bool) {
	fh := guest_read(addr, 0x10, "tim2_file")
	if len(fh) < 0x10 || fh[0] != 'T' || fh[1] != 'I' || fh[2] != 'M' || fh[3] != '2' {return nil, 0, 0, false}
	align: u32 = fh[5] != 0 ? 0x80 : 0x10
	ph_addr := addr + align
	ph = guest_read(ph_addr, 0x30, "tim2_header")
	if len(ph) < 0x30 {return nil, 0, 0, false}
	hsz := u32(u16(ph[0xc]) | u16(ph[0xd]) << 8)
	isz := rd32(ph, 8)
	px_addr = ph_addr + hsz
	clut_addr = px_addr + isz
	return ph, px_addr, clut_addr, true
}

@(private)
hook_tim2_trans_tbp_mode :: proc() {
	if r.mode != .Gs {
		if ph, px_addr, _, ok := tim2_parse_file(arg(0)); ok {
			p := tim2_pic(ph)
			upload_tim2_pixels(p, px_addr, arg(1) & 0x3fff, tim2_tbw(p))
		}
	}
	call_orig(TIM2_TRANS_TBP_MODE)
}

@(private)
hook_tim2_trans_color_tbp :: proc() {
	if r.mode != .Gs {
		if ph, _, clut_addr, ok := tim2_parse_file(arg(0)); ok {
			p := tim2_pic(ph)
			upload_tim2_clut(p, clut_addr, arg(1) & 0x3fff, p.image_type != 5, false)
		}
	}
	call_orig(TIM2_TRANS_COLOR_TBP)
}

// prlib Tim2LoadClut(TIM2_PICTUREHEADER*): uploads CLUT (including 16-color
// IDTEX4 CLUTs that bypass Tim2LoadTexture).
@(private)
hook_tim2_load_clut :: proc() {
	if r.mode != .Gs && arg(0) != 0 {
		ph := guest_read(arg(0), 0x30, "tim2_header")
		if len(ph) == 0x30 {
			p := tim2_pic(ph)
			cbp := tex0_cbp(p.tex0)
			upload_tim2_clut(p, arg(0) + p.hsz + u32(p.image_size), cbp, p.image_type != 5 && p.clut_colors <= 16, true)
		}
	}
	call_orig(TIM2_LOAD_CLUT)
}

// prlib Tim2LoadTexture(int psm, u32 tbp, int tbw, int w, int h, u32 pImage)
@(private)
hook_tim2_load_texture :: proc() {
	if r.mode != .Gs {
		psm := arg(0)
		tbp := arg(1) & 0x3fff
		tbw := max(u32(1), arg(2) & 0x3f)
		w := int(arg(3))
		h := int(arg(4))
		pimg := arg(5)
		if w > 0 && h > 0 && pimg != 0 {
			nbytes := 0
			switch psm {
			case 0: nbytes = w * h * 4
			case 1: nbytes = w * h * 3
			case 2, 0x0a: nbytes = w * h * 2
			case 0x13: nbytes = w * h
			case 0x14: nbytes = (w * h + 1) / 2
			}
			if nbytes > 0 {
				src := guest_read(pimg, nbytes, "tim2_pixels")
				store_rect(psm, tbp, tbw, w, h, src)
			}
		}
	}
	call_orig(TIM2_LOAD_TEXTURE)
}

// 0x00112f68(t, max_t, tim2_a, tim2_b): cross-fades two TIM2 images or CLUTs
// by frac = (min(t, max_t) << 8) / max_t and uploads to tim2_a's TBP/CBP. The
// mixers (0x112ed8 for 8-bit channels, Cl2MixTrans 0x112e38 for 16-bit CLUTs)
// weight tim2_a by frac and tim2_b by 256 - frac: frac 0 copies tim2_b,
// frac >= 256 copies tim2_a.
@(private)
hook_tim2_blend_trans :: proc() {
	if r.mode != .Gs && i32(arg(1)) > 0 && arg(2) != 0 && arg(3) != 0 {
		t_val := min(i32(arg(0)), i32(arg(1)))
		max_t := i32(arg(1))
		frac := (t_val << 8) / max_t
		fh_a := guest_read(arg(2), 0x10, "tim2_file")
		fh_b := guest_read(arg(3), 0x10, "tim2_file")
		if len(fh_a) == 0x10 && len(fh_b) == 0x10 && fh_a[0] == fh_b[0] {
			ph_a, px_a, cl_a, ok_a := tim2_parse_file(arg(2))
			ph_b, px_b, cl_b, ok_b := tim2_parse_file(arg(3))
			if (!ok_a || !ok_b) && fh_a[0] != 'T' {
				al_a := u32(fh_a[5] != 0 ? 0x80 : 0x10)
				al_b := u32(fh_b[5] != 0 ? 0x80 : 0x10)
				ph_a = guest_read(arg(2) + al_a, 0x30, "tim2_header")
				ph_b = guest_read(arg(3) + al_b, 0x30, "tim2_header")
				if len(ph_a) == 0x30 && len(ph_b) == 0x30 {
					hsz_a := u32(u16(ph_a[0xc]) | u16(ph_a[0xd]) << 8)
					hsz_b := u32(u16(ph_b[0xc]) | u16(ph_b[0xd]) << 8)
					px_a = arg(2) + al_a + hsz_a
					px_b = arg(3) + al_b + hsz_b
					cl_a = px_a + rd32(ph_a, 8)
					cl_b = px_b + rd32(ph_b, 8)
					ok_a, ok_b = true, true
				}
			}
			if ok_a && ok_b {
				tex0 := rd64(ph_a, 0x18)
				is_img := fh_a[0] == 'T'
				sz := int(rd32(ph_a, is_img ? 8 : 4))
				typ := u32(is_img ? ph_a[0x13] : (ph_a[0x12] & 0x1f))
				bp := is_img ? tex0_tbp(tex0) : tex0_cbp(tex0)
				bw := is_img ? tex0_tbw(tex0) : 1
				w, h: int
				if is_img {
					w = int(u16(ph_a[0x14]) | u16(ph_a[0x15]) << 8)
					h = int(u16(ph_a[0x16]) | u16(ph_a[0x17]) << 8)
				} else {
					cc := int(u16(ph_a[0xe]) | u16(ph_a[0xf]) << 8)
					w, h = (cc < 17 ? 8 : 16), (cc < 17 ? 2 : 16)
				}
				src_a := guest_read(is_img ? px_a : cl_a, sz, is_img ? "tim2_pixels" : "tim2_clut")
				src_b := guest_read(is_img ? px_b : cl_b, sz, is_img ? "tim2_pixels" : "tim2_clut")
				if len(src_a) >= sz && len(src_b) >= sz && sz > 0 && w > 0 && h > 0 && typ >= 1 && typ <= 3 {
					out := make([]u8, sz, context.temp_allocator)
					if typ == 1 {
						for i := 0; i + 1 < sz; i += 2 {
							va := u16(src_a[i]) | u16(src_a[i + 1]) << 8
							vb := u16(src_b[i]) | u16(src_b[i + 1]) << 8
							r0, g0, b0, a0 := i32(va & 31), i32((va >> 5) & 31), i32((va >> 10) & 31), i32(va >> 15)
							r1, g1, b1, a1 := i32(vb & 31), i32((vb >> 5) & 31), i32((vb >> 10) & 31), i32(vb >> 15)
							rr := u16(clamp((r0 * frac + r1 * (256 - frac)) >> 8, 0, 31))
							gg := u16(clamp((g0 * frac + g1 * (256 - frac)) >> 8, 0, 31))
							bb := u16(clamp((b0 * frac + b1 * (256 - frac)) >> 8, 0, 31))
							aa := u16(frac >= 128 ? a0 : a1)
							vo := rr | (gg << 5) | (bb << 10) | (aa << 15)
							out[i], out[i + 1] = u8(vo), u8(vo >> 8)
						}
					} else {
						for i in 0 ..< sz {
							va, vb := i32(src_a[i]), i32(src_b[i])
							out[i] = u8(clamp((va * frac + vb * (256 - frac)) >> 8, 0, 255))
						}
					}
					psm := TIM2_TYPE_PSM[typ]
					store_rect(psm, bp, bw, w, h, out)
				}
			}
		}
	}
	call_orig(TIM2_BLEND_TRANS)
}

// Upload the picture TIM2INFO `px` describes (its pixels and CLUT) at the
// TBP0 and CBP of picture `at` (Tim2LoadSetX loads one picture at another's
// place; Tim2LoadSet passes the same picture twice).
tim2_store :: proc(at, px: u32) {
	ai := guest_read(at, 0x18, "tim2info")
	pi := guest_read(px, 0x18, "tim2info")
	ah := guest_read(rd32(ai, 4), 0x30, "tim2_header")
	ph := guest_read(rd32(pi, 4), 0x30, "tim2_header")
	tex0 := rd64(ah, 0x18)
	tim2_info_store(px, tex0_tbp(tex0), tex0_cbp(tex0), tex0_tbw(tex0), ph)
}

// CLUT entry idx of a CLUT at cbp (CSM1: 256-colour CLUTs are 16 x 16 with
// index bits 3 and 4 swapped, 16-colour ones 8 x 2).
@(private)
clut_entry :: proc(c: []int, cpsm, cbp, idx: u32, is_256: bool) -> (rgba: u32, a16: u8) {
	j := idx
	if is_256 {j = (idx & ~u32(0x18)) | (idx & 8) << 1 | (idx & 0x10) >> 1}
	x := j & (15 if is_256 else 7)
	y := j >> (4 if is_256 else 3)
	switch cpsm {
	case 2, 0x0a:
		v := view_elem(c, cpsm, cbp, 1, x, y)
		rgb := (v & 0x1f) << 3 | ((v >> 5) & 0x1f) << 11 | ((v >> 10) & 0x1f) << 19
		return rgb, u8(v >> 15)
	case:
		// Undocumented TEX0.CPSM == 1 (PSMCT24) is treated as PSMCT32 by hardware.
		return view_elem(c, 0, cbp, 1, x, y), 0
	}
}

@(private)
tex_up_to_date :: proc(cur: ^Tex) -> bool {
	if cur.buf.buf == 0 {return false}
	if cur.seen_gen == load_gen {return true}
	for i := len(uploads) - 1; i >= 0 && uploads[i].seq > cur.seq; i -= 1 {
		u := &uploads[i]
		n := span(u.psm, u.bw, u.w, u.h)
		if overlap(u.bp, n, cur.lo, cur.n) || (cur.cn > 0 && overlap(u.bp, n, cur.clo, cur.cn)) {return false}
	}
	cur.seen_gen = load_gen
	return true
}

// The texture for k, made or updated now; false if its pixels were never
// loaded by a TIM2 call this package saw.
tex_resolve :: proc(k: Tex_Key) -> (t: ^Tex, ok: bool) {
	// Uploads are only ever replaced by ones covering them, so a texture
	// that was made once stays loadable.
	if cur, ok := &tex_cache[k]; ok && tex_up_to_date(cur) {return cur, true}
	paletted := k.psm == 0x13 || k.psm == 0x14
	if upload_at(k.tbp & 0x3fff) == nil {return nil, false}
	if paletted && upload_at(k.cbp & 0x3fff) == nil {return nil, false}
	if k not_in tex_cache {tex_cache[k] = {}}
	cur := &tex_cache[k]
	w, h := 1 << k.tw, 1 << k.th
	tbw := max(u32(1), k.tbw)
	if cur.buf.buf != 0 {tex_buf_retire(cur.buf)}
	cur.buf = tex_buf_get(w * h * 4)
	cur.w, cur.h = w, h
	cur.lo, cur.n = k.tbp & 0x3fff, span(k.psm, tbw, w, h)
	cur.cn = 0
	if len(cur.host) != w * h {
		if cur.host != nil {delete(cur.host, core.long_allocator())}
		cur.host = make([]u32, w * h, core.long_allocator())
	}
	out := cur.host
	alpha16 :: proc(k: Tex_Key, rgb: u32, a: u8) -> u32 {
		if k.aem && rgb == 0 {return 0}
		return u32(a != 0 ? k.ta1 : k.ta0)
	}
	pal: [256]u32
	if paletted {
		// PS2 hardware treats TEX0.CPSM == PSMCT24 (1) identically to PSMCT32 (0).
		cpsm := k.cpsm == 1 ? 0 : k.cpsm
		is_256 := k.psm == 0x13
		cur.clo = k.cbp & 0x3fff
		cur.cn = span(cpsm, 1, is_256 ? 16 : 8, is_256 ? 16 : 2)
		cc := candidates(cur.clo, cur.cn)
		for i in 0 ..< u32(is_256 ? 256 : 16) {
			rgba, a16 := clut_entry(cc, cpsm, k.cbp, i, is_256)
			switch cpsm {
			case 2, 0x0a: pal[i] = rgba | alpha16(k, rgba, a16) << 24
			case: pal[i] = rgba
			}
		}
	}
	c := candidates(cur.lo, cur.n)
	// A TEX0 naming the newest upload in its range reads that picture
	// directly; texels outside it (or a TEX0 inside a container) go
	// through the page layout.
	direct: ^Upload
	if len(c) > 0 {
		u := &uploads[c[len(c) - 1]]
		if u.bp == cur.lo && u.psm == k.psm && u.psm != 1 && u.bw == tbw {direct = u}
	}
	// out is w * h and pal 256: every index below is in range.
	#no_bounds_check for y in 0 ..< h {
		for x in 0 ..< w {
			v: u32
			got := false
			if direct != nil && x < direct.w && y < direct.h {v, got = upload_elem(direct, x, y)}
			if !got {v = view_elem(c, k.psm, k.tbp, tbw, u32(x), u32(y))}
			px: u32
			switch k.psm {
			case 0x13: px = pal[v & 0xff]
			case 0x14: px = pal[v & 0xf]
			case 2, 0x0a:
				rgb := (v & 0x1f) << 3 | ((v >> 5) & 0x1f) << 11 | ((v >> 10) & 0x1f) << 19
				px = rgb | alpha16(k, rgb, u8(v >> 15)) << 24
			case 1:
				rgb := v & 0xffffff
				px = rgb | (k.aem && rgb == 0 ? 0 : u32(k.ta0)) << 24
			case: px = v
			}
			out[y * w + x] = px
		}
	}
	gpu_write(cur.buf, ([^]u8)(raw_data(out))[:w * h * 4])
	cur.seq = global_write_seq
	cur.seen_gen = load_gen
	return cur, true
}

// Buffers freed once no frame in flight can use them.
retired: [dynamic]struct {
	buf:   core.Vk_Buf,
	frame: int,
}

retire :: proc(b: core.Vk_Buf) {append(&retired, struct {
			buf:   core.Vk_Buf,
			frame: int,
		}{b, stats.frames})}

// Texture buffers are rebuilt whenever an upload they read changes (palette
// animation does this every frame), so a retired one goes back to a pool by
// size once no frame in flight can still read it, instead of being freed and
// allocated again.
@(private)
tex_retired: [dynamic]struct {
	buf:   core.Vk_Buf,
	frame: int,
}
@(private)
tex_free: map[int][dynamic]core.Vk_Buf

@(private)
TEX_FREE_MAX :: 32

@(private)
tex_buf_retire :: proc(b: core.Vk_Buf) {append(&tex_retired, struct {
			buf:   core.Vk_Buf,
			frame: int,
		}{b, stats.frames})}

@(private)
tex_buf_get :: proc(size: int) -> core.Vk_Buf {
	if l, ok := &tex_free[size]; ok && len(l) > 0 {return pop(l)}
	return pool_buf(size)
}

retire_due :: proc() {
	j := 0
	for j < len(tex_retired) {
		if stats.frames - tex_retired[j].frame > 8 {
			b := tex_retired[j].buf
			if b.size not_in tex_free {tex_free[b.size] = make([dynamic]core.Vk_Buf, core.long_allocator())} // host memory (host_containers)
			l := &tex_free[b.size]
			if len(l) < TEX_FREE_MAX {append(l, b)} else {retire(b)}
			unordered_remove(&tex_retired, j)
		} else {
			j += 1
		}
	}
	i := 0
	for i < len(retired) {
		if stats.frames - retired[i].frame > 8 {
			if pool_owns(retired[i].buf) {
				pool_put(retired[i].buf)
			} else {
				gpu_buf_free(retired[i].buf)
			}
			unordered_remove(&retired, i)
		} else {
			i += 1
		}
	}
}

