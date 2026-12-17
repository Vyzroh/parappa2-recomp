// The game's five IOP sound modules compiled to machine code at setup, so the
// second CPU runs no interpreter.
//
// The player's disc supplies the modules; nothing of them is in this
// repository. Each is placed, relocated and linked as the runtime's loader
// (ps2/iop loadcore.odin, irx.odin, sysmem.odin) does it, its functions are
// found from its own relocations, and each function becomes one run of
// r3000.learned_blob. The runtime enters a run only while IOP RAM holds
// exactly the words it was compiled from, and interprets (and counts, in the
// compat line's emu object) anything else. So a wrong address here costs
// speed, never correctness.
package iop_build

import "core:encoding/endian"
import "core:fmt"
import "core:os"
import "core:slice"
import "core:strings"
import "ps:core/disc"
import "ps:recomp/mips"
import "ps:recomp/native"
import "ps:recomp/r3000"

// Part of the setup stamp: raise it when the output changes for the same
// disc and the same runtime patch.
VERSION :: 1

// The modules the runtime runs, in the order the game loads them. It serves
// the others (SIO2MAN, PADMAN, LIBSD, SDRDRV, MCMAN, MCSERV) itself and gives
// them no memory.
MODULES := [?]string{"IRX/MODMIDI.IRX", "IRX/MODHSYN.IRX", "IRX/MODMSIN.IRX", "IRX/WAVE2PS2.IRX", "IRX/TAPCTRL.IRX"}

// Where the runtime's allocator puts the first module, and its rounding
// (ps2/iop/sysmem.odin SYS_BASE, SYS_ALIGN).
FIRST_BASE :: 0x00040000
ALIGN :: 0x100
IOP_RAM :: 0x00200000

// r3000.RULES with the IOP's RAM as where code can run.
@(private = "file")
rules :: proc() -> mips.Rules {
	r := r3000.RULES
	r.ram = {FIRST_BASE, IOP_RAM}
	return r
}

@(private = "file")
Table :: struct {
	at, end: u32, // from the magic word to past the closing zeros
	imports: bool,
	version: u32,
	name:    string,
	count:   u32,
}

@(private = "file")
Module :: struct {
	path:             string,
	img:              []u8, // relocated, at base; no bss
	base, entry:      u32,
	text_lo, text_hi: u32,
	calls:            mips.Set, // jal targets, exports and the entry
	refs:             mips.Set, // other relocated pointers into the text
	tables:           [dynamic]Table,
}

// What build found, for its caller to report.
Stats :: struct {
	functions, stubs: int,
	bytes:            int,
	// Nonzero text words outside the library tables that no function
	// reaches: data in the text, or code only reached in a way not known.
	unreached:        int,
}

// The blob for the disc image at path, for arch. The error is "" on success.
build :: proc(path: string, arch: native.Arch) -> (blob: []u8, st: Stats, err: string) {
	d, opened := disc.open(path)
	if !opened {return nil, {}, "cannot open the disc image"}
	defer disc.close(&d)
	mods: [len(MODULES)]Module
	base := u32(FIRST_BASE)
	for name, k in MODULES {
		file, ok := disc.read_file(&d, name)
		if !ok {return nil, {}, fmt.tprintf("cannot read %s from the disc", name)}
		size: u32
		mods[k], size, err = load(file, name, base)
		if err != "" {return nil, {}, fmt.tprintf("%s: %s", name, err)}
		base += (size + ALIGN - 1) &~ (ALIGN - 1)
		if base > IOP_RAM {return nil, {}, "the modules do not fit the IOP's memory"}
	}
	runs: [dynamic]r3000.Learned
	for &m in mods {
		st.stubs += link(&m, mods[:], &runs)
	}
	for &m in mods {
		functions(&m, &runs, &st)
	}
	st.functions = len(runs) - st.stubs
	blob = r3000.learned_blob(runs[:], arch, exact = false)
	st.bytes = len(blob)
	return
}

// build for the arch named, written to out.
write :: proc(path, arch_name, out: string) -> (st: Stats, err: string) {
	arch, ok := native.parse_arch(arch_name)
	if !ok {return {}, fmt.tprintf("no native backend for %s", arch_name)}
	blob: []u8
	blob, st, err = build(path, arch)
	if err != "" {return}
	if werr := os.write_entire_file(out, blob); werr != nil {
		return st, fmt.tprintf("cannot write %s: %v", out, werr)
	}
	return
}

@(private = "file")
get :: proc(b: []u8, o: u32) -> u32 {
	v, _ := endian.get_u32(b[o:], .Little)
	return v
}

