// Frame-time profile for runner.log, to tell GPU cost from CPU cost per
// pass on a weak GPU (an integrated Vega, say).
//
// GPU: a timestamp query pool per frame slot (told apart by command buffer:
// present gives the renderer one per slot). gpu_mark writes a timestamp where
// the kind of work changes; the interval from one timestamp to the next is
// charged to the bucket the first one named (BOTTOM_OF_PIPE: when everything
// recorded before it has finished, so work that overlaps across a boundary
// lands on one side: the buckets are approximate, their sum exact). The
// slot's results are read when the slot is recorded again, after
// present.frame_begin has waited its fence, so a read never waits on the GPU
// (not-ready results are dropped and counted). The last timestamp is written
// by present.frame_end_hook, after the swapchain blit. Off with
// PS_GPU_TIMING=0, or on a queue with timestampValidBits 0.
//
// CPU: the phases of each vblank, from clock reads the host and present
// already take (host.phase: vblank start, audio, pacing; present.times:
// fence wait, acquire, submit, present) plus this package's own: the
// recording in frame_hook and the guest between vblanks. Each phase keeps its
// average and 99th percentile (a histogram) over the last 60 s and the
// session; lines start "gpu:" and "cpu:". Nothing is parsed from GS
// packets, and a frame costs a few clock reads and one bin bump per phase.
package render

import "core:fmt"
import "core:strings"
import "core:time"
import "ps:core"
import present "ps:ps2/present"
import host "ps:ps2/host"
import vk "vendor:vulkan"

Gpu_Bucket :: enum u8 {
	Other, // barriers and anything between the marked parts
	Upload, // staging copies (textures and meshes) at the top of the frame
	Pass3D, // render passes with 3D mesh draws
	Pass2D, // render passes with only sprites / 2D draws
	Snapshot, // render target to texture snapshots
	Copy, // target to target copies
	Final, // the picture to the scan buffer, then the swapchain blit
}

@(private = "file")
GPU_NAMES := [Gpu_Bucket]string {
	.Other    = "other",
	.Upload   = "upload",
	.Pass3D   = "3d",
	.Pass2D   = "2d",
	.Snapshot = "snapshot",
	.Copy     = "copy",
	.Final    = "final",
}

Cpu_Phase :: enum u8 {
	Frame, // vblank start to the next vblank start
	Guest, // the game's code between vblanks
	Audio, // the host's audio frame
	Record, // frame_hook: staging flush, draws, picture copy
	Fence, // waiting for the frame slot's last submit (GPU behind)
	Acquire, // vkAcquireNextImageKHR
	Submit, // vkQueueSubmit
	Present, // vkQueuePresentKHR
	Pace, // the pacing sleep
	Other, // the rest of the host's frame: events, input, scanout setup
}

@(private = "file")
CPU_NAMES := [Cpu_Phase]string {
	.Frame   = "frame",
	.Guest   = "guest",
	.Audio   = "audio",
	.Record  = "record",
	.Fence   = "gpu-wait",
	.Acquire = "acquire",
	.Submit  = "submit",
	.Present = "present",
	.Pace    = "pace",
	.Other   = "other",
}

// Histogram bins: 0.05 ms up to 20 ms, then 0.5 ms up to 100 ms, then 5 ms up to 1000 ms.
@(private = "file")
STAT_FINE :: 400
@(private = "file")
STAT_MID :: 160
@(private = "file")
STAT_COARSE :: 180
@(private = "file")
STAT_BINS :: STAT_FINE + STAT_MID + STAT_COARSE

@(private = "file")
Stat :: struct {
	n:    int,
	sum:  f64,
	max:  f64,
	hist: [STAT_BINS]u32,
}

@(private = "file")
stat_add :: proc(s: ^Stat, ms: f64) {
	ms := max(ms, 0)
	s.n += 1
	s.sum += ms
	s.max = max(s.max, ms)
	b: int
	if ms < 20 {
		b = int(ms / 0.05)
	} else if ms < 100 {
		b = STAT_FINE + int((ms - 20) / 0.5)
	} else {
		b = STAT_FINE + STAT_MID + int((ms - 100) / 5)
	}
	s.hist[clamp(b, 0, STAT_BINS - 1)] += 1
}

