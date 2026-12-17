// The pads: Sony's EE libpad, answered here instead of by padman.
//
// The game's libpad sends SIF RPCs to padman (sid 0x80000100) for Init,
// PortOpen/Close, SetMainMode, SetActAlign and EnterPressMode, and reads the
// rest (Read, GetState, GetReqState, InfoAct, InfoMode, InfoPressMode) from a
// 256-byte pad area in EE RAM that padman rewrites every vblank: two 128-byte
// frames, of which it reads the one with the higher frame counter.
// SetActDirect sends its six bytes by SIF DMA to frames padman reads at the
// next vblank. Each function below answers what the library code, read from
// its machine code, would return from the values the runtime's padman would
// give it (ps2/iop/pad.odin pad_fill, padman.odin), with the runtime's
// pad_port.odin in padman's place: no RPC, no DMA, no pad area.
//
// The pad data is latched at the same moments padman rewrote the pad area
// (every vblank right after the host's input is taken, and at the open), so
// the game reads the same input on the same frames.
//
// Observed means read in the library's code; inferred is said where it is.
// The only callers are GPadInit, GPadExit, GPadSysRead and GPadRead, which
// use port 0 and 1, slot 0.
package sys

import "ps:core"
import cpu "ps:ps2/cpu"
import iop "ps:ps2/iop"

PAD_INIT :: 0x0015b2f0
PAD_END :: 0x0015b4d0
PAD_PORT_OPEN :: 0x0015b550
PAD_PORT_CLOSE :: 0x0015b738
PAD_READ :: 0x0015b8a0
PAD_GET_STATE :: 0x0015b920
PAD_GET_REQ_STATE :: 0x0015ba38
PAD_INFO_ACT :: 0x0015bac0
PAD_INFO_MODE :: 0x0015bd00
PAD_SET_MAIN_MODE :: 0x0015be38
PAD_SET_ACT_DIRECT :: 0x0015bef0
PAD_SET_ACT_ALIGN :: 0x0015bfb0
PAD_INFO_PRESS_MODE :: 0x0015c1f0
PAD_ENTER_PRESS_MODE :: 0x0015c250

// Every libpad function the game calls. The library's internal functions
// (frame pick 0x15b7f0, SetReqState 0x15b9d0, GetButtonMask 0x15c088,
// SetButtonMask 0x15c140, the SetActDirect DMA 0x15b1d8 and the rest) are
// called only from these, so they no longer run.
PAD_HOOKS :: [?]u32 {
	PAD_INIT,
	PAD_END,
	PAD_PORT_OPEN,
	PAD_PORT_CLOSE,
	PAD_READ,
	PAD_GET_STATE,
	PAD_GET_REQ_STATE,
	PAD_INFO_ACT,
	PAD_INFO_MODE,
	PAD_SET_MAIN_MODE,
	PAD_SET_ACT_DIRECT,
	PAD_SET_ACT_ALIGN,
	PAD_INFO_PRESS_MODE,
	PAD_ENTER_PRESS_MODE,
}

// The library's own state the game can observe through its results: its
// open flag per port and slot (the table at 0x1c7b590, port * 0x70 + slot *
// 0x1c, word 0x10), and whether the socket was ever opened, so that its pad
// area address (word 0) is set. padman's side is in the runtime.
@(private = "file")
lib: struct {
	open:   [2][4]bool,
	opened: [2][4]bool,
}

pad_start :: proc() -> bool {
	core.snap_add(&lib)
	cpu.register(PAD_INIT, pad_init)
	cpu.register(PAD_END, pad_end)
	cpu.register(PAD_PORT_OPEN, pad_port_open)
	cpu.register(PAD_PORT_CLOSE, pad_port_close)
	cpu.register(PAD_READ, pad_read)
	cpu.register(PAD_GET_STATE, pad_get_state)
	cpu.register(PAD_GET_REQ_STATE, pad_get_req_state)
	cpu.register(PAD_INFO_ACT, pad_info_act)
	cpu.register(PAD_INFO_MODE, pad_info_mode)
	cpu.register(PAD_SET_MAIN_MODE, pad_set_main_mode)
	cpu.register(PAD_SET_ACT_DIRECT, pad_set_act_direct)
	cpu.register(PAD_SET_ACT_ALIGN, pad_set_act_align)
	cpu.register(PAD_INFO_PRESS_MODE, pad_info_press_mode)
	cpu.register(PAD_ENTER_PRESS_MODE, pad_enter_press_mode)
	return true
}

// Whether the library has the socket open (its table's word 0x10). The
// library indexes its table without a range check; the game only passes
// ports 0 and 1, slot 0.
@(private = "file")
lib_open :: proc(port, slot: u32) -> bool {
	return port < 2 && slot < 4 && lib.open[port][slot]
}

