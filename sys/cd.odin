// The disc, module loading, the EE's file I/O and the SIF set-up, served
// here instead of by the second processor.
//
// libcdvd (sceCd*) reads the disc image through the runtime's own reader
// (iop.port_*), by LSN and by file name. A read's data lands at once, but
// the drive stays busy CD_READ_EE after the call, the time the runtime's
// cdvdfsv held the read's RPC_END: sceCdSync(1) says busy until then, and
// sceCdRead and sceCdSearchFile refuse to start meanwhile, as the library's
// lock refused them while the read's end had not come.
//
// Module loading (sceSifLoadModule) and the IOP reset (sceSifRebootIop) are
// answered as the runtime's loadfile and reset answered them; no module runs
// (the sound package's iop_irx = false). fileio (sceOpen, sceRead, sceClose,
// sceLseek, sceWrite) goes to the runtime's fd table, through the library's
// own EE fd slots, so the game gets the same descriptors.
//
// The SIF set-up (sceSifInitRpc, sceSifInitIopHeap, sceSdRemoteInit) is
// only noted. Should anything left on the libraries bind or call over the
// SIF afterwards (the movies' audio and stream reads do), the set-up the
// game asked for is made then, by the library's own code, first thing
// (sif_up), and from there on those functions are the library's again.
//
// Observed in the game's code (SetIopModule 0x103140, initSystem, libcdvd,
// sifrpc, fileio, libsdr): what each library function does and returns,
// noted at each hook. The runtime's answers are its servers' (ps2/iop/sifserv.odin).
package sys

import "core:fmt"
import "core:strings"
import "ps:core"
import cpu "ps:ps2/cpu"
import iop "ps:ps2/iop"
import mem "ps:ps2/mem"

// libcdvd
@(private = "file")
CD_SEARCH_FILE :: 0x00166bd8
@(private = "file")
CD_SYNC :: 0x001670e0
@(private = "file")
CD_INIT :: 0x00167360
@(private = "file")
CD_MMODE :: 0x00167838
@(private = "file")
CD_READ :: 0x00167900
@(private = "file")
CD_GET_ERROR :: 0x00167ae0
@(private = "file")
CD_READ_CLOCK :: 0x00167b78
// sifcmd, sifrpc, iopheap, loadfile, the IOP reset
@(private = "file")
SIF_EXIT_CMD :: 0x0015ecc0
@(private = "file")
SIF_INIT_RPC :: 0x0015f110
@(private = "file")
SIF_BIND_RPC :: 0x0015f780
@(private = "file")
SIF_CALL_RPC :: 0x0015f950
@(private = "file")
SIF_INIT_IOP_HEAP :: 0x00163708
@(private = "file")
SIF_LOAD_MODULE :: 0x00164408
@(private = "file")
SIF_REBOOT_IOP :: 0x00164908
// fileio
@(private = "file")
FIO_OPEN :: 0x00160968
@(private = "file")
FIO_CLOSE :: 0x00160bf0
@(private = "file")
FIO_LSEEK :: 0x00160d70
@(private = "file")
FIO_READ :: 0x00160fa8
@(private = "file")
FIO_WRITE :: 0x00161218
// libsdr's sceSdRemoteInit (unnamed in symbols.tsv; its error string names it)
@(private = "file")
SD_REMOTE_INIT :: 0x001719b0

CD_HOOKS :: [?]u32 {
	SIF_EXIT_CMD,
	SIF_INIT_RPC,
	SIF_BIND_RPC,
	SIF_CALL_RPC,
	FIO_OPEN,
	FIO_CLOSE,
	FIO_LSEEK,
	FIO_READ,
	FIO_WRITE,
	SIF_INIT_IOP_HEAP,
	SIF_LOAD_MODULE,
	SIF_REBOOT_IOP,
	CD_SEARCH_FILE,
	CD_SYNC,
	CD_INIT,
	CD_MMODE,
	CD_READ,
	CD_GET_ERROR,
	CD_READ_CLOCK,
	SD_REMOTE_INIT,
}