@(private = "file")
stat_avg :: proc(s: ^Stat) -> f64 {return s.n > 0 ? s.sum / f64(s.n) : 0}

// The q quantile, as the top of its bin (never above the worst seen).
// Returns a negative value when the percentile exceeds 1000 ms.
@(private = "file")
stat_pct :: proc(s: ^Stat, q: f64) -> f64 {
	if s.n == 0 {return 0}
	want := u32(f64(s.n) * q)
	acc: u32
	for c, i in s.hist {
		acc += c
		if acc > want {
			top: f64
			if i < STAT_FINE {
				top = f64(i + 1) * 0.05
			} else if i < STAT_FINE + STAT_MID {
				top = 20 + f64(i - STAT_FINE + 1) * 0.5
			} else {
				top = 100 + f64(i - STAT_FINE - STAT_MID + 1) * 5
			}
			if top > 1000 || (i == STAT_BINS - 1 && s.max > 1000) {return -1}
			return min(top, s.max)
		}
	}
	if s.max > 1000 {return -1}
	return s.max
}

@(private = "file")
Perf_Set :: struct {
	cpu:       [Cpu_Phase]Stat,
	gpu:       [Gpu_Bucket]Stat,
	gpu_total: Stat, // first to last timestamp of a frame
	gpu_late:  int, // results not ready after the fence (dropped)
	gpu_over:  int, // frames with more marks than the pool holds
	t0:        time.Tick,
}

@(private = "file")
GPU_MARKS :: 128 // timestamps a frame may write, the last one included
@(private = "file")
GPU_SLOTS :: 4

@(private = "file")
Gpu_Slot :: struct {
	cmd:   vk.CommandBuffer,
	pool:  vk.QueryPool,
	n:     int, // timestamps written
	ended: bool, // the last timestamp is in
	over:  bool,
	cur:   Gpu_Bucket,
	label: [GPU_MARKS]Gpu_Bucket, // the bucket each timestamp starts
}

@(private = "file")
gt: struct {
	// GPU
	on:       bool, // timestamps usable (after gpu_time_init)
	live:     bool, // a frame is open in slot
	slot:     ^Gpu_Slot,
	slots:    [GPU_SLOTS]Gpu_Slot,
	mask:     u64,
	period:   f64, // ns per tick
	vals:     [GPU_MARKS]u64,
	// CPU
	win, all: Perf_Set,
	rec_ms:   f64, // this frame's frame_hook time
	have_rec: bool, // frame_hook ran this vblank
	prev_start, prev_end: time.Tick, // last vblank's host start, and this package's end
	started:  bool,
}

// Once at startup (diag_start), with the device open.
@(private)
gt_init :: proc() {
	now := time.tick_now()
	gt.win.t0, gt.all.t0 = now, now
	gt.started = true
	switch {
	case core.env("GPU_TIMING") == "0":
		fmt.eprintln("gpu: timestamps off (PS_GPU_TIMING=0)")
	case core.vkc.ts_bits == 0 || core.vkc.ts_period <= 0:
		fmt.eprintln("gpu: this queue has no timestamps (timestampValidBits 0); GPU times not measured")
	case:
		gt.mask = core.vkc.ts_bits >= 64 ? max(u64) : (u64(1) << core.vkc.ts_bits) - 1
		gt.period = f64(core.vkc.ts_period)
		gt.on = true
		present.frame_end_hook = gpu_end
		fmt.eprintfln("gpu: timestamps on, %d valid bits, %.2f ns per tick; per-pass GPU times follow every 60 s", core.vkc.ts_bits, gt.period)
	}
}

