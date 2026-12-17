// Local configuration and disc discovery for the PaRappa the Rapper 2 PC port.
package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "ps:core"

Local :: struct {
	root, image, cards: string,
	iop: string, // the IOP modules' machine code, "" when it was not built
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
	if file_exists(preferred) {
		return preferred
	}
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

local_read :: proc() -> (l: Local) {
	exe_dir, err := os.get_executable_directory(context.allocator)
	if err != nil {
		fmt.eprintln("parappa2: cannot find executable directory:", err)
		os.exit(1)
	}
	// If running from build/ or port/, the repo root is the parent directory.
	base := filepath.base(exe_dir)
	if base == "build" || base == "port" || base == ".build" {
		l.root = filepath.dir(exe_dir)
	} else {
		l.root = exe_dir
	}

	// 1. CLI argument: PaRappa2.exe <path-to-iso>
	if len(os.args) > 1 && file_exists(os.args[1]) {
		l.image = os.args[1]
	}

	// 2. Environment variable: PS_DISC
	if l.image == "" {
		if env_disc, ok := core.env_lookup("DISC"); ok && file_exists(env_disc) {
			l.image = env_disc
		}
	}

	// 3. local.tsv (image\t<path>)
	if l.image == "" {
		tsv_path, _ := filepath.join({l.root, "local.tsv"}, context.temp_allocator)
		if text, rerr := os.read_entire_file(tsv_path, context.temp_allocator); rerr == nil {
			rest := string(text)
			for line in strings.split_lines_iterator(&rest) {
				key, _, value := strings.partition(strings.trim_right(line, "\r"), "\t")
				if key == "image" && value != "" {
					if file_exists(value) {
						l.image = strings.clone(value)
					} else {
						rel, _ := filepath.join({l.root, value}, context.allocator)
						if file_exists(rel) {
							l.image = rel
						}
					}
				}
			}
		}
	}

	// 4. Auto-discover ISO in executable directory or repo root.
	if l.image == "" {
		l.image = find_iso_in(exe_dir)
	}
	if l.image == "" && l.root != exe_dir {
		l.image = find_iso_in(l.root)
	}
	if l.image == "" {
		fmt.eprintln("parappa2: no PaRappa the Rapper 2 ISO found.")
		fmt.eprintln("Place your PS2 ISO dump in the project folder, set PS_DISC, or pass it as an argument.")
		os.exit(1)
	}

	// The sound modules' code, built by setup.sh beside the executable, for
	// PS_SOUND=old. Without it the runtime interprets them.
	l.iop, _ = filepath.join({exe_dir, "iop.bin"}, context.allocator)
	if !file_exists(l.iop) {l.iop = ""}

	// Memory card directory: <root>/.local/cards
	l.cards, _ = filepath.join({l.root, ".local", "cards"}, context.allocator)
	if merr := os.make_directory_all(l.cards); merr != nil && !(merr == .Exist && os.is_dir(l.cards)) {
		fmt.eprintln("parappa2: cannot create memory card directory", l.cards, merr)
		os.exit(1)
	}
	return
}

settings_apply_port :: proc(l: Local) {
	if _, set := os.lookup_env("PS_SCREENSHOT_DIR", context.temp_allocator); !set {
		shots_dir, _ := filepath.join({l.root, "screenshots"}, context.temp_allocator)
		_ = os.set_env("PS_SCREENSHOT_DIR", shots_dir)
	}
	// A rhythm game wants little sound queued: 40 ms (the runtime's Windows
	// default is 80), and the game told the position heard 40 ms back, so a
	// tap on the beat as heard lands a little after it, where the judge
	// rewards it (stage 8 autoplay sweep). Either can be set in the
	// environment.
	for d in ([][2]string{{"PS_AUDIO_LATENCY", "40"}, {"PS_AUDIO_OFFSET", "0"}}) {
		if _, set := os.lookup_env(d[0], context.temp_allocator); !set {_ = os.set_env(d[0], d[1])}
	}
	if core.env("COMPAT") != "1" && !core.settings_apply(l.root) {
		os.exit(1)
	}
}
