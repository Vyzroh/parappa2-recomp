package render

// The renderer core: native colour and depth targets keyed by frame base
// (no GS memory model), one pipeline per material class (the 7 blend
// equations the game uses, depth test and write, RGB-only mask), and the
// frame's draws recorded at the end of the frame into the GS path's
// command buffer.

import "core:fmt"
import "core:os"
import vk "vendor:vulkan"
import "ps:core"
import present "ps:ps2/present"

Blend :: enum u8 {
	Opaque, // no blending
	Lerp_As, // 0x44: (Cs-Cd)*As+Cd
	Add_As, // 0x48: Cs*As+Cd
	Lerp_Fix, // 0x64: (Cs-Cd)*FIX+Cd
	Add_Fix, // 0x68: Cs*FIX+Cd
	Mul_Fix, // 0xa8: Cs*FIX
	Lerp_Ad, // 0x54: (Cs-Cd)*Ad+Cd
}

Ztest :: enum u8 {
	Off, // no depth test or write
	Always,
	Gequal,
	Greater,
}

Material :: struct {
	tex:        Tex_Key,
	tme:        bool,
	fst:        bool,
	blend:      Blend,
	fix:        u8,
	ztest:      Ztest,
	zwrite:     bool,
	atest:      u32, // ATE | ATST << 1 | AREF << 4 | AFAIL << 12
	wrap:       u32, // WMS | WMT << 2
	region:     [4]i32,
	rgb_only:   bool,
	alpha_only: bool,
	use_target: bool,
	src_fbp:    Target_Id,
	scissor:    [4]i32, // {x, y, w, h} in 1x pixels; w<=0||h<=0 -> full frame
}

Vert :: struct {
	p:   [2]f32,
	z:   f32,
	q:   f32,
	st:  [2]f32,
	c:   u32,
	pad: u32,
}

Mesh_Vert :: struct {
	pos:  [4]f32,
	rgba: [4]f32,
	st:   [2]f32,
	pad:  [2]f32,
}

Mesh_UBO :: struct {
	verts:     vk.DeviceAddress, // offset 0
	indices:   vk.DeviceAddress, // offset 8 (0 if non-indexed)
	mvp:       [16]f32,          // offset 16 (column-major mat_screen * mat1)
	params:    [4]f32,           // offset 80: z_off, rgb_mul, alpha_mul, half_y
	uv_scroll: [4]f32,           // offset 96: du, dv, z_inv_max, mode (0=persp, 1=SCREEN, 2=CONTOUR, 3=line, 4=REFMAP)
	pad:       [4]f32,           // offset 112: CONTOUR odd alpha in x, or REFMAP eye_pos in xyz
	mat1:      [16]f32,          // offset 128: node model matrix for REFMAP
	mip_tex:   [6]vk.DeviceAddress, // offset 192: texels of mip levels 1..6 (mesh3d.frag)
	mip_lod:   [4]f32,           // offset 240: 2^L, K, MXL (0: no mipmapping), MMAG | MMIN << 1 | LCM << 4
	clip:      [16]f32,          // offset 256: the VU1 clip matrix * mat1 (mesh3d.vert drops triangles it flags)
	// Filled by record(): what a 2D draw pushes, per draw, so that adjacent 3D
	// draws share one vkCmdDraw (mesh3d.frag reads these, not the push constants).
	tex:       vk.DeviceAddress, // offset 320
	tsize:     [2]i32,           // offset 328
	flags:     u32,              // offset 336
	wrap:      u32,              // offset 340
	region:    [4]i32,           // offset 344
	atest:     u32,              // offset 360
	first:     u32,              // offset 364: the draw's first vertex in the frame's 3D vertex range (368B total)
}
#assert(size_of(Mesh_UBO) == 368 && offset_of(Mesh_UBO, tex) == 320 && offset_of(Mesh_UBO, first) == 364)

Push :: struct {
	verts:  vk.DeviceAddress,
	tex:    vk.DeviceAddress,
	target: [2]f32,
	tsize:  [2]i32,
	flags:  u32,
	wrap:   u32,
	region: [4]i32,
	atest:  u32,
	scale:  f32,
}

Draw_Kind :: enum u8 {
	Tri,
	Clear,
	Copy,
	Mesh3D,
}

Draw :: struct {
	kind:         Draw_Kind,
	fbp:          Target_Id,
	clear_color:  bool,
	clear_depth:  bool,
	color:        u32,
	mat:          Material,
	tex:          vk.DeviceAddress,
	tsize:        [2]i32,
	first:        int,
	count:        int,
	copy_src_fbp: Target_Id,
	copy_src:     [4]i32, // {sx, sy, w, h}
	copy_dst:     [2]i32, // {dx, dy}
	ubo:          Mesh_UBO,
	is_line:      bool,
	cull:         u8, // 0=none, 1=back, 2=front
	z_fixed:      bool, // Mesh3D: its pixels' depth is the fixed-function one (draw_mesh3d)
	vstart:       int, // Mesh3D: its first vertex index (record; whole triangles, in draw order)
}

Target :: struct {
	color, depth: vk.Image,
	cmem, dmem:   vk.DeviceMemory,
	cview, dview: vk.ImageView,
	tex_buf:      core.Vk_Buf, // 1x RGBA8 snapshot for target-as-texture sampling
	tex_ready:    bool,
	fresh:        bool, // never drawn: cleared at first use
	gen:          u64, // bumped each time the GPU may write the colour image (render pass, copy dest, init)
	snap_gen:     u64, // gen when tex_buf last took a snapshot; equal to gen: tex_buf is current
}

COLOR_FMT :: vk.Format.R16G16B16A16_SFLOAT // colour 0..1 for 0..255, alpha 1.0 for 0x80 (unclamped)
DEPTH_FMT :: vk.Format.D32_SFLOAT
RING :: 8 // vertex buffers in turn; the GS path has 3 frames in flight

stats: struct {
	draws:   int,
	frames:  int,
	missing: int, // draws or loads the native side could not do
	mesh3d:  int, // 3D draws, and those drawn without the depth export
	mesh3d_z_fixed: int,
}

g: struct {
	ready:          bool,
	scale:          int,
	layout:         vk.PipelineLayout,
	pipes:          map[[4]u8]vk.Pipeline, // blend, ztest, zwrite, rgb_only|alpha_only<<1
	pipes3d:        map[[6]u8]vk.Pipeline, // blend, ztest, zwrite, rgb_only|alpha_only<<1|z_fixed<<2, is_line, cull
	vert, frag:     []u8,
	targets:          [Target_Id]Target,
	native_fbp:       [Target_Id]bool,
	target_write_seq: [Target_Id]u64,
	out:            vk.Image,
	out_mem:        vk.DeviceMemory,
	read:           core.Vk_Buf, // the last native picture, RGBA8, for compare shots
	read_w, read_h: int,
	ring:           [RING]core.Vk_Buf,
	ring_i:         int,
	verts:          [dynamic]Vert,
	draws:          [dynamic]Draw,
	shown:          bool, // the last frame's picture is a native one
}

