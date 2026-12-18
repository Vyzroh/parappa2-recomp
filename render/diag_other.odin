#+build !windows
package render

// No power plan outside Windows (diag_windows.odin).
@(private)
power_plan :: proc() -> string {return ""}
