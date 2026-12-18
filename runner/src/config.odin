// CLI argument, {data}/config.ini, diagnostic runner.log, and disc/path resolution for PaRappa2Runner.
package main

import "base:runtime"
import "core:fmt"
import "core:io"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:sync"
import si "core:sys/info"
import "core:time"
import sound "../../sound"
import sys "../../sys"
import video "../../video"
import "ps:core"
import sdl "vendor:sdl2"

Runner_Config :: struct {
	root:     string,
	data_dir: string,
	disc:     string,
	native:   string,
	// The port plays the sound (sound/); else the disc's own sound modules do,
	// from iop, their machine code, or interpreted when that is "".
	sound:    bool,
	sys:      bool, // the pads, cards and disc are the port's (sys/)
	video:    bool, // the movie is the port's (video/)
	render:   bool, // native renderer hooks present (render/)
	iop:      string,
	cards:    string,
	// Resolved settings (empty = leave env default)
	latency_ms: string, // Audio/latency_ms -> PS_AUDIO_LATENCY
	offset_ms:  string, // Audio/offset_ms -> PS_AUDIO_OFFSET
	show_fps:   string, // General/show_fps -> PS_FPS ("true" or "false")
	scale:      string,
	backend:    string, // read from an old config.ini only, to say once that it is ignored
	fullscreen: string, // "true" or "false"
	muted:      string, // "true" or "false"
	volume:     string, // "0".."100"
}

@(private = "file")
g_log_file: ^os.File

g_log_path: string

// What to say once runner.log is open: why it is not in {data}/Logs.
@(private = "file")
g_log_note: string

// The sessions runner.log holds, this one included, and the bytes it keeps
// of the earlier ones.
LOG_SESSIONS :: 5
LOG_KEEP_MAX :: 4 << 20
// The line each session starts with (resolve_config writes it first).
LOG_SESSION_MARK :: "================================================================\nPaRappa2Runner started"

@(private = "file")
init_runner_log :: proc(data_dir: string) {
	// {data}/Logs first; where that cannot be made or opened (a read-only
	// install folder), the system's temp folder, so a failure still leaves a log.
	why := "no data folder"
	if data_dir != "" {
		logs_dir, _ := filepath.join({data_dir, "Logs"}, context.temp_allocator)
		if open_runner_log(logs_dir, &why) {return}
	}
	tmp, terr := os.temp_directory(context.temp_allocator)
	if terr != nil {return}
	alt, _ := filepath.join({tmp, "PaRappa2Runner"}, context.temp_allocator)
	if open_runner_log(alt, &why) {
		g_log_note = fmt.aprintf("runner.log could not be used in the data folder (%s); logging to %s instead", why, g_log_path)
	}
}

@(private = "file")
open_runner_log :: proc(logs_dir: string, why: ^string) -> bool {
	if merr := os.make_directory_all(logs_dir); merr != nil && !(merr == .Exist && os.is_dir(logs_dir)) {
		why^ = fmt.tprintf("cannot create %s: %v", logs_dir, merr)
		return false
	}
	p, _ := filepath.join({logs_dir, "runner.log"}, context.allocator)
	// runner.log keeps the last LOG_SESSIONS - 1 sessions before this one
	// (each starts at LOG_SESSION_MARK) and at most LOG_KEEP_MAX bytes of
	// them, so a log sent after a later launch still has the run it is about.
	old, _ := os.read_entire_file(p, context.temp_allocator)
	keep := string(old)
	starts: [dynamic]int
	starts.allocator = context.temp_allocator
	for i := 0; i < len(keep); {
		j := strings.index(keep[i:], LOG_SESSION_MARK)
		if j < 0 {break}
		append(&starts, i + j)
		i += j + len(LOG_SESSION_MARK)
	}
	if len(starts) >= LOG_SESSIONS {keep = keep[starts[len(starts) - (LOG_SESSIONS - 1)]:]}
	if len(keep) > LOG_KEEP_MAX {
		cut := len(keep) - LOG_KEEP_MAX
		if n := strings.index(keep[cut:], "\n"); n >= 0 {cut += n + 1}
		keep = keep[cut:]
	}
	f, err := os.open(p, {.Write, .Create, .Trunc})
	if err != nil {
		why^ = fmt.tprintf("cannot open %s: %v", p, err)
		return false
	}
	if len(keep) > 0 {
		_, _ = os.write_string(f, keep)
		if !strings.has_suffix(keep, "\n") {_, _ = os.write_string(f, "\n")}
		_, _ = os.write_string(f, "\n")
	}
	g_log_path = p
	g_log_file = f
	// From here on what the runtime reports on stderr (the GPU and its driver,
	// the renderer and its scale, warnings) goes to runner.log as well: a
	// player started from RecompLauncher has no console to read it from.
	if g_stderr == nil && os.stderr != nil && os.stderr.stream.procedure != nil {
		g_stderr = os.stderr
		g_tee = {
			impl = g_stderr.impl,
			stream = {procedure = stderr_tee},
		}
		os.stderr = &g_tee
	}
	return true
}

