// The game's movie, played by the port instead of by the game's movie code.
//
// The game has one movie, PSS\P3V2_US.PSS, played by the title screen after
// it has idled through its attract demos (0x120cf8 -> 0x106e10 -> movie_play
// 0x140ee0). movie_play's code reads the file with the disc's streaming
// functions, demultiplexes it, decodes the pictures on the IPU through
// Sony's MPEG library, sends the sound to the second processor and from
// there into the sound processor's input, and shows each picture at the
// vertical blank from an interrupt handler. start puts this package's own
// function in its place: it reads the file from the disc image, decodes the
// pictures with the runtime's MPEG decoder (the IPU's macroblock code, fed
// from memory: ps2/ipu/mpeg.odin), gives the sound to the port's mixer
// (sound/movie.odin), and shows each picture through the game's own
// graphics library calls as its handler made them, the picture going to the
// graphics synthesiser as the same texture upload and sprite. No IPU
// command, IPU or SIF DMA, SIF call or second-processor module is involved.
// With the render package drawing the title natively (PS_RENDER=native or
// compare, PS_RENDER_NATIVE with title or all) each picture is also drawn
// as a native textured sprite; in native mode the GS gets none of it (no
// packet is built or sent, and the swap sets the display without sending
// a draw environment).
//
// What the game sees stays as movie_play left it: the same display set-up
// before and after (0x140e90, 0x140eb8), its pad read each frame with the
// same rules (Start ends the movie, after the eleventh picture, with result
// 1; Square pauses), and the same result, 0 when the movie plays to its end.
// The memory movie_play takes from the game's heap for its buffers is taken
// and given back the same way (UsrMemEndAlloc, UsrMemEndFree); the sizes
// differ, which nothing outside the movie reads.
//
// PS_MOVIE=old (or PS_SYS=old, PS_SOUND=old) runs the game's movie code.
package video

import "core:fmt"
import "core:strings"
import "ps:core"
import "ps:core/disc"
import cpu "ps:ps2/cpu"
import ipu "ps:ps2/ipu"
import mem "ps:ps2/mem"
import render "../render"
import sound "../sound"

MOVIE_PLAY :: 0x00140ee0

// The game's functions the player calls, as movie_play's code does.
@(private) DBUF_MOVIE :: 0x00140e90 // sceGsSetDefDBuffDc for the movie
@(private) DBUF_GAME :: 0x00140eb8 // and back
@(private) PAD_SYS_READ :: 0x00101b00 // GPadSysRead
@(private) PAD_READ :: 0x00102118 // GPadRead(data)
@(private) PAD_DATA :: 0x001892b8 // its data; the pressed buttons at +8
@(private) MEM_END_ALLOC :: 0x001042b8 // UsrMemEndAlloc(size)
@(private) MEM_END_FREE :: 0x00104378 // UsrMemEndFree()
@(private) GS_SYNC_V :: 0x00158208 // sceGsSyncV(0): the field
@(private) GS_SYNC_PATH :: 0x001582a0 // sceGsSyncPath(mode, timeout)
@(private) GS_HALF_OFFSET :: 0x00159190 // sceGsSetHalfOffset(env, x, y, half)
@(private) GS_HALF_OFFSET2 :: 0x00159218
@(private) GS_SWAP :: 0x00159588 // sceGsSwapDBuffDc(db, which)
@(private) GS_PUT_DISP_ENV :: 0x00159858 // sceGsPutDispEnv(disp): its display half
@(private) DMA_GET_CHAN :: 0x00159bf8 // sceDmaGetChan(id)
@(private) DMA_SEND :: 0x00159f48 // sceDmaSend(chan, tag)

// The game's double buffer and its draw environments (0x140740).
@(private) DBUF :: 0x00188f70
@(private) DRAW_ENV0 :: 0x00188fd0
@(private) DRAW_ENV1 :: 0x00189140
// gp-0x7bb4: the game's draw buffer toggle, which the handler flips.
@(private) DBUF_TOGGLE :: 0x003864bc

@(private) BUTTON_START :: 0x0800
@(private) BUTTON_SQUARE :: 0x0080
// The pictures shown before Start is taken (readMpeg: frameCount > 10).
@(private) START_AFTER :: 11
// The vblanks the game's movie code takes to start beyond this player's.
@(private) START_WAIT :: 8

