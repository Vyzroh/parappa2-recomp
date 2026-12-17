// PaRappa the Rapper 2 (USA, SCUS-97167) — Static PC Port
// Built with ps-recomp (Odin) and reverse-engineering references from parappadev/parappa2.
package main

import "core:os"
import render "../../render"
import sound "../../sound"
import sys "../../sys"
import video "../../video"
import "ps:ps2"
import "rec"

TITLE :: "PaRappa the Rapper 2"

disc: string

main :: proc() {
	l := local_read()
	disc = l.image
	settings_apply_port(l)
	ps2.boot(
		{
			disc = l.image,
			title = TITLE,
			cards = l.cards,
			learned = sound.old() ? l.iop : "", // the sound modules' code
			setup = render.setup, // before the window: whether the GS presents
			hooks = hooks,
			vblank = vblank_hook,
			quit = render.finish,
		},
	)
	os.exit(1)
}

hooks :: proc() -> bool {
	rec.register_all()
	sound.start(disc) or_return
	sys.start(disc) or_return
	video.start(disc) or_return
	render.start() or_return
	sys_log_start() or_return
	poke_start() or_return
	autoplay_start() or_return
	hitch_start() or_return
	gscensus_start() or_return
	p6stub_start() or_return
	return sound_log_start()
}

vblank_hook :: proc() {
	gscensus_vblank()
	render.vblank()
}
