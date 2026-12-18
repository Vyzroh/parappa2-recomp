// PaRappa2Prepare — Windowless Easy Setup helper for RecompLauncher.
//
// Validates the player's legally dumped PaRappa the Rapper 2 (USA, SCUS_971.67)
// PS2 disc image and statically recompiles the EE machine code locally into
// {data}/Recomp/native.bin (zero external compiler required). A default build
// also compiles VU1 and the game's IOP sound modules (iop.bin); the native-only
// release (-define:NATIVE_ONLY=true) does neither.
//
// Usage:
//   PaRappa2Prepare --data <dir> --game=<path-to-iso>
//   PaRappa2Prepare --data <dir>                      (idempotent update check)
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:time"
import iop "../../iop"
import "ps:core"
import "ps:core/disc"
import "ps:recomp/mips"
import "ps:recomp/r5900"

PORT_VERSION :: #config(PORT_VERSION, "0.1.0")
PATCH_HASH :: #config(PATCH_HASH, "none")

EXPECTED_SERIAL :: "SCUS-97167"
EXPECTED_BOOT :: "SCUS_971.67"

// Functions the recompiler cannot find by itself: the same list as `entries`
// in tools/recomp.tsv. 0x11b610 is called only through a pointer.
EE_ENTRIES :: "0x0011b610"

// The game's library functions the port replaces: its sound (sound/sound.odin),
// its pads, memory cards and disc (sys/: PAD_HOOKS, MC_HOOKS, CD_HOOKS),
// its movie player (video/: MOVIE_PLAY), and its native renderer hooks (render/).
// The same list as `hooks` in tools/recomp.tsv. The runner looks for this line
// in build.txt, and runs the old way without it.
EE_HOOKS :: "0x0013f4f8 0x0013f580 0x0013f728 0x0013f7b0 0x0015b2f0 0x0015b4d0 0x0015b550 0x0015b738 0x0015b8a0 0x0015b920 0x0015ba38 0x0015bac0 0x0015bd00 0x0015be38 0x0015bef0 0x0015bfb0 0x0015c1f0 0x0015c250 0x0015ecc0 0x0015f110 0x0015f780 0x0015f950 0x00160968 0x00160bf0 0x00160d70 0x00160fa8 0x00161218 0x00163708 0x00164408 0x00164908 0x00166bd8 0x001670e0 0x00167360 0x00167838 0x00167900 0x00167ae0 0x00167b78 0x00168150 0x00168338 0x001683f0 0x001684b0 0x001685e8 0x00168620 0x001686d8 0x00168840 0x00168960 0x00168b50 0x00168c88 0x00168e10 0x00168ff0 0x00169140 0x00169208 0x00169330 0x00169728 0x001719b0 0x00140ee0 0x0011feb0 0x0010efd0 0x0010f090 0x0010f1e0 0x0010f3c0 0x0010f140 0x001173a0 0x00104a90 0x00104d28 0x00159588 0x00159190 0x001231a0 0x0013dec8 0x0013dc50 0x0013ddc0 0x0013d648 0x0013d680 0x0013d6b8 0x0013d6f0 0x0013d728 0x0013d760 0x0013d7d0 0x0013dd48 0x0013dff0 0x0013e100 0x0013e210 0x0013e320 0x0013e5d0 0x0013eb30 0x0013ec20 0x0013f198 0x0010f540 0x0010f6c0 0x0010f6d8 0x0010f708 0x0010f738 0x001175d8 0x001140b8 0x001182b0 0x001023f8 0x001025b0 0x00103d30 0x00103e30 0x001027f8 0x00102ab0 0x00118628 0x00119158 0x00118000 0x00104930 0x00104f78 0x001050c0 0x00156308 0x00156500 0x001567a0 0x00145238 0x001458f0 0x00145ce8 0x00144388 0x00144608 0x001443c0 0x00148608 0x00148810 0x001489e0 0x00148bb0 0x0014eac8 0x0014ee90 0x00149498 0x00157180 0x00124130 0x00121cc0 0x00127998 0x00112f68 0x0014f9b8 0x00114210 0x00115468 0x00153400 0x001531c0 0x00152458 0x00151dd0 0x00153910 0x00153d50 0x001536c8 0x00154058 0x001541a8 0x00154ff0 0x001552e8 0x00150fb0 0x001519a0 0x00151a40 0x0011d128 0x0011d298 0x0011d428 0x0011d5c0 0x0011d778 0x0011e5a8 0x00145018 0x00156f50 0x00156ff8 0x00110008 0x00110460 0x00115630 0x0011b610 0x0011afb0 0x001195c8 0x00119848 0x00103f30 0x001189f0 0x00119bb8 0x0011ade0 0x0011b3f0 0x00119c50 0x00119e98 0x001100d0 0x00103938 0x00159f48 0x0015a020 0x0015a498 0x00158120 0x001582a0 0x001588e0 0x0014b458 0x0014b4e0 0x0014b538 0x0014b5a0 0x0014b638 0x00155628 0x00155760 0x00157dc8 0x0010ede0 0x00110de8 0x001534e8"

