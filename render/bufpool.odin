package render

import "core:fmt"
import vk "vendor:vulkan"
import "ps:core"

// Sub-allocator for the storage buffers the native renderer makes while a
// scene loads (two per SPM chunk, one per texture build). A vkAllocateMemory
// per buffer cost 1-4 ms each on the NVIDIA driver (a kernel call through
// dxcore), so a load that built a few hundred meshes stalled for up to 1.7 s
// in one host frame. Here buffers are slices of a few large blocks; a freed
// slice goes to a free list by size class. Shaders reach buffers by device
// address only, so a slice is as good as a buffer of its own.
//
// What goes through pool_buf (textures, SPM meshes, the movie picture) is
// written once by the host and read by the GPU many times, so with staging
// on (stage_pick) its blocks are pure device-local memory, which the host
// cannot map: gpu_write puts the bytes in a host-visible staging ring and
// stage_flush copies them in, at the top of the frame that draws with them.
// Pool POOL_HOST is gpu_read_mem's memory, written directly: everything with
// staging off, and the spill once the device-local budget is used up.
@(private = "file")
POOL_BLOCK :: 64 << 20 // AMD advises allocations of 64 MB at most
@(private = "file")
POOL_ALIGN :: 256
@(private = "file")
POOL_HOST :: 0
@(private = "file")
POOL_DL :: 1

@(private = "file")
Pool :: struct {
	cur:  core.Vk_Buf, // the block being carved
	off:  int,
	free: map[int][dynamic]core.Vk_Buf, // by size class
}

@(private = "file")
pools: [2]Pool

// Every block's memory and its pool: tells a slice from a buffer of its own.
@(private = "file")
pool_mems: map[vk.DeviceMemory]int

// Four classes an octave (at most 25% over), a multiple of POOL_ALIGN.
@(private = "file")
pool_class :: proc(size: int) -> int {
	n := max(size, POOL_ALIGN)
	shift := 0
	for (n - 1) >> uint(shift) >= 8 {shift += 1}
	step := 1 << uint(max(shift - 2, 0))
	n = (n + step - 1) / step * step
	return (n + POOL_ALIGN - 1) / POOL_ALIGN * POOL_ALIGN
}

// A storage buffer of `size` bytes for data the host writes once and the
// GPU reads many times; write it with gpu_write (ptr is nil when it is in
// device-local memory). Contents are undefined, which they are with a
// buffer of its own as well.
pool_buf :: proc(size: int) -> core.Vk_Buf {
	mem_pick()
	if pool_mems == nil {
		pool_mems = make(type_of(pool_mems), core.long_allocator()) // host memory (host_containers)
		for &p in pools {p.free = make(type_of(p.free), core.long_allocator())}
	}
	cls := pool_class(size)
	if cls > POOL_BLOCK / 4 {
		if stage.on {
			if b, ok := dl_buf(size); ok {return b}
		}
		return gpu_buf(size)
	}
	if stage.on {
		if b, ok := pool_take(POOL_DL, cls, size); ok {return b}
	}
	b, _ := pool_take(POOL_HOST, cls, size)
	return b
}

// A slice of class cls from pool p: a freed one, or the rest of the block
// being carved, or a new block (false when device-local memory is out).
@(private = "file")
pool_take :: proc(p, cls, size: int) -> (b: core.Vk_Buf, ok: bool) {
	pl := &pools[p]
	if l, found := &pl.free[cls]; found && len(l) > 0 {
		b = pop(l)
		b.size = size
		return b, true
	}
	if pl.cur.buf == 0 || pl.off + cls > POOL_BLOCK {
		blk: core.Vk_Buf
		if p == POOL_DL {
			blk = dl_buf(POOL_BLOCK) or_return
			dl.blocks += 1
		} else {
			blk = gpu_buf(POOL_BLOCK)
		}
		pl.cur, pl.off = blk, 0
		pool_mems[blk.mem] = p
	}
	b = pl.cur
	b.addr += vk.DeviceAddress(pl.off)
	if b.ptr != nil {b.ptr = b.ptr[pl.off:]}
	b.size = size
	pl.off += cls
	return b, true
}

// Whether `b` came from pool_buf as a slice (not a buffer of its own).
pool_owns :: proc(b: core.Vk_Buf) -> bool {
	_, ok := pool_mems[b.mem]
	return ok
}

