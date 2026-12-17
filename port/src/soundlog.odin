// PS_SOUND_LOG=<file>: a diagnostic, off unless set. Every call the game
// makes to its sound library (iop_mdl) goes to the file as one line:
//
//   frame  cycles  caller  function  command  arg1  arg2  result  cycles taken
//
// cycles counts EE clocks since boot and caller is the return address. A
// stream command that names a file has the file's sector, size and name at the
// end of its line. A sound bank the game sends (TapCt 803x its samples, 804x
// its header) is also written beside the log as <file>.bank<n>.bd or .hd, so a
// bank's format can be studied without another run. The files hold game data,
// so the path must be in a folder named .local, which git ignores; any other
// stops the game at once.
//
// It wraps the four functions in the call table, whichever are there (the
// port's, or with PS_SOUND=old the game's), and runs them, so nothing the game
// can see changes. Without the variable the table is left as it is.
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"
import cpu "ps:ps2/cpu"
import mem "ps:ps2/mem"

@(private = "file")
WP2_INIT :: 0x0013f4f8
@(private = "file")
WP2_CTRL :: 0x0013f580
@(private = "file")
TAPCT_INIT :: 0x0013f728
@(private = "file")
TAPCT :: 0x0013f7b0

@(private = "file")
sl: struct {
	path:  string,
	file:  ^os.File,
	orig:  [4]cpu.Func_Proc,
	banks: int,
}

@(private = "file")
gpr :: proc(n: u32) -> u32 {
	return u32(cpu.reg(&cpu.state.r, n).d[0])
}

@(private = "file")
ram_at :: proc(a, n: u32) -> []u8 {
	p := a & 0x0fffffff
	if a >> 28 == 7 || n > mem.RAM_SIZE || p > mem.RAM_SIZE - n {return nil}
	return mem.ram[p:][:n]
}

// Whether the path is in a folder named .local.
@(private)
log_in_local :: proc(path: string) -> bool {
	full, err := filepath.abs(path, context.temp_allocator)
	if err != nil {return false}
	dir, _ := strings.replace_all(filepath.dir(full), "\\", "/", context.temp_allocator)
	for part in strings.split_iterator(&dir, "/") {
		if part == ".local" {return true}
	}
	return false
}

// Wrap the sound library, if asked to. Call it once the game's functions are
// registered. False, with the reason printed, when the log may not be there.
sound_log_start :: proc() -> bool {
	path := core.env("SOUND_LOG")
	if path == "" {return true}
	if !log_in_local(path) {
		fmt.eprintln("sound log: refused, the log and the sound banks beside it hold game data.")
		fmt.eprintln("sound log: PS_SOUND_LOG must be a file inside a .local folder, which git ignores, not", path)
		return false
	}
	f, err := os.open(path, {.Write, .Create, .Trunc}, os.Permissions_Default_File)
	if err != nil {
		fmt.eprintln("sound log: cannot create", path, err)
		return false
	}
	sl.path, sl.file = strings.clone(path), f
	wrap :: proc(i: int, at: u32, fn: cpu.Func_Proc) {
		sl.orig[i] = cpu.lookup(at)
		if sl.orig[i] == nil {
			fmt.eprintfln("sound log: no function at %08x", at)
			return
		}
		cpu.register(at, fn)
	}
	wrap(0, WP2_INIT, proc() {logged(0, "WP2Init")})
	wrap(1, WP2_CTRL, proc() {logged(1, "WP2Ctrl")})
	wrap(2, TAPCT_INIT, proc() {logged(2, "TapCtInit")})
	wrap(3, TAPCT, proc() {logged(3, "TapCt")})
	return true
}

@(private = "file")
logged :: proc(i: int, name: string) {
	cmd, a1, a2, ra, t0 := gpr(4), gpr(5), gpr(6), gpr(31), cpu.state.cycles
	note := ""
	switch {
	case i == 1 && (cmd == 0x8013 || cmd == 0x8014): // a sceCdlFILE
		if b := ram_at(a1, 24); b != nil {
			w := ([^]u32)(raw_data(b))
			note = fmt.tprintf("  lsn %d size %d %s", w[0], w[1], strings.truncate_to_byte(string(b[8:]), 0))
		}
	case i == 3 && (cmd & 0xfff0 == 0x8030 || cmd & 0xfff0 == 0x8040):
		if b := ram_at(a1, a2); b != nil {
			out := fmt.tprintf("%s.bank%d.%s", sl.path, sl.banks, "bd" if cmd & 0xfff0 == 0x8030 else "hd")
			if err := os.write_entire_file(out, b); err != nil {fmt.eprintln("sound log: cannot write", out, err)}
			note = fmt.tprintf("  bank%d", sl.banks)
			sl.banks += 1
		}
	}
	sl.orig[i]()
	fmt.fprintfln(
		sl.file,
		"%6d %12d %08x %-9s %04x %08x %08x %08x %d%s",
		t0 / cpu.CYCLES_PER_FRAME, t0, ra, name, cmd, a1, a2, gpr(2), cpu.state.cycles - t0, note,
	)
}
