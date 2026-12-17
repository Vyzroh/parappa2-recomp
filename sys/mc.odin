// The memory cards: Sony's EE libmc, answered here instead of by mcserv on
// the second processor.
//
// The game's libmc (0x168150-0x169908) sends each command to mcserv as a
// SIF RPC that does not wait, and the game asks for the outcome with
// sceMcSync. The functions here take the place of libmc's and hand the same
// request to the runtime's mcserv directly (iop.mcserv_call), so the cards
// are the same host directories in the same format, with the same rollback
// and save-state handling, whichever path wrote them.
//
// What follows is read from libmc's own code in the game (observed), unless
// a comment says inferred:
//
// - Every command first takes libmc's semaphore with PollSema; when that
//   fails (a command not yet synced, or no sceMcInit yet: the semaphore id
//   starts at -1) it returns -200. A path command with a NULL or empty name
//   gives the semaphore back and returns -210.
// - It then sends the request with sceSifCallRpc and, when that succeeds,
//   notes the command number (libmc's "last command" word) and returns 0,
//   still holding the semaphore. sceMkdir is sceMcOpen with flags 0x40 and
//   notes 0x0b instead of 0x02.
// - sceMcSync(mode, &cmd, &result): -1 with no command noted (nothing
//   written). Otherwise, while the RPC is not done, mode 1 returns 0 (after
//   writing cmd) and mode 0 sleeps until it is. Once done it writes cmd,
//   clears the noted command, writes the server's first reply word as
//   result, gives the semaphore back and returns 1.
// - GetInfo, Chdir and Read have an end function that the RPC's completion
//   runs: GetInfo copies type, free clusters and format from its reply block
//   to the caller's pointers, Chdir copies the old directory to the caller's
//   buffer, Read copies the unaligned head and tail the server left in its
//   param block (mcserv leaves none).
//
// The runtime's mcserv answers at once: it runs when the request's SIF
// packet is sent and writes the reply words into EE RAM then, and its
// RPC_END is due at that cycle, delivered at the next event check, which
// recompiled code makes at every function entry (sceMcSync's own call to
// sceSifCheckStatRpc is one). So sceMcSync never saw a command busy in the
// old path, and here every command is done when it returns (inferred from
// the runtime's code, not traced). The end functions ran at that delivery;
// here they run before the command returns.
//
// libmc's state stays where libmc keeps it, in game RAM and the kernel's
// semaphore: the noted command, the reply words, GetInfo's reply block and
// pointers, Chdir's directory buffer, and the semaphore itself, created
// with the same parameters at sceMcInit. Snapshots hold all of it already,
// and a save state taken on either path loads on the other.
package sys

import cpu "ps:ps2/cpu"
import iop "ps:ps2/iop"
import kernel "ps:ps2/kernel"

MC_INIT :: 0x00168150
MC_CHANGE_THREAD_PRIORITY :: 0x00168338
MC_GET_SLOT_MAX :: 0x001683f0 // unnamed in symbols.tsv; fno 0x15, inferred
MC_OPEN :: 0x001684b0
MC_MKDIR :: 0x001685e8
MC_CLOSE :: 0x00168620
MC_SEEK :: 0x001686d8
MC_READ :: 0x00168840
MC_WRITE :: 0x00168960
MC_SYNC :: 0x00168b50
MC_GET_INFO :: 0x00168c88
MC_GET_DIR :: 0x00168e10
MC_CHDIR :: 0x00168ff0
MC_FORMAT :: 0x00169140
MC_DELETE :: 0x00169208
MC_FLUSH :: 0x00169330
MC_UNFORMAT :: 0x00169728

// libmc's SetFileInfo (0x1693e8, fno 0x0e), Rename (0x1695c0, fno 0x0e)
// and GetEntSpace (0x1697f0, fno 0x12) are not replaced: the game never
// calls them.
MC_HOOKS :: [?]u32{
	MC_INIT,
	MC_CHANGE_THREAD_PRIORITY,
	MC_GET_SLOT_MAX,
	MC_OPEN,
	MC_MKDIR,
	MC_CLOSE,
	MC_SEEK,
	MC_READ,
	MC_WRITE,
	MC_SYNC,
	MC_GET_INFO,
	MC_GET_DIR,
	MC_CHDIR,
	MC_FORMAT,
	MC_DELETE,
	MC_FLUSH,
	MC_UNFORMAT,
}