DEFAULT_CONFIG_INI :: `# PaRappa the Rapper 2 settings. Lines starting with # or ; are comments.
# A setting in the environment (PS_SCALE, PS_AUDIO_LATENCY, ...) or on the
# command line (--scale, --fullscreen, --mute, --volume) wins over this file.

[Video]
# Internal resolution multiplier: auto, or a whole number from 1 to 8.
scale = auto
# true: borderless fullscreen (F11 or Alt+Enter toggles it in the game).
fullscreen = false

[Audio]
# true: no sound.
muted = false
# 0 to 100.
volume = 100
# Sound queued ahead of the speakers, in ms (20 to 250). Lower is snappier;
# raise it if you hear crackles.
latency_ms = 40
# Extra delay to allow for what the PC adds after the game (Bluetooth,
# speakers), in ms (-100 to 200). Raise it if you have to tap early, lower
# it if you tap late. Rhythm judging follows it.
offset_ms = 0

[General]
# true: show the frame rate in the window title (F3 toggles it in the game).
show_fps = false
`

@(private = "file")
g_log_file: ^os.File

@(private = "file")
g_log_path: string

@(private = "file")
init_log :: proc(data_dir: string) {
	logs_dir, _ := filepath.join({data_dir, "Logs"}, context.temp_allocator)
	if merr := os.make_directory_all(logs_dir); merr != nil && !(merr == .Exist && os.is_dir(logs_dir)) {
		return
	}
	p, _ := filepath.join({logs_dir, "prepare.log"}, context.allocator)
	f, err := os.open(p, {.Write, .Create, .Trunc})
	if err != nil {
		return
	}
	g_log_path = p
	g_log_file = f
}

@(private = "file")
close_log :: proc() {
	if g_log_file != nil {
		_ = os.flush(g_log_file)
		os.close(g_log_file)
		g_log_file = nil
	}
}

@(private = "file")
log_line :: proc(format: string, args: ..any) {
	if g_log_file == nil {return}
	msg := fmt.tprintf(format, ..args)
	_, _ = os.write_string(g_log_file, msg)
	_, _ = os.write_string(g_log_file, "\n")
	_ = os.flush(g_log_file)
}

progress :: proc(frac: f64, msg: string) {
	log_line("progress %.3f %s", frac, msg)
	fmt.printf("progress %.3f %s\n", frac, msg)
	os.flush(os.stdout)
}

wrong_input :: proc(reason: string) -> ! {
	log_line("WRONG-INPUT game: %s", reason)
	if g_log_path != "" {
		fmt.eprintf("prepare: %s (see %s)\n", reason, g_log_path)
	} else {
		fmt.eprintf("prepare: %s\n", reason)
	}
	os.flush(os.stderr)
	fmt.printf("wrong-input game %s\n", reason)
	os.flush(os.stdout)
	close_log()
	os.exit(1)
}

fail_msg :: proc(format: string, args: ..any) -> ! {
	msg := fmt.tprintf(format, ..args)
	log_line("ERROR: %s", msg)
	if g_log_path != "" {
		fmt.eprintf("prepare: %s (see %s)\n", msg, g_log_path)
	} else {
		fmt.eprintf("prepare: %s\n", msg)
	}
	os.flush(os.stderr)
	close_log()
	os.exit(1)
}

trim_quotes :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if len(t) >= 2 && t[0] == '"' && t[len(t) - 1] == '"' {
		return t[1:len(t) - 1]
	}
	return t
}

