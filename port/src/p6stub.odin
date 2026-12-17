// PS_P6STUB: Phase 6 step 2, a dev check that the native path no longer uses
// the emulated devices. Off unless the variable is set, so the default build
// behaves as before.
//
//   PS_P6STUB=1    a fatal error (with the address) on any EE access to the
//                  GS, DMA, GIF, VIF and IPU register ranges, and on any call
//                  or jump into the EE interpreter (with the PC).
//   PS_P6STUB=2    as 1, but the reset-time accesses listed in p6_tolerated
//                  (step 1 found the game's own init and reset code making
//                  them, with no DMA transfer started) are let through, each
//                  counted; any other denied access is fatal.
//   PS_P6STUB=log  the same checks, but each distinct denied access is only
//                  logged once ("p6stub: ...") and the run goes on; used to
//                  list what the game still touches.
//
// Accesses to the allowed ranges (p6_allowed below) go to the handlers the
// runtime installed, unchanged. Everything else in the two device windows is
// denied, so a register the list does not know is a finding, not a pass.
package main

import "core:fmt"
import "ps:core"
import cpu "ps:ps2/cpu"
import mem "ps:ps2/mem"

@(private = "file")
p6: struct {
	on, fatal:  bool,
	level:      int, // 1 strict, 2 tolerate p6_tolerated, 0 log only
	read:       proc(a: u32, size: int) -> u64,
	write:      proc(a: u32, v: u64, size: int),
	read128:    proc(a: u32) -> u128,
	write128:   proc(a: u32, v: u128),
	seen:       map[u64]u64, // distinct denied accesses: kind, write, address
	interps:    map[u32]u64, // distinct interpreter entries
	interp:     proc(addr: u32), // the runtime's, still run in log mode
	jump:       proc(pc: u32),
}

p6stub_start :: proc() -> bool {
	v := core.env("P6STUB")
	if v == "" || v == "0" {return true}
	p6.on, p6.fatal = true, v != "log"
	p6.level = v == "2" ? 2 : v == "log" ? 0 : 1
	p6.read, p6.write, p6.read128, p6.write128 = mem.hw_read, mem.hw_write, mem.hw_read128, mem.hw_write128
	mem.hw_read, mem.hw_write, mem.hw_read128, mem.hw_write128 = p6_read, p6_write, p6_read128, p6_write128
	p6.interp, p6.jump = cpu.interp_hook, cpu.jump_hook
	cpu.interp_hook = p6_interp
	cpu.jump_hook = p6_jump
	fmt.eprintfln("p6stub: on (%s)", p6.level == 1 ? "fatal" : p6.level == 2 ? "fatal, reset-time accesses tolerated" : "log only")
	return true
}

// The device a hardware address belongs to, and whether the native path may
// still reach it.
@(private = "file")
p6_allowed :: proc(addr: u32) -> (name: string, ok: bool) {
	a := addr & 0x1fffffff
	switch {
	case a >= 0x10000000 && a < 0x10010000:
		o := a & 0xffff
		switch {
		// EE timers 0-3 (T_COUNT, T_MODE, T_COMP, T_HOLD): the game's clock
		// reads and the kernel's alarms run on them.
		case o <= 0x183f && o & 0x7cf == 0: return "timer", true
		// DMAC_STAT: the interrupt flag word the kernel's DMAC handlers read
		// and clear; it is the controller's status, not a channel.
		case o &~ 3 == 0xe010: return "dmac_stat", true
		// INTC_STAT and INTC_MASK: vblank and timer interrupt delivery.
		case o &~ 3 == 0xf000, o &~ 3 == 0xf010: return "intc", true
		// SIO TX: the kernel's debug character output.
		case o &~ 3 == 0xf180: return "sio_tx", true
		// SIF registers (mscom, smcom, msflg, smflg, control): the EE side of
		// the SIF handshake the kernel still performs.
		case o >= 0xf200 && o <= 0xf260: return "sif", true
		// Memory controller and D_ENABLER (0xf400..0xf5ff): written once by
		// the kernel and the game's init, plain registers with no device.
		case o >= 0xf400 && o <= 0xf5ff: return "mch/denabler", true
		case o >= 0x2000 && o < 0x3000: return "IPU", false
		case o >= 0x3000 && o < 0x3800: return "GIF", false
		case o >= 0x3800 && o < 0x3c00: return "VIF0", false
		case o >= 0x3c00 && o < 0x4000: return "VIF1", false
		case o >= 0x4000 && o < 0x8000: return "FIFO(VIF/GIF/IPU)", false
		case o >= 0x8000 && o < 0xe000: return "DMA channel", false
		case o >= 0xe000 && o < 0xe100: return "DMA control", false
		}
		return "other hw", false
	case a >= 0x12000000 && a < 0x12002000:
		o := a & 0x1fff
		switch o &~ 7 {
		// GS_CSR, GS_IMR, GS_SIGLBLID: the status word the game polls for
		// vblank/field and the interrupt mask; the kernel owns these.
		case 0x1000, 0x1010, 0x1080: return "gs csr/imr/siglbl", true
		}
		return "GS privileged", false
	}
	return "", true // not a device window: the runtime's own handling
}