@(private = "file")
put :: proc(b: []u8, o, v: u32) {
	endian.put_u32(b[o:], .Little, v)
}

@(private = "file")
fits :: proc(b: []u8, off, n: u32) -> bool {
	return u64(off) + u64(n) <= u64(len(b))
}

@(private = "file")
in_text :: proc(m: ^Module, a: u32) -> bool {
	return m.text_lo <= a && a < m.text_hi && a & 3 == 0
}

// Places the IRX in file at base: its image relocated, its pointers into its
// own text and its library tables noted. size is what it takes in memory.
@(private = "file")
load :: proc(file: []u8, path: string, base: u32) -> (m: Module, size: u32, err: string) {
	SHT_PROGBITS :: 1
	SHT_REL :: 9
	if len(file) < 52 || string(file[:4]) != "\x7fELF" || get(file, 16) != 0x0008ff80 {
		return m, 0, "not an IOP module"
	}
	phoff, shoff := get(file, 28), get(file, 32)
	shnum := get(file, 48) & 0xffff
	if !fits(file, phoff, 64) || !fits(file, shoff, shnum * 40) {return m, 0, "truncated"}
	info, off := get(file, phoff + 4), get(file, phoff + 32 + 4)
	file_size, mem_size := get(file, phoff + 32 + 16), get(file, phoff + 32 + 20)
	if !fits(file, info, 26) || !fits(file, off, file_size) || mem_size > IOP_RAM {return m, 0, "truncated"}
	sizes := u64(get(file, info + 12)) + u64(get(file, info + 16)) + u64(get(file, info + 20))
	if sizes > IOP_RAM || u64(file_size) > sizes {return m, 0, "bad module sizes"}
	size = max(u32(sizes), mem_size)
	m = {
		path    = path,
		img     = slice.clone(file[off:][:file_size]),
		base    = base,
		entry   = base + get(file, info + 4),
	}
	// The code: the executable section, without the read-only data the
	// module info counts as text.
	for s in 0 ..< shnum {
		h := shoff + 40 * s
		if get(file, h + 4) == SHT_PROGBITS && get(file, h + 8) & mips.SHF_EXEC != 0 {
			if m.text_hi != 0 {return m, 0, "more than one code section"}
			m.text_lo = base + get(file, h + 12)
			m.text_hi = m.text_lo + get(file, h + 20)
		}
	}
	if m.text_hi == 0 || m.text_hi - base > u32(len(m.img)) {return m, 0, "no code section"}
	for s in 0 ..< shnum {
		h := shoff + 40 * s
		if get(file, h + 4) != SHT_REL {continue}
		o, n := get(file, h + 16), get(file, h + 20)
		if !fits(file, o, n) || n % 8 != 0 {return m, 0, "truncated relocations"}
		if !relocate(&m, file[o:][:n]) {return m, 0, "a relocation this build does not know"}
	}
	m.calls[m.entry] = {}
	find_tables(&m)
	return
}

// One relocation section applied to m's image, as ps2/iop irx_relocate does.
@(private = "file")
relocate :: proc(m: ^Module, rel: []u8) -> bool {
	R_NONE, R_32, R_26, R_HI16, R_LO16, R_GPREL16 :: 0, 2, 4, 5, 6, 7
	note :: proc(m: ^Module, a: u32) {
		if in_text(m, a) {m.refs[a] = {}}
	}
	his: [dynamic]u32
	defer delete(his)
	for r := u32(0); r < u32(len(rel)); r += 8 {
		at, t := get(rel, r), get(rel, r + 4) & 0xff
		if t == R_NONE || t == R_GPREL16 {continue}
		if at & 3 != 0 || !fits(m.img, at, 4) {return false}
		w := get(m.img, at)
		switch t {
		case R_32:
			w += m.base
			note(m, w)
		case R_26:
			a := (w & 0x3ffffff) << 2 + m.base
			w = w & 0xfc000000 | a >> 2 & 0x3ffffff
			if w >> 26 == 3 && in_text(m, a) {m.calls[a] = {}}
		case R_HI16:
			append(&his, at)
			continue
		case R_LO16:
			lo := u32(i32(i16(w & 0xffff)))
			for hi in his {
				hw := get(m.img, hi)
				a := hw << 16 + lo + m.base
				put(m.img, hi, hw & 0xffff0000 | (a + 0x8000) >> 16 & 0xffff)
				note(m, a)
			}
			clear(&his)
			w = w & 0xffff0000 | (lo + m.base) & 0xffff
		case:
			return false
		}
		put(m.img, at, w)
	}
	return len(his) == 0
}

