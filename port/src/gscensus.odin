// PS_GS_CENSUS=<file>: a diagnostic for Phase 5, off unless set. Writes, per
// vblank, what the game drew and how:
// - calls of the drawing functions in CENSUS_FNS (prlib's submission and
//   effect functions, and the 2D drawing of the game's own code); counted
//   only for addresses the build calls through its call table: add them to
//   the hooks of a scratch copy of tools/recomp.tsv for a census build
//   (gscensus_hooks prints them);
// - VU1 starts by microprogram entry (an MSCNT counts for the program the
//   last MSCAL started);
// - primitives drawn per GS state (PRIM flags, texture format and source,
//   filtering, wrap, blend, tests, targets);
// - GS transfers by direction and formats.
// Lines: "fn <i> <addr> <name>" and "st <i> <fields>" define ids once, then
// "f <vblank> fn=i:n,... vu=entry:n,... st=i:n,... xf=kind:n,...". It
// changes nothing the game can see.
package main

import "core:fmt"
import "core:os"
import "core:strings"
import "ps:core"
import cpu "ps:ps2/cpu"
import gs "ps:ps2/gs"
import vu "ps:ps2/vu"

@(private = "file")
Census_Fn :: struct {
	addr: u32,
	name: string,
}

@(private = "file")
CENSUS_FNS := [?]Census_Fn {
	{0x001023f8, "ChangeDrawArea"},
	{0x001025b0, "ChangeDrawArea2"},
	{0x001027f8, "GGsSetLocalMoveImage"},
	{0x00102ab0, "GGsExecLocalMoveImage"},
	{0x00103938, "CmnGifFlush"},
	{0x00103d30, "CmnGifADPacketMake"},
	{0x00103e30, "CmnGifADPacketMake2"},
	{0x00103f30, "CmnGifADPacketMakeTrans"},
	{0x00104d28, "Tim2LoadSetX"},
	{0x0010e8b0, "bnNumberDisp"},
	{0x0010ede0, "LessonRoundDisp"},
	{0x0010f140, "SprFlash"},
	{0x0010f3c0, "SprDisp"},
	{0x0010f540, "SprDispAlp"},
	{0x0010f6c0, "SprDispZABnclr"},
	{0x0010f6d8, "SprDispZBnclr"},
	{0x0010f6f0, "SprDispZcheck"},
	{0x0010f708, "SprDispAcheck"},
	{0x0010f750, "SprBox"},
	{0x00111d28, "DrawObjStrDisp"},
	{0x00112488, "DrawObjStrDispTap"},
	{0x00113cd8, "DrawDoubleDispIn"},
	{0x001140b8, "DrawVramClear"},
	{0x00114210, "DrawMoveDispIn"},
	{0x001144d8, "DrawAlphaBlendDisp"},
	{0x00114560, "DrawMozaikuDisp"},
	{0x00114608, "DrawFadeDisp"},
	{0x001147b8, "DrawPlphaIndex8Disp"},
	{0x00114b90, "DrawNoodlesDisp"},
	{0x00114df8, "DrawVramLocalCopy"},
	{0x00114ea8, "DrawVramLocalCopy2"},
	{0x00115468, "MendererCtrlTitleDisp"},
	{0x00116ac0, "UG_WaveDisp"},
	{0x00116db8, "CG_WaveDisp"},
	{0x00116e18, "UG_AlpDisp"},
	{0x00117100, "CG_AlpDisp"},
	{0x00117160, "UG_MozaikuDisp"},
	{0x00117340, "CG_MozaikuDisp"},
	{0x001173a0, "UG_FadeDisp"},
	{0x001175d8, "UG_FadeDisp2"},
	{0x00117898, "CG_FadeDisp"},
	{0x001178f8, "UG_NoodlesDisp"},
	{0x00117cc0, "CG_NoodlesDisp"},
	{0x00117d30, "FD_MonocroDisp"},
	{0x001182b0, "clrColorBuffer"},
	{0x00118628, "MbarNikoDisp"},
	{0x00119158, "ExamDispOn"},
	{0x001195c8, "examNumDisp"},
	{0x00119848, "examLevelDisp"},
	{0x00119c40, "MbarGifTrans"},
	{0x0011ae70, "MbarDisp"},
	{0x0011afb0, "MbarDispScene"},
	{0x0011b208, "MbarDispSceneDraw"},
	{0x0011b3c0, "MbarDispSceneVsDraw"},
	{0x0011b610, "MbarDispGuiScene"},
	{0x0011b928, "MbarDispGuiSceneMbarArea"},
	{0x0011cce0, "LocalBufCopy"},
	{0x0011d128, "WipeLoadInDisp"},
	{0x0011d298, "WipeLoadInDispNR"},
	{0x0011d428, "WipeLoadOutDispNR"},
	{0x0011d5c0, "WipeLoadOutDisp"},
	{0x0011d778, "WipeLoadInDispSame"},
	{0x0011d820, "WipeInReqSame"},
	{0x0011dc20, "WipeInitPrDataPara"},
	{0x0011dd00, "WipeQuitPrDataPara"},
	{0x0011dd50, "WipeDispPrDataPara"},
	{0x0011de20, "WipeEnd"},
	{0x0011de48, "WipeParaInDisp"},
	{0x0011e100, "WipeParaInDispMove"},
	{0x0011e2f0, "WipeParaOutDisp"},
	{0x0011e5a8, "WipeBoxyInDisp"},
	{0x0011e9e0, "WipeBoxyWaitDisp"},
	{0x0011f5f8, "mccGlobalLocalCopy"},
	{0x0011f6c0, "selPlayDisp"},
	{0x0011fb90, "selPlayDispTitleDisp"},
	{0x0011feb0, "logoDispOne"},
	{0x00120038, "startUpDisp"},
	{0x00120118, "selPlayDispType"},
	{0x00120460, "selPlayDispSetPlay"},
	{0x00121cc0, "p3StrDispDs"},
	{0x001250d8, "MNScene_ModelDispSw"},
	{0x00133410, "TsUserList_SetCurDispUserData"},
	{0x00135ea0, "TsMenu_CleanVram"},
	{0x00135fa0, "TsMenu_CaptureVram"},
	{0x0013c660, "MENUFontPutL"},
	{0x0013c7b8, "MENUFontPutS"},
	{0x0013c918, "MENUFontPutR"},
	{0x0013ca88, "_PKFontPut"},
	{0x0013d4e8, "TsDrawUPacket"},
	{0x00143240, "PrDmaStripForSetGifRegister::Freeze"},
	{0x00144000, "PrObjectDatabase::CreateScene"},
	{0x00144248, "PrRenderStuff::Initialize"},
	{0x001442b0, "PrRenderStuff::Cleanup"},
	{0x001442f0, "GetZbufBits"},
	{0x00144388, "PrRenderStuff::StartRender"},
	{0x001443c0, "PrRenderStuff::WaitRender"},
	{0x00144488, "PrRenderStuff::AllocateTransmitDmaArray"},
	{0x00144508, "PrRenderStuff::AppendTransmitDmaTag"},
	{0x001445e0, "PrRenderStuff::SortTransmitDmaArray"},
	{0x00144608, "PrRenderStuff::MergeRender"},
	{0x00144f70, "PrWaitRender"},
	{0x00144f88, "PrSetDepthOfField"},
	{0x00145018, "PrSetContourBlurAlpha"},
	{0x001458f0, "PrSceneObject::Render"},
	{0x00145ce8, "PrSceneObject::InitializeVu1"},
	{0x00145d70, "PrSceneObject::PrepareScreenModelRender"},
	{0x00148470, "PrModelObject::RenderContext1Model"},
	{0x001484a8, "SpmFileHeader::RenderContext1Model"},
	{0x00148608, "SpmNode::RenderContext1Node"},
	{0x00148780, "PrModelObject::RenderScreenModelNode"},
	{0x001487b0, "SpmFileHeader::RenderScreenModelNode"},
	{0x00148810, "SpmNode::RenderScreenModelNode"},
	{0x00148950, "PrModelObject::RenderBackgroundScreenModel"},
	{0x00148980, "SpmFileHeader::RenderBackgroundScreenModel"},
	{0x001489e0, "SpmNode::RenderBackgroundScreenModel"},
	{0x00148af0, "PrModelObject::RenderContext2Model"},
	{0x00148b38, "SpmFileHeader::RenderContext2Model"},
	{0x00148bb0, "SpmNode::RenderContext2Node"},
	{0x001492a0, "PrRenderStuff::InitializeEECore"},
	{0x00149328, "PrRenderStuff::RenderVertexEECoreBothface"},
	{0x001493c8, "PrRenderStuff::RenderVertexEECoreNormal"},
	{0x00149498, "PrRenderStuff::RenderNodeEECore"},
	{0x001497c8, "PrRenderStuff::RenderChunkEECore"},
	{0x0014b420, "PrInitializeMfifo"},
	{0x0014b458, "PrStartMfifo"},
	{0x0014b4e0, "PrStopMfifo"},
	{0x0014b538, "PrWaitMfifo"},
	{0x0014b5a0, "PrSendMfifo"},
	{0x0014b638, "PrMfifoUnsentDataSize"},
	{0x0014eac8, "SpmClusterGeometryNode::RenderClusterNode"},
	{0x0014ee90, "SpmShapeNode::RenderShapeNode"},
	{0x0014f9b8, "PrSceneObject::ApplyDepthOfField"},
	{0x0014fea0, "PrAddDrawAreaDefinition"},
	{0x00150048, "PrAddTextureAreaDefinition"},
	{0x00150150, "PrAddSpriteDefinition"},
	{0x00150308, "PrAddSpriteDefinitionSuperSampled"},
	{0x00150b10, "InitializeNoodleStripRendering"},
	{0x00150fb0, "DrawNoodleStripChunk"},
	{0x001519a0, "PreDrawNoodleStrip"},
	{0x00151a40, "DrawNoodleStrip"},
	{0x00151dd0, "DrawMenderer"},
	{0x00152378, "PrInitializeMenderer"},
	{0x00152458, "PrRenderMenderer"},
	{0x00152c88, "PrInitializeTextureCreation"},
	{0x001531c0, "CreateMendererTexture"},
	{0x00153400, "PrCreateMendererTexture"},
	{0x001534e8, "PrWaitMendererTexture"},
	{0x001536c8, "PrFadeFrameImage"},
	{0x001537a8, "PrInitializeAwfulBackground"},
	{0x00153910, "PrDrawAwfulBackground"},
	{0x00153d50, "PrUpdateAwfulMenderer"},
	{0x00153e38, "PrInitializeAlphaModulation"},
	{0x00154058, "PrCreateAlphaModulation"},
	{0x001541a8, "PrBlendNoodleImage"},
	{0x001547f8, "PrInitializeNoodlePolygonPosition"},
	{0x001548b8, "PrGetNoodlePolygonPosition"},
	{0x00154ff0, "UG_WaveDisp"},
	{0x001552e8, "CG_WaveDisp"},
	{0x00155628, "PrDmaQueue::Start"},
	{0x001562e0, "Tim2LoadPicture"},
	{0x00156308, "Tim2LoadImage"},
	{0x00156500, "Tim2LoadClut"},
	{0x001567a0, "Tim2LoadTexture"},
	{0x00156f50, "PrModelObject::SaveContour"},
	{0x00156ff8, "SpmComplexNode::SaveContour"},
	{0x00157168, "PrModelObject::ResetContour"},
	{0x00157180, "SpmComplexNode::RenderContour"},
	{0x001574b8, "PrWaitDmaFinish"},
}