// sceCdSearchFile's request buffer in libcdvd's data: the IOP writes the
// record over its first CD_FILE bytes when the file is found, and the
// library copies those bytes to the caller's sceCdlFILE either way, so a
// search that fails hands back the last one found (observed, 0x166dec).
@(private = "file")
CD_SEARCH_BUF :: 0x01c80a80

// fileio's EE fd slots {IOP fd, flags (0: free)}, 16 bytes each, 32 of
// them: sceOpen returns the slot's index (observed, 0x1600d0, 0x160158).
@(private = "file")
FIO_FDS :: 0x01c7f040
@(private = "file")
FIO_SLOTS :: 32
// What sceOpen marks a slot with while it opens, kept with the flags after.
@(private = "file")
FIO_SLOT_USED :: 0x10000000

// sceSifRebootIop's prefix to the image path, in its data at 0x383f00
// (observed): the reset packet carries the two together.
@(private = "file")
REBOOT_PREFIX :: "rom0:UDNL "
// The longest path it takes: longer prints an error and returns 0.
@(private = "file")
REBOOT_MAX :: 0x50 - len(REBOOT_PREFIX) - 1

@(private = "file")
CD_EBADF :: 9
// sceOpen's error with every EE slot in use (observed, 0x160a20).
@(private = "file")
FIO_NO_SLOT :: -19

// What the game can see, saved and restored by snapshots.
@(private = "file")
cds: struct {
	// The cycle a read's end comes at, the drive busy before it.
	read_done: u64,
	// The SIF is set up (sif_up has run): the set-up functions are the
	// library's again.
	sif_live:  bool,
	// The set-up the game asked for since the last IOP reset, not yet made.
	want_rpc, want_heap, want_sdr: bool,
}

// The library's own functions under the hooks that hand back to them.
// Host state.
@(private = "file")
cd_lib: struct {
	exit_cmd, init_rpc, bind_rpc, call_rpc, init_heap, reboot, sd_init: cpu.Func_Proc,
}

// Put the disc's, loadfile's, fileio's and the SIF set-up's functions in
// place of the libraries'. path is the disc image, which the runtime opened
// at boot (ps2.boot): the hooks read through it.
cd_start :: proc(path: string) -> bool {
	if iop.iop_irx {
		// The disc's modules run on the IOP and talk over the SIF: they need
		// the reset, the loads and the set-up made the old way.
		fmt.eprintln("sys: the IOP runs the disc's modules: disc, loads and SIF set-up stay on the SIF")
		return true
	}
	core.snap_add(&cds)
	cd_lib = {
		exit_cmd  = cpu.lookup(SIF_EXIT_CMD),
		init_rpc  = cpu.lookup(SIF_INIT_RPC),
		bind_rpc  = cpu.lookup(SIF_BIND_RPC),
		call_rpc  = cpu.lookup(SIF_CALL_RPC),
		init_heap = cpu.lookup(SIF_INIT_IOP_HEAP),
		reboot    = cpu.lookup(SIF_REBOOT_IOP),
		sd_init   = cpu.lookup(SD_REMOTE_INIT),
	}

	cpu.register(CD_INIT, cd_init)
	cpu.register(CD_MMODE, proc() {ret(1)}) // cdvdfsv's MMode answers 1
	cpu.register(CD_GET_ERROR, proc() {ret(0)}) // GetError: no command fails here
	cpu.register(CD_READ_CLOCK, cd_read_clock)
	cpu.register(CD_SEARCH_FILE, cd_search_file)
	cpu.register(CD_READ, cd_read)
	cpu.register(CD_SYNC, cd_sync)

	cpu.register(SIF_INIT_RPC, sif_init_rpc)
	cpu.register(SIF_EXIT_CMD, sif_exit_cmd)
	cpu.register(SIF_INIT_IOP_HEAP, sif_init_iop_heap)
	cpu.register(SD_REMOTE_INIT, sd_remote_init)
	cpu.register(SIF_REBOOT_IOP, sif_reboot_iop)
	cpu.register(SIF_LOAD_MODULE, sif_load_module)
	cpu.register(SIF_BIND_RPC, proc() {if sif_up() {cd_lib_call(cd_lib.bind_rpc, SIF_BIND_RPC)}})
	cpu.register(SIF_CALL_RPC, proc() {if sif_up() {cd_lib_call(cd_lib.call_rpc, SIF_CALL_RPC)}})

	cpu.register(FIO_OPEN, fio_open)
	cpu.register(FIO_CLOSE, fio_close)
	cpu.register(FIO_READ, fio_read)
	cpu.register(FIO_LSEEK, fio_lseek)
	// sceWrite: the disc is read-only, and fileio's WRITE answers -EBADF.
	// Only the debug screen dumps (VramSave) call it, after an sceOpen of a
	// host file, which fails here as there.
	cpu.register(FIO_WRITE, proc() {cd_reti(-CD_EBADF)})
	return true
}

