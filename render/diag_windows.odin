#+build windows
package render

import "core:fmt"
import win "core:sys/windows"

// The active power plan's name and the Windows 11 power mode (the overlay
// the battery flyout sets), from powrprof.dll loaded at the call; "" when
// neither can be read.
@(private)
power_plan :: proc() -> string {
	lib := win.LoadLibraryW(win.L("powrprof.dll"))
	if lib == nil {return ""}
	defer win.FreeLibrary(lib)
	Get_Active :: #type proc "system" (root: rawptr, guid: ^^win.GUID) -> u32
	Read_Name :: #type proc "system" (root: rawptr, scheme, sub, setting: ^win.GUID, buf: [^]u8, size: ^u32) -> u32
	Get_Overlay :: #type proc "system" (guid: ^win.GUID) -> u32
	get_active := cast(Get_Active)win.GetProcAddress(lib, "PowerGetActiveScheme")
	read_name := cast(Read_Name)win.GetProcAddress(lib, "PowerReadFriendlyName")
	get_overlay := cast(Get_Overlay)win.GetProcAddress(lib, "PowerGetEffectiveOverlayScheme")
	plan := ""
	if get_active != nil {
		g: ^win.GUID
		if get_active(nil, &g) == 0 && g != nil {
			defer win.LocalFree(rawptr(g))
			name := ""
			if read_name != nil {
				buf: [256]u16
				size := u32(size_of(buf))
				if read_name(nil, g, nil, nil, ([^]u8)(&buf[0]), &size) == 0 {
					n := 0
					for n < len(buf) && buf[n] != 0 {n += 1}
					name, _ = win.utf16_to_utf8(buf[:n], context.temp_allocator)
				}
			}
			plan = fmt.tprintf("power plan %q (%s)", name, guid_str(g^))
		}
	}
	if get_overlay != nil {
		o: win.GUID
		if get_overlay(&o) == 0 {
			mode := "unknown"
			switch guid_str(o) {
			case "00000000-0000-0000-0000-000000000000": mode = "balanced"
			case "961cc777-2547-4f9d-8174-7d86181b8a7a": mode = "best power efficiency"
			case "3af9b8d9-7c97-431d-ad78-34a8bfea439f": mode = "better performance"
			case "ded574b5-45a0-4f42-8737-46345c09c238": mode = "best performance"
			}
			plan = fmt.tprintf("%s%spower mode %s (%s)", plan, plan != "" ? ", " : "", mode, guid_str(o))
		}
	}
	return plan
}

@(private = "file")
guid_str :: proc(g: win.GUID) -> string {
	d := g.Data4
	return fmt.tprintf("%08x-%04x-%04x-%02x%02x-%02x%02x%02x%02x%02x%02x", g.Data1, g.Data2, g.Data3, d[0], d[1], d[2], d[3], d[4], d[5], d[6], d[7])
}
