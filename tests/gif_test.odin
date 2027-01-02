package tests

import "core:math/rand"
import "core:testing"

import "../src/formats/model"
import "../src/formats/texture"

// A GIF as a player shows it: its size, and each frame laid over the last.
@(private = "file")
Played :: struct {
	width, height: int,
	frames:        [dynamic][]u8,
	delays:        [dynamic]int,
}

@(private = "file")
play :: proc(t: ^testing.T, data: []byte) -> (p: Played) {
	context.allocator = context.temp_allocator
	word :: proc(data: []byte, at: int) -> int {return int(data[at]) | int(data[at + 1]) << 8}
	testing.expect_value(t, string(data[:6]), "GIF89a")
	p.width, p.height = word(data, 6), word(data, 8)
	p.frames, p.delays = make([dynamic][]u8), make([dynamic]int)
	colors := 2 << uint(data[10] & 7)
	palette := data[13:][:colors * 3]
	screen := make([]u8, p.width * p.height * 3)
	at := 13 + colors * 3
	delay, clear_index := 0, -1
	for data[at] != 0x3b {
		if data[at] == 0x21 {
			if data[at + 1] == 0xf9 {
				delay = word(data, at + 4)
				clear_index = data[at + 3] & 1 != 0 ? int(data[at + 6]) : -1
			}
			at += 2
			for data[at] != 0 {
				at += int(data[at]) + 1
			}
			at += 1
			continue
		}
		testing.expect_value(t, data[at], 0x2c)
		left, top, width, height := word(data, at + 1), word(data, at + 3), word(data, at + 5), word(data, at + 7)
		bits := uint(data[at + 10])
		at += 10 + 1
		packed := make([dynamic]byte)
		for data[at] != 0 {
			append(&packed, ..data[at + 1:][:data[at]])
			at += int(data[at]) + 1
		}
		at += 1
		pixels := unpack(packed[:], bits)
		testing.expect_value(t, len(pixels), width * height)
		for index, i in pixels {
			if int(index) != clear_index {
				copy(screen[((top + i / width) * p.width + left + i % width) * 3:], palette[int(index) * 3:][:3])
			}
		}
		shown := make([]u8, len(screen))
		copy(shown, screen)
		append(&p.frames, shown)
		append(&p.delays, delay)
	}
	testing.expect_value(t, at, len(data) - 1)
	return
}

@(private = "file")
unpack :: proc(data: []byte, bits: uint) -> []u8 {
	out := make([dynamic]u8)
	words := make([dynamic][]u8)
	single := make([]u8, 256)
	for &s, i in single {
		s = u8(i)
	}
	stop := 1 << bits + 1
	size := bits + 1
	held, count: uint
	before: []u8
	for b in data {
		held |= uint(b) << count
		count += 8
		for count >= size {
			code := int(held & (1 << size - 1))
			held >>= size
			count -= size
			if code == stop {
				return out[:]
			}
			if code == stop - 1 {
				clear(&words)
				size, before = bits + 1, nil
				continue
			}
			now: []u8
			first := len(out)
			switch {
			case code < stop:
				now = single[code:][:1]
			case code - stop - 1 < len(words):
				now = words[code - stop - 1]
			case:
				// The word being made: the one before with its own first letter.
				now = make([]u8, len(before) + 1)
				copy(now, before)
				now[len(before)] = before[0]
			}
			append(&out, ..now)
			if before != nil && stop + 1 + len(words) < 4096 {
				word := make([]u8, len(before) + 1)
				copy(word, before)
				word[len(before)] = out[first]
				append(&words, word)
			}
			if stop + 1 + len(words) == 1 << size && size < 12 {
				size += 1
			}
			before = now
		}
	}
	return out[:]
}

// A film written as a GIF plays back in its size, frame by frame, near its
// colours: with more codes than the table holds, a frame that changes in one
// place only and one that does not change at all.
@(test)
gif_plays_back_what_was_written :: proc(t: ^testing.T) {
	defer free_all(context.temp_allocator)
	WIDTH, HEIGHT :: 150, 97
	frames: [3]model.Image
	for &f in frames {
		f = {width = WIDTH, height = HEIGHT, pixels = make([]u8, WIDTH * HEIGHT * 4, context.temp_allocator)}
	}
	state := rand.create(7)
	context.random_generator = rand.default_random_generator(&state)
	for i in 0 ..< WIDTH * HEIGHT {
		p := frames[0].pixels[i * 4:][:4]
		p[0], p[1], p[2], p[3] = u8(rand.int_max(4) * 80), u8(i % WIDTH), u8(rand.int_max(2) * 200), 255
	}
	copy(frames[1].pixels, frames[0].pixels)
	for y in 40 ..< 50 {
		for x in 60 ..< 75 {
			copy(frames[1].pixels[(y * WIDTH + x) * 4:], []u8{250, 250, 20, 255})
		}
	}
	copy(frames[2].pixels, frames[1].pixels)

	for colors in ([3]int{texture.GIF_COLORS, 63, 3}) {
		palette := texture.gif_palette(frames[:], colors, context.temp_allocator)
		testing.expect(t, len(palette) <= colors)
		gif := texture.gif_begin(WIDTH, HEIGHT, palette, context.temp_allocator)
		ends: [3]int
		for f, i in frames {
			texture.gif_frame(&gif, f.pixels, 4 + i)
			ends[i] = len(gif.bytes)
		}
		texture.gif_end(&gif)
		played := play(t, gif.bytes[:])
		testing.expect_value(t, played.width, WIDTH)
		testing.expect_value(t, played.height, HEIGHT)
		testing.expect_value(t, len(played.frames), 3)
		testing.expect(t, ends[1] - ends[0] < ends[0] / 10 && ends[2] - ends[1] < 40, "a frame holds more than what changed")
		for shown, i in played.frames {
			testing.expect_value(t, played.delays[i], 4 + i)
			far := 0
			for k in 0 ..< WIDTH * HEIGHT {
				for c in 0 ..< 3 {
					far += abs(int(shown[k * 3 + c]) - int(frames[i].pixels[k * 4 + c]))
				}
			}
			mean := f32(far) / (WIDTH * HEIGHT * 3)
			testing.expectf(t, mean < (colors > 200 ? 6 : colors > 60 ? 12 : 60), "with %d colours frame %d is %.1f off", colors, i, mean)
		}
	}
}
