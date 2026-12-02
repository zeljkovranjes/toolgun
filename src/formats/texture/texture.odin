// Texture images (PNG, JPEG, TGA, BMP) decoded to RGBA8 for a preview, shrunk
// so the longer side is at most a limit: a preview needs no 4K skin.
package texture

import "core:image"
import _ "core:image/bmp"
import _ "core:image/jpeg"
import _ "core:image/png"
import _ "core:image/tga"

import "../model"

// The longest side a preview texture keeps.
PREVIEW_SIZE :: 1024

decode :: proc(data: []byte, name: string, limit := PREVIEW_SIZE, allocator := context.allocator) -> (result: model.Image, ok: bool) {
	img, err := image.load_from_bytes(data, {.alpha_add_if_missing}, context.temp_allocator)
	if err != nil || img == nil || img.width <= 0 || img.height <= 0 {
		return {}, false
	}
	// Every channel as 8 bits: 16-bit images keep their high byte.
	channels := img.channels
	depth := img.depth
	pixels := img.pixels[:]
	step := 1
	for max(img.width, img.height) / step > limit {
		step *= 2
	}
	width, height := img.width / step, img.height / step
	out := make([]u8, width * height * 4, allocator)
	sample :: #force_inline proc(pixels: []u8, depth, channels, width, x, y, c: int) -> u32 {
		i := (y * width + x) * channels + c
		if depth == 16 {
			return u32(pixels[i * 2 + 1])
		}
		return u32(pixels[i])
	}
	for y in 0 ..< height {
		for x in 0 ..< width {
			// A box filter over the step x step pixels this one stands for.
			sum: [4]u32
			for dy in 0 ..< step {
				for dx in 0 ..< step {
					sx, sy := x * step + dx, y * step + dy
					switch channels {
					case 1, 2:
						g := sample(pixels, depth, channels, img.width, sx, sy, 0)
						sum += {g, g, g, channels == 2 ? sample(pixels, depth, channels, img.width, sx, sy, 1) : 255}
					case:
						for c in 0 ..< 3 {
							sum[c] += sample(pixels, depth, channels, img.width, sx, sy, c)
						}
						sum[3] += channels >= 4 ? sample(pixels, depth, channels, img.width, sx, sy, 3) : 255
					}
				}
			}
			area := u32(step * step)
			o := (y * width + x) * 4
			for c in 0 ..< 4 {
				out[o + c] = u8(sum[c] / area)
			}
		}
	}
	return {name = name, width = width, height = height, pixels = out}, true
}
