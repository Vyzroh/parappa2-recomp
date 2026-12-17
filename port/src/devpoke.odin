// PS_POKE=<addr>=<word>[,<addr>=<word>...]: a test aid, off unless set.
// Writes the words into game RAM at the game's first scePadRead, once the
// boot program is loaded. Used to reach the title-screen movie without the
// eight attract demos before it: PS_POKE=0x380018=1 sets the first entry of
// the title loop's demo-count table (copied to its stack each time it
// starts) to one. Either path (PS_SYS=old or not) reads the same RAM.
// An entry <addr>=<word>@<vblank> is written instead at the first
// scePadRead on or after host vblank <vblank> (used to pick a stage on the
// City map: the cursor's curPos, see .local stagecov RECIPES.md).
//
// PS_PEEK=<addr>@<vblank>[,<addr>@<vblank>...]: a test aid, off unless set.
// Prints the word at <addr> to the log at the game's first scePadRead on
// or after host vblank <vblank> (the game reads its pads once a frame), as
// "peek: vblank <v> [<addr>] = <decimal> (0x<hex>)". tests/golden.sh reads
// the Stage 1 score with it.
package main

import "core:fmt"
import "core:strconv"
import "core:strings"
import "ps:core"
import cpu "ps:ps2/cpu"
import host "ps:ps2/host"
import mem "ps:ps2/mem"

@(private = "file")
POKE_AT :: 0x0015b8a0 // scePadRead

@(private = "file")
pk: struct {
	orig:  cpu.Func_Proc,
	words: [dynamic][3]u32, // {addr, word, vblank}
	wdone: [dynamic]bool,
	done:  bool,
	peeks: [dynamic][2]u32, // {addr, vblank}, in the order given
	next:  int, // peeks[next:] not printed yet (sorted by vblank)
}

poke_start :: proc() -> bool {
	spec := core.env("POKE")
	for part in strings.split(spec, ",", context.temp_allocator) {
		if part == "" {continue}
		kv := strings.split(part, "=", context.temp_allocator)
		a, v, vb: u64
		ok := len(kv) == 2
		if ok {a, ok = strconv.parse_u64(kv[0])}
		if ok {
			ws, at, vs := strings.partition(kv[1], "@")
			v, ok = strconv.parse_u64(ws)
			if ok && at != "" {vb, ok = strconv.parse_u64(vs)}
		}
		if !ok || a & 3 != 0 || a >= 32 << 20 {
			fmt.eprintln("poke: bad entry", part, "(want addr=word[@vblank], numbers, addr word-aligned)")
			return false
		}
		append(&pk.words, [3]u32{u32(a), u32(v), u32(vb)})
		append(&pk.wdone, false)
	}
	pk.done = len(pk.words) == 0
	for part in strings.split(core.env("PEEK"), ",", context.temp_allocator) {
		if part == "" {continue}
		kv := strings.split(part, "@", context.temp_allocator)
		a, vb: u64
		ok := len(kv) == 2
		if ok {a, ok = strconv.parse_u64(kv[0])}
		if ok {vb, ok = strconv.parse_u64(kv[1])}
		if !ok || a & 3 != 0 || a >= 32 << 20 {
			fmt.eprintln("peek: bad entry", part, "(want addr@vblank, both numbers, addr word-aligned)")
			return false
		}
		// Kept sorted by vblank (insertion; the list is short).
		e := [2]u32{u32(a), u32(vb)}
		i := len(pk.peeks)
		append(&pk.peeks, e)
		for i > 0 && pk.peeks[i - 1][1] > e[1] {pk.peeks[i] = pk.peeks[i - 1]; i -= 1}
		pk.peeks[i] = e
	}
	if pk.done && len(pk.peeks) == 0 {return true}
	pk.orig = cpu.lookup(POKE_AT)
	cpu.register(POKE_AT, proc() {
		if !pk.done {
			pk.done = true
			vb := u32(host.vblank_count())
			for w, i in pk.words {
				if pk.wdone[i] {continue}
				if vb < w[2] {pk.done = false; continue}
				pk.wdone[i] = true
				(^u32)(raw_data(mem.ram_slice(w[0], 4)))^ = w[1]
				fmt.eprintf("poke: vblank %d [0x%08x] = 0x%x\n", vb, w[0], w[1])
			}
		}
		if pk.next < len(pk.peeks) {
			vb := host.vblank_count()
			for pk.next < len(pk.peeks) && u32(vb) >= pk.peeks[pk.next][1] {
				a := pk.peeks[pk.next][0]
				v := mem.rd32(a)
				fmt.eprintf("peek: vblank %d [0x%08x] = %d (0x%x)\n", vb, a, i32(v), v)
				pk.next += 1
			}
		}
		pk.orig()
	})
	return true
}
