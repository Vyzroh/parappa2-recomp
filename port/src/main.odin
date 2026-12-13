// PaRappa the Rapper 2 (USA, SCUS-97167) — Static PC Port
// Built with ps-recomp (Odin) and reverse-engineering references from parappadev/parappa2.
package main

import "core:os"
import "ps:ps2"
import "rec"

TITLE :: "PaRappa the Rapper 2"

main :: proc() {
	l := local_read()
	settings_apply_port(l)
	ps2.boot(
		{
			disc = l.image,
			title = TITLE,
			cards = l.cards,
			hooks = hooks,
		},
	)
	os.exit(1)
}

hooks :: proc() -> bool {
	rec.register_all()
	return true
}
