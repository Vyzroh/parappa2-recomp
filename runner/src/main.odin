// PaRappa2Runner — Clean, zero-game-data RecompLauncher runtime for PaRappa the Rapper 2 (SCUS-97167).
// Loads the locally generated {data}/Recomp/native.bin static recompilation blob.
// Built with ps-recomp (Odin + Vulkan + SDL2) and reverse-engineering references from parappadev/parappa2.
package main

import "core:os"
import render "../../render"
import sound "../../sound"
import sys "../../sys"
import video "../../video"
import "ps:ps2"
import host "ps:ps2/host"

TITLE :: "PaRappa the Rapper 2"

cfg: Runner_Config

main :: proc() {
	cfg = resolve_config()
	apply_runtime_settings(cfg)
	runner_log("booting ps2 runtime...")
	ps2.boot(
		{
			disc   = cfg.disc,
			title  = TITLE,
			native = cfg.native,
			learned = cfg.iop,
			learned_failed = iop_failed,
			cards  = cfg.cards,
			setup  = setup_hook,
			hooks  = sound_hook,
			vblank = vblank_hook,
			quit   = quit_hook,
		},
	)
	runner_log("ps2.boot failed or returned unexpectedly (exit 1)")
	close_runner_log()
	ach_shutdown()
	os.exit(1)
}

iop_failed :: proc() {
	runner_log("iop.bin could not be loaded: the sound modules run interpreted")
}

sound_hook :: proc() -> bool {
	if !cfg.sound {return true}
	if !sound.start(cfg.disc) {
		runner_log("FATAL(exit 1): cannot read the disc image for the sound")
		return false
	}
	if cfg.sys && !sys.start(cfg.disc) {
		runner_log("FATAL(exit 1): cannot read the disc image for the disc reads")
		return false
	}
	if cfg.video && !video.start(cfg.disc) {
		runner_log("FATAL(exit 1): cannot read the disc image for the movie")
		return false
	}
	if cfg.render && !render.start() {
		runner_log("FATAL(exit 1): the renderer could not start (invalid PS_RENDER setting, or this GPU lacks what it needs; see the lines above)")
		return false
	}
	return true
}

vblank_hook :: proc() {
	ach_frame()
	if cfg.render {
		render.vblank()
	}
}

quit_hook :: proc() {
	if line := host.session_summary(); line != "" {runner_log("%s", line)}
	if cfg.render {
		render.finish()
	}
	ach_shutdown()
}

setup_hook :: proc() -> bool {
	ach_init()
	// Before the window: whether the native renderer presents without the GS.
	if cfg.render && !render.setup() {
		runner_log("FATAL(exit 1): invalid PS_RENDER setting")
		return false
	}
	return true
}
