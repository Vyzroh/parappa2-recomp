// PS_SYS_LOG=<file>: a diagnostic, off unless set. Every call the game makes
// to the disc, card and pad functions sys/ replaces goes to the file as one
// line, whichever code answers it (the port's, or with PS_SYS=old the
// libraries'):
//
//   frame  cycles  caller  address  arg0  arg1  arg2  result  cycles taken
//
// so the two paths can be compared call by call. Per-frame pad reads are
// in, every call. Like PS_SOUND_LOG the file must be inside a .local folder.
package main

import "core:fmt"
import "core:os"
import "ps:core"
import cpu "ps:ps2/cpu"
import mem "ps:ps2/mem"

@(private = "file")
SYS_LOGGED :: [?]u32 {
	0x0015b2f0, 0x0015b4d0, 0x0015b550, 0x0015b738, 0x0015b8a0, 0x0015b920, 0x0015ba38,
	0x0015bac0, 0x0015bd00, 0x0015be38, 0x0015bef0, 0x0015bfb0, 0x0015c1f0, 0x0015c250,
	0x0015ecc0, 0x0015f110, 0x0015f780, 0x0015f950, 0x00160968, 0x00160bf0, 0x00160d70,
	0x00160fa8, 0x00161218, 0x00163708, 0x00164408, 0x00164908, 0x00166bd8, 0x001670e0,
	0x00167360, 0x00167838, 0x00167900, 0x00167ae0, 0x00167b78, 0x00168150, 0x00168338,
	0x001683f0, 0x001684b0, 0x001685e8, 0x00168620, 0x001686d8, 0x00168840, 0x00168960,
	0x00168b50, 0x00168c88, 0x00168e10, 0x00168ff0, 0x00169140, 0x00169208, 0x00169330,
	0x00169728, 0x001719b0,
}

@(private = "file")
yl: struct {
	file: ^os.File,
	orig: [51]cpu.Func_Proc,
}

// Wrap the functions, if asked to. False when the log may not be there.
sys_log_start :: proc() -> bool {
	path := core.env("SYS_LOG")
	if path == "" {return true}
	if !log_in_local(path) {
		fmt.eprintln("sys log: PS_SYS_LOG must be a file inside a .local folder, which git ignores, not", path)
		return false
	}
	f, err := os.open(path, {.Write, .Create, .Trunc}, os.Permissions_Default_File)
	if err != nil {
		fmt.eprintln("sys log: cannot create", path, err)
		return false
	}
	yl.file = f
	// Func_Proc takes no arguments: one small proc per function says which.
	wraps := [51]cpu.Func_Proc{
		proc() {sys_logged(0)},
		proc() {sys_logged(1)},
		proc() {sys_logged(2)},
		proc() {sys_logged(3)},
		proc() {sys_logged(4)},
		proc() {sys_logged(5)},
		proc() {sys_logged(6)},
		proc() {sys_logged(7)},
		proc() {sys_logged(8)},
		proc() {sys_logged(9)},
		proc() {sys_logged(10)},
		proc() {sys_logged(11)},
		proc() {sys_logged(12)},
		proc() {sys_logged(13)},
		proc() {sys_logged(14)},
		proc() {sys_logged(15)},
		proc() {sys_logged(16)},
		proc() {sys_logged(17)},
		proc() {sys_logged(18)},
		proc() {sys_logged(19)},
		proc() {sys_logged(20)},
		proc() {sys_logged(21)},
		proc() {sys_logged(22)},
		proc() {sys_logged(23)},
		proc() {sys_logged(24)},
		proc() {sys_logged(25)},
		proc() {sys_logged(26)},
		proc() {sys_logged(27)},
		proc() {sys_logged(28)},
		proc() {sys_logged(29)},
		proc() {sys_logged(30)},
		proc() {sys_logged(31)},
		proc() {sys_logged(32)},
		proc() {sys_logged(33)},
		proc() {sys_logged(34)},
		proc() {sys_logged(35)},
		proc() {sys_logged(36)},
		proc() {sys_logged(37)},
		proc() {sys_logged(38)},
		proc() {sys_logged(39)},
		proc() {sys_logged(40)},
		proc() {sys_logged(41)},
		proc() {sys_logged(42)},
		proc() {sys_logged(43)},
		proc() {sys_logged(44)},
		proc() {sys_logged(45)},
		proc() {sys_logged(46)},
		proc() {sys_logged(47)},
		proc() {sys_logged(48)},
		proc() {sys_logged(49)},
		proc() {sys_logged(50)},
	}
	for at, i in SYS_LOGGED {
		yl.orig[i] = cpu.lookup(at)
		if yl.orig[i] != nil {cpu.register(at, wraps[i])}
	}
	return true
}

@(private = "file")
sys_logged :: proc(i: int) {
	r :: proc(n: u32) -> u32 {return u32(cpu.reg(&cpu.state.r, n).d[0])}
	at := SYS_LOGGED
	a0, a1, a2, ra, t0 := r(4), r(5), r(6), r(31), cpu.state.cycles
	yl.orig[i]()
	note := ""
	if at[i] == 0x00166bd8 { // sceCdSearchFile: the name
		note = string(cstring(raw_data(mem.ram_slice(a1, 1))))
	}
	fmt.fprintfln(yl.file, "%6d %12d %08x %08x %08x %08x %08x %08x %d %s", t0 / cpu.CYCLES_PER_FRAME, t0, ra, at[i], a0, a1, a2, r(2), cpu.state.cycles - t0, note)
}