// The accesses the game's own init and reset code (initSystem at 0x1033a4,
// sceDmaReset at 0x159cc4, the display-env writer at 0x159840, VIF/PrInit
// code) was seen making in the native/all runs of step 1 (smoke, stage 2,
// movie): no CHCR with STR set, so no transfer starts. They are a blocker
// list for the runtime edit, not an approval; PS_P6STUB=2 only lets them
// through so the rest of a run can be checked.
@(private = "file")
p6_tolerated :: proc(a: u32, write: bool, v: u64) -> bool {
	o := a & 0x1fffffff
	switch {
	case o >= 0x10008000 && o < 0x1000e000:
		// DMA channel registers: reads, and writes that leave CHCR.STR clear
		// (the reset loop writes 0 to every channel register).
		if write && o & 0xff == 0 && v & 0x100 != 0 {return false}
		return true
	case o >= 0x1000e000 && o < 0x1000e070:
		// D_CTRL, D_STAT/PCR/SQWC/RBSR/RBOR, D_STADR: the controller's setup
		// by sceDmaReset and the stall address Render__13PrSceneObject sets.
		return true
	case o &~ 3 == 0x10003810, o &~ 3 == 0x10003820, o &~ 3 == 0x10003c00, o &~ 3 == 0x10003c20:
		// VIF0 FBRST/ERR, VIF1 STAT/ERR: reset and error-mask setup.
		return true
	case o >= 0x12000000 && o < 0x12000100 && write:
		// GS privileged PMODE, SMODE2, DISPFB2, DISPLAY2, BGCOLOR: display
		// setup by the game's sceGsPutDispEnv-like writer (no drawing).
		return true
	}
	return false
}

@(private = "file")
p6_deny :: proc(a: u32, write: bool, v: u64, size: int) {
	name, _ := p6_allowed(a)
	k := u64(write) << 32 | u64(a &~ 3)
	n := p6.seen[k]
	p6.seen[k] = n + 1
	ra := u32(cpu.reg(&cpu.state.r, 31).d[0])
	if p6.level == 2 && p6_tolerated(a, write, v) {
		if n == 0 {fmt.eprintfln("p6stub: tolerated %s of %s %08x (size %d, value %x, ra %08x)", write ? "write" : "read", name, a, size, v, ra)}
		return
	}
	if p6.fatal {
		cpu.fatal("p6stub: %s of %s %08x (size %d, value %x, ra %08x)", write ? "write" : "read", name, a, size, v, ra)
	}
	if n == 0 {
		fmt.eprintfln("p6stub: %s of %s %08x (size %d, value %x, ra %08x)", write ? "write" : "read", name, a, size, v, ra)
	}
}

@(private = "file")
p6_read :: proc(a: u32, size: int) -> u64 {
	if _, ok := p6_allowed(a); !ok {p6_deny(a, false, 0, size)}
	return p6.read(a, size)
}

@(private = "file")
p6_write :: proc(a: u32, v: u64, size: int) {
	if _, ok := p6_allowed(a); !ok {p6_deny(a, true, v, size)}
	p6.write(a, v, size)
}

// A 128-bit access covers 16 bytes: both halves are checked.
@(private = "file")
p6_read128 :: proc(a: u32) -> u128 {
	if _, ok := p6_allowed(a); !ok {p6_deny(a, false, 0, 16)}
	if _, ok := p6_allowed(a + 8); !ok {p6_deny(a + 8, false, 0, 16)}
	return p6.read128(a)
}

@(private = "file")
p6_write128 :: proc(a: u32, v: u128) {
	if _, ok := p6_allowed(a); !ok {p6_deny(a, true, u64(v), 16)}
	if _, ok := p6_allowed(a + 8); !ok {p6_deny(a + 8, true, u64(v >> 64), 16)}
	p6.write128(a, v)
}

@(private = "file")
p6_interp_hit :: proc(what: string, pc: u32) {
	ra := u32(cpu.reg(&cpu.state.r, 31).d[0])
	if p6.fatal {cpu.fatal("p6stub: EE interpreter %s %08x (ra %08x)", what, pc, ra)}
	n := p6.interps[pc]
	p6.interps[pc] = n + 1
	if n == 0 {fmt.eprintfln("p6stub: EE interpreter %s %08x (ra %08x)", what, pc, ra)}
}

@(private = "file")
p6_interp :: proc(addr: u32) {
	p6_interp_hit("call", addr)
	if p6.interp != nil {p6.interp(addr)}
}

@(private = "file")
p6_jump :: proc(pc: u32) {
	p6_interp_hit("jump", pc)
	if p6.jump != nil {p6.jump(pc)}
}
