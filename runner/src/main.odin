// PaRappa2Runner — Clean, zero-game-data RecompLauncher runtime for PaRappa the Rapper 2 (SCUS-97167).
// Loads the locally generated {data}/Recomp/native.bin static recompilation blob.
// Built with ps-recomp (Odin + Vulkan + SDL2) and reverse-engineering references from parappadev/parappa2.
package main

import "core:os"
import "ps:ps2"

TITLE :: "PaRappa the Rapper 2"

main :: proc() {
	cfg := resolve_config()
	apply_runtime_settings(cfg)
	runner_log("booting ps2 runtime...")
	ps2.boot(
		{
			disc   = cfg.disc,
			title  = TITLE,
			native = cfg.native,
			cards  = cfg.cards,
			setup  = setup_hook,
			vblank = ach_frame,
			quit   = ach_shutdown,
		},
	)
	runner_log("ps2.boot failed or returned unexpectedly (exit 1)")
	close_runner_log()
	ach_shutdown()
	os.exit(1)
}

setup_hook :: proc() -> bool {
	ach_init()
	return true
}
