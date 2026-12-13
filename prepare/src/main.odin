// PaRappa2Prepare — Windowless Easy Setup helper for RecompLauncher.
//
// Validates the player's legally dumped PaRappa the Rapper 2 (USA, SCUS_971.67)
// PS2 disc image and statically recompiles EE + VU1 machine code locally into
// {data}/Recomp/native.bin (zero external compiler required).
//
// Usage:
//   PaRappa2Prepare --data <dir> --game=<path-to-iso>
//   PaRappa2Prepare --data <dir>                      (idempotent update check)
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"
import "ps:core/disc"
import "ps:recomp/mips"
import "ps:recomp/r5900"

EXPECTED_SERIAL :: "SCUS-97167"
EXPECTED_BOOT :: "SCUS_971.67"

DEFAULT_CONFIG_INI :: `[Video]
scale = 3
backend = Vulkan
upscaler = linear
fullscreen = false

[Audio]
muted = false
`

progress :: proc(frac: f64, msg: string) {
	fmt.printf("progress %.3f %s\n", frac, msg)
	os.flush(os.stdout)
}

wrong_input :: proc(reason: string) -> ! {
	fmt.printf("wrong-input game %s\n", reason)
	os.flush(os.stdout)
	os.exit(1)
}

fail_msg :: proc(format: string, args: ..any) -> ! {
	fmt.eprintf("prepare: ")
	fmt.eprintf(format, ..args)
	fmt.eprintln()
	fmt.printf("error: ")
	fmt.printf(format, ..args)
	fmt.println()
	os.flush(os.stdout)
	os.exit(1)
}

file_exists :: proc(path: string) -> bool {
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {return false}
	return info.type == .Regular
}

ensure_dir :: proc(path: string) {
	if err := os.make_directory_all(path); err != nil && !(err == .Exist && os.is_dir(path)) {
		fail_msg("cannot create directory %s: %v", path, err)
	}
}

expected_build_stamp :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf("commit=%s\narch=%s\nboot=%s\n", core.COMMIT, core.NATIVE_ARCH_NAME, EXPECTED_BOOT, allocator = allocator)
}

already_prepared :: proc(data_dir: string) -> bool {
	native_path, _ := filepath.join({data_dir, "Recomp", "native.bin"}, context.temp_allocator)
	build_path, _ := filepath.join({data_dir, "Recomp", "build.txt"}, context.temp_allocator)
	if !file_exists(native_path) || !file_exists(build_path) {
		return false
	}
	raw, err := os.read_entire_file(build_path, context.temp_allocator)
	if err != nil {
		return false
	}
	return string(raw) == expected_build_stamp(context.temp_allocator)
}

ensure_user_layout :: proc(data_dir: string) {
	for sub in ([]string{"Cards", "Logs", "Mods", "Cache", "Screenshots"}) {
		p, _ := filepath.join({data_dir, sub}, context.temp_allocator)
		ensure_dir(p)
	}
	cfg_path, _ := filepath.join({data_dir, "config.ini"}, context.temp_allocator)
	if !file_exists(cfg_path) {
		_ = os.write_entire_file(cfg_path, transmute([]u8)string(DEFAULT_CONFIG_INI))
	}
}

