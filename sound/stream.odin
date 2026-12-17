// Streams: the game's music and cutscene sound (.WP2, .XTR), played straight
// from the disc image.
//
// A file is 16-bit 48 kHz PCM in units: 256 samples of each of its channels
// in turn, 512 bytes a channel. A unit is also what positions and lengths
// count, 5.33 ms. One channel plays left and one right, as the game picks, so
// a file holds versions of a song to switch between. In an .XTR file the
// channels that do not play hold data instead, for the game's memory: each
// 512 bytes start with a size and an offset, and the data from byte 16 on
// goes to the offset from an address the game gives. The data arrives ahead
// of its unit's sound, a fixed distance (QUEUE), which the game's reader
// relies on to be there in time.
//
// The end is the game's to see, not only to hear: near the end of the file
// the mode word turns from PLAYING to ENDED, and from there on the position
// only moves once a QUEUE. When those happen follows from how far ahead the
// file would be read (window), so that stays as a number here although
// nothing is read ahead any more.
package sound

import "ps:core/disc"
import cpu "ps:ps2/cpu"
import host "ps:ps2/host"

@(private = "file")
BLOCK :: 512 // a channel's part of a unit, bytes
@(private = "file")
UNIT :: BLOCK / 2 // samples
@(private = "file")
SECTOR :: 2048

// Units handed over at a time, twice before the start and then one each time
// that many have played: 117 ms.
@(private = "file")
QUEUE :: 22
// The bytes of file the game asks to have read ahead, at 8000.
@(private = "file")
WINDOW_DEFAULT :: 0x300 * 512

// The mode word (800b).
@(private = "file")
OPEN :: 0x800
@(private = "file")
PLAYING :: 0x1000
@(private = "file")
ENDED :: 0x8000

// How long a preload reads as busy, in cycles: under a frame, as the disc
// modules answered, so the game starts on the same frame.
@(private = "file")
LOAD_CYCLES :: cpu.CYCLES_PER_FRAME / 2

@(private)
Stream :: struct {
	mode:     u32,
	lsn:      u32, // the file's first sector
	sectors:  u32, // and how many it has
	channels: u32,
	side:     [2]u32, // the channel playing left, and right
	data_to:  u32, // where an .XTR's data goes, 0 nowhere
	window:   u32, // read ahead, bytes
	volume:   [2]i32, // 0x7fff about unity
	master:   [2]i32, // 0x3fff about unity
	start_volume: u32, // what 8 set, taken at the next QUEUE or start
	volume_due:   bool,
	loading:  u64, // a preload is busy until this cycle

	seek:     u32, // the unit the preload began at
	queued:   u32, // units handed over since
	done:     u32, // the unit the last QUEUE that has played out ended at
	read:     u32, // sectors read since the file's start
	stopping: bool, // the file has ended and its last QUEUE is playing

	running:  bool, // units are playing, ENDED or not
	began:    u64, // the clock's sample the first unit started at
	first:    u32, // and which unit it was
	turns:    u64, // QUEUEs played out since
}

// The file's data around the last unit read; only a copy of the disc.
@(private = "file")
cache: struct {
	at, n: u32, // its sectors
	data:  [64 * 1024]u8,
}

// A command of the game's: WP2Ctrl(cmd, a). The bit 0x8000 marks those that
// answer.
@(private)
stream_call :: proc(cmd, a: u32) -> u32 {
	s := &snd.stream
	stream_step()
	switch cmd & 0x7fff {
	case 0x0f, 0x09, 0x0a, 0x06, 0x01, 0x03, 0x05, 0x07: catch_up() // change what is heard
	}
	switch cmd {
	case 0x8000: // set up, a blocks of 512 bytes read ahead
		s^ = {window = a * 512, channels = 2, side = {0, 1}, master = s.master}
	case 0x01: // quit
		s^ = {master = s.master}
	case 0x0d, 0x0e: // the sound and disc drivers' own setup
		s.master = {0x3fff, 0x3fff}
	case 0x0a: s.master = {level(a >> 16), level(a)}
	case 0x800c: // channels
		s.channels, s.side = max(a, 1), {0, 1}
		return a
	case 0x0f: s.side = {a >> 16, a & 0xffff}
	case 0x16: s.data_to = a
	case 0x8013, 0x8014: // open a file, by the disc entry the game found
		f := game_mem(a, 8)
		if len(f) < 8 {return 0}
		w := ([^]u32)(raw_data(f))
		s.lsn, s.sectors = w[0], w[1] / SECTOR
		s.seek, s.queued, s.done, s.read = 0, 0, 0, 0
		s.mode |= OPEN
		s.stopping, s.loading = false, 0
		return cmd == 0x8013 ? s.sectors : 1
	case 0x8007: // seek to unit a, or below it to where a sector starts
		s.volume = {}
		step := whole(s.channels)
		s.seek = a - a % step
		s.read = s.seek * unit_bytes(s) / SECTOR
		s.queued, s.done = 0, s.seek
		s.mode |= OPEN
		s.stopping, s.loading = false, 0
		return 1
	case 0x04, 0x15: // preload, the second without waiting
		if s.mode & OPEN == 0 {return 0}
		s.seek, s.queued = s.read * SECTOR / unit_bytes(s), 0
		s.done = s.seek
		s.read += window_units(s) * unit_bytes(s) / SECTOR
		queue(s)
		queue(s)
		if cmd == 0x15 {s.loading = cpu.state.cycles + LOAD_CYCLES}
	case 0x8017: return u32(cpu.state.cycles < s.loading)
	case 0x8005: // play
		set_volume(s, s.start_volume)
		s.running, s.began, s.turns = true, now(), 0
		s.first = s.seek + s.queued - min(s.queued, 2 * QUEUE)
		s.mode = s.mode & 0xfff | PLAYING
	case 0x06: // stop
		s.volume = {}
		s.mode &= 0xfff &~ OPEN
		s.running, s.stopping, s.loading = false, false, 0
	case 0x03: // close
		s.mode &~= OPEN
		s.running = false
	case 0x08: s.start_volume, s.volume_due = a, true
	case 0x09: set_volume(s, a)
	case 0x800b: return s.mode
	case 0x8010: return position(s)
	case 0x8011: return s.channels == 0 ? 0 : s.sectors * SECTOR / unit_bytes(s)
	case 0x8012: return 0 // no disc error
	case:
		unknown("WP2Ctrl", cmd, a, 0)
	}
	return 0
}

