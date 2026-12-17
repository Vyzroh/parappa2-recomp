// Sample banks: the taps, voices and effects the game triggers.
//
// A bank is a block of ADPCM samples and a header that says which plays on
// which key of which program, at what rate, volume and pan. The game has four
// banks, and plays a note by bank, program and key under an id of its own, 0
// to 15; a new note on an id ends the one before. By default the samples play
// through mixer.odin, and none of the runtime's sound processor is used. With
// PS_MIXER=old they play through the runtime's voices (iop.spu_voice_on): its
// ADPCM, interpolation, envelope and reverb, on core 0.
//
// The header's layout and the volume rule are worked out from the banks the
// game sends and from what its own sampler (Sony's MODHSYN) does with them.
// Its modulation, key and velocity curves and tuning are not done: no bank
// seen uses them, and bank_check says when one would.
package sound

import "core:fmt"
import "core:math"
import cpu "ps:ps2/cpu"

TAPLOG :: #config(TAPLOG, false)

@(private = "file")
BANKS :: 4
@(private = "file")
IDS :: 16
@(private = "file")
VOICES :: 24
@(private = "file")
HEADER_MAX :: 0x3000
@(private = "file")
CORE :: 0
// Samples one note may layer.
@(private = "file")
LAYERS :: 4

// The time a bank takes to arrive: the sound modules moved 8 KB every 4167
// microseconds, twice over (to their memory, then the sound memory), and the
// header in one go. Kept, as the game waits for it and what follows, a stage's
// start included, is timed from there. Setting the modules up took SETUP, with
// the first bank after it.
@(private = "file")
LOAD_STEP :: 4167 * cpu.EE_CLOCK / 1_000_000
@(private = "file")
LOAD_CHUNK :: 0x2000
@(private = "file")
SETUP :: 4_203_474 // cycles, measured

@(private)
Taps :: struct {
	bank:    [BANKS]Bank,
	note:    [IDS]Note,
	voices:  [VOICES]Voice_Use,
	order:   u64, // counts voices started
	loading: u64, // banks are arriving until this cycle
	mode:    u32, // reverb
	depth:   u32,
}

@(private = "file")
Bank :: struct {
	at:     u32, // its samples in sound memory
	size:   u32, // of the header, 0 none
	header: [HEADER_MAX]u8,
}

// What an id plays, and the volume the game gave it.
@(private = "file")
Note :: struct {
	on:     bool,
	bank:   u32,
	volume: u32, // 0 to 127
	voices: [LAYERS]Part,
	n:      int,
}

@(private = "file")
Part :: struct {
	voice: int,
	order: u64, // the voice's when it started, so a voice taken over is left alone
	gain:  u32, // the sample's, of 0x3fff
	pan:   [2]u32, // of 0x80
	pitch: u32,
}

@(private = "file")
Voice_Use :: struct {
	order: u64,
}

