// The runtime's SPU2 model, which the banks play through with PS_MIXER=old
// (taps.odin), each proc the runtime's of the same name (ps2/iop/spu.odin).
// Its voices run on the IOP's clock, which with no sound module running
// moves only when told (spu_sync).
//
// A NATIVE_ONLY build (-define:NATIVE_ONLY=true) has no SPU2 model: start
// refuses PS_MIXER=old and PS_SOUND=old there, so none of these is called
// but spu_sync, which then has no clock to move.
package sound

import "ps:core"
import cpu "ps:ps2/cpu"
import iop "ps:ps2/iop"

// Brings the SPU2 model's clock up to the main processor's.
@(private)
spu_sync :: proc() {
	when !NATIVE_ONLY {iop.iop_sync(cpu.state.cycles)}
}

@(private = "file")
spu_none :: proc() -> ! {
	panic("sound: this native-only build has no SPU2 model (PS_MIXER=old)")
}

@(private)
spu_catch_up :: proc() {
	when NATIVE_ONLY {spu_none()} else {iop.spu_catch_up()}
}

@(private)
sd_init :: proc() {
	when NATIVE_ONLY {spu_none()} else {iop.sd_init()}
}

@(private)
sd_lib_init :: proc() {
	when NATIVE_ONLY {spu_none()} else {iop.sd_lib_init()}
}

@(private)
sd_core_param :: proc(id, value: u32) -> bool {
	when NATIVE_ONLY {spu_none()} else {return iop.sd_core_param(id, value)}
}

@(private)
spu_write :: proc(addr: u32, data: []u8) -> u32 {
	when NATIVE_ONLY {spu_none()} else {return iop.spu_write(addr, data)}
}

@(private)
spu_voice_on :: proc(core, voice: int, k: iop.Spu_Key) {
	when NATIVE_ONLY {spu_none()} else {iop.spu_voice_on(core, voice, k)}
}

@(private)
spu_voice_set :: proc(core, voice: int, pitch, voll, volr: u32) {
	when NATIVE_ONLY {spu_none()} else {iop.spu_voice_set(core, voice, pitch, voll, volr)}
}

@(private)
spu_voice_send :: proc(core, voice: int, on: bool) {
	when NATIVE_ONLY {spu_none()} else {iop.spu_voice_send(core, voice, on)}
}

@(private)
spu_voice_off :: proc(core, voice: int) {
	when NATIVE_ONLY {spu_none()} else {iop.spu_voice_off(core, voice)}
}

@(private)
spu_voice_status :: proc(core, voice: int) -> iop.Spu_Status {
	when NATIVE_ONLY {spu_none()} else {return iop.spu_voice_status(core, voice)}
}

@(private)
spu_effect :: proc(core: int, mode: u32, depth_l, depth_r: i16) -> bool {
	when NATIVE_ONLY {spu_none()} else {return iop.spu_effect(core, mode, depth_l, depth_r)}
}

@(private)
spu_effect_enable :: proc(core: int, on: bool) {
	when NATIVE_ONLY {spu_none()} else {iop.spu_effect_enable(core, on)}
}

@(private)
spu_master :: proc(core: int, l, r: u32) {
	when NATIVE_ONLY {spu_none()} else {iop.spu_master(core, l, r)}
}

// core.NATIVE_ONLY, which a `core` parameter would hide.
@(private = "file")
NATIVE_ONLY :: core.NATIVE_ONLY