@(private = "file")
N_FNS :: len(CENSUS_FNS)

// The VU1 entries prlib starts (CalculateEntryPoint's table), byte addresses.
@(private = "file")
VU_ENTRIES := [?]u32{0x000, 0x378, 0x6d8, 0xa58, 0xd88, 0x11e8, 0x1388, 0x15d8, 0x1a90}

@(private = "file")
St_Key :: struct {
	prim, tex0, tex1, clamp, alpha, test, frame, zbuf, fba, texa, misc: u64,
	src:  u8, // 0 no texture, 1 texture, 2 a frame target drawn this vblank, 3 a depth target
}

@(private = "file")
Xf_Key :: struct {
	dir, spsm, dpsm: u32,
	big:             bool, // 64 x 64 or more
}

@(private = "file")
cs: struct {
	on:      bool,
	file:    ^os.File,
	orig:    [N_FNS]cpu.Func_Proc,
	fns:     [N_FNS]u32,
	vu:      map[u32]u32,
	vu_last: u32,
	st_ids:  map[St_Key]int,
	st:      map[int]u32,
	xf_ids:  map[Xf_Key]int,
	xf:      map[int]u32,
	targets: [dynamic]u32, // frame and depth base pointers drawn this vblank, in blocks
	ztgts:   [dynamic]u32,
	vblank:  u64,
}