file_readable :: proc(path: string) -> (size: i64, err: os.Error) {
	if path == "" {
		return 0, .Not_Exist
	}
	if os.is_dir(path) {
		return 0, .Invalid_Path
	}
	// Open directly instead of os.stat so Windows reparse points / OneDrive files don't hit dwShareMode=0.
	f, oerr := os.open(path)
	if oerr != nil {
		return 0, oerr
	}
	defer os.close(f)
	sz, serr := os.file_size(f)
	if serr != nil {
		return 0, serr
	}
	return sz, nil
}

file_exists :: proc(path: string) -> bool {
	_, err := file_readable(path)
	return err == nil
}

ensure_dir :: proc(path: string) {
	if err := os.make_directory_all(path); err != nil && !(err == .Exist && os.is_dir(path)) {
		fail_msg("cannot create directory %s: %v", path, err)
	}
}

expected_build_stamp :: proc(allocator := context.allocator) -> string {
	return fmt.aprintf(
		"version=%s\ncommit=%s\npatch=%s\nnative_ver=%d\narch=%s\nboot=%s\niop=%d\nhooks=%s\n",
		PORT_VERSION,
		core.COMMIT,
		PATCH_HASH,
		core.NATIVE_VERSION,
		core.NATIVE_ARCH_NAME,
		EXPECTED_BOOT,
		0 if core.NATIVE_ONLY else iop.VERSION,
		EE_HOOKS,
		allocator = allocator,
	)
}

already_prepared :: proc(data_dir: string) -> bool {
	native_path, _ := filepath.join({data_dir, "Recomp", "native.bin"}, context.temp_allocator)
	iop_path, _ := filepath.join({data_dir, "Recomp", "iop.bin"}, context.temp_allocator)
	build_path, _ := filepath.join({data_dir, "Recomp", "build.txt"}, context.temp_allocator)
	// The native-only release has no IOP, so it has no iop.bin.
	if !file_exists(native_path) || (!core.NATIVE_ONLY && !file_exists(iop_path)) || !file_exists(build_path) {
		log_line("already_prepared: missing native.bin, iop.bin or build.txt under %s", data_dir)
		return false
	}
	raw, err := os.read_entire_file(build_path, context.temp_allocator)
	if err != nil {
		log_line("already_prepared: cannot read %s: %v", build_path, err)
		return false
	}
	exp := expected_build_stamp(context.temp_allocator)
	match := string(raw) == exp
	if !match {
		log_line("already_prepared: build stamp mismatch (rebuild needed)")
	}
	return match
}

ensure_user_layout :: proc(data_dir: string) {
	for sub in ([]string{"Cards", "Logs", "Cache", "Screenshots"}) {
		p, _ := filepath.join({data_dir, sub}, context.temp_allocator)
		ensure_dir(p)
	}
	// Under RecompLauncher (RECOMPLAUNCHER=1), let Profile::prepare create config.ini with all defaults from config[0].new.
	rl, rl_ok := os.lookup_env("RECOMPLAUNCHER", context.temp_allocator)
	if rl_ok && rl == "1" {
		log_line("ensure_user_layout: RECOMPLAUNCHER=1, skipping config.ini pre-creation")
		return
	}
	cfg_path, _ := filepath.join({data_dir, "config.ini"}, context.temp_allocator)
	if !file_exists(cfg_path) {
		if werr := os.write_entire_file(cfg_path, transmute([]u8)string(DEFAULT_CONFIG_INI)); werr != nil {
			log_line("warn: could not write default %s: %v", cfg_path, werr)
		} else {
			log_line("wrote default %s", cfg_path)
		}
	}
}

check_disc_file :: proc(path: string) {
	if os.is_dir(path) {
		log_line("check_disc_file: rejected directory path: %s", path)
		wrong_input("Selected path is a folder, not a disc image file (.iso, .bin, or .cue).")
	}
	sz, err := file_readable(path)
	if err != nil {
		log_line("check_disc_file: os.open failed for %q: %v", path, err)
		switch err {
		case .Not_Exist:
			wrong_input(fmt.tprintf("Disc image does not exist: %s", path))
		case .Permission_Denied:
			wrong_input(fmt.tprintf("Cannot open disc image (access denied or locked by another program / mounted drive): %s", path))
		case:
			wrong_input(fmt.tprintf("Cannot open disc image (%v): %s", err, path))
		}
	}
	log_line("check_disc_file: readable (%d bytes): %s", sz, path)
}

