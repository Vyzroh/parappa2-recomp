// Recomp Achievements SDK bindings for PaRappa2Runner.
// Inert (zero network calls, zero overhead) when launched outside RecompLauncher
// (RL_SESSION unset and RL_ACH_TEST unset).
package main

import "base:intrinsics"
import "core:c"
import mem "ps:ps2/mem"

RL_ACH_ENABLED :: #config(RL_ACH, false)
PORT_VERSION :: #config(PORT_VERSION, "0.1.0")

when RL_ACH_ENABLED {
	when ODIN_OS == .Windows {
		foreign import rl_ach {
			"../../build/rl_ach/rl_achievements.lib",
			"system:libucrt.lib",
			"system:libvcruntime.lib",
			"system:libcmt.lib",
			"system:legacy_stdio_definitions.lib",
		}
	} else {
		foreign import rl_ach {
			"../../build/rl_ach/librl_achievements.a",
			"system:pthread",
			"system:m",
		}
	}

	Rl_Ach_Read_Fn :: #type proc "c" (address: u32, buffer: [^]u8, num_bytes: u32, ud: rawptr) -> u32

	@(default_calling_convention = "c")
	foreign rl_ach {
		rl_ach_set_info :: proc(game_id: cstring, version: cstring) ---
		rl_ach_init :: proc(console: cstring, read: Rl_Ach_Read_Fn, ud: rawptr) -> c.int ---
		rl_ach_frame :: proc() ---
		rl_ach_shutdown :: proc() ---
	}

	@(private = "file")
	read_ps2_ram :: proc "c" (address: u32, buffer: [^]u8, num_bytes: u32, ud: rawptr) -> u32 {
		if buffer == nil || num_bytes == 0 || len(mem.ram) == 0 {
			return 0
		}
		off := address & 0x1fffffff
		if off >= u32(len(mem.ram)) {
			return 0
		}
		avail := u32(len(mem.ram)) - off
		n := min(num_bytes, avail)
		intrinsics.mem_copy(buffer, &mem.ram[off], n)
		return n
	}

	ach_init :: proc() {
		rl_ach_set_info("parappa2-recomp", PORT_VERSION)
		_ = rl_ach_init("ps2", read_ps2_ram, nil)
	}

	ach_frame :: proc() {
		rl_ach_frame()
	}

	ach_shutdown :: proc() {
		rl_ach_shutdown()
	}
} else {
	ach_init :: proc() {}
	ach_frame :: proc() {}
	ach_shutdown :: proc() {}
}