// ------------------------------------------------------------------ libcdvd

@(private = "file")
cd_busy :: proc() -> bool {
	return cpu.state.cycles < cds.read_done
}

// sceCdInit(mode): 1. The library binds cdvdfsv's init server and returns 1
// for the answer {1, 0, 0, 0xff} the runtime gives, for every mode, 5
// (exitSystem's shut down) included (observed, 0x167514-0x16760c).
@(private = "file")
cd_init :: proc() {
	ret(1)
}

// sceCdReadClock(sceCdCLOCK *): writes the 8 clock bytes, returns 1, the
// S-command's answer (observed, 0x167c10).
@(private = "file")
cd_read_clock :: proc() {
	if out := game_mem(arg(0), iop.CD_CLOCK); out != nil {iop.port_cd_clock(out)}
	ret(1)
}

// sceCdSearchFile(sceCdlFILE *fp, name): 1 found, 0 not. 0, with nothing
// written, while a read is busy: the library's lock (PollSema on the
// N-command semaphore, then sceCdSync(1)) refuses it (observed, 0x166c14,
// 0x166c4c). The name is taken to 255 characters, as the library copies it.
@(private = "file")
cd_search_file :: proc() {
	fp, name := arg(0), arg(1)
	if cd_busy() {
		ret(0)
		return
	}
	file, found := iop.port_cd_search(game_str(name, 0xff))
	buf := game_mem(CD_SEARCH_BUF, iop.CD_FILE)
	if found {copy(buf, file[:])}
	if out := game_mem(fp, iop.CD_FILE); out != nil {copy(out, buf)}
	ret(u32(found))
}

// sceCdRead(lsn, sectors, buffer, sceCdRMode *): 1 started, 0 refused while
// a read is busy (the lock, as for a search). The library asks DiskReady
// first, which is ready here. The data lands at once; the read ends
// CD_READ_EE later, when the runtime delivered its RPC_END (sif_reply's
// hold, counted from the call; the library's own instructions before its
// SifSetDma are not counted, a few thousand cycles at most: inferred).
@(private = "file")
cd_read :: proc() {
	lsn, sectors, dest, mode := arg(0), arg(1), arg(2), arg(3)
	if cd_busy() {
		ret(0)
		return
	}
	hold: u64 = iop.CD_READ_EE
	if m := game_mem(mode, 3); m != nil && m[2] != 0 {
		// 0x918- and 0x924-byte sectors: the runtime's server refuses them
		// too, and its unheld RPC_END ends the read at once.
		unknown("sceCdRead with data pattern", u32(m[2]))
		hold = 0
	} else {
		iop.port_cd_read(lsn, sectors, dest)
	}
	cds.read_done = cpu.state.cycles + hold
	// The runtime's run_events came at the RPC_END's due: keep that stop.
	if !cpu.in_interrupt {cpu.state.next_event = min(cpu.state.next_event, cds.read_done)}
	ret(1)
}