// The process's own stderr, the file that stands in for it (same handle, so
// what asks about the handle still gets it), and how much of the runtime's
// output this run has put in runner.log, which keeps LOG_TEE_MAX bytes of it.
@(private = "file")
g_stderr: ^os.File
@(private = "file")
g_tee: os.File
@(private = "file")
g_tee_bytes: int
@(private = "file")
LOG_TEE_MAX :: 4 << 20

// The runtime writes from several threads, and so does runner_log.
@(private = "file")
g_log_lock: sync.Mutex

// os.stderr's stream once runner.log is open: every call goes to the real
// stderr, and a write to runner.log too (not flushed to disk each time, as
// runner_log's lines are: the runtime can write many).
@(private = "file")
stderr_tee :: proc(
	stream_data: rawptr,
	mode: os.File_Stream_Mode,
	p: []byte,
	offset: i64,
	whence: io.Seek_From,
	allocator: runtime.Allocator,
) -> (
	n: i64,
	err: os.Error,
) {
	n, err = g_stderr.stream.procedure(g_stderr.stream.data, mode, p, offset, whence, allocator)
	if mode != .Write {return}
	sync.lock(&g_log_lock)
	defer sync.unlock(&g_log_lock)
	if g_log_file != nil && g_tee_bytes < LOG_TEE_MAX {
		g_tee_bytes += len(p)
		_, _ = os.write(g_log_file, p)
		if g_tee_bytes >= LOG_TEE_MAX {
			_, _ = os.write_string(g_log_file, "\n[runner.log holds no more of the runtime's output for this run]\n")
		}
	}
	// Started without a console there is no stderr to take it: the log has it.
	return i64(len(p)), nil
}

runner_log :: proc(format: string, args: ..any) {
	msg := fmt.tprintf(format, ..args)
	sync.lock(&g_log_lock)
	defer sync.unlock(&g_log_lock)
	if g_log_file == nil {return}
	_, _ = os.write_string(g_log_file, msg)
	_, _ = os.write_string(g_log_file, "\n")
	_ = os.flush(g_log_file)
}

// A fatal error the player can see: printed, logged, and, outside
// RecompLauncher (which shows its own), shown in a message box, since a
// runner started by double-click has no console.
fatal :: proc(code: int, msg: string) -> ! {
	runner_log("FATAL(exit %d): %s", code, msg)
	fmt.eprintln("parappa2:", msg)
	log_hint := g_log_path != "" ? fmt.tprintf("\n\nDetails: %s", g_log_path) : ""
	if g_log_path != "" {fmt.eprintln("parappa2: Diagnostic log:", g_log_path)}
	close_runner_log()
	rl, _ := os.lookup_env("RECOMPLAUNCHER", context.temp_allocator)
	hl, _ := os.lookup_env("PS_HEADLESS", context.temp_allocator)
	if rl == "" && hl != "1" {
		text := strings.clone_to_cstring(fmt.tprintf("%s%s", msg, log_hint), context.temp_allocator)
		sdl.ShowSimpleMessageBox(sdl.MESSAGEBOX_ERROR, "PaRappa the Rapper 2", text, nil)
	}
	os.exit(code)
}

