// Renderer diagnostics for runner.log: once at startup the device, the
// render targets, the memory budgets and the power state; every 60 s and at
// exit the memory budgets again and the per-frame work (draws, 3D triangles,
// snapshots, staging bytes) averaged and peaked over the window and the
// session. Counters are bumped where the renderer already counts its work
// (core.odin) and read once per frame at vblank; nothing is logged per draw.
package render

import "core:c"
import "core:fmt"
import "core:strings"
import "core:time"
import "ps:core"
import sdl "vendor:sdl2"
import vk "vendor:vulkan"

DIAG_EVERY :: 60 * time.Second

@(private)
Diag_Frame :: struct {
	draws:     int,
	tris3d:    int,
	snapshots: int,
	stage:     int, // bytes copied through the staging ring
	barriers:  int,
	draws3d:   int, // Mesh3D draws recorded
	draws2d:   int, // sprite / 2D (Tri) draws recorded
	runs3d:    int, // 3D draws left when adjacent compatible ones merge (mesh_mergeable)
	cmds3d:    int, // vkCmdDraw calls the 3D draws took
}

@(private)
Diag_Set :: struct {
	frames: int,
	sum:    Diag_Frame,
	max:    Diag_Frame,
}

@(private)
diag: struct {
	started:    bool,
	cur:        Diag_Frame, // bumped during the frame (core.odin)
	win, all:   Diag_Set,
	last_frames: int,
	last_draws: int,
	last_stage: int,
	last_barriers: int,
	next:       time.Tick,
}

// Counters bumped where the work already happens (core.odin).
@(private)
diag_mesh3d :: proc(verts: int, is_line: bool) {
	if !is_line {diag.cur.tris3d += verts / 3}
}

@(private)
diag_snapshot :: proc() {diag.cur.snapshots += 1}

// record(): a draw as recorded (new_run: it does not merge with the 3D draw
// before it), and each vkCmdDraw a run of 3D draws took.
@(private)
diag_recorded :: proc(kind: Draw_Kind, new_run: bool) {
	#partial switch kind {
	case .Mesh3D:
		diag.cur.draws3d += 1
		if new_run {diag.cur.runs3d += 1}
	case .Tri:
		diag.cur.draws2d += 1
	}
}

@(private)
diag_cmd3d :: proc() {diag.cur.cmds3d += 1}

// Once at startup (render.start), after the host has opened the device.
@(private)
diag_start :: proc() {
	if diag.started || core.vkc.phys == nil {return}
	diag.started = true
	diag.next = time.tick_add(time.tick_now(), DIAG_EVERY)
	diag.last_frames = stats.frames
	diag.last_draws = stats.draws
	diag.last_stage = stage.uploaded
	diag.last_barriers = core.vk_barriers
	gt_init()
	diag_gpu_line()
	diag_targets_line()
	diag_mem_line()
	diag_power_line()
}

@(private = "file")
diag_gpu_line :: proc() {
	drv := vk.PhysicalDeviceDriverProperties {
		sType = .PHYSICAL_DEVICE_DRIVER_PROPERTIES,
	}
	p2 := vk.PhysicalDeviceProperties2 {
		sType = .PHYSICAL_DEVICE_PROPERTIES_2,
		pNext = &drv,
	}
	vk.GetPhysicalDeviceProperties2(core.vkc.phys, &p2)
	p := p2.properties
	api := p.apiVersion
	fmt.eprintfln("diag: gpu: %s (vendor %04x, device %04x), %v, driver %s %s (%v), Vulkan API %d.%d.%d, timestampPeriod %.2f ns",
		cstring(&p.deviceName[0]), p.vendorID, p.deviceID, p.deviceType,
		cstring(&drv.driverName[0]), cstring(&drv.driverInfo[0]), drv.driverID,
		api >> 22, (api >> 12) & 0x3ff, api & 0xfff, p.limits.timestampPeriod)
}

@(private = "file")
diag_targets_line :: proc() {
	scale := g.scale > 0 ? g.scale : max(core.state_scale, 1)
	w, h := FRAME_W * scale, FRAME_H * scale
	fmt.eprintfln("diag: render: scale %d, targets %dx%d, colour %v, depth %v, output %v, swapchain %v",
		scale, w, h, COLOR_FMT, DEPTH_FMT, vk.Format.R8G8B8A8_UNORM, core.vkc.swap_fmt)
}

// VK_EXT_memory_budget: each heap's usage against its budget, when present.
@(private = "file")
diag_mem_line :: proc() {
	budget, usage, n := core.vk_mem_budget()
	if n == 0 {return}
	heaps := core.vkc.mem_props.memoryHeaps
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, "diag: memory:")
	for i in 0 ..< n {
		local := .DEVICE_LOCAL in heaps[i].flags
		mb_u := f64(usage[i]) / (1 << 20)
		mb_b := f64(budget[i]) / (1 << 20)
		pct := 100 * mb_u / max(mb_b, 1)
		if i > 0 {strings.write_string(&b, ";")}
		fmt.sbprintf(&b, " heap %d%s: usage %.0f MB of budget %.0f MB (%.0f%%)", i, local ? " device-local" : "", mb_u, mb_b, pct)
	}
	fmt.eprintln(strings.to_string(b))
}