// sceCdSync(mode): mode 1 (the game's, cdctrlReadSub between MtcWait(1)s):
// 1 while a read is busy, else 0 (observed, 0x167144). Mode 0 waits for the
// read and returns 0; the game never calls it, and a wait cannot be made
// here, so it returns at once.
@(private = "file")
cd_sync :: proc() {
	busy := cd_busy()
	if arg(0) == 0 {
		if busy {unknown("sceCdSync(0)'s wait for a busy read")}
		ret(0)
		return
	}
	ret(u32(busy))
}

// ------------------------------------------------------------- the SIF set-up

// sceSifInitRpc(mode): noted, made by sif_up if anything needs it. Once
// made, the library's: it returns at once when set up already.
@(private = "file")
sif_init_rpc :: proc() {
	if cds.sif_live {
		cd_lib_call(cd_lib.init_rpc, SIF_INIT_RPC)
		return
	}
	cds.want_rpc = true
}

// sceSifExitCmd: what sceSifInitCmd set up comes down. With nothing set up
// there is nothing to remove.
@(private = "file")
sif_exit_cmd :: proc() {
	if cds.sif_live {cd_lib_call(cd_lib.exit_cmd, SIF_EXIT_CMD)}
}

// sceSifInitIopHeap: 0, bound (observed, 0x163774). Noted until sif_up. It
// also marks the heap client ready (the word at IOP_HEAP_READY, -1 in the
// ELF, which the library sets to 0): AllocIopHeap and the others return 0
// without a call while it is negative (observed, 0x163798). Set here too, the
// movie's first AllocIopHeap reaches sceSifCallRpc, whose sif_up binds the
// client before the call is made.
@(private = "file")
sif_init_iop_heap :: proc() {
	if cds.sif_live {
		cd_lib_call(cd_lib.init_heap, SIF_INIT_IOP_HEAP)
		return
	}
	cds.want_heap = true
	if w := game_mem(IOP_HEAP_READY, 4); w != nil {(^u32)(raw_data(w))^ = 0}
	ret(0)
}

@(private = "file")
IOP_HEAP_READY :: 0x00378ef4

// sceSdRemoteInit (initSystem's 0x1035cc): 0, bound to sdrdrv's 0x80000701
// (observed, 0x171a38). Noted until sif_up: only the movies' audio calls
// sdrdrv afterwards (sceSdRemote, 0x171af0).
@(private = "file")
sd_remote_init :: proc() {
	if cds.sif_live {
		cd_lib_call(cd_lib.sd_init, SD_REMOTE_INIT)
		return
	}
	cds.want_sdr = true
	ret(0)
}

// sceSifRebootIop(image): 1, the reset packet sent; 0 for a path too long
// (observed, 0x16495c, 0x164884). The reset ends the SIF set-up made before
// it, as on the IOP, so what was noted goes: SetIopModule asks again.
@(private = "file")
sif_reboot_iop :: proc() {
	if cds.sif_live {
		cd_lib_call(cd_lib.reboot, SIF_REBOOT_IOP)
		return
	}
	path := game_str(arg(0), REBOOT_MAX + 1)
	if len(path) > REBOOT_MAX {
		ret(0)
		return
	}
	iop.port_iop_reset(strings.concatenate({REBOOT_PREFIX, path}, context.temp_allocator))
	cds.want_rpc, cds.want_heap, cds.want_sdr = false, false, false
	ret(1)
}

// sceSifLoadModule(path, arg length, args): the module id, or loadcore's
// error (observed, 0x1643d8: the reply's first word). The path is taken to
// 251 characters, as the library copies it.
@(private = "file")
sif_load_module :: proc() {
	cd_reti(iop.port_load_module(game_str(arg(0), 0xfb)))
}