SPRITE_VERT :: #load("shaders/sprite.vert.spv")
SPRITE_FRAG :: #load("shaders/sprite.frag.spv")
MESH3D_VERT :: #load("shaders/mesh3d.vert.spv")
MESH3D_FRAG :: #load("shaders/mesh3d.frag.spv")
MESH3D_FRAG_Z_FIXED :: #load("shaders/mesh3d_z_fixed.frag.spv") // mesh3d.frag with -DZ_FIXED: no gl_FragDepth

// Whether the device does what this renderer asks of it, from the device's
// own limits and format support (AMD and Intel drivers differ from NVIDIA's
// here): colour and depth targets, 64-bit shader integers (buffer addresses in
// the mesh shaders), push constants, and the largest target. Reports what
// is missing; call after the host has opened the device.
check_device :: proc(scale: int) -> bool {
	props: vk.PhysicalDeviceProperties
	vk.GetPhysicalDeviceProperties(core.vkc.phys, &props)
	ok := true
	need :: proc(what: string, good: bool) -> bool {
		if !good {fmt.eprintfln("render: this GPU lacks %s", what)}
		return good
	}
	fp: vk.FormatProperties
	vk.GetPhysicalDeviceFormatProperties(core.vkc.phys, COLOR_FMT, &fp)
	ok &= need("R16G16B16A16_SFLOAT colour targets with blending", {.COLOR_ATTACHMENT, .COLOR_ATTACHMENT_BLEND, .TRANSFER_SRC, .TRANSFER_DST} <= fp.optimalTilingFeatures)
	vk.GetPhysicalDeviceFormatProperties(core.vkc.phys, DEPTH_FMT, &fp)
	ok &= need("D32_SFLOAT depth targets", {.DEPTH_STENCIL_ATTACHMENT, .TRANSFER_DST} <= fp.optimalTilingFeatures)
	vk.GetPhysicalDeviceFormatProperties(core.vkc.phys, .R8G8B8A8_UNORM, &fp)
	ok &= need("R8G8B8A8_UNORM copies and blits", {.TRANSFER_SRC, .TRANSFER_DST, .BLIT_SRC, .BLIT_DST} <= fp.optimalTilingFeatures)
	ok &= need("64-bit shader integers (shaderInt64)", core.vkc.wide)
	lim := props.limits
	ok &= need(fmt.tprintf("push constants of %d bytes (has %d)", size_of(Push), lim.maxPushConstantsSize), int(lim.maxPushConstantsSize) >= size_of(Push))
	w, h := FRAME_W * scale, FRAME_H * scale
	ok &= need(fmt.tprintf("images of %d x %d (has %d)", w, h, lim.maxImageDimension2D), int(lim.maxImageDimension2D) >= max(w, h))
	ok &= need(fmt.tprintf("framebuffers of %d x %d (has %d x %d)", w, h, lim.maxFramebufferWidth, lim.maxFramebufferHeight), int(lim.maxFramebufferWidth) >= w && int(lim.maxFramebufferHeight) >= h)
	return ok
}

@(private)
init :: proc(scale: int) {
	g.scale = scale
	g.layout = core.vk_layout_create({.VERTEX, .FRAGMENT}, size_of(Push))
	g.out, g.out_mem = core.vk_image_create(u32(FRAME_W * scale), u32(FRAME_H * scale), .R8G8B8A8_UNORM, {.TRANSFER_DST, .TRANSFER_SRC})
	g.read_w, g.read_h = FRAME_W * scale, FRAME_H * scale
	g.read = core.vk_buf_create(g.read_w * g.read_h * 4, {.TRANSFER_DST}, {.HOST_VISIBLE, .HOST_COHERENT, .HOST_CACHED})
	g.ready = true
}

@(private)
pipeline :: proc(m: Material) -> vk.Pipeline {
	key := [4]u8{u8(m.blend), u8(m.ztest), u8(m.zwrite), u8(m.rgb_only) | (u8(m.alpha_only) << 1)}
	if p, ok := g.pipes[key]; ok {return p}
	vm, fm := core.vk_shader_module(SPRITE_VERT), core.vk_shader_module(SPRITE_FRAG)
	defer {
		vk.DestroyShaderModule(core.vkc.device, vm, nil)
		vk.DestroyShaderModule(core.vkc.device, fm, nil)
	}
	stages := [2]vk.PipelineShaderStageCreateInfo {
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = vm, pName = "main"},
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = fm, pName = "main"},
	}
	vin := vk.PipelineVertexInputStateCreateInfo{sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO}
	ia := vk.PipelineInputAssemblyStateCreateInfo{sType = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO, topology = .TRIANGLE_LIST}
	vp := vk.PipelineViewportStateCreateInfo{sType = .PIPELINE_VIEWPORT_STATE_CREATE_INFO, viewportCount = 1, scissorCount = 1}
	rs := vk.PipelineRasterizationStateCreateInfo{sType = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO, polygonMode = .FILL, lineWidth = 1}
	ms := vk.PipelineMultisampleStateCreateInfo{sType = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, rasterizationSamples = {._1}}
	ds := vk.PipelineDepthStencilStateCreateInfo {
		sType            = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
		depthTestEnable  = m.ztest != .Off,
		depthWriteEnable = b32(m.ztest != .Off && m.zwrite),
	}
	switch m.ztest {
	case .Off, .Always: ds.depthCompareOp = .ALWAYS
	case .Gequal: ds.depthCompareOp = .GREATER_OR_EQUAL
	case .Greater: ds.depthCompareOp = .GREATER
	}
	b := vk.PipelineColorBlendAttachmentState {
		colorWriteMask      = m.alpha_only ? {.A} : m.rgb_only ? {.R, .G, .B} : {.R, .G, .B, .A},
		blendEnable         = m.blend != .Opaque,
		colorBlendOp        = .ADD,
		alphaBlendOp        = .ADD,
		srcAlphaBlendFactor = .ONE, // the GS writes As unblended
		dstAlphaBlendFactor = .ZERO,
	}
	switch m.blend {
	case .Opaque:
	case .Lerp_As: b.srcColorBlendFactor, b.dstColorBlendFactor = .SRC_ALPHA, .ONE_MINUS_SRC_ALPHA
	case .Add_As: b.srcColorBlendFactor, b.dstColorBlendFactor = .SRC_ALPHA, .ONE
	case .Lerp_Fix: b.srcColorBlendFactor, b.dstColorBlendFactor = .CONSTANT_ALPHA, .ONE_MINUS_CONSTANT_ALPHA
	case .Add_Fix: b.srcColorBlendFactor, b.dstColorBlendFactor = .CONSTANT_ALPHA, .ONE
	case .Mul_Fix: b.srcColorBlendFactor, b.dstColorBlendFactor = .CONSTANT_ALPHA, .ZERO
	case .Lerp_Ad: b.srcColorBlendFactor, b.dstColorBlendFactor = .DST_ALPHA, .ONE_MINUS_DST_ALPHA
	}
	cb := vk.PipelineColorBlendStateCreateInfo{sType = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, attachmentCount = 1, pAttachments = &b}
	dyn_states := [3]vk.DynamicState{.VIEWPORT, .SCISSOR, .BLEND_CONSTANTS}
	dyn := vk.PipelineDynamicStateCreateInfo{sType = .PIPELINE_DYNAMIC_STATE_CREATE_INFO, dynamicStateCount = 3, pDynamicStates = &dyn_states[0]}
	cfmt := COLOR_FMT
	rend := vk.PipelineRenderingCreateInfo {
		sType                   = .PIPELINE_RENDERING_CREATE_INFO,
		colorAttachmentCount    = 1,
		pColorAttachmentFormats = &cfmt,
		depthAttachmentFormat   = DEPTH_FMT,
	}
	info := vk.GraphicsPipelineCreateInfo {
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &rend,
		stageCount          = 2,
		pStages             = &stages[0],
		pVertexInputState   = &vin,
		pInputAssemblyState = &ia,
		pViewportState      = &vp,
		pRasterizationState = &rs,
		pMultisampleState   = &ms,
		pDepthStencilState  = &ds,
		pColorBlendState    = &cb,
		pDynamicState       = &dyn,
		layout              = g.layout,
	}
	p: vk.Pipeline
	core.vk_check(vk.CreateGraphicsPipelines(core.vkc.device, core.vkc.pipe_cache, 1, &info, nil, &p), "render: pipeline")
	g.pipes[key] = p
	return p
}