// The slot for command buffer cmd, made on first sight.
@(private = "file")
gpu_slot :: proc(cmd: vk.CommandBuffer) -> ^Gpu_Slot {
	for &s in gt.slots {
		if s.cmd == cmd {return &s}
		if s.cmd == nil {
			info := vk.QueryPoolCreateInfo {
				sType      = .QUERY_POOL_CREATE_INFO,
				queryType  = .TIMESTAMP,
				queryCount = GPU_MARKS,
			}
			if !core.vk_ok(vk.CreateQueryPool(core.vkc.device, &info, nil, &s.pool), "vkCreateQueryPool") {
				gt.on = false
				return nil
			}
			s.cmd = cmd
			return &s
		}
	}
	gt.on = false // more command buffers than expected: stop timing
	return nil
}

// frame_hook entry, outside any render pass: the slot's last frame's times
// (its fence has been waited), its pool reset, and the first timestamp.
// Returns the clock for the CPU record time.
@(private)
gpu_begin :: proc(cmd: vk.CommandBuffer) -> time.Tick {
	t0 := time.tick_now()
	gt.live = false
	if !gt.on {return t0}
	s := gpu_slot(cmd)
	if s == nil {return t0}
	if s.ended && s.n >= 2 {gpu_read(s)}
	vk.CmdResetQueryPool(cmd, s.pool, 0, GPU_MARKS)
	vk.CmdWriteTimestamp(cmd, {.BOTTOM_OF_PIPE}, s.pool, 0)
	s.label[0] = .Other
	s.n, s.cur, s.ended, s.over = 1, .Other, false, false
	gt.slot, gt.live = s, true
	return t0
}

// frame_hook exit (deferred): the time its recording took.
@(private)
gpu_hook_done :: proc(t0: time.Tick) {
	gt.rec_ms = time.duration_milliseconds(time.tick_since(t0))
	gt.have_rec = true
}

@(private = "file")
gpu_read :: proc(s: ^Gpu_Slot) {
	n := s.n
	r := vk.GetQueryPoolResults(core.vkc.device, s.pool, 0, u32(n), n * size_of(u64), &gt.vals[0], size_of(u64), {._64})
	if r != .SUCCESS {
		gt.win.gpu_late += 1
		gt.all.gpu_late += 1
		return
	}
	ms :: proc(a, b: u64) -> f64 {return f64((b - a) & gt.mask) * gt.period / 1e6}
	buckets: [Gpu_Bucket]f64
	for i in 0 ..< n - 1 {buckets[s.label[i]] += ms(gt.vals[i], gt.vals[i + 1])}
	total := ms(gt.vals[0], gt.vals[n - 1])
	for set in ([]^Perf_Set{&gt.win, &gt.all}) {
		for v, k in buckets {stat_add(&set.gpu[k], v)}
		stat_add(&set.gpu_total, total)
		if s.over {set.gpu_over += 1}
	}
}

// The commands recorded from here on are bucket b's. Only for the frame
// frame_hook opened; nothing when timing is off or b is already current.
@(private)
gpu_mark :: proc(cmd: vk.CommandBuffer, b: Gpu_Bucket) {
	if !gt.live {return}
	s := gt.slot
	if s.cur == b || s.cmd != cmd {return}
	if s.n >= GPU_MARKS - 1 { // keep the last for gpu_end
		s.over = true
		return
	}
	vk.CmdWriteTimestamp(cmd, {.BOTTOM_OF_PIPE}, s.pool, u32(s.n))
	s.label[s.n] = b
	s.cur = b
	s.n += 1
}

// present.frame_end_hook: the frame's last timestamp, after the swapchain blit.
@(private = "file")
gpu_end :: proc(cmd: vk.CommandBuffer) {
	if !gt.live {return}
	s := gt.slot
	if s.cmd != cmd {return}
	vk.CmdWriteTimestamp(cmd, {.BOTTOM_OF_PIPE}, s.pool, u32(s.n))
	s.label[s.n] = .Other
	s.n += 1
	s.ended = true
	gt.live = false
}