// libmc's variables in game RAM.
@(private = "file") MC_LAST_CMD :: 0x0037b808 // command awaiting sceMcSync, 0 none
@(private = "file") MC_SEMA :: 0x0037b80c // semaphore id, -1 before sceMcInit
@(private = "file") MC_RDATA :: 0x01c82280 // the server's reply words
@(private = "file") MC_INFO :: 0x01c811c0 // GetInfo's reply block, Read's param block
@(private = "file") MC_INFO_PTRS :: 0x01c80ce8 // GetInfo's type, free and format pointers
@(private = "file") MC_DIR_BUF :: 0x01c81280 // Chdir's old directory

// Results libmc makes itself.
@(private = "file") MC_BUSY :: -200 // the semaphore was taken
@(private = "file") MC_NO_NAME :: -210 // NULL or empty name

// mcserv's version numbers sceMcInit requires.
@(private = "file") MC_SERV_VERSION :: 0x20a
@(private = "file") MC_MAN_VERSION :: 0x20e

mc_start :: proc() -> bool {
	cpu.register(MC_INIT, proc() {ret(u32(mc_init()))})
	cpu.register(MC_CHANGE_THREAD_PRIORITY, proc() {
		req, ok := mc_begin()
		if !ok {return}
		mc_put(req, 5, arg(0))
		mc_send(0x14, req)
	})
	cpu.register(MC_GET_SLOT_MAX, proc() {ret(u32(mc_get_slot_max(arg(0))))})
	cpu.register(MC_OPEN, proc() {mc_open(arg(0), arg(1), arg(2), arg(3), 0x02)})
	// sceMcMkdir(port, slot, name): sceMcOpen with flags 0x40, noted as 0x0b.
	cpu.register(MC_MKDIR, proc() {mc_open(arg(0), arg(1), arg(2), iop.MC_CREATE_DIR, 0x0b)})
	cpu.register(MC_CLOSE, proc() {
		req, ok := mc_begin()
		if !ok {return}
		mc_put(req, 0, arg(0))
		mc_send(0x03, req)
	})
	// sceMcSeek(fd, offset, origin).
	cpu.register(MC_SEEK, proc() {
		req, ok := mc_begin()
		if !ok {return}
		mc_put(req, 0, arg(0))
		mc_put(req, 4, arg(1))
		mc_put(req, 5, arg(2))
		mc_send(0x04, req)
	})
	cpu.register(MC_READ, proc() {mc_read(arg(0), arg(1), arg(2))})
	cpu.register(MC_WRITE, proc() {mc_write(arg(0), arg(1), arg(2))})
	cpu.register(MC_SYNC, proc() {ret(u32(mc_sync(arg(0), arg(1), arg(2))))})
	cpu.register(MC_GET_INFO, proc() {mc_get_info(arg(0), arg(1), arg(2), arg(3), arg(4))})
	// sceMcGetDir(port, slot, name, flags, max entries, table).
	cpu.register(MC_GET_DIR, proc() {
		req, ok := mc_begin_named(arg(2))
		if !ok {return}
		mc_put(req, 0, arg(0))
		mc_put(req, 1, arg(1))
		mc_put(req, 2, arg(3))
		mc_put(req, 3, arg(4))
		mc_put(req, 4, arg(5))
		mc_send(0x0d, req)
	})
	cpu.register(MC_CHDIR, proc() {mc_chdir(arg(0), arg(1), arg(2), arg(3))})
	// sceMcFormat(port, slot), sceMcUnformat(port, slot).
	cpu.register(MC_FORMAT, proc() {
		req, ok := mc_begin()
		if !ok {return}
		mc_put(req, 1, arg(0))
		mc_put(req, 2, arg(1))
		mc_send(0x10, req)
	})
	cpu.register(MC_UNFORMAT, proc() {
		req, ok := mc_begin()
		if !ok {return}
		mc_put(req, 1, arg(0))
		mc_put(req, 2, arg(1))
		mc_send(0x11, req)
	})
	// sceMcDelete(port, slot, name).
	cpu.register(MC_DELETE, proc() {
		req, ok := mc_begin_named(arg(2))
		if !ok {return}
		mc_put(req, 0, arg(0))
		mc_put(req, 1, arg(1))
		mc_send(0x0f, req)
	})
	cpu.register(MC_FLUSH, proc() {
		req, ok := mc_begin()
		if !ok {return}
		mc_put(req, 0, arg(0))
		mc_send(0x0a, req)
	})
	return true
}

