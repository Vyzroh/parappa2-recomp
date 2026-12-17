#+build !windows
package main

// PS_HITCH is a Windows-only diagnostic (hitch_windows.odin).
hitch_start :: proc() -> bool {return true}
