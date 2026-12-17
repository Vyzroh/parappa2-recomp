// The sample banks' voices, mixed here instead of through the runtime's
// sound processor model (the default; PS_MIXER=old keeps the model,
// taps.odin's iop.spu_* calls). Each bank's ADPCM is decoded once, when its
// header arrives, into 16-bit PCM; a note's voice plays that PCM at the
// pitch, volume and envelope the game's bank gives it, and every voice goes
// through the core's reverb, then the core's master volume, into the mix,
// on the sound's own clock (sample_at): render is called for each sample
// once, in order, by catch_up and mix.
//
// The maths is the sound processor's as the runtime models it, ported:
// the ADPCM filters, the gaussian interpolation (gauss.odin), the envelope's
// rate counter (PCSX2's ADSR.cpp, as the runtime's spu_rate_step counts it),
// and the PSX reverb (psx-spx's algorithm and presets, the runtime's
// reverb.odin). What is not the chip: no sound memory, no registers, no
// voices that run while silent; the API values (pitch 4.12 at 48 kHz, the
// bank's ADSR words, volumes of 0x3fff) are converted when a note starts.
package sound

import "core:fmt"
import "ps:core"

// Whether the native mixer plays the banks (unless PS_MIXER=old), set at start.
@(private)
mixer_on: bool

@(private)
MIX_VOICES :: 24
@(private = "file")
BLOCK :: 28 // samples in a 16-byte ADPCM block

@(private)
Env_Phase :: enum u8 {Off, Attack, Decay, Sustain, Release}

// A voice's envelope, from the bank's two ADSR words: each rate is 7 bits
// (shift in the high 5, step in the low 2), as the rate counter takes it.
@(private)
Env :: struct {
	attack:        u32,
	attack_exp:    bool,
	decay:         u32,
	sustain_level: i32, // 0 .. 0x8000
	sustain:       u32,
	sustain_down:  bool,
	sustain_exp:   bool,
	release:       u32,
	release_exp:   bool,
}

@(private)
Mix_Voice :: struct {
	phase:   Env_Phase,
	level:   i32, // 0 .. 0x7fff
	counter: u32,
	env:     Env,
	bank:    u32, // the decoded sample: its bank and byte offset there
	off:     u32,
	looping: bool, // in the repeated part
	idx:     u32, // the sample playing
	frac:    u32, // 4.12
	step:    u32, // 4.12, 0x1000 plays at 48 kHz
	last:    [3]i32, // the samples before idx, oldest first
	gain:    [2]i32, // left, right, 0x7fff about unity
}

@(private)
REVERB_MAX :: 0xc020

@(private)
Mixer :: struct {
	voice:  [MIX_VOICES]Mix_Voice,
	effect: bool, // the reverb runs
	mode:   u32, // 0 off, 1 .. 9 the presets
	ret:    [2]i32, // the reverb's return volume, 0x7fff about unity
	master: [2]i32, // 0x4000 is unity
	pos:    u32, // reverb work position
	last:   [2]i32, // previous half-rate output, for the upsample
	half:   u32, // which sample of the reverb's pair this is
	send:   [2][2]i32, // the pair's send
	out:    [2][2]i32, // the pair's return, played during the next pair
	work:   [REVERB_MAX]i16,
}

// A bank's samples as the game sent them, and what is decoded from them:
// host memory, rebuilt from the game's upload (not part of a snapshot).
@(private = "file")
bank_bytes: [4][dynamic]u8
@(private = "file")
Pcm :: struct {
	pcm:   []i16, // to the block with the end flag
	loop:  []i16, // from the last loop start to that end, as it plays again
	loops: bool,
}
@(private = "file")
decoded: map[[2]u32]Pcm

// Take a bank's samples (TapCt 0x8030); what was decoded from the last ones
// goes.
@(private)
mixer_bank :: proc(k: u32, data: []u8) {
	for key, p in decoded {
		if key[0] == k {
			delete(p.pcm, core.host_allocator)
			delete(p.loop, core.host_allocator)
			delete_key(&decoded, key)
		}
	}
	if bank_bytes[k] == nil {bank_bytes[k] = make([dynamic]u8, core.host_allocator)}
	resize(&bank_bytes[k], len(data))
	copy(bank_bytes[k][:], data)
}