// A command of the game's: TapCt(cmd, a, b). The low digit is a bank.
@(private)
tap_call :: proc(cmd, a, b: u32) -> u32 {
	t := &snd.taps
	k := cmd & 15
	k_ok := k < BANKS
	// What changes, changes at its own sample: the voices' clock is the sound
	// processor's, which nothing else moves once it runs no program.
	spu_sync()
	if mixer_on {catch_up()} else {spu_catch_up()}
	switch cmd & 0xfff0 {
	case 0x00: // set up
		t^ = {}
		t.loading = cpu.state.cycles + SETUP
		if mixer_on {
			mixer_reset()
			break
		}
		sd_init()
		sd_lib_init()
		for v in 0 ..< VOICES {spu_voice_send(CORE, v, true)}
	case 0x50: if k_ok {bank_close(k)}
	case 0x60: for i in u32(0) ..< BANKS {bank_close(i)}
	case 0x8010: if k_ok {t.bank[k].at = a}
	case 0x8020: // room for a header
		if k_ok {t.bank[k].size = 0}
	case 0x8030: // samples
		if !k_ok {break}
		notes_off(k)
		if mixer_on {mixer_bank(k, game_mem(a, b))} else {spu_write(t.bank[k].at, game_mem(a, b))}
		load_take(2 * ((b + LOAD_CHUNK - 1) / LOAD_CHUNK))
		return 0
	case 0x8040: // header
		if !k_ok {break}
		t.bank[k].size = u32(copy(t.bank[k].header[:], game_mem(a, b)))
		bank_check(k)
		if mixer_on {bank_decode(k)}
		load_take(1)
		return 0
	case 0x8070: return u32(cpu.state.cycles < t.loading)
	case 0x0120: t.loading = 0 // drop what has not arrived
	case 0x80, 0xa0: // the reverb's return volume, left << 16 | right, 0x7fff about unity
		if mixer_on {
			snd.mix.ret = {level(a >> 16), level(a)}
			break
		}
		sd_core_param(0x0b80 | CORE, a >> 16)
		sd_core_param(0x0c80 | CORE, a & 0xffff)
	case 0x90: // the master volume, left << 16 | right, 0x3fff about unity
		if mixer_on {
			snd.mix.master = {master_gain(a >> 16), master_gain(a & 0xffff)}
			break
		}
		spu_master(CORE, a >> 16, a & 0xffff)
	case 0xb0: // reverb: preset a (bit 8 clears it), return volume b
		fresh := t.mode != a ? u32(0x100) : 0
		t.mode, t.depth = a, b
		ok: bool
		if mixer_on {
			ok = mixer_reverb(a &~ 0x100, level(b), fresh != 0 || a & 0x100 != 0)
		} else {
			ok = spu_effect(CORE, a &~ 0x100 | fresh, i16(u16(b)), i16(u16(b)))
			spu_effect_enable(CORE, true)
		}
		if !ok {unknown("TapCt", cmd, a, b)}
	case 0xc0: // the sound driver's own setup
		if mixer_on {
			snd.mix.master = {master_gain(0x3fff), master_gain(0x3fff)}
			break
		}
		spu_master(CORE, 0x3fff, 0x3fff)
	case 0xd0: if k_ok && a < IDS {note_on(a, k, b & 0xff, b >> 8 & 0x7f)}
	case 0xe0: if a < IDS {note_off(a)}
	case 0xf0: if a < IDS {t.note[a].volume = b & 0x7f} // of the next note
	case 0x0130:
		if a < IDS && t.note[a].on {
			t.note[a].volume = min(b, 0x7f)
			note_volume(&t.note[a])
		}
	case 0x0100, 0x0110: // pause and go on: nothing, as in the sound modules
	case: unknown("TapCt", cmd, a, b)
	}
	return a
}

@(private = "file")
load_take :: proc(steps: u32) {
	t := &snd.taps
	t.loading = max(t.loading, cpu.state.cycles) + u64(steps) * LOAD_STEP
}

@(private = "file")
bank_close :: proc(k: u32) {
	notes_off(k)
	snd.taps.bank[k].size = 0
}

// End every note of a bank.
@(private = "file")
notes_off :: proc(k: u32) {
	for &n, id in snd.taps.note {
		if n.on && n.bank == k {
			note_off(u32(id))
			n.on = false
		}
	}
}

@(private = "file")
note_off :: proc(id: u32) {
	n := &snd.taps.note[id]
	for p in n.voices[:n.n] {
		if snd.taps.voices[p.voice].order != p.order {continue}
		if mixer_on {mixer_off_voice(p.voice)} else {spu_voice_off(CORE, p.voice)}
	}
	n.n = 0
}

// The header's chunk `tag` and the place of its entry i; 0 for none.
@(private = "file")
entry :: proc(h: []u8, tag: string, i: u32) -> u32 {
	for at := u32(0); int(at) + 16 <= len(h); {
		size := rd32(h, at + 8)
		if string(h[at + 4:][:4]) == tag {
			if i > rd32(h, at + 12) {return 0}
			x := rd32(h, at + 16 + 4 * i)
			return x == 0xffffffff || int(x) >= len(h) ? 0 : at + x
		}
		if size > u32(len(h)) {break}
		at += max(size, 16)
	}
	return 0
}