@(private = "file")
wrap :: proc($I: int) -> cpu.Func_Proc {
	return proc() {
		cs.fns[I] += 1
		cs.orig[I]()
	}
}

// The addresses a census build must hook, for its scratch recomp.tsv.
gscensus_hooks :: proc() -> string {
	b := strings.builder_make(context.temp_allocator)
	for f in CENSUS_FNS {fmt.sbprintf(&b, " 0x%08x", f.addr)}
	return strings.to_string(b)
}

gscensus_start :: proc() -> bool {
	path := core.env("GS_CENSUS")
	if path == "" {return true}
	// NATIVE_ONLY: the census counts GS draws and uploads, and no GS is linked.
	when core.NATIVE_ONLY {
		fmt.eprintln("gs census: PS_GS_CENSUS needs the GS, which this build does not have")
		return false
	} else {
	if core.env("GS_CENSUS_HOOKS") != "" {
		fmt.println(gscensus_hooks())
		os.exit(0)
	}
	f, err := os.open(path, {.Write, .Create, .Trunc}, os.Permissions_Default_File)
	if err != nil {
		fmt.eprintln("gs census: cannot write", path)
		return false
	}
	cs.file, cs.on = f, true
	wraps := [N_FNS]cpu.Func_Proc{wrap(0), wrap(1), wrap(2), wrap(3), wrap(4), wrap(5), wrap(6), wrap(7), wrap(8), wrap(9), wrap(10), wrap(11), wrap(12), wrap(13), wrap(14), wrap(15), wrap(16), wrap(17), wrap(18), wrap(19), wrap(20), wrap(21), wrap(22), wrap(23), wrap(24), wrap(25), wrap(26), wrap(27), wrap(28), wrap(29), wrap(30), wrap(31), wrap(32), wrap(33), wrap(34), wrap(35), wrap(36), wrap(37), wrap(38), wrap(39), wrap(40), wrap(41), wrap(42), wrap(43), wrap(44), wrap(45), wrap(46), wrap(47), wrap(48), wrap(49), wrap(50), wrap(51), wrap(52), wrap(53), wrap(54), wrap(55), wrap(56), wrap(57), wrap(58), wrap(59), wrap(60), wrap(61), wrap(62), wrap(63), wrap(64), wrap(65), wrap(66), wrap(67), wrap(68), wrap(69), wrap(70), wrap(71), wrap(72), wrap(73), wrap(74), wrap(75), wrap(76), wrap(77), wrap(78), wrap(79), wrap(80), wrap(81), wrap(82), wrap(83), wrap(84), wrap(85), wrap(86), wrap(87), wrap(88), wrap(89), wrap(90), wrap(91), wrap(92), wrap(93), wrap(94), wrap(95), wrap(96), wrap(97), wrap(98), wrap(99), wrap(100), wrap(101), wrap(102), wrap(103), wrap(104), wrap(105), wrap(106), wrap(107), wrap(108), wrap(109), wrap(110), wrap(111), wrap(112), wrap(113), wrap(114), wrap(115), wrap(116), wrap(117), wrap(118), wrap(119), wrap(120), wrap(121), wrap(122), wrap(123), wrap(124), wrap(125), wrap(126), wrap(127), wrap(128), wrap(129), wrap(130), wrap(131), wrap(132), wrap(133), wrap(134), wrap(135), wrap(136), wrap(137), wrap(138), wrap(139), wrap(140), wrap(141), wrap(142), wrap(143), wrap(144), wrap(145), wrap(146), wrap(147), wrap(148), wrap(149), wrap(150), wrap(151), wrap(152), wrap(153), wrap(154), wrap(155), wrap(156), wrap(157), wrap(158), wrap(159), wrap(160), wrap(161), wrap(162), wrap(163), wrap(164), wrap(165), wrap(166), wrap(167)}
	for f, i in CENSUS_FNS {
		cs.orig[i] = cpu.lookup(f.addr)
		if cs.orig[i] != nil {cpu.register(f.addr, wraps[i])}
	}
	for fn, i in CENSUS_FNS {fmt.fprintf(cs.file, "fn %d 0x%08x %s\n", i, fn.addr, fn.name)}
	gs.draw_census = census_draw
	gs.xfer_census = census_xfer
	vu.vu1_census = census_vu1
	return true
	}
}