// Decode the sample at byte `off` of bank k, once.
@(private)
mixer_decode :: proc(k, off: u32) {
	if decoded == nil {decoded = make(map[[2]u32]Pcm, core.host_allocator)}
	key := [2]u32{k, off}
	if key in decoded {return}
	d := bank_bytes[k][:]
	F := [5][2]i32{{0, 0}, {60, 0}, {115, -52}, {98, -55}, {122, -60}}
	hist: [2]i32
	block :: proc(b: []u8, hist: ^[2]i32, out: ^[dynamic]i16, F: [5][2]i32) {
		shift := u32(b[0] & 15)
		f := min(int(b[0] >> 4), 4)
		for n in 0 ..< BLOCK {
			nib := (b[2 + n / 2] >> (u32(n & 1) * 4)) & 15
			s := i32(i16(u16(nib) << 12)) >> shift
			s += (hist[0] * F[f][0] + hist[1] * F[f][1] + 32) >> 6
			s = clamp(s, -32768, 32767)
			hist[1], hist[0] = hist[0], s
			append(out, i16(s))
		}
	}
	out := make([dynamic]i16, core.host_allocator)
	loop_at := off
	end := off
	loops := false
	for b := off; int(b) + 16 <= len(d); b += 16 {
		flags := d[b + 1]
		if flags & 4 != 0 {loop_at = b}
		block(d[b:][:16], &hist, &out, F)
		end = b
		if flags & 1 != 0 {
			loops = flags & 2 != 0
			break
		}
	}
	p := Pcm{pcm = out[:], loops = loops}
	if loops {
		again := make([dynamic]i16, core.host_allocator)
		for b := loop_at; b <= end; b += 16 {block(d[b:][:16], &hist, &again, F)}
		p.loop = again[:]
	}
	decoded[{k, off}] = p
}

// The envelope from a bank's ADSR words (the sound processor's ADSR1 and
// ADSR2 layout).
@(private)
env_from :: proc(adsr1, adsr2: u32) -> Env {
	return {
		attack = (adsr1 >> 8) & 0x7f,
		attack_exp = adsr1 & 0x8000 != 0,
		decay = ((adsr1 >> 4) & 15) << 2,
		sustain_level = i32((adsr1 & 15) + 1) * 0x800,
		sustain = (adsr2 >> 6) & 0x7f,
		sustain_down = adsr2 & 0x4000 != 0,
		sustain_exp = adsr2 & 0x8000 != 0,
		release = (adsr2 & 31) << 2,
		release_exp = adsr2 & 0x20 != 0,
	}
}

// Start voice v on sample `off` of bank k: step 4.12 (0x1000 is 48 kHz),
// gains of 0x7fff.
@(private)
mixer_on_voice :: proc(v: int, k, off, step: u32, gain: [2]i32, env: Env) {
	mixer_decode(k, off)
	snd.mix.voice[v] = {
		phase = .Attack,
		env   = env,
		bank  = k,
		off   = off,
		step  = min(step, 0x3fff),
		gain  = gain,
	}
}

@(private)
mixer_set_voice :: proc(v: int, step: u32, gain: [2]i32) {
	snd.mix.voice[v].step = min(step, 0x3fff)
	snd.mix.voice[v].gain = gain
}

@(private)
mixer_off_voice :: proc(v: int) {
	x := &snd.mix.voice[v]
	if x.phase != .Off {x.phase, x.counter = .Release, 0}
}

@(private)
mixer_playing :: proc(v: int) -> bool {return snd.mix.voice[v].phase != .Off}

// The sound driver's setup: every voice silent, the reverb off.
@(private)
mixer_reset :: proc() {
	m := &snd.mix
	m.voice = {}
	m.effect = false
}

// The reverb: preset 1 .. 9 (0 off) at return volume `depth` (0x7fff about
// unity), its work area cleared when asked. False for a preset not known.
@(private)
mixer_reverb :: proc(mode: u32, depth: i32, clear: bool) -> bool {
	if mode > 9 {return false}
	m := &snd.mix
	if clear {
		m.work = {}
		m.pos, m.last, m.half, m.send, m.out = 0, {}, 0, {}, {}
	}
	m.mode = mode
	m.ret = {depth, depth}
	m.effect = true
	return true
}