// The chunks' names as they are stored, last letter first.
@(private = "file")
RATES :: "igaV"
@(private = "file")
SAMPLES :: "lpmS"
@(private = "file")
SETS :: "tesS"
@(private = "file")
PROGRAMS :: "gorP"

@(private = "file")
rd8 :: proc(h: []u8, at: u32) -> u32 {
	return int(at) < len(h) ? u32(h[at]) : 0
}
@(private = "file")
rd16 :: proc(h: []u8, at: u32) -> u32 {
	return rd8(h, at) | rd8(h, at + 1) << 8
}
@(private = "file")
rd32 :: proc(h: []u8, at: u32) -> u32 {
	return rd16(h, at) | rd16(h, at + 2) << 16
}

// Play key `key` of a bank's program on an id.
@(private = "file")
note_on :: proc(id, k, program, key: u32) {
	t := &snd.taps
	note_off(id)
	n := &t.note[id]
	n.on, n.bank = true, k
	b := &t.bank[k]
	h := b.header[:b.size]
	prog := entry(h, PROGRAMS, program)
	if prog == 0 {return}
	for i in 0 ..< rd8(h, prog + 4) {
		split := prog + rd32(h, prog) + i * rd8(h, prog + 5)
		if key < rd8(h, split + 2) || key > rd8(h, split + 4) {continue}
		set := entry(h, SETS, rd16(h, split))
		if set == 0 {continue}
		for j in 0 ..< rd8(h, set + 3) {
			s := entry(h, SAMPLES, rd16(h, set + 4 + 2 * j))
			if s == 0 || n.n == LAYERS {continue}
			vag := entry(h, RATES, rd16(h, s))
			if vag == 0 {continue}
			n.voices[n.n] = part_on(k, b.at, h, prog, split, s, vag, key, n.volume)
			n.n += 1
		}
	}
}

// Start one sample of a note.
@(private = "file")
part_on :: proc(k, at: u32, h: []u8, prog, split, s, vag, key, volume: u32) -> (p: Part) {
	t := &snd.taps
	// The volumes of the program, the split, the sample and the velocity,
	// which is always full.
	p.gain = rd8(h, prog + 6) * rd8(h, split + 0x10) * rd8(h, s + 0x10) * 127 >> 14
	p.pan = pan(int(rd8(h, prog + 7)) + int(rd8(h, split + 0x11)) + int(rd8(h, s + 0x0d)) - 0x80)
	p.pitch = rd16(h, vag + 4) * 0x1000 / RATE
	if base := rd8(h, s + 0x0b); base != key {
		p.pitch = u32(math.round(f64(p.pitch) * math.pow(2, (f64(key) - f64(base)) / 12)))
	}
	// A free voice, or the oldest.
	p.voice = 0
	for v in 0 ..< VOICES {
		if !(mixer_on ? mixer_playing(v) : spu_voice_status(CORE, v).on) {
			p.voice = v
			break
		}
		if t.voices[v].order < t.voices[p.voice].order {p.voice = v}
	}
	t.order += 1
	p.order = t.order
	t.voices[p.voice].order = p.order
	l, r := part_volume(p, volume)
	if TAPLOG {fmt.eprintfln("TAPON %d voice %d", now(), p.voice)}
	if mixer_on {
		mixer_on_voice(p.voice, k, rd32(h, vag), p.pitch, {i32(l) * 2, i32(r) * 2}, env_from(rd16(h, s + 0x12), rd16(h, s + 0x14)))
		return
	}
	spu_voice_on(CORE, p.voice, {
		ssa   = at + rd32(h, vag),
		pitch = p.pitch,
		voll  = l,
		volr  = r,
		adsr1 = rd16(h, s + 0x12),
		adsr2 = rd16(h, s + 0x14),
	})
	return
}

// A pan of 0 to 127 as left and right gains of 0x80: the side it leans to
// stays full, and the other falls off evenly.
@(private = "file")
pan :: proc(x: int) -> [2]u32 {
	d := clamp(clamp(x, 0, 127) - 64, -63, 63)
	fall := u32((63 - abs(d)) * 0x80 / 63)
	return d > 0 ? {fall, 0x80} : {0x80, fall}
}

