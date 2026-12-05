package shaderq

import "core:math"

// An RGBA8 image, rows from the top.
Image :: struct {
	width, height: int,
	pixels:        []u8,
}

// How far an image is from the reference: SSIM of the luma (1 is the same
// image) and PSNR of the colour in dB (higher is closer; +Inf the same).
Difference :: struct {
	ssim:     f64,
	psnr:     f64,
	// The share of pixels whose colour moved by more than 8 of 255.
	changed:  f64,
	same:     bool,
	comparable: bool,
}

// Compares two images of the same size. SSIM is Wang et al. (2004) over 8x8
// windows every 4 pixels, on luma (Rec. 601), with the paper's constants.
compare :: proc(reference, image: Image) -> (d: Difference) {
	if reference.width != image.width || reference.height != image.height || reference.width < 8 || reference.height < 8 {
		return
	}
	d.comparable = true
	w, h := reference.width, reference.height
	luma :: #force_inline proc(p: []u8, i: int) -> f64 {
		return 0.299 * f64(p[i]) + 0.587 * f64(p[i + 1]) + 0.114 * f64(p[i + 2])
	}
	squared := 0.0
	changed := 0
	for i := 0; i < w * h * 4; i += 4 {
		moved := 0
		for c in 0 ..< 3 {
			e := f64(reference.pixels[i + c]) - f64(image.pixels[i + c])
			squared += e * e
			moved = max(moved, abs(int(reference.pixels[i + c]) - int(image.pixels[i + c])))
		}
		if moved > 8 {
			changed += 1
		}
	}
	d.changed = f64(changed) / f64(w * h)
	mse := squared / f64(w * h * 3)
	d.same = mse == 0
	d.psnr = mse == 0 ? math.inf_f64(1) : 10 * math.log10(255 * 255 / mse)
	C1 :: (0.01 * 255) * (0.01 * 255)
	C2 :: (0.03 * 255) * (0.03 * 255)
	total, windows := 0.0, 0
	for y := 0; y + 8 <= h; y += 4 {
		for x := 0; x + 8 <= w; x += 4 {
			sa, sb, saa, sbb, sab := 0.0, 0.0, 0.0, 0.0, 0.0
			for dy in 0 ..< 8 {
				row := ((y + dy) * w + x) * 4
				for dx in 0 ..< 8 {
					i := row + dx * 4
					a := luma(reference.pixels, i)
					b := luma(image.pixels, i)
					sa += a
					sb += b
					saa += a * a
					sbb += b * b
					sab += a * b
				}
			}
			n :: 64.0
			ma, mb := sa / n, sb / n
			va := saa / n - ma * ma
			vb := sbb / n - mb * mb
			cov := sab / n - ma * mb
			total += ((2 * ma * mb + C1) * (2 * cov + C2)) / ((ma * ma + mb * mb + C1) * (va + vb + C2))
			windows += 1
		}
	}
	d.ssim = windows > 0 ? total / f64(windows) : 1
	return
}

// Where two images differ, as a picture: black where they match, brighter
// the more they differ (amplified so a small change shows).
difference_image :: proc(reference, image: Image, gain := 8, allocator := context.allocator) -> Image {
	if reference.width != image.width || reference.height != image.height {
		return {}
	}
	out := Image{reference.width, reference.height, make([]u8, len(reference.pixels), allocator)}
	for i := 0; i < len(out.pixels); i += 4 {
		moved := 0
		for c in 0 ..< 3 {
			moved = max(moved, abs(int(reference.pixels[i + c]) - int(image.pixels[i + c])))
		}
		v := min(255, moved * gain)
		// Heat: black, red, then yellow and white.
		out.pixels[i] = u8(min(255, v * 2))
		out.pixels[i + 1] = u8(max(0, min(255, v * 2 - 255)))
		out.pixels[i + 2] = u8(max(0, v * 4 - 3 * 255) / 1)
		out.pixels[i + 3] = 255
	}
	return out
}