// Make the SIF set-up the game asked for, once, when a bind or a call over
// the SIF needs it: sceSifInitRpc, then sceSifInitIopHeap and
// sceSdRemoteInit if they were called, each by the library's own code, the
// registers kept around them. False when an unwind is under way.
@(private = "file")
sif_up :: proc() -> bool {
	if cds.sif_live {return true}
	cds.sif_live = true
	fmt.eprintln("sys: a library needs the SIF: making the set-up the game asked for")
	saved := cpu.state.r
	cpu.reg(&cpu.state.r, 4).d[0] = 0
	cd_lib_call(cd_lib.init_rpc, SIF_INIT_RPC)
	if cpu.state.unwinding {return false}
	if cds.want_heap {
		cd_lib_call(cd_lib.init_heap, SIF_INIT_IOP_HEAP)
		if cpu.state.unwinding {return false}
	}
	if cds.want_sdr {
		cd_lib_call(cd_lib.sd_init, SD_REMOTE_INIT)
		if cpu.state.unwinding {return false}
	}
	cds.want_rpc, cds.want_heap, cds.want_sdr = false, false, false
	cpu.state.r = saved
	return true
}

// Run the library's function `f` at `addr`, as cpu.call would have.
@(private = "file")
cd_lib_call :: proc(f: cpu.Func_Proc, addr: u32) {
	cpu.spin_dirty |= cpu.SPIN_SIDE
	when !core.FLAT {
		if f != nil {
			f()
			return
		}
	}
	if cpu.interp_hook != nil {
		cpu.interp_hook(addr)
		return
	}
	cpu.fatal("sys: no library function at %08x", addr)
}

// ------------------------------------------------------------------- fileio

// Return a signed result.
@(private = "file")
cd_reti :: proc(v: i32) {
	ret(transmute(u32)v)
}

// The EE slot of fd, false for none in use.
@(private = "file")
fio_slot :: proc(fd: u32) -> (e: u32, ok: bool) {
	if fd >= FIO_SLOTS {return}
	e = FIO_FDS + fd * 16
	return e, mem.rd32(e + 4) != 0
}

// sceOpen(name, flags): the EE slot, or the IOP's error with the slot freed
// (observed, 0x160b68-0x160bb8). The name is taken to 1023 characters, the
// flags sent without bits 28 and 31, as the library sends them.
@(private = "file")
fio_open :: proc() {
	name, flags := game_str(arg(0), 0x3ff), arg(1)
	slot: u32 = FIO_SLOTS
	for i in u32(0) ..< FIO_SLOTS {
		if mem.rd32(FIO_FDS + i * 16 + 4) == 0 {
			slot = i
			break
		}
	}
	if slot == FIO_SLOTS {
		cd_reti(FIO_NO_SLOT)
		return
	}
	e := FIO_FDS + slot * 16
	fd := iop.port_open(name, flags & 0x6fffffff)
	if fd < 0 {
		cd_reti(fd)
		return
	}
	mem.wr32(e, u32(fd))
	mem.wr32(e + 4, FIO_SLOT_USED | flags)
	ret(slot)
}

// sceClose(fd): 0, or the IOP's error; -CD_EBADF for no slot. The slot is
// freed either way (observed, 0x160ce4, 0x160d3c).
@(private = "file")
fio_close :: proc() {
	e, ok := fio_slot(arg(0))
	if !ok {
		cd_reti(-CD_EBADF)
		return
	}
	r := iop.port_close(mem.rd32(e))
	mem.wr32(e + 4, 0)
	cd_reti(r >= 0 ? 0 : r)
}

// sceRead(fd, buffer, size): the count read, or the IOP's error; -CD_EBADF for
// no slot. A disc file's read held the reading thread CD_READ_EE on the SIF
// path, which a hook cannot: it returns at once (said once). The game reads
// only rom0:ROMVER so (libscf's 0x171f00).
@(private = "file")
fio_read :: proc() {
	e, ok := fio_slot(arg(0))
	if !ok {
		cd_reti(-CD_EBADF)
		return
	}
	n, disc := iop.port_read(mem.rd32(e), arg(1), arg(2))
	if disc {unknown("sceRead's 1 ms hold of a disc file")}
	cd_reti(n)
}

// sceLseek(fd, offset, whence): the new position, or the IOP's error;
// -CD_EBADF for no slot.
@(private = "file")
fio_lseek :: proc() {
	e, ok := fio_slot(arg(0))
	if !ok {
		cd_reti(-CD_EBADF)
		return
	}
	cd_reti(iop.port_seek(mem.rd32(e), transmute(i32)arg(1), arg(2)))
}