// One sample of the rate counter of a level stepping at `rate` (PCSX2's
// ADSR.cpp, as the runtime counts it).
@(private = "file")
rate_step :: proc(level: ^i32, counter: ^u32, rate: u32, decrease, exponential: bool) {
	shift := rate >> 2
	inc := u32(0x8000) >> (max(shift, 11) - 11)
	if exponential && !decrease && level^ > 0x6000 {inc >>= 2}
	inc = max(inc, 1)
	counter^ += inc
	if counter^ < 0x8000 {return}
	counter^ = 0
	step := i32(rate & 3)
	delta := (decrease ? step - 8 : 7 - step) << (11 - min(shift, 11))
	if exponential && decrease {delta = i32(i16((delta * level^) >> 15))}
	level^ = clamp(level^ + delta, 0, 0x7fff)
}

@(private = "file")
envelope :: proc(v: ^Mix_Voice) {
	e := &v.env
	switch v.phase {
	case .Attack:
		rate_step(&v.level, &v.counter, e.attack, false, e.attack_exp)
		if v.level >= 0x7fff {v.phase = .Decay}
	case .Decay:
		rate_step(&v.level, &v.counter, e.decay, true, true)
		if v.level <= e.sustain_level {v.phase = .Sustain}
	case .Sustain:
		rate_step(&v.level, &v.counter, e.sustain, e.sustain_down, e.sustain_exp)
		if v.level == 0 {v.phase = .Off}
	case .Release:
		rate_step(&v.level, &v.counter, e.release, true, e.release_exp)
		if v.level == 0 {v.phase = .Off}
	case .Off:
	}
}

// One sample of a voice, then on by its step; past the end it repeats the
// loop or stops.
@(private = "file")
voice_sample :: proc(v: ^Mix_Voice, p: ^Pcm) -> i32 {
	cur := v.looping ? p.loop : p.pcm
	at :: #force_inline proc(cur: []i16, i: u32) -> i32 {return int(i) < len(cur) ? i32(cur[i]) : 0}
	s := gauss(v.last[0], v.last[1], v.last[2], at(cur, v.idx), v.frac >> 4)
	v.frac += v.step
	for v.frac >= 0x1000 {
		v.frac -= 0x1000
		v.last = {v.last[1], v.last[2], at(cur, v.idx)}
		v.idx += 1
		if int(v.idx) < len(cur) {continue}
		v.idx = 0
		if !p.loops || len(p.loop) == 0 {
			v.phase, v.level = .Off, 0
			break
		}
		v.looping = true
		cur = p.loop
	}
	return s
}

// Add the voices, their reverb and the master volume to interleaved stereo.
@(private)
mixer_render :: proc(out: []i32) {
	m := &snd.mix
	wet := m.effect && m.mode != 0
	for n := 0; n + 1 < len(out); n += 2 {
		acc, send: [2]i32
		for &v in m.voice {
			if v.phase == .Off {continue}
			p, ok := &decoded[{v.bank, v.off}]
			if !ok {
				v.phase = .Off
				continue
			}
			s := voice_sample(&v, p)
			if v.phase == .Off {continue}
			envelope(&v)
			s = s * v.level >> 15
			l, r := s * v.gain[0] >> 15, s * v.gain[1] >> 15
			acc += {l, r}
			send += {l, r}
		}
		if wet {
			acc += m.out[m.half]
			m.send[m.half] = send
			m.half ~= 1
			if m.half == 0 {reverb_pair(m)}
		}
		for side in 0 ..< 2 {
			out[n + side] += i32(clamp(i64(acc[side]) * i64(m.master[side]) >> 14, -32768, 32767))
		}
	}
}

