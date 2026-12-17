package main

import "base:runtime"
import "core:math"

// A short cheerful chime for a finished publish: four rising notes, each a
// soft bell that fades, under a second, quiet. Made here as a WAV in memory,
// so no sound file ships; each system plays it with what it already has
// (chime_windows.odin, chime_posix.odin). It is a GUI setting, on unless
// switched off, and never plays in a shot.

CHIME_SETTING :: "sound"

@(private = "file")
CHIME_RATE :: 22050

// The WAV, made once and kept: Windows plays it from memory while it lasts.
chime_sound: []u8

// Plays the chime on a job of its own, so the frame never waits for it.
chime_play :: proc() {
	if shot.path != "" || gui_setting(CHIME_SETTING) == "off" {
		return
	}
	if chime_sound == nil {
		chime_sound = chime_wav(runtime.heap_allocator())
	}
	job := job_go(job_new(.Chime))
	job_drop(&job)
}

// The chime as a 16-bit mono WAV file.
@(private = "file")
chime_wav :: proc(allocator := context.allocator) -> []u8 {
	// C6, E6, G6 and C7, one after another, each ringing on.
	NOTES :: [4]f32{1046.5, 1318.5, 1568.0, 2093.0}
	STEP :: 0.075
	LENGTH :: 0.7
	count := int(LENGTH * CHIME_RATE)
	data := make([]u8, 44 + count * 2, allocator)
	put32 :: proc(b: []u8, at: int, v: u32) {
		b[at], b[at + 1], b[at + 2], b[at + 3] = u8(v), u8(v >> 8), u8(v >> 16), u8(v >> 24)
	}
	put16 :: proc(b: []u8, at: int, v: u16) {
		b[at], b[at + 1] = u8(v), u8(v >> 8)
	}
	copy(data[0:], "RIFF")
	put32(data, 4, u32(36 + count * 2))
	copy(data[8:], "WAVEfmt ")
	put32(data, 16, 16)
	put16(data, 20, 1)
	put16(data, 22, 1)
	put32(data, 24, CHIME_RATE)
	put32(data, 28, CHIME_RATE * 2)
	put16(data, 32, 2)
	put16(data, 34, 16)
	copy(data[36:], "data")
	put32(data, 40, u32(count * 2))
	notes := NOTES
	for i in 0 ..< count {
		t := f32(i) / CHIME_RATE
		sample: f32
		for frequency, n in notes {
			at := t - f32(n) * STEP
			if at < 0 {
				continue
			}
			// A quick rise, a soft fall, and an octave above for the bell.
			level := min(at / 0.005, 1) * math.exp(-at * 7)
			wave := math.sin(2 * math.PI * frequency * at) + 0.3 * math.sin(4 * math.PI * frequency * at)
			sample += level * wave
		}
		// The whole fades to nothing at the end.
		sample *= 0.16 * min((LENGTH - t) / 0.05, 1)
		put16(data, 44 + i * 2, u16(i16(clamp(sample, -1, 1) * 32767)))
	}
	return data
}