@(private = "file")
census_vu1 :: proc(addr: u32) {
	for e in VU_ENTRIES {
		if addr == e {
			cs.vu_last = e
			cs.vu[e] += 1
			return
		}
	}
	cs.vu[cs.vu_last | 0x8000_0000] += 1 // a continuation of the last program
}

@(private = "file")
census_draw :: proc(kind, prim: u64) {
	r := &gs.state.regs
	n := u64(prim >> 9) & 1
	k := St_Key {
		prim  = (prim & 0x7f8) | kind,
		tex1  = r[0x14 + n] & 0x1fd,
		alpha = r[0x42 + n],
		test  = r[0x47 + n] & 0x7ffff,
		frame = r[0x4c + n] & 0xffffffff_3f3f01ff,
		zbuf  = r[0x4e + n] & 0x1_0f0001ff,
		fba   = r[0x4a + n] & 1,
		misc  = (r[0x46] & 1) | (r[0x45] & 1) << 1 | (r[0x49] & 1) << 2, // COLCLAMP, DTHE, PABE
	}
	fbp := u32(r[0x4c + n] & 0x1ff) * 32
	zbp := u32(r[0x4e + n] & 0x1ff) * 32
	if prim & 0x10 != 0 {
		t0 := r[0x06 + n]
		k.tex0 = t0 & 0x01ff_fffc_03f0_0000 // PSM, TW, TH, TCC, TFX, CPSM, CSM
		k.clamp = r[0x08 + n] & 0xf
		k.texa = r[0x3b]
		tbp := u32(t0 & 0x3fff)
		k.src = 1
		for t in cs.targets {if tbp == t {k.src = 2}}
		for t in cs.ztgts {if tbp == t {k.src = 3}}
	}
	if !has(cs.targets[:], fbp) {append(&cs.targets, fbp)}
	if k.zbuf & 0x1_0000_0000 == 0 && !has(cs.ztgts[:], zbp) {append(&cs.ztgts, zbp)}
	id, ok := cs.st_ids[k]
	if !ok {
		id = len(cs.st_ids)
		cs.st_ids[k] = id
		fmt.fprintf(cs.file, "st %d prim=%03x tex0=%016x tex1=%03x clamp=%x alpha=%010x test=%05x frame=%016x zbuf=%09x fba=%d texa=%010x misc=%d src=%d\n",
			id, k.prim, k.tex0, k.tex1, k.clamp, k.alpha, k.test, k.frame, k.zbuf, k.fba, k.texa, k.misc, k.src)
	}
	cs.st[id] += 1
}