// The library tables in m's text, by the rules of ps2/iop irx_tables, and the
// exported functions among its certain entries.
@(private = "file")
find_tables :: proc(m: ^Module) {
	IMPORT :: 0x41e00000
	EXPORT :: 0x41c00000
	word :: proc(m: ^Module, a: u32) -> u32 {return get(m.img, a - m.base)}
	scan: for a := m.text_lo; a + 20 <= m.text_hi; a += 4 {
		magic := word(m, a)
		if magic != IMPORT && magic != EXPORT || word(m, a + 4) != 0 {continue}
		t := Table {
			at      = a,
			imports = magic == IMPORT,
			version = word(m, a + 8) & 0xffff,
			name    = strings.truncate_to_byte(string(m.img[a + 12 - m.base:][:8]), 0),
		}
		if t.name == "" || t.version >> 8 == 0 || t.version >> 8 > 15 {continue}
		p := a + 20
		for {
			if p + (t.imports ? 8 : 4) > m.text_hi {continue scan}
			w := word(m, p)
			if t.imports {
				if w == 0 && word(m, p + 4) == 0 {break}
				if w != 0x03e00008 || word(m, p + 4) >> 16 != 0x2400 {continue scan}
				p += 8
			} else {
				if w == 0 {break}
				if !in_text(m, w) {continue scan}
				p += 4
			}
			t.count += 1
		}
		t.end = p + (t.imports ? 8 : 4)
		if !t.imports {
			for k in 0 ..< t.count {m.calls[word(m, a + 20 + 4 * k)] = {}}
		}
		append(&m.tables, t)
	}
}

// Patches m's import stubs for libraries the other modules export to
// `j export; nop`, as the runtime links them, each a run of its own. A stub
// for one of Sony's libraries never runs: the runtime serves the call.
@(private = "file")
link :: proc(m: ^Module, mods: []Module, runs: ^[dynamic]r3000.Learned) -> (n: int) {
	for t in m.tables {
		if !t.imports {continue}
		find: for &x in mods {
			for e in x.tables {
				if e.imports || e.name != t.name || e.version >> 8 != t.version >> 8 {continue}
				for k in 0 ..< t.count {
					stub := t.at + 20 + 8 * k
					fno := get(m.img, stub + 4 - m.base) & 0xffff
					if fno >= e.count {continue}
					f := get(x.img, e.at + 20 + 4 * fno - x.base)
					put(m.img, stub - m.base, 0x08000000 | f >> 2 & 0x3ffffff)
					put(m.img, stub + 4 - m.base, 0)
					append(runs, run(m, stub, stub, stub + 8))
					n += 1
				}
				break find
			}
		}
	}
	return
}

@(private = "file")
run :: proc(m: ^Module, entry, lo, hi: u32) -> r3000.Learned {
	words := make([]u32, (hi - lo) / 4)
	for &w, k in words {w = get(m.img, lo + 4 * u32(k) - m.base)}
	return {entry = entry, lo = lo, words = words}
}

// m's functions, one run each, from the stretches of text between its
// library tables.
@(private = "file")
functions :: proc(m: ^Module, runs: ^[dynamic]r3000.Learned, st: ^Stats) {
	r := rules()
	img := mips.Image {
		base  = m.base,
		data  = m.img,
		entry = m.entry,
	}
	reached: mips.Set
	defer delete(reached)
	lo := m.text_lo
	for k in 0 ..= len(m.tables) {
		hi := k < len(m.tables) ? m.tables[k].at : m.text_hi
		if hi > lo {
			known, fixed: mips.Set
			for a in m.calls {
				if lo <= a && a < hi {known[a], fixed[a] = {}, {}}
			}
			// A pointer to a leaf has no prologue to know it by, but it
			// follows a return. Labels of a jump table can too: build_module
			// puts those back inside the function that branches past them.
			for a in m.refs {
				if lo <= a && a < hi && (a == lo || mips.terminator_before(r, img, a)) {known[a] = {}}
			}
			entries, calls, guessed := mips.module_entries(r, img, lo, hi, nil, m.refs, known)
			for a in calls {fixed[a] = {}}
			for f in mips.build_module(r, img, lo, hi, entries, nil, fixed, m.refs, guessed) {
				append(runs, run(m, f.entry, f.start, f.end))
				for a in f.insns {reached[a] = {}}
				// A jump through a register may go to any word of it.
				if f.computed {
					for a := f.start; a < f.end; a += 4 {reached[a] = {}}
				}
			}
			for a := lo; a < hi; a += 4 {
				if a not_in reached && get(m.img, a - m.base) != 0 {st.unreached += 1}
			}
		}
		if k < len(m.tables) {lo = m.tables[k].end}
	}
}