pool_put :: proc(b: core.Vk_Buf) {
	pl := &pools[pool_mems[b.mem]]
	cls := pool_class(b.size)
	if cls not_in pl.free {pl.free[cls] = make([dynamic]core.Vk_Buf, core.long_allocator())}
	append(&pl.free[cls], b)
}

// Where buffers the GPU reads every frame (textures, vertices, constants)
// live. The first host-visible coherent type is system memory, which AMD
// GPUs read uncached: on an integrated Radeon a frame took 200 ms there. A
// device-local type that the host can also map (AMD's integrated GPUs, and
// any GPU with Resizable BAR / Smart Access Memory) is read through the
// GPU's caches, so it is taken when its heap has room: this package keeps
// under GPU_MEM_SHARE of it, falling back to system memory past that. A heap
// under GPU_MEM_HEAP_MIN (the 256 MB BAR window of an APU or a card without
// Resizable BAR) only takes the hot buffers: the vertex buffer and the
// per-frame arena, which are read again every frame. The host only writes these
// buffers (reads from such memory are slow), Tex.host holds what the CPU
// reads back. PS_VK_HOSTMEM=1 keeps everything in system memory, with no
// staging; PS_VK_HOSTMEM=hot tests the small-heap path (as a 256 MB heap).
@(private)
GPU_MEM_HEAP_MIN :: 1 << 30
@(private)
GPU_MEM_HEAP_SMALL :: 64 << 20
@(private)
GPU_MEM_SHARE :: 0.5
@(private)
GPU_MEM_SHARE_SMALL :: 0.5 // the driver uses this heap too (GPUOpen, "Using Vulkan Device Memory")

@(private)
gpu_mem: struct {
	picked:  bool,
	local:   bool, // a device-local host-visible type is in use
	small:   bool, // its heap is under GPU_MEM_HEAP_MIN: hot buffers only
	heap:    u32, // its heap
	peak:    int,
	spilled: int, // buffers that went to system memory past the budget
	budget:  int,
	used:    int,
	sizes:   map[vk.DeviceMemory]int, // device-local allocations
}

@(private)
HOST_MEM :: vk.MemoryPropertyFlags{.HOST_VISIBLE, .HOST_COHERENT}

// Pick where buffers go (gpu_read_mem's memory, and whether pool_buf's
// go to pure device-local memory through staging), once, and log it.
@(private)
mem_pick :: proc() {
	if gpu_mem.picked {return}
	gpu_mem.picked = true
	want := HOST_MEM + {.DEVICE_LOCAL}
	props := core.vkc.mem_props
	best: vk.DeviceSize
	for i in 0 ..< props.memoryHeapCount {
		h := props.memoryHeaps[i]
		fmt.eprintf("render: memory heap %d: %d MB%s\n", i, h.size >> 20, .DEVICE_LOCAL in h.flags ? " device-local" : "")
	}
	for i in 0 ..< props.memoryTypeCount {
		t := props.memoryTypes[i]
		fmt.eprintf("render: memory type %d: heap %d %v\n", i, t.heapIndex, t.propertyFlags)
	}
	for i in 0 ..< props.memoryTypeCount {
		t := props.memoryTypes[i]
		if want <= t.propertyFlags && props.memoryHeaps[t.heapIndex].size > best {
			best = props.memoryHeaps[t.heapIndex].size
			gpu_mem.heap = t.heapIndex
		}
	}
	if core.env("VK_HOSTMEM") == "1" {
		fmt.eprintln("render: buffers in system memory (PS_VK_HOSTMEM=1)")
	} else if best >= GPU_MEM_HEAP_MIN && core.env("VK_HOSTMEM") != "hot" {
		gpu_mem.local = true
		gpu_mem.budget = int(f64(best) * GPU_MEM_SHARE)
		fmt.eprintf("render: buffers in device-local host-visible memory (heap %d MB, using up to %d MB)\n", best >> 20, gpu_mem.budget >> 20)
	} else if best >= GPU_MEM_HEAP_SMALL || (best > 0 && core.env("VK_HOSTMEM") == "hot") {
		if best >= GPU_MEM_HEAP_MIN {best = GPU_MEM_HEAP_MIN / 4} // PS_VK_HOSTMEM=hot: test as a 256 MB heap
		gpu_mem.local, gpu_mem.small = true, true
		gpu_mem.budget = int(f64(best) * GPU_MEM_SHARE_SMALL)
		fmt.eprintf("render: vertex and frame buffers in device-local host-visible memory (heap %d MB, using up to %d MB) (per-frame buffers only)\n", best >> 20, gpu_mem.budget >> 20)
	} else {
		fmt.eprintf("render: buffers in system memory (device-local host-visible heap %d MB)\n", best >> 20)
	}
	stage_pick()
}