@(private)
pipeline3d :: proc(m: Material, is_line: bool, cull: u8, z_fixed: bool) -> vk.Pipeline {
	key := [6]u8{u8(m.blend), u8(m.ztest), u8(m.zwrite), u8(m.rgb_only) | (u8(m.alpha_only) << 1) | (u8(z_fixed) << 2), u8(is_line), cull}
	if p, ok := g.pipes3d[key]; ok {return p}
	// Without the depth export (gl_FragDepth) the GPU may test depth before the
	// fragment shader runs (AMD's early-Z and Hi-Z): z_fixed draws, whose pixels
	// would export the fixed-function depth anyway.
	vm, fm := core.vk_shader_module(MESH3D_VERT), core.vk_shader_module(z_fixed ? MESH3D_FRAG_Z_FIXED : MESH3D_FRAG)
	defer {
		vk.DestroyShaderModule(core.vkc.device, vm, nil)
		vk.DestroyShaderModule(core.vkc.device, fm, nil)
	}
	stages := [2]vk.PipelineShaderStageCreateInfo {
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.VERTEX}, module = vm, pName = "main"},
		{sType = .PIPELINE_SHADER_STAGE_CREATE_INFO, stage = {.FRAGMENT}, module = fm, pName = "main"},
	}
	vin := vk.PipelineVertexInputStateCreateInfo{sType = .PIPELINE_VERTEX_INPUT_STATE_CREATE_INFO}
	ia := vk.PipelineInputAssemblyStateCreateInfo {
		sType    = .PIPELINE_INPUT_ASSEMBLY_STATE_CREATE_INFO,
		topology = is_line ? .LINE_LIST : .TRIANGLE_LIST,
	}
	vp := vk.PipelineViewportStateCreateInfo{sType = .PIPELINE_VIEWPORT_STATE_CREATE_INFO, viewportCount = 1, scissorCount = 1}
	cm: vk.CullModeFlags
	if cull == 1 {cm = {.BACK}} else if cull == 2 {cm = {.FRONT}}
	rs := vk.PipelineRasterizationStateCreateInfo {
		sType       = .PIPELINE_RASTERIZATION_STATE_CREATE_INFO,
		polygonMode = .FILL,
		cullMode    = cm,
		frontFace   = .COUNTER_CLOCKWISE,
		lineWidth   = 1,
	}
	ms := vk.PipelineMultisampleStateCreateInfo{sType = .PIPELINE_MULTISAMPLE_STATE_CREATE_INFO, rasterizationSamples = {._1}}
	ds := vk.PipelineDepthStencilStateCreateInfo {
		sType            = .PIPELINE_DEPTH_STENCIL_STATE_CREATE_INFO,
		depthTestEnable  = m.ztest != .Off,
		depthWriteEnable = b32(m.ztest != .Off && m.zwrite),
	}
	switch m.ztest {
	case .Off, .Always: ds.depthCompareOp = .ALWAYS
	case .Gequal: ds.depthCompareOp = .GREATER_OR_EQUAL
	case .Greater: ds.depthCompareOp = .GREATER
	}
	b := vk.PipelineColorBlendAttachmentState {
		colorWriteMask      = m.alpha_only ? {.A} : m.rgb_only ? {.R, .G, .B} : {.R, .G, .B, .A},
		blendEnable         = m.blend != .Opaque,
		colorBlendOp        = .ADD,
		alphaBlendOp        = .ADD,
		srcAlphaBlendFactor = .ONE,
		dstAlphaBlendFactor = .ZERO,
	}
	switch m.blend {
	case .Opaque:
	case .Lerp_As: b.srcColorBlendFactor, b.dstColorBlendFactor = .SRC_ALPHA, .ONE_MINUS_SRC_ALPHA
	case .Add_As: b.srcColorBlendFactor, b.dstColorBlendFactor = .SRC_ALPHA, .ONE
	case .Lerp_Fix: b.srcColorBlendFactor, b.dstColorBlendFactor = .CONSTANT_ALPHA, .ONE_MINUS_CONSTANT_ALPHA
	case .Add_Fix: b.srcColorBlendFactor, b.dstColorBlendFactor = .CONSTANT_ALPHA, .ONE
	case .Mul_Fix: b.srcColorBlendFactor, b.dstColorBlendFactor = .CONSTANT_ALPHA, .ZERO
	case .Lerp_Ad: b.srcColorBlendFactor, b.dstColorBlendFactor = .DST_ALPHA, .ONE_MINUS_DST_ALPHA
	}
	cb := vk.PipelineColorBlendStateCreateInfo{sType = .PIPELINE_COLOR_BLEND_STATE_CREATE_INFO, attachmentCount = 1, pAttachments = &b}
	dyn_states := [3]vk.DynamicState{.VIEWPORT, .SCISSOR, .BLEND_CONSTANTS}
	dyn := vk.PipelineDynamicStateCreateInfo{sType = .PIPELINE_DYNAMIC_STATE_CREATE_INFO, dynamicStateCount = 3, pDynamicStates = &dyn_states[0]}
	cfmt := COLOR_FMT
	rend := vk.PipelineRenderingCreateInfo {
		sType                   = .PIPELINE_RENDERING_CREATE_INFO,
		colorAttachmentCount    = 1,
		pColorAttachmentFormats = &cfmt,
		depthAttachmentFormat   = DEPTH_FMT,
	}
	info := vk.GraphicsPipelineCreateInfo {
		sType               = .GRAPHICS_PIPELINE_CREATE_INFO,
		pNext               = &rend,
		stageCount          = 2,
		pStages             = &stages[0],
		pVertexInputState   = &vin,
		pInputAssemblyState = &ia,
		pViewportState      = &vp,
		pRasterizationState = &rs,
		pMultisampleState   = &ms,
		pDepthStencilState  = &ds,
		pColorBlendState    = &cb,
		pDynamicState       = &dyn,
		layout              = g.layout,
	}
	p: vk.Pipeline
	core.vk_check(vk.CreateGraphicsPipelines(core.vkc.device, core.vkc.pipe_cache, 1, &info, nil, &p), "render: pipeline3d")
	g.pipes3d[key] = p
	return p
}