@(private = "file")
REVERB_PRESETS := [9][32]u16 {
	{0x007d, 0x005b, 0x6d80, 0x54b8, 0xbed0, 0x0000, 0x0000, 0xba80, 0x5800, 0x5300, 0x04d6, 0x0333, 0x03f0, 0x0227, 0x0374, 0x01ef, 0x0334, 0x01b5, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x01b4, 0x0136, 0x00b8, 0x005c, 0x8000, 0x8000},
	{0x0033, 0x0025, 0x70f0, 0x4fa8, 0xbce0, 0x4410, 0xc0f0, 0x9c00, 0x5280, 0x4ec0, 0x03e4, 0x031b, 0x03a4, 0x02af, 0x0372, 0x0266, 0x031c, 0x025d, 0x025c, 0x018e, 0x022f, 0x0135, 0x01d2, 0x00b7, 0x018f, 0x00b5, 0x00b4, 0x0080, 0x004c, 0x0026, 0x8000, 0x8000},
	{0x00b1, 0x007f, 0x70f0, 0x4fa8, 0xbce0, 0x4510, 0xbef0, 0xb4c0, 0x5280, 0x4ec0, 0x0904, 0x076b, 0x0824, 0x065f, 0x07a2, 0x0616, 0x076c, 0x05ed, 0x05ec, 0x042e, 0x050f, 0x0305, 0x0462, 0x02b7, 0x042f, 0x0265, 0x0264, 0x01b2, 0x0100, 0x0080, 0x8000, 0x8000},
	{0x00e3, 0x00a9, 0x6f60, 0x4fa8, 0xbce0, 0x4510, 0xbef0, 0xa680, 0x5680, 0x52c0, 0x0dfb, 0x0b58, 0x0d09, 0x0a3c, 0x0bd9, 0x0973, 0x0b59, 0x08da, 0x08d9, 0x05e9, 0x07ec, 0x04b0, 0x06ef, 0x03d2, 0x05ea, 0x031d, 0x031c, 0x0238, 0x0154, 0x00aa, 0x8000, 0x8000},
	{0x01a5, 0x0139, 0x6000, 0x5000, 0x4c00, 0xb800, 0xbc00, 0xc000, 0x6000, 0x5c00, 0x15ba, 0x11bb, 0x14c2, 0x10bd, 0x11bc, 0x0dc1, 0x11c0, 0x0dc3, 0x0dc0, 0x09c1, 0x0bc4, 0x07c1, 0x0a00, 0x06cd, 0x09c2, 0x05c1, 0x05c0, 0x041a, 0x0274, 0x013a, 0x8000, 0x8000},
	{0x033d, 0x0231, 0x7e00, 0x5000, 0xb400, 0xb000, 0x4c00, 0xb000, 0x6000, 0x5400, 0x1ed6, 0x1a31, 0x1d14, 0x183b, 0x1bc2, 0x16b2, 0x1a32, 0x15ef, 0x15ee, 0x1055, 0x1334, 0x0f2d, 0x11f6, 0x0c5d, 0x1056, 0x0ae1, 0x0ae0, 0x07a2, 0x0464, 0x0232, 0x8000, 0x8000},
	{0x0001, 0x0001, 0x7fff, 0x7fff, 0x0000, 0x0000, 0x0000, 0x8100, 0x0000, 0x0000, 0x1fff, 0x0fff, 0x1005, 0x0005, 0x0000, 0x0000, 0x1005, 0x0005, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x1004, 0x1002, 0x0004, 0x0002, 0x8000, 0x8000},
	{0x0001, 0x0001, 0x7fff, 0x7fff, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x1fff, 0x0fff, 0x1005, 0x0005, 0x0000, 0x0000, 0x1005, 0x0005, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x0000, 0x1004, 0x1002, 0x0004, 0x0002, 0x8000, 0x8000},
	{0x0017, 0x0013, 0x70f0, 0x4fa8, 0xbce0, 0x4510, 0xbef0, 0x8500, 0x5f80, 0x54c0, 0x0371, 0x02af, 0x02e5, 0x01df, 0x02b0, 0x01d7, 0x0358, 0x026a, 0x01d6, 0x011e, 0x012d, 0x00b1, 0x011f, 0x0059, 0x01a0, 0x00e3, 0x0058, 0x0040, 0x0028, 0x0014, 0x8000, 0x8000},
}