// Boot.vblank, after the host's frame: this vblank's CPU phases.
@(private)
cpu_vblank :: proc() {
	if !gt.started {return}
	now := time.tick_now()
	defer {
		gt.prev_start, gt.prev_end = host.phase.start, now
		gt.have_rec = false
		gt.rec_ms = 0
	}
	if gt.prev_start == {} || host.phase.start == {} {return}
	ms :: proc(d: time.Duration) -> f64 {return time.duration_milliseconds(d)}
	v: [Cpu_Phase]f64
	v[.Frame] = ms(time.tick_diff(gt.prev_start, host.phase.start))
	v[.Guest] = ms(time.tick_diff(gt.prev_end, host.phase.start))
	v[.Audio] = host.phase.audio_ms
	v[.Pace] = host.phase.pace_ms
	if gt.have_rec {
		v[.Record] = gt.rec_ms
		v[.Fence] = present.times.fence
		v[.Acquire] = present.times.acquire
		v[.Submit] = present.times.submit
		v[.Present] = present.times.present
	}
	// The frame is the vblank's start to the next one's; the guest ran before
	// this vblank began, so it is the frame's own share too. Whatever the
	// named phases leave is the host's other work.
	v[.Other] = v[.Frame] - (v[.Guest] + v[.Audio] + v[.Record] + v[.Fence] + v[.Acquire] + v[.Submit] + v[.Present] + v[.Pace])
	// A gap of a second or more (a load, a minimised window) is no frame.
	if v[.Frame] > 1000 {return}
	for set in ([]^Perf_Set{&gt.win, &gt.all}) {
		for p in Cpu_Phase {stat_add(&set.cpu[p], v[p])}
	}
}

@(private = "file")
pct_str :: proc(b: ^strings.Builder, s: ^Stat, q: f64) {
	v := stat_pct(s, q)
	if v < 0 {fmt.sbprintf(b, ">1000")} else {fmt.sbprintf(b, "%.2f", v)}
}

// The "gpu:" and "cpu:" lines of the last 60 s (session = false; the window
// then starts again) or of the session.
@(private)
gt_lines :: proc(what: string, session: bool) {
	if !gt.started {return}
	s := session ? &gt.all : &gt.win
	defer if !session {gt.win = {t0 = time.tick_now()}}
	b := strings.builder_make(context.temp_allocator)
	if n := s.cpu[.Frame].n; n > 0 {
		secs := time.duration_seconds(time.tick_since(s.t0))
		fmt.sbprintf(&b, "cpu: %s, %d frames (avg/p99 ms):", what, n)
		for p in Cpu_Phase {
			st := &s.cpu[p]
			fmt.sbprintf(&b, " %s %.2f/", CPU_NAMES[p], stat_avg(st))
			pct_str(&b, st, 0.99)
		}
		fmt.sbprintf(&b, "; worst frame %.1f ms, %.1f FPS", s.cpu[.Frame].max, f64(n) / max(secs, 0.001))
		fmt.eprintln(strings.to_string(b))
	}
	if gn := s.gpu_total.n; gn > 0 {
		strings.builder_reset(&b)
		fmt.sbprintf(&b, "gpu: %s, %d frames (avg/p99 ms): total %.2f/", what, gn, stat_avg(&s.gpu_total))
		pct_str(&b, &s.gpu_total, 0.99)
		for k in Gpu_Bucket {
			st := &s.gpu[k]
			fmt.sbprintf(&b, " %s %.2f/", GPU_NAMES[k], stat_avg(st))
			pct_str(&b, st, 0.99)
		}
		fmt.sbprintf(&b, "; worst %.1f ms, %d late, %d over mark limit", s.gpu_total.max, s.gpu_late, s.gpu_over)
		fmt.eprintln(strings.to_string(b))
	}
}

// The bucket of the render pass that starts at draw i on target fbp: 3D when
// any of its draws is a mesh, else 2D. (Only a lookahead over draws that
// the pass loop in record() is about to walk.)
@(private)
gpu_pass_kind :: proc(i: int, fbp: Target_Id) -> Gpu_Bucket {
	if !gt.live {return .Other}
	for j := i; j < len(g.draws) && g.draws[j].fbp == fbp && g.draws[j].kind != .Copy; j += 1 {
		if g.draws[j].kind == .Mesh3D {return .Pass3D}
	}
	return .Pass2D
}
