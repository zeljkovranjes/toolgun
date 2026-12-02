package tests

import "core:fmt"
import "core:image"
import _ "core:image/png"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/formats/texture"

// Decodes a fixture WebP and compares it with libwebp's own decoding (made
// with `magick x.webp x.ref.png`): every channel within a tolerance.
@(private = "file")
expect_webp_matches :: proc(t: ^testing.T, name: string, width, height: int, tolerance: int) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	data, err := os.read_entire_file(fmt.tprintf("/tmp/toolgun-fixtures/webp/%s.webp", name), context.allocator)
	if err != nil {
		return
	}
	pixels, w, h, ok := texture.decode_webp(data)
	testing.expect(t, ok, name)
	testing.expect_value(t, w, width)
	testing.expect_value(t, h, height)
	ref, ref_err := image.load_from_file(fmt.tprintf("/tmp/toolgun-fixtures/webp/%s.ref.png", name), {.alpha_add_if_missing})
	if !testing.expect_value(t, ref_err, nil) || !ok || w != ref.width || h != ref.height || ref.depth != 8 {
		return
	}
	worst := 0
	for i in 0 ..< w * h * 4 {
		worst = max(worst, abs(int(pixels[i]) - int(ref.pixels[i])))
	}
	testing.expectf(t, worst <= tolerance, "%s: a channel is %d off libwebp's", name, worst)
}

@(test)
webp_lossless_decodes_exactly :: proc(t: ^testing.T) {
	expect_webp_matches(t, "lossless", 301, 203, 0)
	expect_webp_matches(t, "palette", 301, 203, 0)
	expect_webp_matches(t, "palette16", 301, 203, 0)
}

@(test)
webp_lossy_decodes_like_libwebp :: proc(t: ^testing.T) {
	expect_webp_matches(t, "lossy", 301, 203, 2)
	expect_webp_matches(t, "lossy_alpha", 301, 203, 2)
}