validate_elf_bounds :: proc(elf: []u8) -> (section_count: int, err_msg: string, ok: bool) {
	u16le :: proc(b: []u8, o: int) -> u32 {return u32(b[o]) | u32(b[o + 1]) << 8}
	u32le :: proc(b: []u8, o: int) -> u32 {return u32(b[o]) | u32(b[o + 1]) << 8 | u32(b[o + 2]) << 16 | u32(b[o + 3]) << 24}

	if len(elf) < 52 || string(elf[:4]) != "\x7fELF" {
		return 0, "missing ELF header", false
	}
	if elf[4] != 1 || elf[5] != 1 {
		return 0, fmt.tprintf("unexpected ELF class/endian (%d/%d)", elf[4], elf[5]), false
	}
	shoff := u64(u32le(elf, 32))
	shentsize := u64(u16le(elf, 46))
	shnum := int(u16le(elf, 48))
	shstrndx := int(u16le(elf, 50))
	total := u64(len(elf))

	if shnum <= 0 || shentsize < 40 {
		return 0, fmt.tprintf("invalid section table header (shnum=%d, shentsize=%d)", shnum, shentsize), false
	}
	if shoff + u64(shnum) * shentsize > total {
		return 0, fmt.tprintf("truncated ELF section table (end=%d > file=%d)", shoff + u64(shnum) * shentsize, total), false
	}
	if shstrndx < 0 || shstrndx >= shnum {
		return 0, fmt.tprintf("invalid shstrndx (%d >= %d)", shstrndx, shnum), false
	}

	str_hdr := int(shoff + u64(shstrndx) * shentsize)
	str_off := u64(u32le(elf, str_hdr + 16))
	str_size := u64(u32le(elf, str_hdr + 20))
	if str_off + str_size > total {
		return 0, fmt.tprintf("truncated shstrtab section (end=%d > file=%d)", str_off + str_size, total), false
	}

	SHT_NOBITS :: 8
	SHF_ALLOC :: 2
	SHF_EXECINSTR :: 4
	has_exec := false

	for i in 0 ..< shnum {
		h := int(shoff + u64(i) * shentsize)
		name_off := u64(u32le(elf, h))
		typ := u32le(elf, h + 4)
		flags := u32le(elf, h + 8)
		off := u64(u32le(elf, h + 16))
		size := u64(u32le(elf, h + 20))
		if (flags & SHF_ALLOC) == 0 || size == 0 {
			continue
		}
		if name_off >= str_size {
			return 0, fmt.tprintf("section %d name offset out of range (%d >= %d)", i, name_off, str_size), false
		}
		nul_ok := false
		for k := str_off + name_off; k < str_off + str_size; k += 1 {
			if elf[k] == 0 {
				nul_ok = true
				break
			}
		}
		if !nul_ok {
			return 0, fmt.tprintf("section %d name is not NUL-terminated", i), false
		}
		if typ != SHT_NOBITS && off + size > total {
			return 0, fmt.tprintf("section %d truncated (end=%d > file=%d)", i, off + size, total), false
		}
		if (flags & SHF_EXECINSTR) != 0 && typ != SHT_NOBITS {
			has_exec = true
		}
	}

	if !has_exec {
		return 0, "ELF contains no executable code section", false
	}
	return shnum, "", true
}

rename_with_retry :: proc(old_path, new_path: string) -> os.Error {
	err: os.Error
	for attempt in 0 ..< 8 {
		err = os.rename(old_path, new_path)
		if err == nil {
			return nil
		}
		log_line("rename retry %d (%s -> %s): %v", attempt + 1, old_path, new_path, err)
		time.sleep(50 * time.Millisecond)
	}
	return err
}

