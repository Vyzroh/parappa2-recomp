package render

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
	if cls > POOL_BLOCK / 4 {return core.vk_buf_create(size, {.STORAGE_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})}
	if l, ok := &pool.free[cls]; ok && len(l) > 0 {
		b := pop(l)
		b.size = size
		return b
	}
	if pool.cur.buf == 0 || pool.off + cls > POOL_BLOCK {
		pool.cur = core.vk_buf_create(POOL_BLOCK, {.STORAGE_BUFFER}, {.HOST_VISIBLE, .HOST_COHERENT})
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