// The picture and the texture it goes to (0x1403b8).
@(private) W :: 640
@(private) H :: 448
@(private) TEX_TBP :: 0x1180
@(private) TEX_TBW :: W / 64
// The DMA packet of one picture: the upload, then the sprite for field 0;
// the sprite again for field 1 (the texture stays).
@(private) IMAGE_QW :: W * H * 4 / 16
@(private) IMAGE_CHUNK :: 32767 // a GIF tag's NLOOP
@(private) SPRITE_QW :: 2 + 9 // DMA tag, GIF tag, nine registers
@(private) UPLOAD_QW :: 2 + 4 + 3 * 2 + IMAGE_QW
@(private) SLOT_BYTES :: (UPLOAD_QW + 2 * SPRITE_QW) * 16
@(private) SLOTS :: 2

@(private)
image: disc.Disc

// Whether the old path was asked for.
old :: proc() -> bool {
	return core.env("MOVIE") == "old" || core.env("SYS") == "old" || sound.old()
}

// Put this package's movie player in place of the game's. path is the disc
// image. Call it once the game's functions are registered, with the port's
// sound running; false when the image cannot be read.
start :: proc(path: string) -> bool {
	if old() {
		fmt.eprintln("video: the game's movie code plays the movie")
		return true
	}
	image = disc.open(path, core.host_allocator) or_return
	cpu.register(MOVIE_PLAY, proc() {
		r, _ := play(arg(0))
		ret(r)
	})
	return true
}

@(private)
arg :: proc(n: u32) -> u32 {
	return u32(cpu.reg(&cpu.state.r, 4 + n).d[0])
}

@(private)
ret :: proc(v: u32) {
	cpu.reg(&cpu.state.r, 2).d[0] = u64(i64(i32(v)))
}

@(private)
rd32 :: proc(a: u32) -> u32 {
	return (^u32)(raw_data(mem.ram_slice(a, 4)))^
}

@(private)
wr32 :: proc(a, v: u32) {
	(^u32)(raw_data(mem.ram_slice(a, 4)))^ = v
}

// Call the game's function at addr with up to eight arguments, keeping the
// registers around it; its result. ok is false when an unwind is under way.
@(private)
call :: proc(addr: u32, args: ..u32) -> (v: u32, ok: bool) {
	saved := cpu.state.r
	for a, i in args {cpu.reg(&cpu.state.r, 4 + u32(i)).d[0] = u64(i64(i32(a)))}
	cpu.call(addr)
	v = u32(cpu.reg(&cpu.state.r, 2).d[0])
	if cpu.state.unwinding {return v, false}
	cpu.state.r = saved
	return v, true
}

// ------------------------------------------------------------ the file

@(private)
Demux :: struct {
	lba, size, at: u32, // the file, and the bytes read of it
	buf:          [dynamic]u8, // read, not yet parsed
	es:           [dynamic]u8, // video elementary stream
	es_at:        int, // its first byte not yet decoded
	pcm:          [dynamic]u8, // audio bytes after the sound header
	sound_head:   bool, // the SShd/SSbd header was read
	eof:          bool,
}

@(private)
READ_BYTES :: 64 * 2048

// Read and parse more of the file. False at its end.
@(private)
demux_more :: proc(d: ^Demux) -> bool {
	if d.at >= d.size {
		d.eof = true
		return false
	}
	n := min(READ_BYTES, d.size - d.at)
	old_len := len(d.buf)
	resize(&d.buf, old_len + int(n))
	got := disc.read_at(&image, d.lba, i64(d.at), d.buf[old_len:])
	resize(&d.buf, old_len + got)
	d.at += n
	if got < int(n) {d.at = d.size}
	demux_parse(d)
	return true
}