main :: proc() {
	data_dir := ""
	game_path := ""

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--data" || a == "--user-dir":
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				i += 1
				data_dir = trim_quotes(args[i])
			}
		case strings.has_prefix(a, "--data="):
			data_dir = trim_quotes(a[len("--data="):])
		case strings.has_prefix(a, "--user-dir="):
			data_dir = trim_quotes(a[len("--user-dir="):])
		case a == "--game" || a == "--disc":
			if i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-") {
				i += 1
				game_path = trim_quotes(args[i])
			}
		case strings.has_prefix(a, "--game="):
			game_path = trim_quotes(a[len("--game="):])
		case strings.has_prefix(a, "--disc="):
			game_path = trim_quotes(a[len("--disc="):])
		}
	}

	if data_dir == "" {
		if env_data, ok := os.lookup_env("RECOMPLAUNCHER_DATA", context.allocator); ok && env_data != "" {
			data_dir = trim_quotes(env_data)
		}
	}
	if data_dir == "" {
		fail_msg("missing --data <directory>")
	}

	ensure_dir(data_dir)
	init_log(data_dir)

	exe_dir, _ := os.get_executable_directory(context.temp_allocator)
	cwd, _ := os.get_working_directory(context.temp_allocator)
	rl_flag, _ := os.lookup_env("RECOMPLAUNCHER", context.temp_allocator)
	rl_data, _ := os.lookup_env("RECOMPLAUNCHER_DATA", context.temp_allocator)

	log_line("================================================================")
	log_line("PaRappa2Prepare started")
	log_line("version=%s commit=%s patch=%s native_ver=%d arch=%s", PORT_VERSION, core.COMMIT, PATCH_HASH, core.NATIVE_VERSION, core.NATIVE_ARCH_NAME)
	log_line("exe_dir=%s", exe_dir)
	log_line("cwd=%s", cwd)
	log_line("RECOMPLAUNCHER=%q RECOMPLAUNCHER_DATA=%q", rl_flag, rl_data)
	for arg, idx in os.args {
		log_line("argv[%d]=%q", idx, arg)
	}
	log_line("resolved data_dir=%q game_path=%q", data_dir, game_path)

	ensure_user_layout(data_dir)

	// Clean any stale staging or rollback directory left by a cancelled or killed setup run.
	stage_dir, _ := filepath.join({data_dir, "Recomp.preparing"}, context.allocator)
	backup_dir, _ := filepath.join({data_dir, "Recomp.old"}, context.allocator)
	if os.exists(stage_dir) {
		log_line("cleaning stale staging dir: %s", stage_dir)
		_ = os.remove_all(stage_dir)
	}
	if os.exists(backup_dir) {
		log_line("cleaning stale backup dir: %s", backup_dir)
		_ = os.remove_all(backup_dir)
	}

	// Idempotent update re-run when --game is omitted and native blob already matches.
	if game_path == "" {
		if already_prepared(data_dir) {
			progress(1.0, "Already set up")
			close_log()
			os.exit(0)
		}
		wrong_input("No disc image was provided and existing recompiled files need to be rebuilt.")
	}

	progress(0.05, "Opening disc image")
	check_disc_file(game_path)

	d, opened := disc.open(game_path)
	if !opened {
		log_line("disc.open failed for: %s", game_path)
		wrong_input("File could not be opened as a PlayStation 2 disc image (.iso, .bin, or .cue). If it is mounted or open in another app, unmount/close it first.")
	}
	cnf, has_cnf := disc.system_cnf(&d, context.temp_allocator)
	if !has_cnf || !cnf.ps2 {
		disc.close(&d)
		log_line("disc.system_cnf invalid (has_cnf=%v ps2=%v) for %s", has_cnf, cnf.ps2, game_path)
		wrong_input("Disc is not a PlayStation 2 game (missing PS2 BOOT2 entry in SYSTEM.CNF).")
	}

	norm_serial := strings.to_upper(cnf.serial, context.temp_allocator)
	boot_base := strings.to_upper(filepath.base(cnf.boot), context.temp_allocator)
	log_line("SYSTEM.CNF: serial=%q boot=%q boot_base=%q", norm_serial, cnf.boot, boot_base)
	if norm_serial != EXPECTED_SERIAL && boot_base != EXPECTED_BOOT {
		found := norm_serial if norm_serial != "" else boot_base
		disc.close(&d)
		wrong_input(fmt.tprintf("Expected PaRappa the Rapper 2 (USA, %s), found %s.", EXPECTED_SERIAL, found))
	}

	progress(0.20, "Verifying SCUS_971.67 executable")
	elf, read_ok := disc.read_file(&d, cnf.boot, context.temp_allocator)
	disc.close(&d)
	if !read_ok {
		log_line("disc.read_file failed for %s", cnf.boot)
		wrong_input("Could not read SCUS_971.67 from the disc image (the file may be truncated or corrupted).")
	}
	sec_count, elf_err, elf_ok := validate_elf_bounds(elf)
	if !elf_ok {
		log_line("ELF validation failed (%d bytes): %s", len(elf), elf_err)
		wrong_input("The SCUS_971.67 executable in this disc image is truncated or corrupted. Please re-dump your disc.")
	}
	log_line("ELF verified: %d bytes, %d sections", len(elf), sec_count)

	ensure_dir(stage_dir)
	stage_native, _ := filepath.join({stage_dir, "native.bin"}, context.allocator)
	stage_iop, _ := filepath.join({stage_dir, "iop.bin"}, context.allocator)
	stage_build, _ := filepath.join({stage_dir, "build.txt"}, context.allocator)
	stage_disc, _ := filepath.join({stage_dir, "disc.txt"}, context.allocator)

	progress(0.40, "Statically recompiling the game code")
	t0 := time.now()
	opts := mips.Options {
		path   = "prepare",
		values = make(map[string]string),
	}
	opts.values["backend"] = "r5900"
	opts.values["disc"] = game_path
	opts.values["native_arch"] = core.NATIVE_ARCH_NAME
	opts.values["native_out"] = stage_native
	// The native-only runtime has no VU micro mode: the game's VU1 work is
	// the port's renderer's, so no microprogram is compiled.
	opts.values["native_vu"] = "false" if core.NATIVE_ONLY else "true"
	opts.values["cycles_per_insn"] = "1"
	opts.values["entries"] = EE_ENTRIES
	opts.values["hooks"] = EE_HOOKS
	opts.values["quiet"] = "true"
	log_line("invoking r5900.generate -> %s", stage_native)
	r5900.generate(opts)
	elapsed_ms := time.duration_milliseconds(time.since(t0))

	native_sz, native_err := file_readable(stage_native)
	if native_err != nil || native_sz <= 0 {
		_ = os.remove_all(stage_dir)
		fail_msg("recompiler did not produce native.bin (err=%v, size=%d)", native_err, native_sz)
	}
	log_line("r5900.generate finished in %.1f ms -> native.bin (%d bytes)", elapsed_ms, native_sz)

	// The disc's sound modules run only on the IOP, which the native-only
	// release does not have (the port plays the sound, sound/): no iop.bin.
	if !core.NATIVE_ONLY {
		progress(0.80, "Statically recompiling the sound modules")
		t1 := time.now()
		iop_st, iop_err := iop.write(game_path, core.NATIVE_ARCH_NAME, stage_iop)
		if iop_err != "" {
			_ = os.remove_all(stage_dir)
			fail_msg("could not recompile the sound modules: %s", iop_err)
		}
		log_line(
			"iop.write finished in %.1f ms -> iop.bin (%d bytes, %d functions, %d import stubs, %d text words no function reaches)",
			time.duration_milliseconds(time.since(t1)),
			iop_st.bytes,
			iop_st.functions,
			iop_st.stubs,
			iop_st.unreached,
		)
	}

	progress(0.90, "Finalizing setup")
	stamp := expected_build_stamp(context.temp_allocator)
	if werr := os.write_entire_file(stage_build, transmute([]u8)stamp); werr != nil {
		_ = os.remove_all(stage_dir)
		fail_msg("cannot write build.txt: %v", werr)
	}
	if derr := os.write_entire_file(stage_disc, transmute([]u8)game_path); derr != nil {
		log_line("warn: cannot write disc.txt: %v", derr)
	}

	// Swap Recomp/ -> Recomp.old -> Recomp/ atomically so Windows AV locks never destroy a working build.
	final_dir, _ := filepath.join({data_dir, "Recomp"}, context.allocator)
	had_backup := false
	if os.exists(final_dir) {
		if rerr := rename_with_retry(final_dir, backup_dir); rerr != nil {
			_ = os.remove_all(stage_dir)
			fail_msg("cannot back up existing Recomp directory (%s -> %s): %v", final_dir, backup_dir, rerr)
		}
		had_backup = true
	}
	if rnerr := rename_with_retry(stage_dir, final_dir); rnerr != nil {
		if had_backup {
			_ = rename_with_retry(backup_dir, final_dir)
		}
		_ = os.remove_all(stage_dir)
		fail_msg("cannot finalize Recomp directory (%s -> %s): %v", stage_dir, final_dir, rnerr)
	}
	if had_backup {
		_ = os.remove_all(backup_dir)
	}

	progress(1.0, "Setup complete")
	close_log()
	os.exit(0)
}