// The memory flags for a GPU-read buffer of `size` bytes.
@(private)
gpu_read_mem :: proc(size: int, hot: bool) -> vk.MemoryPropertyFlags {
	mem_pick()
	if gpu_mem.local && (hot || !gpu_mem.small) {
		// A heap shared with the pure device-local pool also keeps both under dl.budget.
		shared_ok := !stage.on || dl.heap != gpu_mem.heap || gpu_mem.used + dl.used + size <= dl.budget
		if gpu_mem.used + size <= gpu_mem.budget && shared_ok {
			gpu_mem.used += size
			gpu_mem.peak = max(gpu_mem.peak, gpu_mem.used)
			return HOST_MEM + {.DEVICE_LOCAL}
		}
		gpu_mem.spilled += 1
	}
	return HOST_MEM
}

// A GPU-read storage buffer (gpu_read_mem's memory), mapped.
@(private)
gpu_buf :: proc(size: int, hot := false) -> core.Vk_Buf {
	flags := gpu_read_mem(size, hot)
	b := core.vk_buf_create(size, {.STORAGE_BUFFER}, flags)
	if .DEVICE_LOCAL in flags {
		if gpu_mem.sizes == nil {gpu_mem.sizes = make(map[vk.DeviceMemory]int, core.long_allocator())}
		gpu_mem.sizes[b.mem] = size
	}
	return b
}

// Free a buffer of its own (not the pool's), giving back its budget.
@(private)
gpu_buf_free :: proc(b: core.Vk_Buf) {
	if n, ok := gpu_mem.sizes[b.mem]; ok {
		gpu_mem.used -= n
		delete_key(&gpu_mem.sizes, b.mem)
	}
	if n, ok := dl.sizes[b.mem]; ok {
		dl.used -= n
		delete_key(&dl.sizes, b.mem)
		delete_key(&dl.base, b.buf)
	}
	vk.DestroyBuffer(core.vkc.device, b.buf, nil)
	vk.FreeMemory(core.vkc.device, b.mem, nil)
}

// ------------------------------------------------- device-local + staging

// Pure device-local memory (DEVICE_LOCAL without HOST_VISIBLE): VRAM on a
// discrete card, the carve-out on an APU, read through the GPU's caches
// like the device-local host-visible type but without its small BAR
// window. This package keeps under GPU_MEM_SHARE of its heap, counting
// gpu_mem's buffers too when they are in the same heap.
@(private)
dl: struct {
	type:    i32, // memory type index, -1: none
	heap:    u32,
	budget:  int,
	used:    int,
	peak:    int,
	blocks:  int, // pool blocks made
	spilled: int, // pool_buf calls that went to gpu_read_mem's memory past the budget
	failed:  bool, // an allocation failed: no more tries
	sizes:   map[vk.DeviceMemory]int,
	base:    map[vk.Buffer]vk.DeviceAddress, // each buffer's address at offset 0
}

// The staging ring: host-visible coherent chunks the host writes bytes
// into, copied to their device-local buffers by stage_flush. A chunk is
// carved front to back across frames; it is carved again from the start
// only once RING frames have passed since the last frame that copied out
// of it (the GS path keeps 3 frames in flight; the retire rule waits 8).
// A scene load that uploads more in one frame than the chunks hold gets new
// chunks; idle chunks past STAGE_KEEP are freed.
@(private = "file")
STAGE_CHUNK :: 16 << 20
@(private = "file")
STAGE_KEEP :: 32 << 20
@(private = "file")
STAGE_ALIGN :: 16

@(private)
Stage_Chunk :: struct {
	buf:   core.Vk_Buf,
	off:   int,
	frame: int, // stats.frames of the last flush that copied from it
	open:  bool, // written since the last flush
}

@(private)
Stage_Copy :: struct {
	src, dst: vk.Buffer,
	region:   vk.BufferCopy,
}

@(private)
stage: struct {
	on:       bool,
	chunks:   [dynamic]Stage_Chunk,
	cur:      int, // the chunk being carved, -1: none
	pend:     [dynamic]Stage_Copy,
	total:    int, // bytes of chunks
	peak:     int,
	uploaded: int, // bytes copied through the ring
	copies:   int,
}