// The library's SetReqState (0x15b9d0): sets the request state byte of the
// pad area when the socket is open (observed).
@(private = "file")
set_req :: proc(port, slot: u32, v: u8) {
	if lib_open(port, slot) {iop.pad_port_set_req(port, slot, v)}
}

// The six bytes at a in the game's memory.
@(private = "file")
six :: proc(a: u32) -> (b: [6]u8, ok: bool) {
	m := game_mem(a, 6)
	if m == nil {return}
	copy(b[:], m)
	return b, true
}

// scePadInit(mode): binds padman's two sids, checks its version (padman
// answers 0x400, major 4), clears the open flag of every socket, sends Init
// (padman answers 1) and returns that (observed). padman's side keeps its
// open sockets: Init does not close them.
@(private = "file")
pad_init :: proc() {
	lib.open = {}
	ret(1)
}

// scePadEnd: sends End, which closes every socket on padman's side, and
// returns its answer, 1 (observed). The library's open flags stay set, so a
// socket still open reads its last pad area (observed: End clears only the
// library's init flag).
@(private = "file")
pad_end :: proc() {
	iop.pad_port_end()
	ret(1)
}

// scePadPortOpen(port, slot, addr): 0 for an area not 64-byte aligned or a
// socket already open; else Open, which rewrites every open pad area at once
// (padman calls pad_update), and returns its answer, 1 (observed).
@(private = "file")
pad_port_open :: proc() {
	port, slot, addr := arg(0), arg(1), arg(2)
	if addr & 0x3f != 0 || lib_open(port, slot) {
		ret(0)
		return
	}
	if port >= 2 || slot >= 4 {
		// The library would write past its table; padman ignores the socket
		// (no pad area rewrite) and answers 1.
		unknown("scePadPortOpen", port, slot, addr)
		ret(1)
		return
	}
	iop.pad_port_open(port, slot)
	lib.open[port][slot] = true
	lib.opened[port][slot] = true
	ret(1)
}

// scePadPortClose(port, slot): 0 when not open; else Close and its answer, 1
// (observed).
@(private = "file")
pad_port_close :: proc() {
	port, slot := arg(0), arg(1)
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	iop.pad_port_close(port, slot)
	lib.open[port][slot] = false
	ret(1)
}

// scePadRead(port, slot, data): 0 when not open; else copies the pad area's
// length word of bytes (4 digital, 8 analog, 20 with pressures, 0 for an
// empty socket) to data and returns that length (observed).
@(private = "file")
pad_read :: proc() {
	port, slot, data := arg(0), arg(1), arg(2)
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	f := iop.pad_info(port, slot)
	if f.length != 0 {
		m := game_mem(data, f.length)
		if m == nil {
			unknown("scePadRead", port, slot, data)
			ret(0)
			return
		}
		copy(m, f.data[:f.length])
	}
	ret(f.length)
}

// scePadGetState(port, slot): 0x63 when not open (observed: the library's
// own value); else the state byte, 6 stable or 0 for an empty socket, read as
// 5 while the stable pad's request state is 2 (busy) (observed).
@(private = "file")
pad_get_state :: proc() {
	port, slot := arg(0), arg(1)
	if !lib_open(port, slot) {
		ret(0x63)
		return
	}
	f := iop.pad_info(port, slot)
	if f.state == iop.PAD_STATE_STABLE && f.req == 2 {
		ret(5)
		return
	}
	ret(u32(f.state))
}

// scePadGetReqState(port, slot): 0 when not open; else the request state
// byte: 2 from a request until the next vblank, then 0 (observed).
@(private = "file")
pad_get_req_state :: proc() {
	port, slot := arg(0), arg(1)
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	ret(u32(iop.pad_info(port, slot).req))
}

// scePadInfoAct(port, slot, actno, term): 0 when not open, mode info not
// valid or the actuators unknown; actno -1 gives the number of actuators (2);
// else for actno below that, term 1..4 gives the actuator's function, sub
// function, data size and current, 0 for another term (observed).
@(private = "file")
pad_info_act :: proc() {
	port, slot, actno, term := arg(0), arg(1), i32(arg(2)), arg(3)
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	f := iop.pad_info(port, slot)
	if f.ok != 1 || f.config < 2 || actno >= i32(f.nr_acts) {
		ret(0)
		return
	}
	if actno == -1 {
		ret(u32(f.nr_acts))
		return
	}
	if actno < 0 {
		// The library reads before the actuator table (inferred: bytes
		// padman never writes).
		unknown("scePadInfoAct", port, slot, u32(actno), term)
		ret(0)
		return
	}
	if term < 1 || term > 4 {
		ret(0)
		return
	}
	ret(u32(f.acts[actno][term - 1]))
}

