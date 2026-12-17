// A movie's sound: 16-bit stereo at the mixer's rate, handed over by the
// port's movie player (video/) as it reads the movie, and mixed in order as
// the clock reaches it. The game's own movie code plays the same samples
// through the second processor into the sound processor's input, at the
// input volume 0x7fff and the master volume 0x3fff it sets for the movie
// (0x13f9f8, 0x13f914): gains of 0x7fff / 0x8000 and then 0x3fff / 0x4000,
// each rounded down, which is what is applied here.
package sound

@(private)
MOVIE_GAIN_IN :: 0x7fff // of 0x8000
@(private)
MOVIE_GAIN_OUT :: 0x3fff // of 0x4000
// The most samples held: a movie's player keeps well below this.
@(private)
MOVIE_MAX :: 10 * RATE

@(private)
movie: struct {
	pcm:    [dynamic][2]i16,
	head:   int,
	on:     bool, // playing: the clock takes samples
	queued: bool, // samples may be held
}

// Start taking samples; none plays until movie_audio_play.
movie_audio_start :: proc() {
	clear(&movie.pcm)
	movie.head = 0
	movie.on, movie.queued = false, true
}

// Add samples, in order, after those held. False when too many are held.
movie_audio_push :: proc(pcm: [][2]i16) -> bool {
	if !movie.queued {return true}
	if movie.head > 0 && movie.head >= len(movie.pcm) / 2 {
		remove_range(&movie.pcm, 0, movie.head)
		movie.head = 0
	}
	if len(movie.pcm) - movie.head + len(pcm) > MOVIE_MAX {return false}
	append(&movie.pcm, ..pcm)
	return true
}

// Play (or pause) the held samples from the clock's next sample on.
movie_audio_play :: proc(on: bool) {
	catch_up()
	movie.on = on
}

// The samples held, not yet played.
movie_audio_held :: proc() -> int {
	return len(movie.pcm) - movie.head
}

// Stop and drop what is held.
movie_audio_stop :: proc() {
	catch_up()
	delete(movie.pcm)
	movie = {}
}

// Add the movie's next samples to interleaved stereo.
@(private)
movie_render :: proc(out: []i32) {
	if !movie.on {return}
	n := min(len(out) / 2, len(movie.pcm) - movie.head)
	for i in 0 ..< n {
		x := movie.pcm[movie.head + i]
		for side in 0 ..< 2 {
			v := i32(x[side]) * MOVIE_GAIN_IN >> 15
			out[2 * i + side] += v * MOVIE_GAIN_OUT >> 14
		}
	}
	movie.head += n
}