// Take the whole packets in d.buf.
@(private)
demux_parse :: proc(d: ^Demux) {
	b := d.buf[:]
	i := 0
	for i + 6 <= len(b) {
		if b[i] != 0 || b[i + 1] != 0 || b[i + 2] != 1 {
			i += 1 // not at a start code: resynchronise
			continue
		}
		code := b[i + 3]
		switch {
		case code == 0xba: // pack header
			if i + 14 > len(b) {break}
			if b[i + 4] >> 6 == 1 {
				n := 14 + int(b[i + 13] & 7)
				if i + n > len(b) {break}
				i += n
			} else {
				i += 12 // MPEG-1
			}
			continue
		case code == 0xb9: // program end
			i += 4
			continue
		case code >= 0xbb:
			n := 6 + (int(b[i + 4]) << 8 | int(b[i + 5]))
			if i + n > len(b) {break}
			p := b[i + 6:i + n]
			if (code == 0xe0 || code == 0xbd) && len(p) >= 3 && p[0] >> 6 == 2 {
				pay := p[3 + int(p[2]):]
				if code == 0xe0 {
					append(&d.es, ..pay)
				} else if len(pay) > 4 {
					append(&d.pcm, ..pay[4:]) // past the substream header
				}
			}
			i += n
			continue
		case:
			i += 4
			continue
		}
		break // a packet runs past what was read
	}
	remove_range(&d.buf, 0, i)
}

// The movie's sound so far, in whole blocks (0x200 bytes left, then 0x200
// right, 16-bit little endian), to the mixer.
@(private)
demux_sound :: proc(d: ^Demux) {
	if !d.sound_head {
		// "SShd" {size 0x18: type, rate, channels, interleave, loop, loop},
		// then "SSbd" {size}.
		if len(d.pcm) < 8 + 0x18 + 8 {return}
		p := d.pcm[:]
		ok := string(p[0:4]) == "SShd" && string(p[32:36]) == "SSbd"
		if !ok || le32(p[12:]) != 48000 || le32(p[16:]) != 2 || le32(p[20:]) != 0x200 || le32(p[8:]) != 1 {
			fmt.eprintln("video: the movie's sound is not 48 kHz 16-bit stereo; it is left out")
			d.sound_head = true
			clear(&d.pcm)
			return
		}
		remove_range(&d.pcm, 0, 40)
		d.sound_head = true
	}
	blocks := len(d.pcm) / 0x400
	if blocks == 0 {return}
	out := make([][2]i16, blocks * 256, context.temp_allocator)
	for k in 0 ..< blocks {
		l := d.pcm[k * 0x400:]
		r := d.pcm[k * 0x400 + 0x200:]
		for j in 0 ..< 256 {
			out[k * 256 + j] = {i16(u16(l[2 * j]) | u16(l[2 * j + 1]) << 8), i16(u16(r[2 * j]) | u16(r[2 * j + 1]) << 8)}
		}
	}
	sound.movie_audio_push(out)
	remove_range(&d.pcm, 0, blocks * 0x400)
}

@(private)
le32 :: proc(p: []u8) -> u32 {
	return u32(p[0]) | u32(p[1]) << 8 | u32(p[2]) << 16 | u32(p[3]) << 24
}

// ------------------------------------------------------------ pictures

// Bytes of stream past the next undecoded one that a picture can need.
@(private)
LOOKAHEAD :: 1 << 20

// Decode the next picture to show into d's output. False at the end.
@(private)
next_picture :: proc(m: ^ipu.Mpeg, d: ^Demux, flushed: ^bool) -> bool {
	for {
		for !d.eof && len(d.es) - d.es_at < LOOKAHEAD {
			demux_more(d)
		}
		used, shown, ok := ipu.mpeg_decode(m, d.es[d.es_at:], d.eof)
		if !ok {
			fmt.eprintln("video: the movie's video is not a stream the decoder takes; it ends here")
			return false
		}
		d.es_at += used
		if d.es_at > LOOKAHEAD {
			remove_range(&d.es, 0, d.es_at)
			d.es_at = 0
		}
		if shown {return true}
		if used == 0 || d.es_at >= len(d.es) {
			if !d.eof {
				demux_more(d)
				continue
			}
			if !flushed^ {
				flushed^ = true
				if ipu.mpeg_flush(m) {return true}
			}
			return false
		}
	}
}

