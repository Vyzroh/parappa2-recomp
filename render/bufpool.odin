package render

import "core:fmt"
import vk "vendor:vulkan"
import "ps:core"

// Sub-allocator for the small host-visible storage buffers the native
// renderer makes while a scene loads (two per SPM chunk, one per texture
// build). A vkAllocateMemory per buffer cost 1-4 ms each on the NVIDIA
// driver (a kernel call through dxcore), so a load that built a few hundred
// meshes stalled for up to 1.7 s in one host frame. Here buffers are slices
// of a few large blocks; a freed slice goes to a free list by size class.
// Shaders reach buffers by device address only, so a slice is as good as a
// buffer of its own.
@(private = "file")
POOL_BLOCK :: 64 << 20
@(private = "file")
POOL_ALIGN :: 256

@(private = "file")
pool: struct {
	cur:  core.Vk_Buf, // the block being carved
	off:  int,
	mems: map[vk.DeviceMemory]struct{}, // every block's memory: tells a slice from a buffer of its own
	free: map[int][dynamic]core.Vk_Buf, // by size class
}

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

// A host-visible, coherent storage buffer of `size` bytes. Contents are
// undefined, which they are with a buffer of its own as well.
pool_buf :: proc(size: int) -> core.Vk_Buf {
	cls := pool_class(size)
	if pool.mems == nil {
		pool.mems = make(type_of(pool.mems), core.long_allocator()) // host memory (host_containers)
		pool.free = make(type_of(pool.free), core.long_allocator())
	}
	if cls > POOL_BLOCK / 4 {return gpu_buf(size)}
	if l, ok := &pool.free[cls]; ok && len(l) > 0 {
		b := pop(l)
		b.size = size
		return b
	}
	if pool.cur.buf == 0 || pool.off + cls > POOL_BLOCK {
		pool.cur = gpu_buf(POOL_BLOCK)
		pool.off = 0
		pool.mems[pool.cur.mem] = {}
	}
	b := pool.cur
	b.addr += vk.DeviceAddress(pool.off)
	b.ptr = b.ptr[pool.off:]
	b.size = size
	pool.off += cls
	return b
}

// Whether `b` came from pool_buf as a slice (not a buffer of its own).
pool_owns :: proc(b: core.Vk_Buf) -> bool {
	_, ok := pool.mems[b.mem]
	return ok
}

pool_put :: proc(b: core.Vk_Buf) {
	cls := pool_class(b.size)
	if cls not_in pool.free {pool.free[cls] = make([dynamic]core.Vk_Buf, core.long_allocator())}
	append(&pool.free[cls], b)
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
// reads back. PS_VK_HOSTMEM=1 keeps everything in system memory;
// PS_VK_HOSTMEM=hot tests the small-heap path (as a 256 MB heap).
@(private)
GPU_MEM_HEAP_MIN :: 1 << 30
@(private)
GPU_MEM_HEAP_SMALL :: 64 << 20
@(private)
GPU_MEM_SHARE :: 0.5
@(private)
GPU_MEM_SHARE_SMALL :: 0.75

@(private)
gpu_mem: struct {
	picked:  bool,
	local:   bool, // a device-local host-visible type is in use
	small:   bool, // its heap is under GPU_MEM_HEAP_MIN: hot buffers only
	peak:    int,
	spilled: int, // buffers that went to system memory past the budget
	budget:  int,
	used:    int,
	sizes:   map[vk.DeviceMemory]int, // device-local allocations
}

@(private)
HOST_MEM :: vk.MemoryPropertyFlags{.HOST_VISIBLE, .HOST_COHERENT}

// The memory flags for a GPU-read buffer of `size` bytes.
@(private)
gpu_read_mem :: proc(size: int, hot: bool) -> vk.MemoryPropertyFlags {
	if !gpu_mem.picked {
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
			if want <= t.propertyFlags {best = max(best, props.memoryHeaps[t.heapIndex].size)}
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
			fmt.eprintf("render: vertex and frame buffers in device-local host-visible memory (heap %d MB, using up to %d MB), textures in system memory\n", best >> 20, gpu_mem.budget >> 20)
		} else {
			fmt.eprintf("render: buffers in system memory (device-local host-visible heap %d MB)\n", best >> 20)
		}
	}
	if gpu_mem.local && (hot || !gpu_mem.small) {
		if gpu_mem.used + size <= gpu_mem.budget {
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
	vk.DestroyBuffer(core.vkc.device, b.buf, nil)
	vk.FreeMemory(core.vkc.device, b.mem, nil)
}