// AC or battery, the charge left, and (Windows) the active power plan name:
// a laptop on battery or in an efficiency plan clocks its GPU down.
@(private = "file")
diag_power_line :: proc() {
	secs, pct: c.int
	st := sdl.GetPowerInfo(&secs, &pct)
	src: string
	#partial switch st {
	case .ON_BATTERY: src = "battery"
	case .NO_BATTERY: src = "AC, no battery"
	case .CHARGING:   src = "AC, charging"
	case .CHARGED:    src = "AC, charged"
	case:             src = "unknown"
	}
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, "diag: power: %s", src)
	if pct >= 0 {fmt.sbprintf(&b, ", battery %d%%", pct)}
	if secs >= 0 {fmt.sbprintf(&b, ", %d min left", secs / 60)}
	if plan := power_plan(); plan != "" {fmt.sbprintf(&b, ", %s", plan)}
	fmt.eprintln(strings.to_string(b))
}

@(private = "file")
diag_set_add :: proc(s: ^Diag_Set, f: Diag_Frame, frames: int) {
	s.frames += frames
	s.sum.draws += f.draws
	s.sum.tris3d += f.tris3d
	s.sum.snapshots += f.snapshots
	s.sum.stage += f.stage
	s.sum.barriers += f.barriers
	s.max.draws = max(s.max.draws, f.draws)
	s.max.tris3d = max(s.max.tris3d, f.tris3d)
	s.max.snapshots = max(s.max.snapshots, f.snapshots)
	s.max.stage = max(s.max.stage, f.stage)
	s.max.barriers = max(s.max.barriers, f.barriers)
	s.sum.draws3d += f.draws3d
	s.sum.draws2d += f.draws2d
	s.sum.runs3d += f.runs3d
	s.sum.cmds3d += f.cmds3d
	s.max.draws3d = max(s.max.draws3d, f.draws3d)
	s.max.draws2d = max(s.max.draws2d, f.draws2d)
	s.max.runs3d = max(s.max.runs3d, f.runs3d)
	s.max.cmds3d = max(s.max.cmds3d, f.cmds3d)
}

@(private = "file")
diag_stats_line :: proc(what: string, s: ^Diag_Set) {
	if s.frames == 0 {return}
	n := f64(s.frames)
	fmt.eprintfln("diag: %s, %d frames (avg/max): draws %.1f/%d, 3D triangles %.1f/%d, snapshots %.1f/%d, staging bytes %.0f/%d, full barriers %.1f/%d",
		what, s.frames,
		f64(s.sum.draws) / n, s.max.draws,
		f64(s.sum.tris3d) / n, s.max.tris3d,
		f64(s.sum.snapshots) / n, s.max.snapshots,
		f64(s.sum.stage) / n, s.max.stage,
		f64(s.sum.barriers) / n, s.max.barriers)
	fmt.eprintfln("diag: %s, draws by kind (avg/max): 3D %.1f/%d, 2D %.1f/%d, 3D if adjacent compatible ones merge %.1f/%d, 3D vkCmdDraw calls %.1f/%d",
		what,
		f64(s.sum.draws3d) / n, s.max.draws3d,
		f64(s.sum.draws2d) / n, s.max.draws2d,
		f64(s.sum.runs3d) / n, s.max.runs3d,
		f64(s.sum.cmds3d) / n, s.max.cmds3d)
}

// One frame's counters into the window and session sets (render.vblank, after
// the frame's frame_hook has run).
@(private = "file")
diag_frame :: proc() {
	frames := stats.frames - diag.last_frames
	diag.last_frames = stats.frames
	f := diag.cur
	f.draws = stats.draws - diag.last_draws
	f.stage = stage.uploaded - diag.last_stage
	f.barriers = core.vk_barriers - diag.last_barriers
	diag.last_draws, diag.last_stage, diag.last_barriers = stats.draws, stage.uploaded, core.vk_barriers
	diag.cur = {}
	if frames <= 0 {return}
	diag_set_add(&diag.win, f, frames)
	diag_set_add(&diag.all, f, frames)
}

// Boot.vblank: per-frame accounting and the line every DIAG_EVERY.
@(private)
diag_vblank :: proc() {
	if !diag.started {return}
	diag_frame()
	cpu_vblank()
	now := time.tick_now()
	if time.tick_diff(diag.next, now) < 0 {return}
	diag.next = time.tick_add(now, DIAG_EVERY)
	diag_mem_line()
	diag_stats_line("last 60 s", &diag.win)
	gt_lines("last 60 s", false)
	diag.win = {}
}

// Boot.quit: the session's totals.
@(private)
diag_report :: proc() {
	if !diag.started {return}
	diag_mem_line()
	diag_stats_line("session totals", &diag.all)
	gt_lines("session totals", true)
}