// Write slot k's packet for the picture in m.out into game memory at a:
// the upload and field 0's sprite, then field 1's sprite at a + the
// returned offset.
@(private)
write_packet :: proc(a: u32, m: ^ipu.Mpeg) -> (field1: u32) {
	q := ([^]u64)(raw_data(mem.ram_slice(a, SLOT_BYTES)))
	n := 0
	put :: proc(q: [^]u64, n: ^int, lo, hi: u64) {
		q[2 * n^], q[2 * n^ + 1] = lo, hi
		n^ += 1
	}
	CNT :: u64(1) << 28
	END :: u64(7) << 28
	AD :: u64(0xe)
	giftag :: proc(nloop: u64, eop: bool, flg: u64, nreg: u64) -> u64 {
		return nloop | (eop ? 1 << 15 : 0) | flg << 58 | nreg << 60
	}
	// Upload: BITBLTBUF, TRXPOS, TRXREG, TRXDIR.
	put(q, &n, CNT | 5, 0)
	put(q, &n, giftag(4, false, 0, 1), AD)
	put(q, &n, u64(TEX_TBP) << 32 | u64(TEX_TBW) << 48, 0x50)
	put(q, &n, 0, 0x51)
	put(q, &n, u64(W) | u64(H) << 32, 0x52)
	put(q, &n, 0, 0x53)
	src := ([^]u8)(raw_data(m.out))
	done := 0
	for done < IMAGE_QW {
		k := min(IMAGE_CHUNK, IMAGE_QW - done)
		put(q, &n, CNT | u64(k + 1), 0)
		put(q, &n, giftag(u64(k), false, 2, 0), 0) // IMAGE
		copy(([^]u8)(&q[2 * n])[:k * 16], src[done * 16:][:k * 16])
		n += k
		done += k
	}
	sprite :: proc(q: [^]u64, n: ^int) {
		put(q, n, END | 10, 0)
		put(q, n, giftag(9, true, 0, 1), AD)
		put(q, n, 0, 0x3f) // TEXFLUSH
		put(q, n, 0x60, 0x14) // TEX1_1: linear
		put(q, n, 0xe_a802_9180, 0x06) // TEX0_1: TBP 0x1180, TBW 10, PSMCT32, 1024 x 1024
		put(q, n, 0x80808080, 0x01) // RGBAQ
		put(q, n, 0x116, 0x00) // PRIM: sprite, textured, UV
		put(q, n, 8 | 8 << 16, 0x03) // UV
		put(q, n, 0x6c00 | 0x7900 << 16, 0x05) // XYZ2: (1728, 1936)
		put(q, n, (8 + W * 16) | (8 + H * 16) << 16, 0x03)
		put(q, n, (0x6c00 + W * 16) | (0x7900 + H / 2 * 16) << 16, 0x05) // 640 x 224
	}
	sprite(q, &n)
	field1 = u32(n * 16)
	sprite(q, &n)
	return field1
}

// ------------------------------------------------------------ the player

@(private)
Slot :: struct {
	state:  u32, // 2 ready, 1 field 0 shown, 0 free (the handler's)
	field1: u32,
}

