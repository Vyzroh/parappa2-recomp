// PS_AUTOPLAY=<frames>: a test aid, off unless set. Plays PaRappa's part
// from the game's own chart: at each scePadRead it reads the rhythm bar's
// request for PaRappa (mbar_req_str[PINDEX_PARA]: the TAPSET and the line's
// current_time) and the bar's clock (mbar_ctrl_time), and taps each TAPDAT's
// button so that the game reads the press on the frame whose clock is
// nearest current_time + taptimeStart + time, shifted by <frames> (negative:
// early). The judge (ScrCtrlIndvJob) times a press by that clock, so 0 is a
// perfect player with no host latency, and a sweep of <frames> shows where
// the judge is centred. Each tap is logged as
// "autoplay: frame <f> key <k> target <T> clock <c> step <d>".
// Addresses are the USA disc's: MbarReq (0x1199d0) stores the request at
// 0x1c5e110 + 0x24 * index, MbarSetCtrlTime (0x119ae8) the clock at gp - 0x756c.
package main

import "core:fmt"
import "core:strconv"
import "ps:core"
import cpu "ps:ps2/cpu"
import host "ps:ps2/host"
import mem "ps:ps2/mem"

@(private = "file")
AP_PAD_READ :: 0x0015b8a0 // scePadRead
@(private = "file")
AP_MBAR_REQ :: 0x01c5e110 // mbar_req_str[PINDEX_MAX], 0x24 each
@(private = "file")
AP_PINDEX_PARA :: 2
@(private = "file")
AP_CTRL_TIME_GP :: -0x756c // mbar_ctrl_time, from gp

@(private = "file")
ap: struct {
	on:       bool,
	shift:    int,
	orig:     cpu.Func_Proc,
	set, cur: u32, // the request the list was made from
	targets:  [dynamic][2]i32, // {time, key index}
	done:     [dynamic]bool,
	prev:     i32, // the clock at the last read
	taps:     int,
	pending:  [dynamic][2]i32, // taps made at the last read: {target, key}
}

autoplay_start :: proc() -> bool {
	v, has := core.env_lookup("AUTOPLAY")
	if !has {return true}
	n, ok := strconv.parse_int(v)
	if !ok {
		fmt.eprintln("autoplay: want PS_AUTOPLAY=<frames>, a signed number")
		return false
	}
	ap.on, ap.shift = true, n
	ap.orig = cpu.lookup(AP_PAD_READ)
	cpu.register(AP_PAD_READ, proc() {
		autoplay_read()
		ap.orig()
	})
	return true
}

@(private = "file")
autoplay_read :: proc() {
	gp := u32(cpu.state.r.slot[28].d[0])
	clock := i32(mem.rd32(gp + transmute(u32)i32(AP_CTRL_TIME_GP)))
	step := clock - ap.prev
	ap.prev = clock
	req := u32(AP_MBAR_REQ + 0x24 * AP_PINDEX_PARA)
	set, cur := mem.rd32(req + 4), mem.rd32(req + 8)
	if set != ap.set || cur != ap.cur {
		ap.set, ap.cur = set, cur
		clear(&ap.targets)
		clear(&ap.done)
		if set != 0 {
			size := i32(mem.rd32(set + 4))
			dat := mem.rd32(set + 8)
			start := i32(mem.rd32(set + 0x14))
			for i in 0 ..< clamp(size, 0, 64) {
				d := dat + u32(i) * 0x38
				append(&ap.targets, [2]i32{i32(cur) + start + i32(mem.rd32(d)), i32(i16(mem.rd16(d + 4)))})
				append(&ap.done, false)
			}
		}
	}
	// The tap made at the last read is read now: the judge times it by
	// this clock, so clock - target is its error (5.33 ms a unit).
	for p in ap.pending {
		fmt.eprintf("autoplay: read key %d at clock %d, target %d, error %d units\n", p[1], clock, p[0], clock - p[0])
	}
	clear(&ap.pending)
	if step <= 0 || step > 64 {return} // the clock stopped or jumped
	f := u64(host.frame_count())
	for t, i in ap.targets {
		if ap.done[i] {continue}
		// The press is read at the next scePadRead, about one step on.
		goal := t[0] + i32(ap.shift) * step - step / 2
		if clock + step < goal {continue}
		ap.done[i] = true
		if clock + step < t[0] - 4 * step {continue} // stale
		b: core.Buttons
		switch t[1] {
		case 1: b = {.Triangle}
		case 2: b = {.Circle}
		case 3: b = {.Cross}
		case 4: b = {.Square}
		case 5: b = {.L1}
		case 6: b = {.R1}
		case: continue
		}
		core.input_tap(0, b, f + 2)
		append(&ap.pending, t)
		ap.taps += 1
		fmt.eprintf("autoplay: frame %d key %d target %d clock %d step %d\n", f, t[1], t[0], clock, step)
	}
}