// The bytes in one unit.
@(private = "file")
unit_bytes :: proc(s: ^Stream) -> u32 {
	return max(s.channels, 1) * BLOCK
}

// The fewest units that fill whole sectors.
@(private = "file")
whole :: proc(channels: u32) -> u32 {
	n := u32(1)
	for n * channels % (SECTOR / BLOCK) != 0 {n += 1}
	return n
}

// The units of file read ahead, an even number.
@(private = "file")
window_units :: proc(s: ^Stream) -> u32 {
	w := s.window != 0 ? s.window : WINDOW_DEFAULT
	return w / unit_bytes(s) / 2 * 2
}

@(private = "file")
set_volume :: proc(s: ^Stream, v: u32) {
	s.volume = {level(v >> 16), level(v)}
}

// The unit playing now.
@(private = "file")
position :: proc(s: ^Stream) -> u32 {
	if s.mode & PLAYING == 0 || !s.running {return s.done}
	// With a sound device the game is told the unit being heard, which the
	// device's queue puts host.audio_heard_ms behind the one being mixed:
	// the game judges a tap by this position, so the player taps to what
	// they hear. s.done less its turns is the unit the stream began at.
	if lag := u64(host.audio_heard_ms) * RATE / 1000; lag > 0 {
		t := now()
		heard := t > s.began + lag ? t - lag - s.began : 0
		return s.done - u32(s.turns) * QUEUE + u32(heard / UNIT)
	}
	return s.done + u32((now() - s.began) % (QUEUE * UNIT) / UNIT)
}

// Take the QUEUEs that have played out since the last time.
@(private)
stream_step :: proc() {
	s := &snd.stream
	if !s.running {return}
	for t := (now() - s.began) / (QUEUE * UNIT); s.turns < t; s.turns += 1 {
		if s.stopping { // the last has played: the stream stops, its position held
			s.stopping = false
			s.volume = {}
			s.mode &= 0xfff &~ OPEN
			s.running = false
			break
		}
		s.done += QUEUE
		if s.volume_due {
			set_volume(s, s.start_volume)
			s.volume_due = false
		}
		queue(s)
	}
}

// Hand the next QUEUE over: its data goes to the game, and when it crosses
// into the other half of the window, that much more of the file counts as
// read, the end included.
@(private = "file")
queue :: proc(s: ^Stream) {
	if s.data_to != 0 {
		for u in s.seek + s.queued ..< s.seek + s.queued + QUEUE {send_data(s, u)}
	}
	half := max(window_units(s) / 2, 1)
	was := s.queued / half
	s.queued += QUEUE
	if s.queued / half == was {return}
	if s.mode & ENDED != 0 {
		s.stopping = true
		return
	}
	left := s.sectors - min(s.read, s.sectors)
	more := half * unit_bytes(s)
	if left * SECTOR <= more {
		s.mode = s.mode & 0xfff | ENDED
		s.read += left
	} else {
		s.read += more / SECTOR
	}
}

@(private = "file")
send_data :: proc(s: ^Stream, u: u32) {
	buf: [BLOCK]u8
	for c in 0 ..< s.channels {
		if c == s.side[0] || c == s.side[1] || !read(s, u, c, buf[:]) {continue}
		w := ([^]u32)(&buf)
		size := min(w[0], BLOCK - 16)
		if size == 0 {continue}
		copy(game_mem(s.data_to + w[1], size), buf[16:][:size])
	}
}

// Channel c of unit u, from the disc; false past the file's end.
@(private = "file")
read :: proc(s: ^Stream, u, c: u32, buf: []u8) -> bool {
	off := u64(u) * u64(unit_bytes(s)) + u64(c) * BLOCK
	if c >= s.channels || off + BLOCK > u64(s.sectors) * SECTOR {return false}
	at := s.lsn + u32(off / SECTOR)
	if at < cache.at || at >= cache.at + cache.n {
		cache.at, cache.n = at, len(cache.data) / SECTOR
		got := disc.read_at(&image, at, 0, cache.data[:])
		for &x in cache.data[got:] {x = 0}
	}
	copy(buf, cache.data[(at - cache.at) * SECTOR + u32(off % SECTOR):])
	return true
}

// Add the stream from clock sample `at` on to interleaved stereo.
@(private)
stream_render :: proc(at: u64, out: []i32) {
	s := &snd.stream
	if !s.running || s.volume == {} {return}
	n := at < s.began ? int(min(s.began - at, u64(len(out) / 2))) : 0
	for n < len(out) / 2 {
		k := at + u64(n) - s.began
		u, i := s.first + u32(k / UNIT), int(k % UNIT)
		m := min(UNIT - i, len(out) / 2 - n)
		for c, side in s.side {
			pcm: [UNIT]i16
			if !read(s, u, c, ([^]u8)(&pcm)[:BLOCK]) {continue}
			for x, j in pcm[i:][:m] {
				v := i32(x) * s.volume[side] >> 15
				out[2 * (n + j) + side] += v * s.master[side] >> 14
			}
		}
		n += m
	}
}