@(private = "file")
has :: proc(a: []u32, v: u32) -> bool {
	for x in a {if x == v {return true}}
	return false
}

@(private = "file")
census_xfer :: proc(dir: u32) {
	r := &gs.state.regs
	blt, reg := r[0x50], r[0x52]
	k := Xf_Key {
		dir  = dir & 3,
		spsm = u32(blt >> 24) & 0x3f,
		dpsm = u32(blt >> 56) & 0x3f,
		big  = reg & 0xfff >= 64 && (reg >> 32) & 0xfff >= 64,
	}
	if k.dir == 0 {k.spsm = 0}
	if k.dir == 1 {k.dpsm = 0}
	id, ok := cs.xf_ids[k]
	if !ok {
		id = len(cs.xf_ids)
		cs.xf_ids[k] = id
		fmt.fprintf(cs.file, "xf %d dir=%d spsm=%02x dpsm=%02x big=%v\n", id, k.dir, k.spsm, k.dpsm, k.big)
	}
	cs.xf[id] += 1
}

// Boot.vblank: one line for the vblank that ended.
gscensus_vblank :: proc() {
	if !cs.on {return}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "f %d fn=", cs.vblank)
	for c, i in cs.fns {if c != 0 {fmt.sbprintf(&b, "%d:%d,", i, c)}}
	strings.write_string(&b, " vu=")
	for e, c in cs.vu {fmt.sbprintf(&b, "%x:%d,", e, c)}
	strings.write_string(&b, " st=")
	for i, c in cs.st {fmt.sbprintf(&b, "%d:%d,", i, c)}
	strings.write_string(&b, " xf=")
	for i, c in cs.xf {fmt.sbprintf(&b, "%d:%d,", i, c)}
	strings.write_byte(&b, '\n')
	os.write_string(cs.file, strings.to_string(b))
	cs.fns = {}
	clear(&cs.vu)
	clear(&cs.st)
	clear(&cs.xf)
	clear(&cs.targets)
	clear(&cs.ztgts)
	cs.vblank += 1
}
