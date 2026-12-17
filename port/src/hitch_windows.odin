// PS_HITCH=<ms>: a diagnostic, off unless set (Windows only). A watchdog
// thread watches the vblank counter; when the main thread has spent more than
// <ms> inside one frame it samples the main thread's call stack every few
// milliseconds and, when the frame ends, prints one line:
//
//   hitch: vblank <n> took <ms> ms, <k> samples, top stacks (module+offset ...)
//
// Resolve offsets against the link map (-extra-linker-flags:/MAP:...).
package main

import "core:fmt"
import win "core:sys/windows"
import "core:thread"
import "core:time"
import "core:strconv"
import "core:strings"
import "ps:core"
import "ps:ps2/host"

foreign import k32 "system:kernel32.lib"

@(private = "file")
UNWIND_HISTORY :: struct {
	d: [2 + 12 * 2]u64,
}

@(private = "file")
@(default_calling_convention = "system")
foreign k32 {
	GetModuleHandleExW :: proc(flags: u32, addr: rawptr, h: ^win.HMODULE) -> win.BOOL ---
	RtlLookupFunctionEntry :: proc(pc: u64, base: ^u64, hist: rawptr) -> rawptr ---
	RtlVirtualUnwind :: proc(kind: u32, base: u64, pc: u64, fn: rawptr, ctx: ^win.CONTEXT, data: ^rawptr, frame: ^u64, ptrs: rawptr) -> rawptr ---
}

@(private = "file")
hs: struct {
	ms:     int,
	thread: win.HANDLE,
}

hitch_start :: proc() -> bool {
	v := core.env("HITCH")
	if v == "" {return true}
	n, ok := strconv.parse_int(v)
	if !ok || n <= 0 {
		fmt.eprintln("hitch: PS_HITCH wants a number of milliseconds, not", v)
		return false
	}
	hs.ms = n
	cur := win.GetCurrentProcess()
	win.DuplicateHandle(cur, win.GetCurrentThread(), cur, &hs.thread, 0, false, win.DUPLICATE_SAME_ACCESS)
	thread.create_and_start(hitch_watch, context)
	return true
}

@(private = "file")
Sample :: [6]u64

@(private = "file")
modname :: proc(pc: u64, buf: []u8) -> (base: u64, name: string) {
	h: win.HMODULE
	if !GetModuleHandleExW(0x4 | 0x2, rawptr(uintptr(pc)), &h) {return 0, "?"}
	w: [260]u16
	l := win.GetModuleFileNameW(h, &w[0], 260)
	s, _ := win.utf16_to_utf8(w[:l], context.temp_allocator)
	i := strings.last_index_byte(s, '\\')
	return u64(uintptr(h)), s[i + 1:]
}

@(private = "file")
hitch_watch :: proc() {
	last, seen := host.vblank_count(), time.tick_now()
	samples: [dynamic]string
	for {
		time.sleep(2 * time.Millisecond)
		now, vb := time.tick_now(), host.vblank_count()
		if vb != last {
			took := time.duration_milliseconds(time.tick_diff(seen, now))
			if took > f64(hs.ms) && len(samples) > 0 {
				counts := map[string]int{}
				for s in samples {counts[s] += 1}
				fmt.eprintfln("hitch: vblank %d took %.0f ms, %d samples", vb, took, len(samples))
				// print the 6 most common stacks
				for _ in 0 ..< 6 {
					best, bn := "", 0
					for k, c in counts {if c > bn {best, bn = k, c}}
					if bn == 0 {break}
					fmt.eprintfln("hitch:   %4d  %s", bn, best)
					delete_key(&counts, best)
				}
			}
			for s in samples {delete(s)}
			clear(&samples)
			last, seen = vb, now
			continue
		}
		if time.duration_milliseconds(time.tick_diff(seen, now)) < f64(hs.ms) {continue}
		// stalled: sample
		if win.SuspendThread(hs.thread) == ~win.DWORD(0) {continue}
		ctx: win.CONTEXT
		ctx.ContextFlags = 0x100001 | 0x100002 // CONTROL | INTEGER
		ok := win.GetThreadContext(hs.thread, &ctx)
		pcs: [12]u64
		np := 0
		if ok {
			for np < 12 && ctx.Rip != 0 {
				pcs[np] = ctx.Rip
				np += 1
				base: u64
				fe := RtlLookupFunctionEntry(ctx.Rip, &base, nil)
				if fe == nil {break}
				hd: rawptr
				fr: u64
				RtlVirtualUnwind(0, base, ctx.Rip, fe, &ctx, &hd, &fr, nil)
			}
		}
		win.ResumeThread(hs.thread)
		sb: strings.Builder
		strings.builder_init(&sb)
		for i in 0 ..< np {
			b, n := modname(pcs[i], nil)
			fmt.sbprintf(&sb, "%s+%x ", n, pcs[i] - b)
		}
		append(&samples, strings.to_string(sb))
	}
}