// Whether pool_buf's buffers go to pure device-local memory: when such a
// type exists, unless PS_VK_HOSTMEM=1 or PS_VK_STAGING=0.
@(private = "file")
stage_pick :: proc() {
	dl.type = -1
	props := core.vkc.mem_props
	for i in 0 ..< props.memoryTypeCount {
		f := props.memoryTypes[i].propertyFlags
		no := vk.MemoryPropertyFlags{.HOST_VISIBLE, .LAZILY_ALLOCATED, .PROTECTED}
		if .DEVICE_LOCAL in f && card(f & no) == 0 {
			dl.type, dl.heap = i32(i), props.memoryTypes[i].heapIndex
			break
		}
	}
	switch {
	case core.env("VK_HOSTMEM") == "1":
		fmt.eprintln("render: staging off (PS_VK_HOSTMEM=1): textures and meshes written directly")
	case core.env("VK_STAGING") == "0":
		fmt.eprintln("render: staging off (PS_VK_STAGING=0): textures and meshes written directly")
	case dl.type < 0:
		fmt.eprintln("render: staging off (no device-local type without host access): textures and meshes written directly")
	case:
		stage.on = true
		heap := int(props.memoryHeaps[dl.heap].size)
		dl.budget = int(f64(heap) * GPU_MEM_SHARE)
		dl.sizes = make(type_of(dl.sizes), core.long_allocator()) // host memory (host_containers)
		dl.base = make(type_of(dl.base), core.long_allocator())
		stage.chunks = make(type_of(stage.chunks), core.long_allocator())
		stage.pend = make(type_of(stage.pend), core.long_allocator())
		stage.cur = -1
		fmt.eprintfln("render: staging on: textures and meshes in device-local memory type %d (heap %d, %d MB, using up to %d MB), written through a staging ring", dl.type, dl.heap, heap >> 20, dl.budget >> 20)
	}
}

// A buffer of its own in pure device-local memory, not mapped; false past
// the budget or when the allocation fails.
@(private = "file")
dl_buf :: proc(size: int) -> (b: core.Vk_Buf, ok: bool) {
	if dl.failed {return}
	shared := gpu_mem.local && gpu_mem.heap == dl.heap ? gpu_mem.used : 0
	if dl.used + shared + size > dl.budget {
		dl.spilled += 1
		return
	}
	dev := core.vkc.device
	info := vk.BufferCreateInfo {
		sType = .BUFFER_CREATE_INFO,
		size  = vk.DeviceSize(size),
		usage = {.STORAGE_BUFFER, .TRANSFER_DST, .SHADER_DEVICE_ADDRESS},
	}
	core.vk_check(vk.CreateBuffer(dev, &info, nil, &b.buf), "vkCreateBuffer")
	req: vk.MemoryRequirements
	vk.GetBufferMemoryRequirements(dev, b.buf, &req)
	res := vk.Result.ERROR_OUT_OF_DEVICE_MEMORY
	if req.memoryTypeBits & (1 << u32(dl.type)) != 0 {
		flags := vk.MemoryAllocateFlagsInfo {
			sType = .MEMORY_ALLOCATE_FLAGS_INFO,
			flags = {.DEVICE_ADDRESS},
		}
		alloc := vk.MemoryAllocateInfo {
			sType           = .MEMORY_ALLOCATE_INFO,
			pNext           = &flags,
			allocationSize  = req.size,
			memoryTypeIndex = u32(dl.type),
		}
		res = vk.AllocateMemory(dev, &alloc, nil, &b.mem)
	}
	if res != .SUCCESS {
		vk.DestroyBuffer(dev, b.buf, nil)
		dl.failed = true
		dl.spilled += 1
		fmt.eprintfln("render: device-local allocation of %d MB failed (%v); textures and meshes go to host-visible memory from now", size >> 20, res)
		return {}, false
	}
	core.vk_check(vk.BindBufferMemory(dev, b.buf, b.mem, 0), "vkBindBufferMemory")
	ai := vk.BufferDeviceAddressInfo {
		sType  = .BUFFER_DEVICE_ADDRESS_INFO,
		buffer = b.buf,
	}
	b.addr = vk.GetBufferDeviceAddress(dev, &ai)
	b.size = size
	dl.used += size
	dl.peak = max(dl.peak, dl.used)
	dl.sizes[b.mem] = size
	dl.base[b.buf] = b.addr
	return b, true
}

