// The game's pads, memory cards and disc, served by the port instead of by
// the console's second processor.
//
// The game reaches them through Sony's EE libraries (libpad, libmc, libcdvd,
// sifrpc and loadfile), which talk to modules on the second processor over
// the SIF. start puts this package's own functions in place of the library
// functions the game calls, so no request leaves the main processor: pad.odin
// the pads, mc.odin the memory cards, cd.odin the disc, module loading and the
// SIF set-up. Each answers as the runtime's own service for that module did,
// with the same results at the same cycles, so the game runs as before.
//
// PS_SYS=old keeps the library code and the runtime's services, to compare
// with.
package sys

import "core:fmt"
import "ps:core"
import cpu "ps:ps2/cpu"
import mem "ps:ps2/mem"

// Whether the old path was asked for.
old :: proc() -> bool {
	return core.env("SYS") == "old"
}

// Put this package's functions in place of the libraries'. path is the disc
// image. Call it once the game's functions are registered; false when the
// image cannot be read.
start :: proc(path: string) -> bool {
	if old() {
		fmt.eprintln("sys: PS_SYS=old, the libraries talk to the second processor")
		return true
	}
	pad_start() or_return
	mc_start() or_return
	cd_start(path) or_return
	timed_start()
	return true
}

// The EE cycles each replaced library function took on the old path, as
// PS_SYS_LOG (port/src/syslog.odin) measured them on the smoke run with
// PS_SYS=old: the game's code calls them, so its timeline runs on them. A
// hook counts them before it answers, and the game's own code then runs at
// the cycles it did: a disc read ends, a sound bank is ready and a stream
// starts at the same cycle as before, and the recorded sound is the same to
// the sample. Functions the game calls only from libraries the hooks replace
// (sceSifCallRpc inside libcdvd, say) are not counted: those calls are gone.
// Where the time depends on the arguments, cost says how (observed on that
// run; a case it never made is inferred from the nearest one).
@(private = "file")
TIMED :: [?]struct {
	at:   u32,
	base: u64,
} {
	{0x0015b2f0, 1651}, // scePadInit
	{0x0015b550, 592}, // scePadPortOpen
	{0x0015b8a0, 1772}, // scePadRead
	{0x0015b920, 1700}, // scePadGetState: 1704 for port 0
	{0x0015ba38, 1697}, // scePadGetReqState
	{0x0015bac0, 1718}, // scePadInfoAct
	{0x0015bd00, 1721}, // scePadInfoMode
	{0x0015be38, 2153}, // scePadSetMainMode
	{0x0015bef0, 3487}, // scePadSetActDirect
	{0x0015bfb0, 2202}, // scePadSetActAlign
	{0x0015ecc0, 68}, // sceSifExitCmd
	{0x0015f110, 1101}, // sceSifInitRpc, the game's own two calls
	{0x00160968, 2231}, // sceOpen
	{0x00160bf0, 755}, // sceClose
	{0x00160fa8, 880}, // sceRead
	{0x00163708, 371}, // sceSifInitIopHeap
	{0x00164408, 2236}, // sceSifLoadModule: 2234 to 3010, by the path
	{0x00164908, 1005}, // sceSifRebootIop
	{0x00166bd8, 856}, // sceCdSearchFile: 9 more a step, by the name
	{0x001670e0, 25}, // sceCdSync
	{0x00167360, 1043}, // sceCdInit: 1070 for mode 1
	{0x00167838, 974}, // sceCdMmode
	{0x00167900, 1136}, // sceCdRead: and 80 a sector (the data cache over the buffer), 7 more off a 64-byte line
	{0x00167ae0, 543}, // sceCdGetError
	{0x00167b78, 563}, // sceCdReadClock
	{0x00168150, 927}, // sceMcInit
	{0x00168b50, 25}, // sceMcSync: 50 for a finished command, 52 in mode 0
	{0x00168c88, 414}, // sceMcGetInfo
	{0x00168e10, 7847}, // sceMcGetDir
	{0x001719b0, 70426}, // sceSdRemoteInit
}

@(private = "file")
timed: [len(TIMED)]cpu.Func_Proc