main :: proc() {
	data_dir := ""
	game_path := ""

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--data" || a == "--user-dir":
			if i + 1 < len(args) {
				i += 1
				data_dir = args[i]
			}
		case strings.has_prefix(a, "--data="):
			data_dir = a[len("--data="):]
		case strings.has_prefix(a, "--user-dir="):
			data_dir = a[len("--user-dir="):]
		case a == "--game" || a == "--disc":
			if i + 1 < len(args) {
				i += 1
				game_path = args[i]
			}
		case strings.has_prefix(a, "--game="):
			game_path = a[len("--game="):]
		case strings.has_prefix(a, "--disc="):
			game_path = a[len("--disc="):]
		}
	}

	if data_dir == "" {
		if env_data, ok := os.lookup_env("RECOMPLAUNCHER_DATA", context.allocator); ok && env_data != "" {
			data_dir = env_data
		}
	}
	if data_dir == "" {
		fail_msg("missing --data <directory>")
	}

	ensure_dir(data_dir)
	ensure_user_layout(data_dir)

	// Clean any stale staging directory left by a cancelled or killed setup run.
	stage_dir, _ := filepath.join({data_dir, "Recomp.preparing"}, context.allocator)
	if os.exists(stage_dir) {
		_ = os.remove_all(stage_dir)
	}

	// Idempotent update re-run when --game is omitted and native blob already matches.
	if game_path == "" {
		if already_prepared(data_dir) {
			progress(1.0, "Already set up")
			os.exit(0)
		}
		wrong_input("No disc image was provided and existing recompiled files need to be rebuilt.")
	}

	progress(0.05, "Opening disc image")
	if !file_exists(game_path) {
		wrong_input(fmt.tprintf("Disc image does not exist: %s", game_path))
	}

	d, opened := disc.open(game_path)
	if !opened {
		wrong_input("File is not a valid PlayStation 2 disc image (.iso, .bin, or .cue).")
	}
	cnf, has_cnf := disc.system_cnf(&d, context.temp_allocator)
	if !has_cnf || !cnf.ps2 {
		disc.close(&d)
		wrong_input("Disc is not a PlayStation 2 game (missing PS2 BOOT2 entry in SYSTEM.CNF).")
	}

	norm_serial := strings.to_upper(cnf.serial, context.temp_allocator)
	boot_base := strings.to_upper(filepath.base(cnf.boot), context.temp_allocator)
	if norm_serial != EXPECTED_SERIAL && boot_base != EXPECTED_BOOT {
		found := norm_serial if norm_serial != "" else boot_base
		disc.close(&d)
		wrong_input(fmt.tprintf("Expected PaRappa the Rapper 2 (USA, %s), found %s.", EXPECTED_SERIAL, found))
	}

	progress(0.20, "Verifying SCUS_971.67 executable")
	elf, read_ok := disc.read_file(&d, cnf.boot, context.temp_allocator)
	disc.close(&d)
	if !read_ok || len(elf) < 52 || string(elf[:4]) != "\x7fELF" {
		wrong_input("Could not read a valid SCUS_971.67 PS2 ELF from the disc image.")
	}

	ensure_dir(stage_dir)
	stage_native, _ := filepath.join({stage_dir, "native.bin"}, context.allocator)
	stage_build, _ := filepath.join({stage_dir, "build.txt"}, context.allocator)

	progress(0.40, "Statically recompiling EE and VU1 code")
	opts := mips.Options {
		path   = "prepare",
		values = make(map[string]string),
	}
	opts.values["backend"] = "r5900"
	opts.values["disc"] = game_path
	opts.values["native_arch"] = core.NATIVE_ARCH_NAME
	opts.values["native_out"] = stage_native
	opts.values["native_vu"] = "true"
	opts.values["cycles_per_insn"] = "1"
	opts.values["quiet"] = "true"
	r5900.generate(opts)

	if !file_exists(stage_native) {
		_ = os.remove_all(stage_dir)
		fail_msg("recompiler did not produce native.bin")
	}

	progress(0.90, "Finalizing setup")
	stamp := expected_build_stamp(context.temp_allocator)
	if werr := os.write_entire_file(stage_build, transmute([]u8)stamp); werr != nil {
		_ = os.remove_all(stage_dir)
		fail_msg("cannot write build.txt: %v", werr)
	}

	final_dir, _ := filepath.join({data_dir, "Recomp"}, context.allocator)
	if os.exists(final_dir) {
		if rerr := os.remove_all(final_dir); rerr != nil {
			_ = os.remove_all(stage_dir)
			fail_msg("cannot replace existing Recomp directory: %v", rerr)
		}
	}
	if rnerr := os.rename(stage_dir, final_dir); rnerr != nil {
		_ = os.remove_all(stage_dir)
		fail_msg("cannot finalize Recomp directory: %v", rnerr)
	}

	progress(1.0, "Setup complete")
	os.exit(0)
}