close_runner_log :: proc() {
	sync.lock(&g_log_lock)
	defer sync.unlock(&g_log_lock)
	if g_log_file != nil {
		_ = os.flush(g_log_file)
		os.close(g_log_file)
		g_log_file = nil
	}
}

@(private = "file")
trim_quotes :: proc(s: string) -> string {
	t := strings.trim_space(s)
	if len(t) >= 2 && t[0] == '"' && t[len(t) - 1] == '"' {
		return t[1:len(t) - 1]
	}
	return t
}

@(private = "file")
file_readable :: proc(path: string) -> (ok: bool, err: os.Error) {
	if path == "" {
		return false, .Not_Exist
	}
	if os.is_dir(path) {
		return false, .Invalid_Path
	}
	// Open directly so Windows symlinks / OneDrive reparse points do not hit os.stat dwShareMode=0.
	f, oerr := os.open(path)
	if oerr != nil {
		return false, oerr
	}
	os.close(f)
	return true, nil
}

@(private = "file")
file_exists :: proc(path: string) -> bool {
	ok, _ := file_readable(path)
	return ok
}

@(private = "file")
find_disc_in :: proc(dir: string) -> string {
	if dir == "" || !os.is_dir(dir) {return ""}
	preferred, _ := filepath.join({dir, "PaRappa the Rapper 2 (USA) (En,Ja).iso"}, context.allocator)
	if file_exists(preferred) {return preferred}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {return ""}
	for ext in ([]string{".iso", ".cue", ".bin"}) {
		for e in entries {
			if e.type == .Directory {continue}
			if strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ext) {
				p, _ := filepath.join({dir, e.name}, context.allocator)
				if file_exists(p) {
					return p
				}
			}
		}
	}
	return ""
}

@(private = "file")
load_ini :: proc(path: string, cfg: ^Runner_Config) {
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {
		runner_log("config.ini not loaded (%s): %v", path, err)
		if err == .Not_Exist {write_default_ini(path)}
		return
	}
	runner_log("loaded config.ini: %s", path)
	section := ""
	rest := string(raw)
	for line in strings.split_lines_iterator(&rest) {
		s := strings.trim_space(line)
		if s == "" || strings.has_prefix(s, "#") || strings.has_prefix(s, ";") {
			continue
		}
		if strings.has_prefix(s, "[") && strings.has_suffix(s, "]") {
			section = strings.trim_space(s[1 : len(s) - 1])
			continue
		}
		k, _, v := strings.partition(s, "=")
		key := strings.trim_space(k)
		val := strings.trim_space(v)
		full := fmt.tprintf("%s/%s", section, key) if section != "" else key
		switch full {
		case "Video/scale":
			cfg.scale = strings.clone(val)
		case "Video/backend":
			cfg.backend = strings.clone(val)
		case "Video/fullscreen":
			cfg.fullscreen = strings.clone(val)
		case "Audio/muted":
			cfg.muted = strings.clone(val)
		case "Audio/volume":
			cfg.volume = strings.clone(val)
		case "Audio/latency_ms":
			cfg.latency_ms = strings.clone(val)
		case "Audio/offset_ms":
			cfg.offset_ms = strings.clone(val)
		case "General/show_fps":
			cfg.show_fps = strings.clone(val)
		}
	}
}