// Put a wrapper that counts the time in front of each hook TIMED lists.
@(private = "file")
timed_start :: proc() {
	wraps := [len(TIMED)]cpu.Func_Proc {
		proc() {timed_call(0)}, proc() {timed_call(1)}, proc() {timed_call(2)}, proc() {timed_call(3)},
		proc() {timed_call(4)}, proc() {timed_call(5)}, proc() {timed_call(6)}, proc() {timed_call(7)},
		proc() {timed_call(8)}, proc() {timed_call(9)}, proc() {timed_call(10)}, proc() {timed_call(11)},
		proc() {timed_call(12)}, proc() {timed_call(13)}, proc() {timed_call(14)}, proc() {timed_call(15)},
		proc() {timed_call(16)}, proc() {timed_call(17)}, proc() {timed_call(18)}, proc() {timed_call(19)},
		proc() {timed_call(20)}, proc() {timed_call(21)}, proc() {timed_call(22)}, proc() {timed_call(23)},
		proc() {timed_call(24)}, proc() {timed_call(25)}, proc() {timed_call(26)}, proc() {timed_call(27)},
		proc() {timed_call(28)}, proc() {timed_call(29)},
	}
	t := TIMED
	for e, i in t {
		timed[i] = cpu.lookup(e.at)
		if timed[i] != nil {cpu.register(e.at, wraps[i])}
	}
}

@(private = "file")
timed_call :: proc(i: int) {
	t := TIMED
	cpu.state.cycles += cost(t[i].at, t[i].base)
	timed[i]()
}

// How many 9-cycle steps sceCdSearchFile's name costs: one a character past
// 16 (observed on all 144 searches, names of 16 to 20 characters; the first
// search of a boot takes 361 more, and the first read too, not counted).
@(private = "file")
search_steps :: proc(name: string) -> u64 {
	return u64(max(len(name) - 16, 0))
}

// The time of one call: base, and what the arguments add.
@(private = "file")
cost :: proc(at: u32, base: u64) -> u64 {
	switch at {
	case 0x0015b920:
		return base + (4 if arg(0) == 0 else 0)
	case 0x00167360:
		return base + (27 if arg(0) == 1 else 0)
	case 0x00167900:
		return base + 80 * u64(arg(1)) + (7 if arg(2) & 63 != 0 else 0)
	case 0x00166bd8:
		return base + 9 * search_steps(game_str(arg(1)))
	case 0x00168b50:
		if mc_pending() {return 52 if arg(0) == 0 else 50}
	}
	return base
}

// Every library function start replaces must be called through the call
// table, which the recompiler's hooks option arranges: PAD_HOOKS, MC_HOOKS and
// CD_HOOKS, listed in tools/recomp.tsv and prepare's EE_HOOKS.

// Argument n (0 to 7: $a0-$a3, $t0-$t3) as the game passed it.
@(private)
arg :: proc(n: u32) -> u32 {
	return u32(cpu.reg(&cpu.state.r, 4 + n).d[0])
}

// Return v to the game, sign extended as the processor keeps a word.
@(private)
ret :: proc(v: u32) {
	cpu.reg(&cpu.state.r, 2).d[0] = u64(i64(i32(v)))
}

// The n bytes of the game's memory at a, or nil where it has none.
@(private)
game_mem :: proc(a, n: u32) -> []u8 {
	p := a & 0x0fffffff
	if a >> 28 == 7 || n > mem.RAM_SIZE || p > mem.RAM_SIZE - n {return nil}
	return mem.ram_slice(a, n)
}

// The NUL-terminated string at a in the game's memory, at most n bytes.
@(private)
game_str :: proc(a: u32, n: u32 = 256) -> string {
	b := game_mem(a, n)
	for c, i in b {if c == 0 {return string(b[:i])}}
	return string(b)
}

// Say once that the game made a call nothing here answers.
@(private)
unknown :: proc(name: string, a: ..u32) {
	@(static) said: map[string]bool
	if said == nil {said = make(map[string]bool, core.host_allocator)}
	if name in said {return}
	said[name] = true
	fmt.eprintfln("sys: %s%v is not handled", name, a)
}