// The voice's volume registers, 0x3fff full, for an id's volume; 127 counts
// as 128.
@(private = "file")
part_volume :: proc(p: Part, volume: u32) -> (l, r: u32) {
	v := (volume == 127 ? 128 : volume) * p.gain >> 7
	return min(v * p.pan[0] >> 7, 0x3fff), min(v * p.pan[1] >> 7, 0x3fff)
}

@(private = "file")
note_volume :: proc(n: ^Note) {
	for p in n.voices[:n.n] {
		if snd.taps.voices[p.voice].order != p.order {continue}
		l, r := part_volume(p, n.volume)
		if mixer_on {mixer_set_voice(p.voice, p.pitch, {i32(l) * 2, i32(r) * 2})} else {spu_voice_set(CORE, p.voice, p.pitch, l, r)}
	}
}

// Decode every sample a bank's header names (the native mixer).
@(private = "file")
bank_decode :: proc(k: u32) {
	h := snd.taps.bank[k].header[:snd.taps.bank[k].size]
	for at := u32(0); int(at) + 16 <= len(h); {
		size := rd32(h, at + 8)
		if string(h[at + 4:][:4]) == RATES {
			for i in u32(0) ..= rd32(h, at + 12) {
				if vag := entry(h, RATES, i); vag != 0 {mixer_decode(k, rd32(h, vag))}
			}
			return
		}
		if size > u32(len(h)) {break}
		at += max(size, 16)
	}
}

// A master volume as the game gives it (0x3fff about unity, bit 15 a sweep,
// taken at full) as a gain of 0x4000.
@(private = "file")
master_gain :: proc(v: u32) -> i32 {
	if v & 0x8000 != 0 {return 0x3fff}
	return i32(i16(u16(v << 1))) >> 1
}

// Say what a bank asks for that is not done here: every byte of its samples
// and splits but the ones read above must be as in the banks this was made
// from.
@(private = "file")
bank_check :: proc(k: u32) {
	SAMPLE := [42]i16 {
		-1, -1, 0x01, 0x40, 0x7f, 0x00, 0x01, 0x00, 0x00, 0x01, 0x00, -1, 0x00, -1,
		0x00, 0x0a, -1, 0xff, -1, -1, -1, -1, 0x00, 0x3c, 0x00, 0x3c, 0x00, 0x3c,
		0x00, 0x3c, 0x00, 0x3c, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x3f,
	}
	SPLIT := [20]i16 {
		-1, -1, -1, 0x3c, -1, -1, 0x00, 0x01, 0x00, 0x01, 0x00, 0x3c, 0x00, 0x3c, 0x00, 0x3c, -1, -1, 0x00, 0x00,
	}
	h := snd.taps.bank[k].header[:snd.taps.bank[k].size]
	if entry(h, PROGRAMS, 0) == 0 && entry(h, SAMPLES, 0) == 0 {
		fmt.eprintfln("sound: bank %d's header (%d bytes) is not one known", k, len(h))
		return
	}
	for i in u32(0) ..< 0x100 {
		if s := entry(h, SAMPLES, i); s != 0 {
			for want, j in SAMPLE {
				if got := rd8(h, s + u32(j)); want >= 0 && got != u32(want) {
					fmt.eprintfln("sound: bank %d sample %d: byte %d is %02x, not %02x: not handled", k, i, j, got, want)
				}
			}
		}
		if p := entry(h, PROGRAMS, i); p != 0 {
			for n in 0 ..< rd8(h, p + 4) {
				for want, j in SPLIT {
					if got := rd8(h, p + rd32(h, p) + n * rd8(h, p + 5) + u32(j)); want >= 0 && got != u32(want) {
						fmt.eprintfln("sound: bank %d program %d split %d: byte %d is %02x, not %02x: not handled", k, i, n, j, got, want)
					}
				}
			}
		}
	}
}
