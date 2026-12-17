// The game's sound, played by the port instead of by the sound modules its
// disc carries for the console's second processor.
//
// The game reaches its sound through four functions (iop_mdl): WP2Init and
// WP2Ctrl for streams, TapCtInit and TapCt for sample banks. start puts this
// package's own in their place, so no request leaves the main processor.
// stream.odin plays the streams and taps.odin the banks.
//
// Everything runs on one clock, the output sample: the emulated main clock
// counted at 48 kHz (sample_at). The mixer, the position the game judges
// by and the sound's start and stop all read it, so what the game is told is
// what is being mixed, and neither depends on the host. The host's queue to
// the sound device comes after the mix, as before: what is heard is later by
// its length (core.AUDIO_LATENCY_MS, the setting).
//
// PS_SOUND=old runs the disc's own sound modules instead, to compare with.
// Without it none of them is loaded. By default the sample banks play
// through this package's own mixer (mixer.odin) rather than the runtime's
// sound processor model; PS_MIXER=old uses that model.
package sound

import "core:fmt"
import "ps:core"
import "ps:core/disc"
import cpu "ps:ps2/cpu"
import host "ps:ps2/host"
import iop "ps:ps2/iop"
import kernel "ps:ps2/kernel"
import mem "ps:ps2/mem"

WP2_INIT :: 0x0013f4f8
WP2_CTRL :: 0x0013f580
TAPCT_INIT :: 0x0013f728
TAPCT :: 0x0013f7b0

RATE :: iop.MIX_RATE

// What the game can see or hear, saved and restored by snapshots.
@(private)
snd: struct {
	stream: Stream,
	taps:   Taps,
	mix:    Mixer, // the native mixer's voices and reverb (PS_MIXER=native)
	// The clock's sample the next mixed sample is, and the samples from there
	// on already rendered (catch_up), interleaved stereo.
	mixed:   u64,
	ahead:   [2 * AHEAD]i32,
	ahead_n: int,
}

// -define:NOSTREAM=true leaves the streams out of the mix (to compare the banks' sound alone).
NOSTREAM :: #config(NOSTREAM, false)

// The most samples a command renders ahead of the mix: two vblanks.
@(private)
AHEAD :: RATE / 30

@(private)
image: disc.Disc

// Whether the old path was asked for. A NATIVE_ONLY build has no IOP to run
// the sound modules on, and refuses it (start).
old :: proc() -> bool {
	when core.NATIVE_ONLY {return false}
	return core.env("SOUND") == "old"
}

// Put this package's functions in place of the game's. path is the disc
// image. Call it once the game's functions are registered; false when the
// image cannot be read.
start :: proc(path: string) -> bool {
	// NATIVE_ONLY (-define:NATIVE_ONLY=true): no IOP and no SPU2 model, so
	// the native mixer is the only sound.
	when core.NATIVE_ONLY {
		if core.env("SOUND") == "old" {
			fmt.eprintln("sound: this build plays sound only natively: PS_SOUND=old needs the IOP, which it does not have")
			return false
		}
		if core.env("MIXER") == "old" {
			fmt.eprintln("sound: this build plays sound only natively: PS_MIXER=old needs the SPU2 model, which it does not have")
			return false
		}
	}
	if old() {
		fmt.eprintln("sound: PS_SOUND=old, the disc's own sound modules play")
		return true
	}
	// Every module the game loads is either the runtime's own work or one of
	// its five sound modules: answer the loads, run none.
	iop.iop_irx = false
	image = disc.open(path, core.host_allocator) or_return
	core.snap_add(&snd)
	// The native mixer is the default (owner's listen, 2026-12-16).
	// PS_MIXER=old keeps the runtime's SPU2 model (spu.odin), except under
	// NATIVE_ONLY.
	if core.env("MIXER") != "old" {
		mixer_on = true
		snd.mix.master = {0x4000, 0x4000} // unity until the game sets it
		mixer_say()
	}
	host.port_mix = mix
	cpu.register(WP2_INIT, proc() {ret(1)})
	cpu.register(WP2_CTRL, proc() {ret(stream_call(arg(0), arg(1)))})
	cpu.register(TAPCT_INIT, proc() {ret(1)})
	cpu.register(TAPCT, proc() {ret(tap_call(arg(0), arg(1), arg(2)))})
	return true
}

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

// The clock: the output sample at cycle t of the main processor.
@(private)
sample_at :: proc(t: u64) -> u64 {
	return u64(u128(t) * RATE / cpu.EE_CLOCK)
}

// The main clock on the frame grid (kernel.frame_time): its cycles in the
// default build; in NATIVE_ONLY, which ends a frame where the game waits for
// the vblank, held at the frame's end while a late frame runs past it, so
// the position the game judges by stays with the 800.8 samples a vblank
// mixed.
@(private)
now :: proc() -> u64 {
	return sample_at(kernel.frame_time())
}

// Render up to now with the settings as they are, so a command about to
// change them takes effect at its own sample and not at the next mix.
@(private)
catch_up :: proc() {
	t := now()
	if t <= snd.mixed {return}
	n := int(min(t - snd.mixed, AHEAD))
	if n <= snd.ahead_n {return}
	out := snd.ahead[2 * snd.ahead_n:2 * n]
	for &x in out {x = 0}
	render(snd.mixed + u64(snd.ahead_n), out)
	snd.ahead_n = n
}

// Add the sound from clock sample `at` on to interleaved stereo.
@(private)
render :: proc(at: u64, out: []i32) {
	when !NOSTREAM {stream_render(at, out)}
	movie_render(out)
	if mixer_on {mixer_render(out)}
}

// The host's mix, once a vblank: the next samples of the clock. It asks for
// exactly a vblank's worth, so the two stay together; after a pause in the
// mixing (a state load) it goes on from now.
@(private)
mix :: proc(acc: []i32) {
	// The voices are mixed next, up to their own clock, which with no sound
	// module running only moves when told: left behind, it puts a note at the
	// wrong sample.
	spu_sync()
	n := len(acc) / 2
	t := now()
	if end := snd.mixed + u64(n); end + AHEAD < t || end > t + AHEAD {
		snd.mixed, snd.ahead_n = t - min(t, u64(n)), 0
	}
	stream_step()
	k := min(snd.ahead_n, n)
	for x, i in snd.ahead[:2 * k] {acc[i] += x}
	copy(snd.ahead[:], snd.ahead[2 * k:2 * snd.ahead_n])
	snd.ahead_n -= k
	if k < n {render(snd.mixed + u64(k), acc[2 * k:])}
	snd.mixed += u64(n)
}

// A volume register's value as a gain of 0x7fff about unity.
@(private)
level :: proc(v: u32) -> i32 {
	return i32(i16(u16(v)))
}

// Say once that the game made a call nothing here answers.
@(private)
unknown :: proc(name: string, cmd, a, b: u32) {
	@(static) said: [32]u32
	@(static) n: int
	for c in said[:n] {if c == cmd {return}}
	if n < len(said) {said[n] = cmd; n += 1}
	fmt.eprintfln("sound: %s(%04x, %08x, %08x) is not known", name, cmd, a, b)
}
