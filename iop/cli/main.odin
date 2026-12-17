// iopc: the standalone build's IOP step.
//
// Usage: iopc <disc image> <out>
package main

import "core:fmt"
import "core:os"
import iop ".."
import "ps:core"

main :: proc() {
	if len(os.args) != 3 {
		fmt.eprintln("usage: iopc <disc image> <out>")
		os.exit(2)
	}
	st, err := iop.write(os.args[1], core.NATIVE_ARCH_NAME, os.args[2])
	if err != "" {
		fmt.eprintln("iopc:", err)
		os.exit(1)
	}
	fmt.printfln("iop: %d functions and %d import stubs, %d bytes; %d text words no function reaches -> %s", st.functions, st.stubs, st.bytes, st.unreached, os.args[2])
}