// Work area per preset, in samples at the reverb's 24 kHz.
@(private = "file")
REVERB_WORK := [9]u32{0x1360, 0xfa0, 0x2420, 0x37f0, 0x56f0, 0x7b60, 0xc020, 0xc020, 0x1e00}

// The reverb at half the output rate over a pair of send samples (psx-spx's
// algorithm, as the runtime's reverb_mix runs it); its return for the pair,
// the midpoint and then the new sample, plays over the next pair.
@(private = "file")
reverb_pair :: proc(m: ^Mixer) {
	r := &REVERB_PRESETS[m.mode - 1]
	size := REVERB_WORK[m.mode - 1]
	vol :: #force_inline proc(r: ^[32]u16, i: int) -> i32 {return i32(i16(r[i]))}
	at :: #force_inline proc(m: ^Mixer, r: ^[32]u16, i: int, d: i32, size: u32) -> ^i16 {
		return &m.work[(i32(m.pos) + i32(r[i]) * 4 + d) %% i32(size)]
	}
	sat :: #force_inline proc(x: i32) -> i16 {return i16(clamp(x, -32768, 32767))}
	rd :: #force_inline proc(p: ^i16) -> i32 {return i32(p^)}
	viir, vwall := vol(r, 2), vol(r, 7)
	vapf1, vapf2 := vol(r, 8), vol(r, 9)
	dapf1, dapf2 := i32(r[0]) * 4, i32(r[1]) * 4
	lin := i32(sat((m.send[0][0] + m.send[1][0]) / 2)) * vol(r, 30) >> 15
	rin := i32(sat((m.send[0][1] + m.send[1][1]) / 2)) * vol(r, 31) >> 15
	refl :: #force_inline proc(m: ^Mixer, r: ^[32]u16, s, d: int, x, viir, vwall: i32, size: u32) -> i16 {
		prev := rd(at(m, r, s, -1, size))
		return sat(((x + rd(at(m, r, d, 0, size)) * vwall >> 15) - prev) * viir >> 15 + prev)
	}
	at(m, r, 10, 0, size)^ = refl(m, r, 10, 16, lin, viir, vwall, size)
	at(m, r, 11, 0, size)^ = refl(m, r, 11, 17, rin, viir, vwall, size)
	at(m, r, 18, 0, size)^ = refl(m, r, 18, 25, lin, viir, vwall, size)
	at(m, r, 19, 0, size)^ = refl(m, r, 19, 24, rin, viir, vwall, size)
	lout := (vol(r, 3) * rd(at(m, r, 12, 0, size)) + vol(r, 4) * rd(at(m, r, 14, 0, size)) +
		vol(r, 5) * rd(at(m, r, 20, 0, size)) + vol(r, 6) * rd(at(m, r, 22, 0, size))) >> 15
	rout := (vol(r, 3) * rd(at(m, r, 13, 0, size)) + vol(r, 4) * rd(at(m, r, 15, 0, size)) +
		vol(r, 5) * rd(at(m, r, 21, 0, size)) + vol(r, 6) * rd(at(m, r, 23, 0, size))) >> 15
	apf :: #force_inline proc(m: ^Mixer, r: ^[32]u16, s: int, x, d, v: i32, size: u32) -> i32 {
		t := rd(at(m, r, s, -d, size))
		y := sat(x - (v * t >> 15))
		at(m, r, s, 0, size)^ = y
		return i32(y) * v >> 15 + t
	}
	lout = apf(m, r, 26, lout, dapf1, vapf1, size)
	rout = apf(m, r, 27, rout, dapf1, vapf1, size)
	lout = apf(m, r, 28, lout, dapf2, vapf2, size)
	rout = apf(m, r, 29, rout, dapf2, vapf2, size)
	lout = i32(sat(lout)) * m.ret[0] >> 15
	rout = i32(sat(rout)) * m.ret[1] >> 15
	m.pos = (m.pos + 1) % size
	m.out = {{(m.last[0] + lout) / 2, (m.last[1] + rout) / 2}, {lout, rout}}
	m.last = {lout, rout}
}

// Say once which mixer plays the banks.
@(private)
mixer_say :: proc() {
	fmt.eprintln("sound: native mixer, the banks play through the port's own mixer (PS_MIXER=old for the SPU2 model)")
}
