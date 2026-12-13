// CLI argument, {data}/config.ini, and standalone disc/path resolution for PaRappa2Runner.
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "ps:core"

Runner_Config :: struct {
	root:     string,
	data_dir: string,
	disc:     string,
	native:   string,
	cards:    string,
	// Resolved settings (empty = leave env default)
	scale:      string,
	backend:    string, // "Vulkan" or "Software"
	upscaler:   string, // "linear" or "fsr1"
	fullscreen: string, // "true" or "false"
	muted:      string, // "true" or "false"
	volume:     string, // "0".."100"
}

@(private = "file")
file_exists :: proc(path: string) -> bool {
	if path == "" {return false}
	info, err := os.stat(path, context.temp_allocator)
	if err != nil {return false}
	return info.type == .Regular
}

@(private = "file")
find_iso_in :: proc(dir: string) -> string {
	preferred, _ := filepath.join({dir, "PaRappa the Rapper 2 (USA) (En,Ja).iso"}, context.allocator)
	if file_exists(preferred) {return preferred}
	entries, err := os.read_all_directory_by_path(dir, context.temp_allocator)
	if err != nil {return ""}
	for e in entries {
		if e.type == .Regular && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".iso") {
			p, _ := filepath.join({dir, e.name}, context.allocator)
			return p
		}
	}
	return ""
}

