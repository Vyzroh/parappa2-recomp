// PaRappa2Runner — Clean, zero-game-data RecompLauncher runtime for PaRappa the Rapper 2 (SCUS-97167).
// Loads the locally generated {data}/Recomp/native.bin static recompilation blob.
// Built with ps-recomp (Odin + Vulkan + SDL2) and reverse-engineering references from parappadev/parappa2.
package main

import "core:strings"
import "core:time"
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
	ach_shutdown()
	fatal(1, "The game could not start.\n\nThe most likely cause is the graphics card: this game needs a GPU with Vulkan 1.3. Update your graphics driver and try again. If it still fails, the details are in runner.log.")
}

iop_failed :: proc() {
	runner_log("iop.bin could not be loaded: the sound modules run interpreted")
}

sound_hook :: proc() -> bool {
	if !cfg.sound {return true}
	if !sound.start(cfg.disc) {
		fatal(1, "Cannot read the disc image for the game's sound. Check that the .iso is still where it was and is not in use by another program.")
	}
	if cfg.sys && !sys.start(cfg.disc) {
		fatal(1, "Cannot read the disc image for the game's disc reads. Check that the .iso is still where it was and is not in use by another program.")
	}
	if cfg.video && !video.start(cfg.disc) {
		fatal(1, "Cannot read the disc image for the game's movies. Check that the .iso is still where it was and is not in use by another program.")
	}
	if cfg.render && !render.start() {
		fatal(1, "The graphics could not start. This game needs a GPU with Vulkan 1.3: update your graphics driver, and check that the GPU supports it. runner.log has the details.")
	}
	return true
}

// Wall time between the periodic session lines in runner.log, so a crash
// still leaves timings.
SUMMARY_EVERY :: 60 * time.Second

@(private = "file")
g_summary_at: time.Tick
@(private = "file")
g_summary_n: int

vblank_hook :: proc() {
	if g_summary_at == {} {
		g_summary_at = time.tick_now()
	} else if now := time.tick_now(); time.tick_diff(g_summary_at, now) >= SUMMARY_EVERY {
		g_summary_at = now
		g_summary_n += 1
		if line := host.session_summary(); line != "" {
			runner_log("session (%d s): %s", g_summary_n * int(SUMMARY_EVERY / time.Second), strings.trim_prefix(line, "session: "))
		}
	}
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
	runner_log("session ended cleanly")
}

setup_hook :: proc() -> bool {
	ach_init()
	// Before the window: whether the native renderer presents without the GS.
	if cfg.render && !render.setup() {
		fatal(1, "Invalid PS_RENDER setting: unset the PS_RENDER environment variable and start the game again.")
	}
	return true
}
