package texture

import "core:math"

import "../model"

// An eye's colour as s&box's procedural eye shader (citizen_eye.shader) draws
// it, baked into an image over the eyeball's UVs: the sclera, an iris of a
// colour (sRGB) and radius around a centre with radial fibres, a warmer
// collarette and a dark limbal ring, and the pupil as a fraction of the iris.
// The shader repeats this over each UV tile, so it samples with wrapping.
Eye :: struct {
	iris_color:  [3]f32,
	iris_radius: f32,
	iris_center: [2]f32,
	pupil:       f32,
	seed:        f32,
}

// The shader's anatomy constants, in iris-radius units.
@(private = "file")
LIMBAL_WIDTH :: 0.09
@(private = "file")
LIMBAL_STRENGTH :: 0.82
@(private = "file")
FIBER_COUNT :: 96
@(private = "file")
SCLERA :: [3]f32{0.69, 0.685, 0.67}
@(private = "file")
SCLERA_EDGE :: [3]f32{0.58, 0.37, 0.34}
@(private = "file")
SCLERA_REDNESS :: 0.45

eye_image :: proc(eye: Eye, size := 256, allocator := context.allocator) -> model.Image {
	pixels := make([]u8, size * size * 4, allocator)
	radius := clamp(eye.iris_radius, 0.02, 0.48)
	pupil := clamp(eye.pupil, 0.02, 0.95)
	base := [3]f32{to_linear(eye.iris_color.r), to_linear(eye.iris_color.g), to_linear(eye.iris_color.b)}
	// Cool (blue, green) irises keep a weaker warm inner zone.
	cool := clamp((max(base.g, base.b) - base.r) / max(max(base.g, base.b) * 0.6, 0.001), 0, 1)
	luminance := 0.2126 * base.r + 0.7152 * base.g + 0.0722 * base.b
	base = base + (luminance - base) * cool * 0.3
	sclera := [3]f32{to_linear(SCLERA.r), to_linear(SCLERA.g), to_linear(SCLERA.b)}
	sclera_edge := [3]f32{to_linear(SCLERA_EDGE.r), to_linear(SCLERA_EDGE.g), to_linear(SCLERA_EDGE.b)}
	// Half a texel of softness at the iris and pupil edges.
	soft := 1.5 / (f32(size) * radius)
	for y in 0 ..< size {
		for x in 0 ..< size {
			uv := [2]f32{(f32(x) + 0.5) / f32(size), (f32(y) + 0.5) / f32(size)}
			d := uv - eye.iris_center
			distance := math.sqrt(d.x * d.x + d.y * d.y)
			r := distance / radius
			angle := (math.atan2(d.y, d.x) / math.TAU + 0.5) * FIBER_COUNT

			// Sclera: redder towards the edge, with faint cloudy variation.
			red_start := radius * 1.08
			redness := smoothstep(red_start, max(0.34, red_start + 0.10), distance) * SCLERA_REDNESS
			white := sclera + (sclera_edge - sclera) * redness
			white *= 1 + (value_noise(uv.x * 33, uv.y * 33, eye.seed) - 0.5) * 0.1

			// Iris: radial fibres that wander and fade, a warm collarette,
			// darker towards the rim, a limbal ring and the pupil.
			radial := clamp((r - pupil) / max(1 - pupil, 0.05), 0, 1)
			fiber := periodic_noise(angle + value_noise(radial * 3, angle * 0.05, eye.seed) * 2, FIBER_COUNT, eye.seed)
			fine := periodic_noise(angle * 3 + radial * 5, FIBER_COUNT * 3, eye.seed + 17)
			inner := 1 - smoothstep(0.15, 0.45, radial)
			warm := inner * (0.6 - 0.4 * clamp((base.b - base.g) / max(base.b * 0.4, 0.001), 0, 1))
			iris := base * ([3]f32{0.95, 1, 1.03} + ([3]f32{1.6, 0.9, 0.5} - [3]f32{0.95, 1, 1.03}) * warm)
			iris *= 1 - 0.2 * smoothstep(0.65, 1, r)
			iris *= 0.7 + 0.45 * fiber + 0.2 * (fine - 0.5)
			limbal := smoothstep(1 - LIMBAL_WIDTH - 0.06, 1 - LIMBAL_WIDTH + 0.06, r)
			iris = iris + (base * 0.12 - iris) * limbal * LIMBAL_STRENGTH
			rim := 1 - smoothstep(0, 0.08, r - pupil)
			iris *= 1 - rim * 0.55
			iris *= smoothstep(pupil - soft, pupil + soft, r)

			inside := 1 - smoothstep(1 - soft, 1 + soft, r)
			color := white + (iris - white) * inside
			o := (y * size + x) * 4
			pixels[o + 0] = to_byte(color.r)
			pixels[o + 1] = to_byte(color.g)
			pixels[o + 2] = to_byte(color.b)
			pixels[o + 3] = 255
		}
	}
	return {name = "procedural eye", width = size, height = size, pixels = pixels}
}

@(private = "file")
smoothstep :: proc(a, b, x: f32) -> f32 {
	t := clamp((x - a) / (b - a), 0, 1)
	return t * t * (3 - 2 * t)
}

@(private = "file")
hash :: proc(v, seed: f32) -> f32 {
	h := math.sin(v * 127.1 + seed * 311.7) * 43758.5453
	return h - math.floor(h)
}

// Smooth noise around a circle of count cells, so it has no seam where the
// angle wraps.
@(private = "file")
periodic_noise :: proc(x: f32, count: f32, seed: f32) -> f32 {
	cell := math.floor(x)
	t := x - cell
	t = t * t * (3 - 2 * t)
	a := hash(math.mod(cell, count), seed)
	b := hash(math.mod(cell + 1, count), seed)
	return a + (b - a) * t
}

@(private = "file")
value_noise :: proc(x, y, seed: f32) -> f32 {
	cx, cy := math.floor(x), math.floor(y)
	tx, ty := x - cx, y - cy
	tx, ty = tx * tx * (3 - 2 * tx), ty * ty * (3 - 2 * ty)
	h :: proc(x, y, seed: f32) -> f32 {
		return hash(x * 12.9898 + y * 78.233, seed)
	}
	top := h(cx, cy, seed) + (h(cx + 1, cy, seed) - h(cx, cy, seed)) * tx
	bottom := h(cx, cy + 1, seed) + (h(cx + 1, cy + 1, seed) - h(cx, cy + 1, seed)) * tx
	return top + (bottom - top) * ty
}

@(private = "file")
to_linear :: proc(c: f32) -> f32 {
	return c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
}

@(private = "file")
to_byte :: proc(linear: f32) -> u8 {
	c := clamp(linear, 0, 1)
	s := c <= 0.0031308 ? c * 12.92 : 1.055 * math.pow(c, 1 / 2.4) - 0.055
	return u8(s * 255 + 0.5)
}