@(private)
view_create :: proc(img: vk.Image, f: vk.Format, aspect: vk.ImageAspectFlags) -> (v: vk.ImageView) {
	info := vk.ImageViewCreateInfo {
		sType            = .IMAGE_VIEW_CREATE_INFO,
		image            = img,
		viewType         = .D2,
		format           = f,
		subresourceRange = {aspectMask = aspect, levelCount = 1, layerCount = 1},
	}
	core.vk_check(vk.CreateImageView(core.vkc.device, &info, nil, &v), "render: view")
	return
}

@(private)
target :: proc(fbp: Target_Id) -> ^Target {
	t := &g.targets[fbp]
	if t.color == 0 {
		w, h := u32(FRAME_W * g.scale), u32(FRAME_H * g.scale)
		t.color, t.cmem = core.vk_image_create(w, h, COLOR_FMT, {.COLOR_ATTACHMENT, .TRANSFER_SRC, .TRANSFER_DST})
		t.depth, t.dmem = core.vk_image_create(w, h, DEPTH_FMT, {.DEPTH_STENCIL_ATTACHMENT, .TRANSFER_DST})
		t.cview = view_create(t.color, COLOR_FMT, {.COLOR})
		t.dview = view_create(t.depth, DEPTH_FMT, {.DEPTH})
		t.fresh = true
	}
	return t
}

@(private)
mark_fbp_native :: proc(fbp: Target_Id, on: bool) {
	g.native_fbp[fbp] = on
}

@(private)
touch_target :: proc(fbp: Target_Id) {
	g.target_write_seq[fbp] = next_write_seq()
}

// The game's TEX0 TBP names one of the render targets (gsvalue.odin) and the
// target is still live: drawn since, and nothing uploaded at that base after.
@(private)
is_live_target :: proc(tbp: u32) -> (id: Target_Id, live: bool) {
	known: bool
	id, known = known_target(tbp)
	if !known {return}
	t_seq := g.target_write_seq[id]
	if t_seq == 0 {return}
	if upload_seq_at(tbp) > t_seq {return}
	live = true
	return
}

// Clear target `fbp` to colour `rgba` (RGBA8, alpha on PS2's 0x80 scale),
// optionally clearing depth to 0.
clear_color :: proc(fbp: Target_Id, rgba: u32, clear_depth: bool) {
	append(&g.draws, Draw{kind = .Clear, fbp = fbp, color = rgba, clear_color = true, clear_depth = clear_depth})
	touch_target(fbp)
}

// Clear only the depth buffer of target `fbp` to 0 (furthest).
clear_depth :: proc(fbp: Target_Id) {
	append(&g.draws, Draw{kind = .Clear, fbp = fbp, clear_color = false, clear_depth = true})
}

// Draw a 3D mesh using mesh3d.vert + mesh3d.frag.
// in_range: the caller has shown that mesh3d.vert sets zclamp 1 on none of its
// triangles (model3d.odin's z_in_range).
draw_mesh3d :: proc(fbp: Target_Id, mat: Material, ubo: Mesh_UBO, vert_count: int, is_line: bool, cull: u8, in_range := false) {
	if vert_count <= 0 {return}
	// mesh3d.frag exports the fixed-function depth except on zclamp 1 triangles,
	// which only indexed triangle draws in perspective have (not SCREEN, mode 1,
	// nor the line quads, mode 3); and the depth does nothing where the test is
	// off, or always passes and nothing is written.
	mode := ubo.uv_scroll.w
	no_zclamp := in_range || (mode > 0.5 && mode < 1.5) || (mode > 2.5 && mode < 3.5) || ubo.indices == 0
	d := Draw {
		kind    = .Mesh3D,
		fbp     = fbp,
		mat     = mat,
		count   = vert_count,
		ubo     = ubo,
		is_line = is_line,
		cull    = cull,
		z_fixed = no_zclamp || mat.ztest == .Off || (mat.ztest == .Always && !mat.zwrite),
	}
	if mat.tme {
		if !mat.use_target && mat.tex.psm == 0 {
			if id, live := is_live_target(mat.tex.tbp); live {
				d.mat.use_target = true
				d.mat.src_fbp = id
			}
		}
		if d.mat.use_target {
			d.tsize = {TARGET_TEX_W, TARGET_TEX_H}
		} else {
			t, ok := tex_resolve(mat.tex)
			if !ok {
				stats.missing += 1
				return
			}
			d.tex = t.buf.addr
			d.tsize = {i32(t.w), i32(t.h)}
		}
	}
	append(&g.draws, d)
	mark_fbp_native(fbp, true)
	touch_target(fbp)
	stats.draws += 1
	stats.mesh3d += 1
	if d.z_fixed {stats.mesh3d_z_fixed += 1}
	diag_mesh3d(vert_count, is_line)
}

// A clear of the frame at fbp to black and depth 0, as double-buffer swap does.
clear :: proc(fbp: Target_Id) {
	clear_color(fbp, 0, true)
}

// Copy a rectangle from `src_fbp` to `dst_fbp` (1x frame coordinates).
copy_rect :: proc(dst_fbp: Target_Id, dx, dy: i32, src_fbp: Target_Id, sx, sy, w, h: i32) {
	if w <= 0 || h <= 0 {return}
	append(&g.draws, Draw {
		kind         = .Copy,
		fbp          = dst_fbp,
		copy_src_fbp = src_fbp,
		copy_src     = {sx, sy, w, h},
		copy_dst     = {dx, dy},
	})
	if g.native_fbp[src_fbp] {mark_fbp_native(dst_fbp, true)}
	touch_target(dst_fbp)
}