@(private = "file")
load_ini :: proc(path: string, cfg: ^Runner_Config) {
	raw, err := os.read_entire_file(path, context.temp_allocator)
	if err != nil {return}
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
		case "Video/upscaler":
			cfg.upscaler = strings.clone(val)
		case "Video/fullscreen":
			cfg.fullscreen = strings.clone(val)
		case "Audio/muted":
			cfg.muted = strings.clone(val)
		case "Audio/volume":
			cfg.volume = strings.clone(val)
		}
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
	base := filepath.base(exe_dir)
	if base == "build" || base == "port" || base == ".build" {
		cfg.root = filepath.dir(exe_dir)
	} else {
		cfg.root = exe_dir
	}

	// Track explicit CLI overrides so they beat config.ini.
	cli_scale, cli_backend, cli_upscaler, cli_fullscreen, cli_muted, cli_volume: string

	args := os.args[1:]
	for i := 0; i < len(args); i += 1 {
		a := args[i]
		switch {
		case a == "--user-dir" || a == "--data":
			if i + 1 < len(args) {i += 1; cfg.data_dir = args[i]}
		case strings.has_prefix(a, "--user-dir="):
			cfg.data_dir = a[len("--user-dir="):]
		case strings.has_prefix(a, "--data="):
			cfg.data_dir = a[len("--data="):]
		case a == "--disc" || a == "--game":
			if i + 1 < len(args) {i += 1; cfg.disc = args[i]}
		case strings.has_prefix(a, "--disc="):
			cfg.disc = a[len("--disc="):]
		case strings.has_prefix(a, "--game="):
			cfg.disc = a[len("--game="):]
		case a == "--native":
			if i + 1 < len(args) {i += 1; cfg.native = args[i]}
		case strings.has_prefix(a, "--native="):
			cfg.native = a[len("--native="):]
		case a == "--scale":
			if i + 1 < len(args) {i += 1; cli_scale = args[i]}
		case strings.has_prefix(a, "--scale="):
			cli_scale = a[len("--scale="):]
		case a == "--backend":
			if i + 1 < len(args) {i += 1; cli_backend = args[i]}
		case strings.has_prefix(a, "--backend="):
			cli_backend = a[len("--backend="):]
		case a == "--sw":
			cli_backend = "Software"
		case a == "--upscaler":
			if i + 1 < len(args) {i += 1; cli_upscaler = args[i]}
		case strings.has_prefix(a, "--upscaler="):
			cli_upscaler = a[len("--upscaler="):]
		case a == "--fullscreen":
			cli_fullscreen = "true"
		case a == "--windowed":
			cli_fullscreen = "false"
		case a == "--mute":
			cli_muted = "true"
		case a == "--no-mute":
			cli_muted = "false"
		case a == "--volume":
			if i + 1 < len(args) {i += 1; cli_volume = args[i]}
		case strings.has_prefix(a, "--volume="):
			cli_volume = a[len("--volume="):]
		case !strings.has_prefix(a, "-") && cfg.disc == "":
			if file_exists(a) {cfg.disc = a}
		}
	}

	if cfg.data_dir == "" {
		if env_data, ok := os.lookup_env("RECOMPLAUNCHER_DATA", context.allocator); ok && env_data != "" {
			cfg.data_dir = env_data
		} else {
			cfg.data_dir, _ = filepath.join({cfg.root, ".local"}, context.allocator)
		}
	}

	// Load {data}/config.ini before applying explicit CLI overrides.
	ini_path, _ := filepath.join({cfg.data_dir, "config.ini"}, context.temp_allocator)
	load_ini(ini_path, &cfg)

	if cli_scale != "" {cfg.scale = cli_scale}
	if cli_backend != "" {cfg.backend = cli_backend}
	if cli_upscaler != "" {cfg.upscaler = cli_upscaler}
	if cli_fullscreen != "" {cfg.fullscreen = cli_fullscreen}
	if cli_muted != "" {cfg.muted = cli_muted}
	if cli_volume != "" {cfg.volume = cli_volume}

	// Disc fallback order: CLI -> PS_DISC -> auto-discover in exe/root dirs.
	if cfg.disc == "" {
		if env_disc, ok := core.env_lookup("DISC"); ok && file_exists(env_disc) {
			cfg.disc = env_disc
		}
	}
	if cfg.disc == "" {
		cfg.disc = find_iso_in(exe_dir)
	}
	if cfg.disc == "" && cfg.root != exe_dir {
		cfg.disc = find_iso_in(cfg.root)
	}
	if cfg.disc == "" || !file_exists(cfg.disc) {
		fmt.eprintln("parappa2: disc image not found. Run setup or pass --disc <path-to-iso>.")
		os.exit(2)
	}

	// Native blob: explicit --native -> {data}/Recomp/native.bin.
	if cfg.native == "" {
		cand, _ := filepath.join({cfg.data_dir, "Recomp", "native.bin"}, context.allocator)
		if file_exists(cand) {
			cfg.native = cand
		}
	}
	if cfg.native == "" || !file_exists(cfg.native) {
		fmt.eprintln("parappa2: recompiled native.bin not found under", cfg.data_dir)
		fmt.eprintln("Run PaRappa2Prepare first to recompile your PaRappa the Rapper 2 disc.")
		os.exit(2)
	}

	// Ensure user data directories live strictly under {data}.
	for sub in ([]string{"Cards", "Logs", "Mods", "Cache", "Screenshots"}) {
		p, _ := filepath.join({cfg.data_dir, sub}, context.temp_allocator)
		if merr := os.make_directory_all(p); merr != nil && !(merr == .Exist && os.is_dir(p)) {
			fmt.eprintln("parappa2: cannot create directory", p, merr)
			os.exit(1)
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
	if cfg.scale != "" {
		if n, ok := strconv.parse_int(cfg.scale); ok && n >= 1 && n <= 8 {
			set_env_if_unset("PS_SCALE", cfg.scale)
		}
	} else {
		set_env_if_unset("PS_SCALE", "3")
	}

	if strings.equal_fold(cfg.backend, "software") || strings.equal_fold(cfg.backend, "sw") {
		set_env_if_unset("PS_SW", "1")
	} else if cfg.backend != "" {
		set_env_if_unset("PS_SW", "0")
	}

	if strings.equal_fold(cfg.upscaler, "fsr1") {
		set_env_if_unset("PS_UPSCALER", "fsr1")
	}

	if strings.equal_fold(cfg.fullscreen, "true") || cfg.fullscreen == "1" {
		set_env_if_unset("PS_FULLSCREEN", "1")
	}

	if strings.equal_fold(cfg.muted, "true") || cfg.muted == "1" {
		set_env_if_unset("PS_MUTE", "1")
	}

	if cfg.volume != "" {
		vol_str := strings.trim_suffix(strings.trim_space(cfg.volume), "%")
		if v, ok := strconv.parse_f64(vol_str); ok {
			vol := clamp(int(v + 0.5), 0, 100)
			set_env_if_unset("PS_VOLUME", fmt.tprintf("%d", vol))
		}
	}
}