// scePadInfoMode(port, slot, term, offs): 0 when not open, mode info not
// valid or a request busy. term 1: the current mode ID's high nibble (4
// digital, 7 analog and pressure), 0 in config mode 0xf3; 2: the current
// mode's table entry; 3: its index; 4: offs -1 gives the number of modes (2),
// else the table entry at offs, 0 past the table. Terms 2..4 answer 0 while
// the pad has no mode info yet (config 1); another term gives 0 (observed).
@(private = "file")
pad_info_mode :: proc() {
	port, slot, term, offs := arg(0), arg(1), arg(2), i32(arg(3))
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	f := iop.pad_info(port, slot)
	if f.ok != 1 || f.req == 2 {
		ret(0)
		return
	}
	switch term {
	case 1:
		ret(f.mode == 0xf3 ? 0 : u32(f.mode >> 4))
	case 2:
		ret(f.config == 1 ? 0 : u32(f.modes[f.cur_offs]))
	case 3:
		ret(f.config == 1 ? 0 : u32(f.cur_offs))
	case 4:
		switch {
		case f.config == 1: ret(0)
		case offs == -1: ret(u32(f.nr_modes))
		case offs >= i32(f.nr_modes): ret(0)
		case offs < 0:
			// The library reads before the mode table (inferred: bytes
			// padman never writes).
			unknown("scePadInfoMode", port, slot, term, u32(offs))
			ret(0)
		case: ret(u32(f.modes[offs]))
		}
	case:
		ret(0)
	}
}

// scePadSetMainMode(port, slot, offs, lock): no open check in the library.
// padman answers 1 and leaves the pad as it is; the library then sets the
// request state busy and returns 1 (observed).
@(private = "file")
pad_set_main_mode :: proc() {
	port, slot := arg(0), arg(1)
	set_req(port, slot, 2)
	ret(1)
}

// scePadSetActDirect(port, slot, data): no open check in the library: it
// reads the pad area the socket last had. 0 when its mode info is not valid;
// else it sends the six bytes, which padman acts on at the next vblank while
// the socket is open there, and returns 1 (observed). The library returns 0
// when the socket's previous transfer is still running; the runtime's SIF DMA
// reads as running for 64 cycles after it is set (32 bytes), so only a second
// call that close behind, with no other transfer between, would see that
// (inferred never to happen here: one call a frame).
@(private = "file")
pad_set_act_direct :: proc() {
	port, slot, data := arg(0), arg(1), arg(2)
	if port >= 2 || slot >= 4 || !lib.opened[port][slot] {
		// The library would read from address 0's pad area (inferred:
		// mode info not valid there).
		ret(0)
		return
	}
	if iop.pad_info(port, slot).ok != 1 {
		ret(0)
		return
	}
	b, ok := six(data)
	if !ok {
		unknown("scePadSetActDirect", port, slot, data)
		ret(0)
		return
	}
	iop.pad_port_act_direct(port, slot, b)
	ret(1)
}

// scePadSetActAlign(port, slot, data): no open check in the library. padman
// sets the socket's player's align to the six bytes and answers 1; the
// library then sets the request state busy and returns 1 (observed).
@(private = "file")
pad_set_act_align :: proc() {
	port, slot, data := arg(0), arg(1), arg(2)
	b, ok := six(data)
	if !ok {
		unknown("scePadSetActAlign", port, slot, data)
		ret(0)
		return
	}
	iop.pad_port_act_align(port, slot, b)
	set_req(port, slot, 2)
	ret(1)
}

// scePadInfoPressMode(port, slot): 1 when open and the pad area's button
// mask (bytes 0x79..0x7c, read when mode info is valid, config 2 and model 2
// or more) is the DualShock 2 set 0x3ffff; else 0 (observed).
@(private = "file")
pad_info_press_mode :: proc() {
	port, slot := arg(0), arg(1)
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	f := iop.pad_info(port, slot)
	mask: u32
	if f.ok == 1 && f.config >= 2 && f.model >= 2 {mask = f.button_mask}
	ret(mask == 0x3ffff ? 1 : 0)
}

// scePadEnterPressMode(port, slot): 0 when not open; else SetButtonMask with
// all 12 pressures, which padman answers 1 for an open socket with a pad in
// it (the mode shows from the next vblank), 0 otherwise; on 1 the library
// sets the request state busy. Returns the answer (observed).
@(private = "file")
pad_enter_press_mode :: proc() {
	port, slot := arg(0), arg(1)
	if !lib_open(port, slot) {
		ret(0)
		return
	}
	ok := iop.pad_port_button_mask(port, slot, 0xfff)
	if ok {set_req(port, slot, 2)}
	ret(ok ? 1 : 0)
}