// Write `data` into `b` at byte `off`: directly when it is mapped, else
// through the staging ring, copied before the next frame's draws.
@(private)
gpu_write :: proc(b: core.Vk_Buf, data: []u8, off := 0) {
	n := len(data)
	if n == 0 {return}
	if b.ptr != nil {
		copy(b.ptr[off:][:n], data)
		return
	}
	src, soff, dst := stage_alloc(n)
	copy(dst, data)
	base, ok := dl.base[b.buf]
	assert(ok, "gpu_write: an unmapped buffer that is not device-local")
	append(&stage.pend, Stage_Copy{src = src, dst = b.buf, region = {srcOffset = soff, dstOffset = vk.DeviceSize(b.addr - base) + vk.DeviceSize(off), size = vk.DeviceSize(n)}})
	stage.uploaded += n
}

// n bytes of the staging ring: its buffer, their offset, the mapped bytes.
@(private = "file")
stage_alloc :: proc(n: int) -> (src: vk.Buffer, off: vk.DeviceSize, dst: []u8) {
	need := (n + STAGE_ALIGN - 1) &~ (STAGE_ALIGN - 1)
	c: ^Stage_Chunk
	if stage.cur >= 0 {
		c = &stage.chunks[stage.cur]
		if c.off + need > c.buf.size {c = nil}
	}
	if c == nil {
		// A chunk no frame in flight copies from, carved again from the start.
		for &k, i in stage.chunks {
			if !k.open && stats.frames - k.frame > RING && k.buf.size >= need {
				c, stage.cur = &k, i
				c.off = 0
				break
			}
		}
	}
	if c == nil {
		size := max(STAGE_CHUNK, (need + STAGE_CHUNK - 1) / STAGE_CHUNK * STAGE_CHUNK)
		append(&stage.chunks, Stage_Chunk{buf = core.vk_buf_create(size, {.TRANSFER_SRC}, HOST_MEM), frame = stats.frames})
		stage.cur = len(stage.chunks) - 1
		c = &stage.chunks[stage.cur]
		stage.total += size
		stage.peak = max(stage.peak, stage.total)
	}
	c.open = true
	o := c.off
	c.off += need
	return c.buf.buf, vk.DeviceSize(o), c.buf.ptr[o:][:n]
}

// The pending staging copies, then one barrier from the copies to the
// shaders that read them. frame_hook, before the frame's draws.
@(private)
stage_flush :: proc(cmd: vk.CommandBuffer) {
	if !stage.on || len(stage.pend) == 0 {return}
	regions := make([dynamic]vk.BufferCopy, 0, len(stage.pend), context.temp_allocator)
	i := 0
	for i < len(stage.pend) {
		s, d := stage.pend[i].src, stage.pend[i].dst
		clear_dynamic_array(&regions)
		for i < len(stage.pend) && stage.pend[i].src == s && stage.pend[i].dst == d {
			append(&regions, stage.pend[i].region)
			i += 1
		}
		vk.CmdCopyBuffer(cmd, s, d, u32(len(regions)), raw_data(regions))
	}
	stage.copies += len(stage.pend)
	clear_dynamic_array(&stage.pend)
	mb := vk.MemoryBarrier {
		sType         = .MEMORY_BARRIER,
		srcAccessMask = {.TRANSFER_WRITE},
		dstAccessMask = {.SHADER_READ},
	}
	vk.CmdPipelineBarrier(cmd, {.TRANSFER}, {.VERTEX_SHADER, .FRAGMENT_SHADER}, {}, 1, &mb, 0, nil, 0, nil)
	for &c in stage.chunks {
		if c.open {c.open, c.frame = false, stats.frames}
	}
	// Free idle chunks past STAGE_KEEP (a scene load's).
	for j := len(stage.chunks) - 1; j >= 0 && stage.total > STAGE_KEEP; j -= 1 {
		c := stage.chunks[j]
		if j == stage.cur || stats.frames - c.frame <= RING {continue}
		vk.DestroyBuffer(core.vkc.device, c.buf.buf, nil)
		vk.FreeMemory(core.vkc.device, c.buf.mem, nil)
		stage.total -= c.buf.size
		ordered_remove(&stage.chunks, j)
		if j < stage.cur {stage.cur -= 1}
	}
}

// The exit report's staging line.
@(private)
stage_report :: proc() {
	if !stage.on {return}
	fmt.eprintfln("render: staging uploaded %d MB in %d copies, ring peaked at %d MB; device-local pool %d MB (peak %d MB of %d MB, %d blocks), %d went to host-visible memory",
		stage.uploaded >> 20, stage.copies, stage.peak >> 20, dl.used >> 20, dl.peak >> 20, dl.budget >> 20, dl.blocks, dl.spilled)
}