// Written on the first launch (no config.ini yet): every key there is, at its
// default, so the file says what can be set.
DEFAULT_INI :: `# PaRappa the Rapper 2 settings. Lines starting with # or ; are comments.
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
write_default_ini :: proc(path: string) {
	_ = os.make_directory_all(filepath.dir(path))
	if werr := os.write_entire_file(path, transmute([]u8)string(DEFAULT_INI)); werr != nil {
		runner_log("could not write the default config.ini %s: %v", path, werr)
	} else {
		runner_log("wrote the default config.ini: %s", path)
	}
}

@(private = "file")
set_env_if_unset :: proc(name, value: string) {
	if value == "" {return}
	if _, exists := os.lookup_env(name, context.temp_allocator); exists {return}
	_ = os.set_env(name, value)
}

resolve_config :: proc() -> (cfg: Runner_Config) {
	exe_dir, err := os.get_executable_directory(context.allocator)
	if err != nil {
		fmt.eprintln("parappa2: cannot determine executable directory:", err)
		os.exit(1)
	}
	manifest_beside_exe, _ := filepath.join({exe_dir, "recomplauncher.json"}, context.temp_allocator)
	base := filepath.base(exe_dir)
	if (base == "build" || base == "port" || base == ".build") && !file_exists(manifest_beside_exe) {
		cfg.root = filepath.dir(exe_dir)
	} else {
		cfg.root = exe_dir
	}

	// Track explicit CLI overrides so they beat config.ini, and inspect --disc/--game candidates safely.
	cli_scale, cli_fullscreen, cli_muted, cli_volume: string
	disc_args := make([dynamic]string, context.temp_allocator)

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		next_ok := i + 1 < len(args) && !strings.has_prefix(args[i + 1], "-")
		switch {
		case a == "--user-dir" || a == "--data":
			if next_ok {i += 1; cfg.data_dir = trim_quotes(args[i])}
		case strings.has_prefix(a, "--user-dir="):
			cfg.data_dir = trim_quotes(a[len("--user-dir="):])
		case strings.has_prefix(a, "--data="):
			cfg.data_dir = trim_quotes(a[len("--data="):])
		case a == "--disc" || a == "--game":
			if next_ok {i += 1; append(&disc_args, trim_quotes(args[i]))}
		case strings.has_prefix(a, "--disc="):
			append(&disc_args, trim_quotes(a[len("--disc="):]))
		case strings.has_prefix(a, "--game="):
			append(&disc_args, trim_quotes(a[len("--game="):]))
		case a == "--native":
			if next_ok {i += 1; cfg.native = trim_quotes(args[i])}
		case strings.has_prefix(a, "--native="):
			cfg.native = trim_quotes(a[len("--native="):])
		case a == "--scale":
			if next_ok {i += 1; cli_scale = args[i]}
		case strings.has_prefix(a, "--scale="):
			cli_scale = a[len("--scale="):]
		case a == "--fullscreen":
			cli_fullscreen = "true"
		case a == "--windowed":
			cli_fullscreen = "false"
		case a == "--mute":
			cli_muted = "true"
		case a == "--no-mute":
			cli_muted = "false"
		case a == "--volume":
			if next_ok {i += 1; cli_volume = args[i]}
		case strings.has_prefix(a, "--volume="):
			cli_volume = a[len("--volume="):]
		case !strings.has_prefix(a, "-"):
			cand := trim_quotes(a)
			if cand != "" && (os.is_dir(cand) || file_exists(cand)) {
				append(&disc_args, cand)
			}
		}
	}

	data_source := "cli"
	if cfg.data_dir == "" {
		if env_data, ok := os.lookup_env("RECOMPLAUNCHER_DATA", context.allocator); ok && env_data != "" {
			cfg.data_dir = trim_quotes(env_data)
			data_source = "RECOMPLAUNCHER_DATA"
		} else {
			exe_rl_data, _ := filepath.join({exe_dir, "recompdata"}, context.allocator)
			root_rl_data, _ := filepath.join({cfg.root, "recompdata"}, context.allocator)
			if os.is_dir(exe_rl_data) {
				cfg.data_dir = exe_rl_data
				data_source = "auto(exe_dir/recompdata)"
			} else if cfg.root != exe_dir && os.is_dir(root_rl_data) {
				cfg.data_dir = root_rl_data
				data_source = "auto(root/recompdata)"
			} else {
				cfg.data_dir, _ = filepath.join({cfg.root, ".local"}, context.allocator)
				data_source = "fallback(.local)"
			}
		}
	}

	init_runner_log(cfg.data_dir)
	cwd, _ := os.get_working_directory(context.temp_allocator)
	rl_flag, _ := os.lookup_env("RECOMPLAUNCHER", context.temp_allocator)
	rl_data, _ := os.lookup_env("RECOMPLAUNCHER_DATA", context.temp_allocator)
	ps_disc_env, _ := core.env_lookup("DISC")

	runner_log("================================================================")
	runner_log("PaRappa2Runner started")
	if g_log_note != "" {runner_log("%s", g_log_note)}
	runner_log("version=%s commit=%s arch=%s", PORT_VERSION, core.COMMIT, core.NATIVE_ARCH_NAME)
	runner_log("exe_dir=%s", exe_dir)
	runner_log("cwd=%s", cwd)
	runner_log("cfg.root=%s", cfg.root)
	runner_log("cfg.data_dir=%s (source=%s)", cfg.data_dir, data_source)
	runner_log("RECOMPLAUNCHER=%q RECOMPLAUNCHER_DATA=%q PS_DISC=%q", rl_flag, rl_data, ps_disc_env)
	for arg, idx in os.args {
		runner_log("argv[%d]=%q", idx, arg)
	}
	{
		now := time.now()
		y, mo, d := time.date(now)
		h, mi, sec := time.clock(now)
		runner_log("started_utc=%04d-%02d-%02d %02d:%02d:%02d", y, int(mo), d, h, mi, sec)
	}
	// The machine, for reports: OS, CPU, cores, memory.
	if v, ok := si.os_version(context.temp_allocator); ok {runner_log("os=%s", v.full)}
	runner_log("cpu=%s", si.cpu_name())
	if pc, lc, ok := si.cpu_core_count(); ok {runner_log("cpu_cores=%d physical, %d logical", pc, lc)}
	if total, free, _, _, ok := si.ram_stats(); ok {runner_log("ram=%d MB total, %d MB free", total >> 20, free >> 20)}
	// Every PS_ setting in the environment (test and tuning switches): a log
	// sent in says which were on.
	if env, eerr := os.environ(context.temp_allocator); eerr == nil {
		for e in env {
			if strings.has_prefix(e, "PS_") {runner_log("env %s", e)}
		}
	}

	// Load {data}/config.ini before applying explicit CLI overrides.
	ini_path, _ := filepath.join({cfg.data_dir, "config.ini"}, context.temp_allocator)
	load_ini(ini_path, &cfg)

	if cli_scale != "" {cfg.scale = cli_scale}
	// The release renders natively only (no Vulkan GS, no Software GS, no
	// upscaler choice): an old config.ini's Video/backend and Video/upscaler
	// do not select anything. Say so once.
	if cfg.backend != "" && !strings.equal_fold(cfg.backend, "vulkan") {
		runner_log("config.ini Video/backend=%s is ignored: this build renders natively only", cfg.backend)
	}
	if cli_fullscreen != "" {cfg.fullscreen = cli_fullscreen}
	if cli_muted != "" {cfg.muted = cli_muted}
	if cli_volume != "" {cfg.volume = cli_volume}

	// Evaluate CLI disc candidates while self-healing trailing directory args (e.g. Launch Options `--disc <folder>`).
	last_bad_disc := ""
	last_bad_reason := ""
	disc_source := ""
	for cand in disc_args {
		if os.is_dir(cand) {
			if cfg.disc != "" {
				runner_log("ignoring trailing --disc directory argument %q; keeping valid disc %q", cand, cfg.disc)
				fmt.eprintln("parappa2: ignoring trailing folder --disc option:", cand)
				continue
			}
			if found := find_disc_in(cand); found != "" {
				cfg.disc = strings.clone(found)
				disc_source = fmt.tprintf("cli-dir(%s)", cand)
				runner_log("resolved disc inside directory %q -> %q", cand, cfg.disc)
			} else {
				last_bad_disc = cand
				last_bad_reason = "directory contains no .iso, .cue, or .bin disc image"
				runner_log("disc candidate is directory without disc image: %q", cand)
			}
		} else if ok, oerr := file_readable(cand); ok {
			cfg.disc = strings.clone(cand)
			disc_source = "cli"
		} else {
			last_bad_disc = cand
			last_bad_reason = fmt.tprintf("%v", oerr)
			runner_log("disc candidate unusable %q: %v", cand, oerr)
		}
	}

	// Disc fallback order: PS_DISC -> {data}/Recomp/disc.txt -> auto-discover in exe/root/cwd.
	if cfg.disc == "" && ps_disc_env != "" {
		if ok, oerr := file_readable(ps_disc_env); ok {
			cfg.disc = strings.clone(ps_disc_env)
			disc_source = "PS_DISC"
		} else {
			last_bad_disc = ps_disc_env
			last_bad_reason = fmt.tprintf("PS_DISC: %v", oerr)
			runner_log("PS_DISC unusable %q: %v", ps_disc_env, oerr)
		}
	}
	if cfg.disc == "" {
		saved_disc_file, _ := filepath.join({cfg.data_dir, "Recomp", "disc.txt"}, context.temp_allocator)
		if raw_disc, rerr := os.read_entire_file(saved_disc_file, context.temp_allocator); rerr == nil {
			cand := trim_quotes(string(raw_disc))
			if ok, oerr := file_readable(cand); ok {
				cfg.disc = strings.clone(cand)
				disc_source = "Recomp/disc.txt"
			} else if cand != "" {
				last_bad_disc = cand
				last_bad_reason = fmt.tprintf("saved disc.txt: %v", oerr)
				runner_log("saved disc.txt unusable %q: %v", cand, oerr)
			}
		}
	}
	if cfg.disc == "" {
		if found := find_disc_in(exe_dir); found != "" {
			cfg.disc = found
			disc_source = "auto(exe_dir)"
		}
	}
	if cfg.disc == "" && cfg.root != exe_dir {
		if found := find_disc_in(cfg.root); found != "" {
			cfg.disc = found
			disc_source = "auto(root)"
		}
	}
	if cfg.disc == "" && cwd != "" && cwd != exe_dir && cwd != cfg.root {
		if found := find_disc_in(cwd); found != "" {
			cfg.disc = found
			disc_source = "auto(cwd)"
		}
	}

	if ok, d_err := file_readable(cfg.disc); cfg.disc == "" || !ok {
		if last_bad_disc == "" {
			last_bad_disc = cfg.disc if cfg.disc != "" else "(none supplied)"
		}
		if last_bad_reason == "" {
			last_bad_reason = fmt.tprintf("%v", d_err) if cfg.disc != "" else "no disc argument or .iso/.cue/.bin found"
		}
		fatal(2, fmt.tprintf("Disc image not found (tried: %s; reason: %s).\n\nPut your PaRappa the Rapper 2 (USA) .iso in the game folder, drag it onto PaRappa2Runner.exe, or start it with --disc=<iso-file>. In RecompLauncher, run Easy Setup and clear any folder saved in Launch Options.", last_bad_disc, last_bad_reason))
	}
	runner_log("resolved disc=%q (source=%s)", cfg.disc, disc_source)

	// Native blob: explicit --native -> {data}/Recomp/native.bin.
	if cfg.native == "" {
		cand, _ := filepath.join({cfg.data_dir, "Recomp", "native.bin"}, context.allocator)
		if file_exists(cand) {
			cfg.native = cand
		} else {
			cfg.native = cand
		}
	}
	// Outside RecompLauncher nothing else runs Easy Setup: when native.bin is
	// missing or from an older setup, run PaRappa2Prepare from beside this
	// exe on the disc just found (it records the disc in Recomp/disc.txt for
	// the next launch).
	if rl, _ := os.lookup_env("RECOMPLAUNCHER", context.temp_allocator); rl == "" && setup_stale(cfg.native) {
		run_setup(exe_dir, cfg.data_dir, cfg.disc)
	}
	if ok, n_err := file_readable(cfg.native); !ok {
		fatal(2, fmt.tprintf("The recompiled game files were not found at %s (%v).\n\nRun Easy Setup in RecompLauncher, or keep PaRappa2Prepare.exe next to PaRappa2Runner.exe so the game can set itself up.", cfg.native, n_err))
	}
	runner_log("resolved native=%q", cfg.native)
	// The game's calls reach the port's sound only in code built for it, which
	// build.txt says (prepare's EE_HOOKS).
	stamp, _ := filepath.join({filepath.dir(cfg.native), "build.txt"}, context.temp_allocator)
	built, _ := os.read_entire_file(stamp, context.temp_allocator)
	cfg.sound = !sound.old()
	if cfg.sound && !strings.contains(string(built), "\nhooks=0x") {
		runner_log("native.bin is from an older setup: the disc's sound modules play; run Easy Setup again")
		cfg.sound = false
	}
	// The pads, cards and disc too (sys/), from the first hook they added:
	// scePadInit.
	cfg.sys = cfg.sound && !sys.old() && strings.contains(string(built), " 0x0015b2f0 ")
	if cfg.sound && !sys.old() && !cfg.sys {
		runner_log("native.bin is from an older setup: the pads, cards and disc go through the second processor; run Easy Setup again")
	}
	// The movie too (video/), from its hook: movie_play.
	cfg.video = cfg.sys && !video.old() && strings.contains(string(built), " 0x00140ee0")
	if cfg.sys && !video.old() && !cfg.video {
		runner_log("native.bin is from an older setup: the movie plays through the game's movie code; run Easy Setup again")
	}
	cfg.render = cfg.video && strings.contains(string(built), " 0x00145238")
	if cfg.video && !cfg.render && core.env("RENDER") != "" && core.env("RENDER") != "gs" {
		runner_log("native.bin is from an older setup: native renderer hooks unavailable; run Easy Setup again")
	}
	when core.NATIVE_ONLY {
		// No IOP, no GS and no interpreter in this build: a native.bin from an
		// older setup (without the port's hooks) cannot run, and there is no
		// iop.bin to fall back on.
		if !cfg.render {
			fatal(2, "The recompiled game files are from an older setup. Run Easy Setup again in RecompLauncher (or delete the Recomp folder in the data folder and start the game again).")
		}
	} else {
		if !cfg.sound {
			cfg.iop, _ = filepath.join({filepath.dir(cfg.native), "iop.bin"}, context.allocator)
			if ok, i_err := file_readable(cfg.iop); !ok {
				runner_log("no iop.bin beside native.bin (%v): the sound modules run interpreted", i_err)
				cfg.iop = ""
			}
		}
	}
	runner_log("sound: %s", "native" if cfg.sound else "the disc's modules")
	runner_log("pads, cards, disc: %s", "native" if cfg.sys else "through the second processor")
	runner_log("movie: %s", "native" if cfg.video else "the game's movie code")
	runner_log("render: %s", "native" if core.NATIVE_ONLY else (core.env("RENDER") if cfg.render && core.env("RENDER") != "" else "gs"))

	// Ensure user data directories live strictly under {data}.
	for sub in ([]string{"Cards", "Logs", "Cache", "Screenshots"}) {
		p, _ := filepath.join({cfg.data_dir, sub}, context.temp_allocator)
		if merr := os.make_directory_all(p); merr != nil && !(merr == .Exist && os.is_dir(p)) {
			fatal(1, fmt.tprintf("The game cannot create its data folder %s (%v).\n\nIt keeps your saves, settings and logs there. If the game is in a protected folder such as Program Files, move it somewhere you can write to (for example your Documents or Desktop), or start it with --user-dir=<a writable folder>.", p, merr))
		}
	}
	cfg.cards, _ = filepath.join({cfg.data_dir, "Cards"}, context.allocator)
	return
}

apply_runtime_settings :: proc(cfg: Runner_Config) {
	// Keep ps-recomp auxiliary state and screenshots inside {data}, never inside {install}.
	set_env_if_unset("PS_DATA", cfg.data_dir)
	shots_dir, _ := filepath.join({cfg.data_dir, "Screenshots"}, context.temp_allocator)
	set_env_if_unset("PS_SCREENSHOT_DIR", shots_dir)
	if core.env("COMPAT") == "1" {
		return
	}
	// Rhythm timing (as port/src/local.odin): 40 ms of sound queued, and the
	// game judges by the position heard that far back. Either can be set in
	// the environment.
	if n, ok := strconv.parse_int(strings.trim_space(cfg.latency_ms)); ok {
		set_env_if_unset("PS_AUDIO_LATENCY", fmt.tprintf("%d", n))
	}
	if n, ok := strconv.parse_int(strings.trim_space(cfg.offset_ms)); ok {
		set_env_if_unset("PS_AUDIO_OFFSET", fmt.tprintf("%d", n))
	}
	if strings.equal_fold(cfg.show_fps, "true") || cfg.show_fps == "1" {
		set_env_if_unset("PS_FPS", "1")
	}
	set_env_if_unset("PS_AUDIO_LATENCY", "40")
	set_env_if_unset("PS_AUDIO_OFFSET", "0")
	// "auto" (or nothing) leaves PS_SCALE unset: the renderer then picks 3x, or
	// a lower scale on an integrated GPU.
	if n, ok := strconv.parse_int(cfg.scale); ok && n >= 1 && n <= 8 {
		set_env_if_unset("PS_SCALE", cfg.scale)
	}

	if strings.equal_fold(cfg.fullscreen, "true") || cfg.fullscreen == "1" {
		set_env_if_unset("PS_FULLSCREEN", "1")
	} else {
		set_env_if_unset("PS_FULLSCREEN", "0")
	}

	if strings.equal_fold(cfg.muted, "true") || cfg.muted == "1" {
		set_env_if_unset("PS_MUTE", "1")
	} else {
		set_env_if_unset("PS_MUTE", "0")
	}

	if cfg.volume != "" {
		vol_str := strings.trim_suffix(strings.trim_space(cfg.volume), "%")
		if v, ok := strconv.parse_f64(vol_str); ok {
			vol := clamp(int(v + 0.5), 0, 100)
			set_env_if_unset("PS_VOLUME", fmt.tprintf("%d", vol))
		}
	} else {
		set_env_if_unset("PS_VOLUME", "100")
	}

	runner_log(
		"settings: PS_SCALE=%s PS_FULLSCREEN=%s PS_MUTE=%s PS_VOLUME=%s PS_AUDIO_LATENCY=%s PS_AUDIO_OFFSET=%s PS_FPS=%s",
		os.get_env("PS_SCALE", context.temp_allocator),
		os.get_env("PS_FULLSCREEN", context.temp_allocator),
		os.get_env("PS_MUTE", context.temp_allocator),
		os.get_env("PS_VOLUME", context.temp_allocator),
		os.get_env("PS_AUDIO_LATENCY", context.temp_allocator),
		os.get_env("PS_AUDIO_OFFSET", context.temp_allocator),
		os.get_env("PS_FPS", context.temp_allocator),
	)
}

// Whether native.bin is missing or from a setup without the port's render
// hooks (build.txt), which this build cannot run.
@(private = "file")
setup_stale :: proc(native: string) -> bool {
	if ok, _ := file_readable(native); !ok {return true}
	stamp, _ := filepath.join({filepath.dir(native), "build.txt"}, context.temp_allocator)
	built, _ := os.read_entire_file(stamp, context.temp_allocator)
	return !strings.contains(string(built), " 0x00145238")
}

// Easy Setup without RecompLauncher: PaRappa2Prepare --data <data> --disc
// <disc>, waited for; its own log is Logs/prepare.log.
@(private = "file")
run_setup :: proc(exe_dir, data_dir, disc: string) {
	exe := "PaRappa2Prepare.exe" when ODIN_OS == .Windows else "PaRappa2Prepare"
	prep, _ := filepath.join({exe_dir, exe}, context.temp_allocator)
	if !file_exists(prep) {
		runner_log("setup: %s not found; cannot set up without RecompLauncher", prep)
		return
	}
	runner_log("setup: running %s --data %q --disc %q", prep, data_dir, disc)
	fmt.eprintln("parappa2: first launch: recompiling the game from your disc (a few seconds)...")
	p, err := os.process_start({command = {prep, "--data", data_dir, "--disc", disc}})
	if err != nil {
		runner_log("setup: cannot start: %v", err)
		return
	}
	st, werr := os.process_wait(p)
	runner_log("setup: exited %d (%v)", st.exit_code, werr)
}