// A 4-corner quad (TL, TR, BL, BR) in 1x frame pixels with per-vertex UVs and RGBA8 colours.
quad :: proc(m: Material, p: [4][2]f32, st: [4][2]f32, c: [4]u32, z: f32 = 0) {
	d := Draw{kind = .Tri, fbp = r.draw_fbp, mat = m, first = len(g.verts), count = 6}
	if m.tme {
		if !m.use_target && m.tex.psm == 0 {
			if id, live := is_live_target(m.tex.tbp); live {
				d.mat.use_target = true
				d.mat.src_fbp = id
			}
		}
		if d.mat.use_target {
			d.tsize = {TARGET_TEX_W, TARGET_TEX_H}
		} else {
			t, ok := tex_resolve(m.tex)
			if !ok {
				stats.missing += 1
				return
			}
			d.tex = t.buf.addr
			d.tsize = {i32(t.w), i32(t.h)}
		}
	}
	v := [4]Vert {
		{p = p[0], z = z, q = 1, st = st[0], c = c[0]},
		{p = p[1], z = z, q = 1, st = st[1], c = c[1]},
		{p = p[2], z = z, q = 1, st = st[2], c = c[2]},
		{p = p[3], z = z, q = 1, st = st[3], c = c[3]},
	}
	append(&g.verts, v[0], v[1], v[2], v[1], v[3], v[2])
	append(&g.draws, d)
	mark_fbp_native(r.draw_fbp, true)
	touch_target(r.draw_fbp)
	stats.draws += 1
}

// A sprite from corner a to b (frame pixels at 1x) with texel coordinates
// from s0 to s1 (FST), colour c (RGBA8, 0x80 is 1.0).
sprite :: proc(m: Material, a, b: [2]f32, s0, s1: [2]f32, c: u32, z: f32 = 0) {
	quad(m, {{a.x, a.y}, {b.x, a.y}, {a.x, b.y}, {b.x, b.y}}, {{s0.x, s0.y}, {s1.x, s0.y}, {s0.x, s1.y}, {s1.x, s1.y}}, {c, c, c, c}, z)
}

@(private)
img_barrier :: proc(cmd: vk.CommandBuffer, img: vk.Image, aspect: vk.ImageAspectFlags, from, to: vk.ImageLayout) {
	b := vk.ImageMemoryBarrier {
		sType               = .IMAGE_MEMORY_BARRIER,
		srcAccessMask       = {.MEMORY_READ, .MEMORY_WRITE},
		dstAccessMask       = {.MEMORY_READ, .MEMORY_WRITE},
		oldLayout           = from,
		newLayout           = to,
		srcQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		dstQueueFamilyIndex = vk.QUEUE_FAMILY_IGNORED,
		image               = img,
		subresourceRange    = {aspectMask = aspect, levelCount = 1, layerCount = 1},
	}
	vk.CmdPipelineBarrier(cmd, {.ALL_COMMANDS}, {.ALL_COMMANDS}, {}, 0, nil, 0, nil, 1, &b)
}