// A word of the game's memory; 0 where it has none.
@(private = "file")
mc_rd :: proc(a: u32) -> u32 {
	b := game_mem(a, 4)
	return b == nil ? 0 : (^u32)(raw_data(b))^
}

@(private = "file")
mc_wr :: proc(a, v: u32) {
	if b := game_mem(a, 4); b != nil {(^u32)(raw_data(b))^ = v}
}

// Word n of a request.
@(private = "file")
mc_put :: proc(req: []u8, n: int, v: u32) {
	(^u32)(&req[4 * n])^ = v
}

// What every command does first: take libmc's semaphore, or return -200.
// The request it gives is zeroed, on the temporary allocator.
@(private = "file")
mc_begin :: proc() -> (req: []u8, ok: bool) {
	// The card's state is outside RAM: a loop that calls libmc does work.
	cpu.spin_dirty |= cpu.SPIN_SIDE
	if kernel.poll_sema(i32(mc_rd(MC_SEMA))) < 0 {
		mc_ret(MC_BUSY)
		return nil, false
	}
	return make([]u8, iop.MC_REQUEST_SIZE, context.temp_allocator), true
}

// mc_begin for a path command: then a NULL or empty name gives the
// semaphore back and returns -210; else the name, at most 0x3ff bytes, is
// in the request at 0x14.
@(private = "file")
mc_begin_named :: proc(name: u32) -> (req: []u8, ok: bool) {
	req = mc_begin() or_return
	s := name == 0 ? "" : game_str(name, 0x3ff)
	if s == "" {
		mc_release()
		mc_ret(MC_NO_NAME)
		return nil, false
	}
	copy(req[0x14:0x413], s)
	return req, true
}

// Return a negative result to the game.
@(private = "file")
mc_ret :: proc(v: i32) {
	ret(u32(v))
}

@(private = "file")
mc_release :: proc() {
	kernel.signal_sema(i32(mc_rd(MC_SEMA)))
}

// Run a request, keep the reply word where libmc's RPC receives it, note the
// command for sceMcSync and return 0, as sceSifCallRpc succeeding.
// Whether a command awaits sceMcSync.
@(private)
mc_pending :: proc() -> bool {
	return mc_rd(MC_LAST_CMD) != 0
}

@(private = "file")
mc_send :: proc(fno: u32, req: []u8, cmd: u32 = 0) {
	r := mc_serve(fno, req)
	mc_wr(MC_RDATA, u32(r))
	mc_wr(MC_LAST_CMD, cmd != 0 ? cmd : fno)
	ret(0)
}

@(private = "file")
mc_serve :: proc(fno: u32, req: []u8) -> i32 {
	r, ok := iop.mcserv_call(fno, req)
	if !ok {unknown("mcserv fno", fno)}
	return r
}

// sceMcInit: create the semaphore if there is none (max 1, count 1), finish
// a command still noted as sceMcSync(0) would, bind to mcserv and ask its
// versions (fno 0xfe): the reply's first word, or -120 or -121 for an
// mcserv or mcman older than it needs. The bind is the runtime's business no
// more: nothing here binds.
@(private = "file")
mc_init :: proc() -> i32 {
	cpu.spin_dirty |= cpu.SPIN_SIDE
	if i32(mc_rd(MC_SEMA)) < 0 {
		// The parameter block where libmc's frame has it, below the caller's
		// stack: max count and initial count 1, option 0; the attribute word
		// is left as found, as libmc leaves it.
		param := u32(cpu.reg(&cpu.state.r, 29).d[0]) - 0xb0 + 0x10
		mc_wr(param + 4, 1)
		mc_wr(param + 8, 1)
		mc_wr(param + 0x14, 0)
		mc_wr(MC_SEMA, u32(i32(kernel.create_sema(param))))
	}
	mc_sync(0, 0, 0)
	// libmc's WaitSema and SignalSema around the call leave the count as
	// it was.
	req := make([]u8, iop.MC_REQUEST_SIZE, context.temp_allocator)
	mc_serve(0xfe, req)
	if b := game_mem(MC_RDATA, 12); b != nil {copy(b, req[:12])}
	w := ([^]u32)(raw_data(req))
	if i32(w[1]) < MC_SERV_VERSION {return -120}
	if i32(w[2]) < MC_MAN_VERSION {return -121}
	return i32(w[0])
}