// movie_play(file entry): 1 when Start ended it, else 0.
@(private)
play :: proc(entry: u32) -> (result: u32, ok: bool) {
	name := strings.clone_from_cstring(cstring(raw_data(mem.ram_slice(rd32(entry + 4), 1))), context.temp_allocator)
	path, _ := strings.replace_all(name, "\\", "/", context.temp_allocator)
	if i := strings.last_index(path, ";"); i >= 0 {path = path[:i]}
	f, found := disc.find(&image, path, context.temp_allocator)
	if !found {
		fmt.eprintln("video: no", name, "on the disc; the movie is left out")
		return 0, true
	}
	fmt.eprintf("video: playing %s (%d bytes)\n", name, f.size)
	_ = call(DBUF_MOVIE) or_return

	d := Demux{lba = f.lba, size = f.size}
	defer {delete(d.buf); delete(d.es); delete(d.pcm)}
	m: ipu.Mpeg
	ipu.mpeg_init(&m)
	defer {ipu.mpeg_report(&m); ipu.mpeg_destroy(&m)}
	sound.movie_audio_start()
	defer sound.movie_audio_stop()

	base := call(MEM_END_ALLOC, SLOTS * SLOT_BYTES) or_return
	if base == 0 {
		fmt.eprintln("video: no room on the game's heap; the movie is left out")
		_, _ = call(DBUF_GAME)
		return 0, true
	}
	chan := call(DMA_GET_CHAN, 2) or_return

	slots: [SLOTS]Slot
	gs_path := render.movie_gs()
	native := render.movie_native()
	pics: [SLOTS][dynamic]u32 // the pictures, for the native sprite
	defer for &p in pics {delete(p)}
	ready, next := 0, 0 // the slot shown next, the slot filled next
	pictures := 0
	ended, flushed, playing, paused := false, false, false, false
	stop := false
	for !stop {
		// Fill the free slots.
		for !ended && !paused && slots[next].state == 0 {
			if !next_picture(&m, &d, &flushed) {
				ended = true
				break
			}
			if gs_path {slots[next].field1 = write_packet(base + u32(next) * SLOT_BYTES, &m)}
			if native {
				resize(&pics[next], len(m.out))
				copy(pics[next][:], m.out)
			}
			slots[next].state = 2
			next = (next + 1) % SLOTS
			pictures += 1
			demux_sound(&d)
		}
		demux_sound(&d)
		// The pad, as readMpeg reads it.
		_ = call(PAD_SYS_READ) or_return
		_ = call(PAD_READ, PAD_DATA) or_return
		pressed := u32((^u16)(raw_data(mem.ram_slice(PAD_DATA + 8, 2)))^)
		if pictures >= START_AFTER {
			if !paused && pressed & BUTTON_START != 0 {
				result = 1
				break
			}
			if pressed & BUTTON_SQUARE != 0 {
				paused = !paused
				if playing {sound.movie_audio_play(!paused)}
			}
		}
		// Showing starts with the queue full, at a field 0 (0x140980).
		if !playing {
			if slots[0].state == 2 && (slots[1].state == 2 || ended) {
				// The game's code takes longer to start: reading the first
				// sectors through the stream functions and the second
				// processor, filling its buffers. Observed on the old path,
				// it shows each picture START_WAIT vblanks after this player
				// would; waiting as long keeps the movie where it was.
				for _ in 0 ..< START_WAIT {_ = call(GS_SYNC_V, 0) or_return}
				for {
					fv := call(GS_SYNC_V, 0) or_return
					if fv != 1 {break}
				}
				playing = true
				sound.movie_audio_play(true)
				continue
			}
			if ended {break}
		}
		field := call(GS_SYNC_V, 0) or_return
		if !playing || paused {continue}
		// The vertical blank handler (0x140740).
		busy := call(GS_SYNC_PATH, 1, 0) or_return
		if busy != 0 {continue}
		s := &slots[ready]
		if s.state == 0 {
			if ended {stop = true}
			continue
		}
		t := rd32(DBUF_TOGGLE) ~ 1
		wr32(DBUF_TOGGLE, t)
		env := u32(t != 0 ? DRAW_ENV1 : DRAW_ENV0)
		half := (field & 1) ~ 1
		_ = call(GS_HALF_OFFSET, env, 0x800, 0x800, half) or_return
		_ = call(GS_HALF_OFFSET2, env + 0x80, 0x800, 0x800, half) or_return
		at := base + u32(ready) * SLOT_BYTES
		show := (field & 1 == 0 && s.state == 2) || (field & 1 == 1 && s.state == 1)
		if !show {continue}
		if gs_path {
			_ = call(GS_SWAP, DBUF, t) or_return
		} else {
			_ = call(GS_PUT_DISP_ENV, DBUF + (t & 1) * 0x28) or_return
			render.movie_swap(t)
		}
		_ = call(GS_SYNC_PATH, 0, 0) or_return
		if native {render.movie_picture(pics[ready][:], s.state == 2)}
		if field & 1 == 0 {
			if gs_path {_ = call(DMA_SEND, chan, at) or_return}
			s.state = 1
		} else {
			if gs_path {_ = call(DMA_SEND, chan, at + s.field1) or_return}
			s.state = 0
			ready = (ready + 1) % SLOTS
		}
	}
	_ = call(GS_SYNC_PATH, 0, 0) or_return
	_ = call(MEM_END_FREE) or_return
	_ = call(DBUF_GAME) or_return
	fmt.eprintf("video: %d pictures shown, result %d\n", pictures, result)
	return result, true
}