@(private)
ensure_target_init :: proc(cmd: vk.CommandBuffer, t: ^Target) {
	if !t.fresh {return}
	img_barrier(cmd, t.color, {.COLOR}, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
	img_barrier(cmd, t.depth, {.DEPTH}, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
	cv := vk.ClearColorValue{}
	dv := vk.ClearDepthStencilValue{depth = 0}
	cr := vk.ImageSubresourceRange{aspectMask = {.COLOR}, levelCount = 1, layerCount = 1}
	dr := vk.ImageSubresourceRange{aspectMask = {.DEPTH}, levelCount = 1, layerCount = 1}
	vk.CmdClearColorImage(cmd, t.color, .TRANSFER_DST_OPTIMAL, &cv, 1, &cr)
	vk.CmdClearDepthStencilImage(cmd, t.depth, .TRANSFER_DST_OPTIMAL, &dv, 1, &dr)
	t.gen += 1
	img_barrier(cmd, t.color, {.COLOR}, .TRANSFER_DST_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
	img_barrier(cmd, t.depth, {.DEPTH}, .TRANSFER_DST_OPTIMAL, .DEPTH_ATTACHMENT_OPTIMAL)
	t.fresh = false
}

TARGET_TEX_W :: 1024
TARGET_TEX_H :: 256

@(private)
snapshot_target_tex :: proc(cmd: vk.CommandBuffer, src_fbp: Target_Id) -> vk.DeviceAddress {
	st := target(src_fbp)
	ensure_target_init(cmd, st)
	if st.tex_ready && st.snap_gen == st.gen {
		return st.tex_buf.addr
	}
	diag_snapshot()
	gpu_mark(cmd, .Snapshot)
	if st.tex_buf.buf == 0 {
		sz := TARGET_TEX_W * TARGET_TEX_H * 4
		st.tex_buf = core.vk_buf_create(sz, {.TRANSFER_DST, .STORAGE_BUFFER}, {.DEVICE_LOCAL})
		vk.CmdFillBuffer(cmd, st.tex_buf.buf, 0, vk.DeviceSize(sz), 0)
		core.vk_barrier(cmd)
	}
	img_barrier(cmd, st.color, {.COLOR}, .COLOR_ATTACHMENT_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
	img_barrier(cmd, g.out, {.COLOR}, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
	sw, sh := i32(FRAME_W * g.scale), i32(FRAME_H * g.scale)
	blit := vk.ImageBlit {
		srcSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		srcOffsets     = {{0, 0, 0}, {sw, sh, 1}},
		dstSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		dstOffsets     = {{0, 0, 0}, {FRAME_W, FRAME_H, 1}},
	}
	vk.CmdBlitImage(cmd, st.color, .TRANSFER_SRC_OPTIMAL, g.out, .TRANSFER_DST_OPTIMAL, 1, &blit, .NEAREST)
	img_barrier(cmd, st.color, {.COLOR}, .TRANSFER_SRC_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
	img_barrier(cmd, g.out, {.COLOR}, .TRANSFER_DST_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
	rg := vk.BufferImageCopy {
		bufferRowLength  = TARGET_TEX_W,
		imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		imageExtent      = {FRAME_W, FRAME_H, 1},
	}
	vk.CmdCopyImageToBuffer(cmd, g.out, .TRANSFER_SRC_OPTIMAL, st.tex_buf.buf, 1, &rg)
	core.vk_barrier(cmd)
	st.tex_ready = true
	st.snap_gen = st.gen
	return st.tex_buf.addr
}

// Record the frame's draws, then (when the displayed frame is a native
// one) its picture into the scanout buffer and the compare readback.
// gs.frame_hook, or host.native_frame when the GS does not present (setup).
frame_hook :: proc(cmd: vk.CommandBuffer, scan: vk.Buffer, w, h: int, fbp_blocks: u32) -> bool {
	if !g.ready {init(max(1, w / FRAME_W))}
	t_hook := gpu_begin(cmd)
	defer gpu_hook_done(t_hook)
	stats.frames += 1
	retire_due()
	spm_stat_frame()
	defer {
		clear_dynamic_array(&g.verts)
		clear_dynamic_array(&g.draws)
	}
	gpu_mark(cmd, .Upload)
	stage_flush(cmd) // staged texture and mesh bytes, before the draws that read them
	gpu_mark(cmd, .Other)
	if len(g.draws) > 0 {record(cmd)}
	gpu_mark(cmd, .Final)
	shown_id, known := known_target(fbp_blocks)
	t := &g.targets[shown_id]
	g.shown = known && t.color != 0 && !t.fresh && g.native_fbp[shown_id]
	if !g.shown {return false}
	sw, sh := i32(FRAME_W * g.scale), i32(FRAME_H * g.scale)
	if r.mode == .Native && !shot_due_now() && present.direct_blit(t.color, u32(sw), u32(sh)) {
		return true
	}
	img_barrier(cmd, t.color, {.COLOR}, .COLOR_ATTACHMENT_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
	img_barrier(cmd, g.out, {.COLOR}, .UNDEFINED, .TRANSFER_DST_OPTIMAL)
	blit := vk.ImageBlit {
		srcSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		srcOffsets     = {{0, 0, 0}, {sw, sh, 1}},
		dstSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		dstOffsets     = {{0, 0, 0}, {sw, sh, 1}},
	}
	vk.CmdBlitImage(cmd, t.color, .TRANSFER_SRC_OPTIMAL, g.out, .TRANSFER_DST_OPTIMAL, 1, &blit, .NEAREST)
	img_barrier(cmd, t.color, {.COLOR}, .TRANSFER_SRC_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
	img_barrier(cmd, g.out, {.COLOR}, .TRANSFER_DST_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
	rg := vk.BufferImageCopy {
		bufferRowLength  = u32(sw),
		imageSubresource = {aspectMask = {.COLOR}, layerCount = 1},
		imageExtent      = {u32(sw), u32(sh), 1},
	}
	if shot_due_now() {vk.CmdCopyImageToBuffer(cmd, g.out, .TRANSFER_SRC_OPTIMAL, g.read.buf, 1, &rg)}
	if r.mode != .Native {return false}
	// The scanout buffer is w x h; the frame's top left part of it.
	present.scan_prepare(int(sw) >= w && int(sh) >= h) // the copy below covers the scan: no black fill first
	rg.bufferRowLength = u32(w)
	rg.imageExtent = {u32(min(int(sw), w)), u32(min(int(sh), h)), 1}
	vk.CmdCopyImageToBuffer(cmd, g.out, .TRANSFER_SRC_OPTIMAL, scan, 1, &rg)
	return true
}

@(private)
record :: proc(cmd: vk.CommandBuffer) {
	vb := &g.ring[g.ring_i]
	g.ring_i = (g.ring_i + 1) % RING
	verts_bytes := len(g.verts) * size_of(Vert)
	ubo_base := (verts_bytes + 15) & ~int(15)
	// The 3D draws: their records (Mesh_UBO) at ubo_base, then a table of each
	// triangle slot's record (its byte offset from ubo_base) at tab_base. Draw
	// d's vertices are vstart ..< vstart + count of one vertex range, each draw
	// starting on a fresh triangle slot, so a run of adjacent draws can be one
	// vkCmdDraw (mesh3d.vert finds its record from gl_VertexIndex / 3).
	mesh_count, slots := 0, 0
	for &d in g.draws {
		if d.kind == .Mesh3D {
			mesh_count += 1
			slots += (d.count + 2) / 3
		}
	}
	tab_base := ubo_base + mesh_count * size_of(Mesh_UBO)
	need := tab_base + slots * size_of(u32)
	if vb.size < need {
		if vb.buf != 0 {retire(vb^)}
		vb^ = gpu_buf(max(need * 2, 1 << 16), hot = true)
	}
	if verts_bytes > 0 {copy(vb.ptr[:verts_bytes], ([^]u8)(raw_data(g.verts))[:verts_bytes])}
	ubo_off := ubo_base
	tab := ([^]u32)(&vb.ptr[tab_base])
	vstart := 0
	for &d in g.draws {
		if d.kind == .Mesh3D {
			d.first = ubo_off
			d.vstart = vstart
			u := &d.ubo
			u.tex = d.tex // a target snapshot's address is set at record time (set_draw_tex)
			u.tsize = d.tsize
			u.flags = draw_flags(&d.mat)
			u.wrap = d.mat.wrap
			u.region = d.mat.region
			u.atest = d.mat.atest
			u.first = u32(vstart)
			copy(vb.ptr[ubo_off:ubo_off + size_of(Mesh_UBO)], ([^]u8)(u)[:size_of(Mesh_UBO)])
			n := (d.count + 2) / 3
			off := u32(ubo_off - ubo_base)
			for k in 0 ..< n {tab[vstart / 3 + k] = off}
			vstart += n * 3
			ubo_off += size_of(Mesh_UBO)
		}
	}
	core.vk_barrier(cmd)
	ext := vk.Extent2D{u32(FRAME_W * g.scale), u32(FRAME_H * g.scale)}
	i := 0
	for i < len(g.draws) {
		if g.draws[i].kind == .Copy {
			d := &g.draws[i]
			i += 1
			st := target(d.copy_src_fbp)
			dt := target(d.fbp)
			gpu_mark(cmd, .Copy)
			ensure_target_init(cmd, st)
			ensure_target_init(cmd, dt)
			sx0 := clamp(d.copy_src[0], 0, FRAME_W) * i32(g.scale)
			sy0 := clamp(d.copy_src[1], 0, FRAME_H) * i32(g.scale)
			sx1 := clamp(d.copy_src[0] + d.copy_src[2], 0, FRAME_W) * i32(g.scale)
			sy1 := clamp(d.copy_src[1] + d.copy_src[3], 0, FRAME_H) * i32(g.scale)
			dx0 := clamp(d.copy_dst[0], 0, FRAME_W) * i32(g.scale)
			dy0 := clamp(d.copy_dst[1], 0, FRAME_H) * i32(g.scale)
			dx1 := clamp(d.copy_dst[0] + d.copy_src[2], 0, FRAME_W) * i32(g.scale)
			dy1 := clamp(d.copy_dst[1] + d.copy_src[3], 0, FRAME_H) * i32(g.scale)
			if sx1 > sx0 && sy1 > sy0 && dx1 > dx0 && dy1 > dy0 {
				dt.gen += 1
				img_barrier(cmd, st.color, {.COLOR}, .COLOR_ATTACHMENT_OPTIMAL, .TRANSFER_SRC_OPTIMAL)
				if dt.color != st.color {
					img_barrier(cmd, dt.color, {.COLOR}, .COLOR_ATTACHMENT_OPTIMAL, .TRANSFER_DST_OPTIMAL)
				}
				blit := vk.ImageBlit {
					srcSubresource = {aspectMask = {.COLOR}, layerCount = 1},
					srcOffsets     = {{sx0, sy0, 0}, {sx1, sy1, 1}},
					dstSubresource = {aspectMask = {.COLOR}, layerCount = 1},
					dstOffsets     = {{dx0, dy0, 0}, {dx1, dy1, 1}},
				}
				dst_layout: vk.ImageLayout = dt.color == st.color ? .TRANSFER_SRC_OPTIMAL : .TRANSFER_DST_OPTIMAL
				vk.CmdBlitImage(cmd, st.color, .TRANSFER_SRC_OPTIMAL, dt.color, dst_layout, 1, &blit, .NEAREST)
				img_barrier(cmd, st.color, {.COLOR}, .TRANSFER_SRC_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
				if dt.color != st.color {
					img_barrier(cmd, dt.color, {.COLOR}, .TRANSFER_DST_OPTIMAL, .COLOR_ATTACHMENT_OPTIMAL)
				}
			}
			continue
		}
		if (g.draws[i].kind == .Tri || g.draws[i].kind == .Mesh3D) && g.draws[i].mat.tme && g.draws[i].mat.use_target {
			set_draw_tex(vb, &g.draws[i], snapshot_target_tex(cmd, g.draws[i].mat.src_fbp))
		}
		fbp := g.draws[i].fbp
		t := target(fbp)
		if t.fresh {
			img_barrier(cmd, t.color, {.COLOR}, .UNDEFINED, .COLOR_ATTACHMENT_OPTIMAL)
			img_barrier(cmd, t.depth, {.DEPTH}, .UNDEFINED, .DEPTH_ATTACHMENT_OPTIMAL)
		}
		ca := vk.RenderingAttachmentInfo {
			sType       = .RENDERING_ATTACHMENT_INFO,
			imageView   = t.cview,
			imageLayout = .COLOR_ATTACHMENT_OPTIMAL,
			loadOp      = t.fresh ? .CLEAR : .LOAD,
			storeOp     = .STORE,
		}
		da := vk.RenderingAttachmentInfo {
			sType       = .RENDERING_ATTACHMENT_INFO,
			imageView   = t.dview,
			imageLayout = .DEPTH_ATTACHMENT_OPTIMAL,
			loadOp      = t.fresh ? .CLEAR : .LOAD,
			storeOp     = .STORE,
		}
		t.fresh = false
		t.gen += 1 // the pass below may write this target's colour
		ri := vk.RenderingInfo {
			sType                = .RENDERING_INFO,
			renderArea           = {extent = ext},
			layerCount           = 1,
			colorAttachmentCount = 1,
			pColorAttachments    = &ca,
			pDepthAttachment     = &da,
		}
		gpu_mark(cmd, gpu_pass_kind(i, fbp))
		vk.CmdBeginRendering(cmd, &ri)
		vp := vk.Viewport{0, 0, f32(ext.width), f32(ext.height), 0, 1}
		vk.CmdSetViewport(cmd, 0, 1, &vp)
		bound: vk.Pipeline
		first_in_pass := true
		prev3d: ^Draw // the last draw recorded, when a 3D one (diag: draws merging would leave)
		prev_sc: vk.Rect2D
		bound_sc := vk.Rect2D{extent = {max(u32), max(u32)}} // none set in this pass yet
		pushed3d := false // the push constants are the 3D draws' (the same for all of them)
		for i < len(g.draws) && g.draws[i].fbp == fbp && g.draws[i].kind != .Copy {
			if !first_in_pass && (g.draws[i].kind == .Tri || g.draws[i].kind == .Mesh3D) && g.draws[i].mat.tme && g.draws[i].mat.use_target {
				// A snapshot of another target that is still current needs no pass break.
				sst := &g.targets[g.draws[i].mat.src_fbp]
				if g.draws[i].mat.src_fbp == fbp || !sst.tex_ready || sst.snap_gen != sst.gen {break}
				set_draw_tex(vb, &g.draws[i], sst.tex_buf.addr)
			}
			first_in_pass = false
			d := &g.draws[i]
			i += 1
			if d.kind == .Clear {
				cl: [2]vk.ClearAttachment
				ncl: u32 = 0
				if d.clear_color {
					cl[ncl] = vk.ClearAttachment {
						aspectMask      = {.COLOR},
						colorAttachment = 0,
						clearValue      = {
							color = {
								float32 = {
									f32(d.color & 0xff) / 255,
									f32((d.color >> 8) & 0xff) / 255,
									f32((d.color >> 16) & 0xff) / 255,
									f32((d.color >> 24) & 0xff) / 128,
								},
							},
						},
					}
					ncl += 1
				}
				if d.clear_depth {
					cl[ncl] = vk.ClearAttachment{aspectMask = {.DEPTH}, clearValue = {depthStencil = {depth = 0}}}
					ncl += 1
				}
				if ncl > 0 {
					rect := vk.ClearRect{rect = {extent = ext}, layerCount = 1}
					vk.CmdClearAttachments(cmd, ncl, &cl[0], 1, &rect)
				}
				prev3d = nil
				continue
			}
			sc := draw_scissor(d, ext)
			diag_recorded(d.kind, d.kind != .Mesh3D || prev3d == nil || !mesh_mergeable(prev3d, d) || sc != prev_sc)
			prev3d = d.kind == .Mesh3D ? d : nil
			prev_sc = sc
			if sc != bound_sc {
				vk.CmdSetScissor(cmd, 0, 1, &sc)
				bound_sc = sc
			}
			p := d.kind == .Mesh3D ? pipeline3d(d.mat, d.is_line, d.cull, d.z_fixed) : pipeline(d.mat)
			if p != bound {
				vk.CmdBindPipeline(cmd, .GRAPHICS, p)
				bound = p
			}
			if d.mat.blend == .Lerp_Fix || d.mat.blend == .Add_Fix || d.mat.blend == .Mul_Fix {
				f := f32(d.mat.fix) / 128
				bc := [4]f32{f, f, f, f}
				vk.CmdSetBlendConstants(cmd, &bc)
			}
			if d.kind == .Mesh3D {
				// The run of draws after d that merge with it (mesh_mergeable, the
				// same scissor), each checked as the pass loop above checks a draw
				// that samples a target, one vkCmdDraw for all.
				last := d
				for i < len(g.draws) {
					nd := &g.draws[i]
					if !mesh_mergeable(last, nd) || draw_scissor(nd, ext) != sc {break}
					if nd.mat.tme && nd.mat.use_target {
						sst := &g.targets[nd.mat.src_fbp]
						if nd.mat.src_fbp == fbp || !sst.tex_ready || sst.snap_gen != sst.gen {break}
						set_draw_tex(vb, nd, sst.tex_buf.addr)
					}
					diag_recorded(.Mesh3D, false)
					last = nd
					i += 1
				}
				prev3d = last
				if !pushed3d {
					pc := Push {
						verts  = vb.addr + vk.DeviceAddress(ubo_base),
						tex    = vb.addr + vk.DeviceAddress(tab_base),
						target = {FRAME_W, FRAME_H},
						scale  = f32(g.scale),
					}
					vk.CmdPushConstants(cmd, g.layout, {.VERTEX, .FRAGMENT}, 0, size_of(Push), &pc)
					pushed3d = true
				}
				vk.CmdDraw(cmd, u32(last.vstart + last.count - d.vstart), 1, u32(d.vstart), 0)
				diag_cmd3d()
				continue
			}
			pc := Push {
				verts  = vb.addr + vk.DeviceAddress(d.first * size_of(Vert)),
				tex    = d.tex,
				target = {FRAME_W, FRAME_H},
				tsize  = d.tsize,
				flags  = draw_flags(&d.mat),
				wrap   = d.mat.wrap,
				region = d.mat.region,
				atest  = d.mat.atest,
				scale  = f32(g.scale),
			}
			vk.CmdPushConstants(cmd, g.layout, {.VERTEX, .FRAGMENT}, 0, size_of(Push), &pc)
			pushed3d = false
			vk.CmdDraw(cmd, u32(d.count), 1, 0, 0)
		}
		vk.CmdEndRendering(cmd)
	}
	core.vk_barrier(cmd)
}

// The shader's TME 1, FST 2, bilinear 4, TCC 8, TFX << 4, render target 64.
@(private)
draw_flags :: proc(m: ^Material) -> (flags: u32) {
	if m.tme {
		flags |= 1
		if m.fst {flags |= 2}
		if m.tex.bilinear {flags |= 4}
		if m.tex.tcc != 0 {flags |= 8}
		flags |= m.tex.tfx << 4
		// A render target stores alpha as a/128 on the UNORM scale.
		if m.use_target {flags |= 64}
	}
	return
}

// Draw d samples a render target's snapshot at addr; a 3D draw's record in vb
// (written before the pass loop) takes the address too.
@(private)
set_draw_tex :: proc(vb: ^core.Vk_Buf, d: ^Draw, addr: vk.DeviceAddress) {
	d.tex = addr
	d.tsize = {TARGET_TEX_W, TARGET_TEX_H}
	if d.kind == .Mesh3D {
		d.ubo.tex, d.ubo.tsize = d.tex, d.tsize
		copy(vb.ptr[d.first + int(offset_of(Mesh_UBO, tex)):][:size_of(vk.DeviceAddress) + size_of([2]i32)], ([^]u8)(&d.ubo.tex)[:size_of(vk.DeviceAddress) + size_of([2]i32)])
	}
}

// The scissor rectangle of draw d in target pixels (the full frame when unset).
@(private)
draw_scissor :: proc(d: ^Draw, ext: vk.Extent2D) -> vk.Rect2D {
	sc := vk.Rect2D{extent = ext}
	if d.mat.scissor[2] > 0 && d.mat.scissor[3] > 0 {
		sx0 := clamp(d.mat.scissor[0], 0, FRAME_W)
		sy0 := clamp(d.mat.scissor[1], 0, FRAME_H)
		sx1 := clamp(d.mat.scissor[0] + d.mat.scissor[2], sx0, FRAME_W)
		sy1 := clamp(d.mat.scissor[1] + d.mat.scissor[3], sy0, FRAME_H)
		sc = vk.Rect2D {
			offset = {sx0 * i32(g.scale), sy0 * i32(g.scale)},
			extent = {u32((sx1 - sx0) * i32(g.scale)), u32((sy1 - sy0) * i32(g.scale))},
		}
	}
	return sc
}

// Whether 3D draw b, recorded right after 3D draw a in the same pass with the
// same scissor, can join a's vkCmdDraw: the same pipeline (pipeline3d's key),
// the same blend constant where the blend reads one, and a's vertices whole
// triangles (a merged draw's primitives are its draws' in turn). Texture,
// flags, wrap, region and alpha test are per-draw data (Mesh_UBO).
@(private)
mesh_mergeable :: proc(a, b: ^Draw) -> bool {
	if a.kind != .Mesh3D || b.kind != .Mesh3D || a.fbp != b.fbp {return false}
	if a.is_line || b.is_line || a.count % 3 != 0 {return false}
	ma, mb := &a.mat, &b.mat
	if ma.blend != mb.blend || ma.ztest != mb.ztest || ma.zwrite != mb.zwrite {return false}
	if ma.rgb_only != mb.rgb_only || ma.alpha_only != mb.alpha_only {return false}
	if a.z_fixed != b.z_fixed || a.cull != b.cull {return false}
	if (ma.blend == .Lerp_Fix || ma.blend == .Add_Fix || ma.blend == .Mul_Fix) && ma.fix != mb.fix {return false}
	return true
}

// PS_SHOT vblanks: native_<vblank>.ppm beside the GS path's shot, when the
// frame shown is a native one (compare mode).
shots_vblank :: proc(vb: int) {
	if vb == r.last_shot_vb {return}
	due := false
	for s in r.shots {if s == vb {due = true}}
	if !due || !g.ready || !g.shown {return}
	r.last_shot_vb = vb
	vk.QueueWaitIdle(core.vkc.queue)
	px := ([^]u32)(g.read.ptr)[:g.read_w * g.read_h]
	buf := make([]u8, len(px) * 3 + 32, context.temp_allocator)
	head := fmt.bprintf(buf, "P6\n%d %d\n255\n", g.read_w, g.read_h)
	n := len(head)
	for p in px {
		buf[n], buf[n + 1], buf[n + 2] = u8(p), u8(p >> 8), u8(p >> 16)
		n += 3
	}
	name := fmt.tprintf("native_%d.ppm", vb)
	if os.write_entire_file(name, buf[:n]) != nil {fmt.eprintln("render: cannot write", name)}
	fmt.eprintfln("render: native shot %d", vb)
}

// ------------------------------------------------------------ frame arena

// Host-visible memory that the native draws of one frame write per-frame
// data into (the refreshed vertices of deformed models): one buffer per frame
// in turn, RING of them, so a buffer is written again only RING frames after
// the frame that read it (the GS path keeps 3 in flight). A frame that needs
// more than its buffer holds gets a new, larger one; the old one is retired,
// so draws already recorded with its addresses still read valid memory.
FRAME_ARENA_MIN :: 4 << 20
FRAME_ARENA_ALIGN :: 256

@(private)
frame_arena: struct {
	bufs:  [RING]core.Vk_Buf,
	slot:  int,
	off:   int,
	frame: int, // stats.frames the slot and offset are for
	used:  bool,
	peak:  int, // the most one frame used, in bytes
}

// n bytes in this frame's arena: their device address and the mapped bytes.
@(private)
frame_arena_alloc :: proc(n: int) -> (addr: vk.DeviceAddress, dst: []u8) {
	a := &frame_arena
	if !a.used || a.frame != stats.frames {
		a.used, a.frame = true, stats.frames
		a.slot = stats.frames % RING
		a.off = 0
	}
	b := &a.bufs[a.slot]
	off := (a.off + FRAME_ARENA_ALIGN - 1) &~ (FRAME_ARENA_ALIGN - 1)
	if b.buf == 0 || off + n > b.size {
		size := max(FRAME_ARENA_MIN, b.size * 2)
		for size < off + n {size *= 2}
		if b.buf != 0 {retire(b^)}
		b^ = gpu_buf(size, hot = true)
		off = 0
	}
	a.off = off + n
	a.peak = max(a.peak, a.off)
	return b.addr + vk.DeviceAddress(off), b.ptr[off:][:n]
}