// sceMcSync(mode, &cmd, &result). Every command is done when it returns, so
// mode 0's sleep and mode 1's busy answer never come.
@(private = "file")
mc_sync :: proc(mode, cmd, result: u32) -> i32 {
	cpu.spin_dirty |= cpu.SPIN_SIDE
	last := mc_rd(MC_LAST_CMD)
	if last == 0 {return -1}
	if cmd != 0 {mc_wr(cmd, last)}
	mc_wr(MC_LAST_CMD, 0)
	if result != 0 {mc_wr(result, mc_rd(MC_RDATA))}
	mc_release()
	return 1
}

// sceMcGetSlotMax(port) waits for its RPC: the reply's first word, the
// semaphore given back, no command noted.
@(private = "file")
mc_get_slot_max :: proc(port: u32) -> i32 {
	req, ok := mc_begin()
	if !ok {return MC_BUSY}
	mc_put(req, 1, port)
	r := mc_serve(0x15, req)
	mc_wr(MC_RDATA, u32(r))
	mc_release()
	return r
}

// sceMcOpen(port, slot, name, flags); sceMcMkdir notes cmd 0x0b.
@(private = "file")
mc_open :: proc(port, slot, name, flags, cmd: u32) {
	req, ok := mc_begin_named(name)
	if !ok {return}
	mc_put(req, 0, port)
	mc_put(req, 1, slot)
	mc_put(req, 2, flags)
	mc_send(0x02, req, cmd)
}

// sceMcRead(fd, buffer, size): the server writes the whole read into the
// buffer and clears the param block's head and tail counts, so the end
// function copies nothing.
@(private = "file")
mc_read :: proc(fd, buf, size: u32) {
	req, ok := mc_begin()
	if !ok {return}
	mc_put(req, 0, fd)
	mc_put(req, 3, size)
	mc_put(req, 6, buf)
	mc_put(req, 7, MC_INFO)
	mc_send(0x05, req)
}

// sceMcWrite(fd, buffer, size). Up to 16 bytes all travel in the request;
// past that the request carries the bytes before the buffer's next 16-byte
// boundary and the server reads the rest from RAM.
@(private = "file")
mc_write :: proc(fd, buf, size: u32) {
	req, ok := mc_begin()
	if !ok {return}
	mc_put(req, 0, fd)
	head, rest, from := size, u32(0), u32(0)
	if i32(size) > 16 {
		head = ((buf - 1) & 0xfffffff0) - (buf - 16)
		rest, from = size - head, buf + head
	}
	mc_put(req, 3, rest)
	mc_put(req, 5, head)
	mc_put(req, 6, from)
	if b := game_mem(buf, min(head, 16)); b != nil {copy(req[0x20:0x30], b)}
	mc_send(0x06, req)
}

// sceMcGetInfo(port, slot, &type, &free, &format): the server fills the
// reply block for the pointers given, and the end function copies the
// block's words 0, 1 and 0x24 to them.
@(private = "file")
mc_get_info :: proc(port, slot, type, free, format: u32) {
	req, ok := mc_begin()
	if !ok {return}
	mc_put(req, 1, port)
	mc_put(req, 2, slot)
	mc_put(req, 3, u32(format != 0))
	mc_put(req, 4, u32(free != 0))
	mc_put(req, 5, u32(type != 0))
	mc_put(req, 7, MC_INFO)
	mc_wr(MC_INFO_PTRS, type)
	mc_wr(MC_INFO_PTRS + 4, free)
	mc_wr(MC_INFO_PTRS + 8, format)
	mc_send(0x01, req)
	if p := mc_rd(MC_INFO_PTRS); p != 0 {mc_wr(p, mc_rd(MC_INFO))}
	if p := mc_rd(MC_INFO_PTRS + 4); p != 0 {mc_wr(p, mc_rd(MC_INFO + 4))}
	if p := mc_rd(MC_INFO_PTRS + 8); p != 0 {mc_wr(p, mc_rd(MC_INFO + 0x90))}
}

// sceMcChdir(port, slot, name, old dir buffer): the server writes the old
// directory to libmc's buffer, and the end function copies it, at most
// 0x3ff bytes and a NUL, to the caller's buffer if there is one.
@(private = "file")
mc_chdir :: proc(port, slot, name, out: u32) {
	req, ok := mc_begin_named(name)
	if !ok {return}
	mc_put(req, 0, port)
	mc_put(req, 1, slot)
	mc_put(req, 4, MC_DIR_BUF)
	mc_send(0x0c, req)
	if out == 0 {return}
	cur := game_str(MC_DIR_BUF, 0x3ff)
	if b := game_mem(out, u32(len(cur)) + 1); b != nil {
		copy(b, cur)
		b[len(cur)] = 0
	}
}
