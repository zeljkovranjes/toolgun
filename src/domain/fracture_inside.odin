// What the inside of a broken model looks like when no material is chosen: a
// small texture that repeats, made from noise, with its bumps and how it
// shines. s&box ships no broken wood or stone to use instead.
package domain

import "core:math"
import "core:math/linalg"

Fracture_Inside :: enum u8 {
	Glass,
	Wood,
	Stone,
	Ceramic,
	Metal,
	Cardboard,
	Plastic,
	Foam,
}

FRACTURE_INSIDE_NAMES := [Fracture_Inside]string {
	.Glass     = "glass",
	.Wood      = "wood",
	.Stone     = "stone",
	.Ceramic   = "ceramic",
	.Metal     = "metal",
	.Cardboard = "cardboard",
	.Plastic   = "plastic",
	.Foam      = "foam",
}

Fracture_Look :: struct {
	// sRGB, the two ends the noise runs between.
	low, high: [3]f32,
	metal:     f32,
	rough:     f32,
	// Lattice cells across and down the texture; wood's fibres run down it.
	cells:     [2]int,
	bump:      f32,
}

FRACTURE_LOOKS := [Fracture_Inside]Fracture_Look {
	.Glass     = {low = {0.62, 0.80, 0.74}, high = {0.72, 0.88, 0.82}, rough = 0.12, cells = {4, 4}},
	.Wood      = {low = {0.47, 0.31, 0.18}, high = {0.78, 0.60, 0.40}, rough = 0.85, cells = {32, 3}, bump = 1.6},
	.Stone     = {low = {0.40, 0.39, 0.37}, high = {0.68, 0.66, 0.63}, rough = 0.92, cells = {10, 10}, bump = 1.8},
	.Ceramic   = {low = {0.76, 0.72, 0.66}, high = {0.88, 0.85, 0.80}, rough = 0.8, cells = {14, 14}, bump = 0.6},
	.Metal     = {low = {0.42, 0.42, 0.43}, high = {0.60, 0.60, 0.61}, metal = 1, rough = 0.5, cells = {20, 4}, bump = 0.4},
	.Cardboard = {low = {0.52, 0.39, 0.26}, high = {0.68, 0.53, 0.37}, rough = 0.95, cells = {40, 6}, bump = 0.8},
	.Plastic   = {low = {0.30, 0.30, 0.30}, high = {0.37, 0.37, 0.37}, rough = 0.6, cells = {8, 8}, bump = 0.2},
	.Foam      = {low = {0.72, 0.64, 0.45}, high = {0.84, 0.77, 0.58}, rough = 0.95, cells = {24, 24}, bump = 1},
}

// The inside for a style on a surface: plates of plastic or card are not
// metal within.
fracture_inside :: proc(style: Fracture_Style, surface: string) -> Fracture_Inside {
	switch surface {
	case "cardboard":
		return .Cardboard
	case "plastic", "plastic.sheet", "rubber":
		return .Plastic
	case "fabric":
		return .Foam
	case "ceramic":
		return .Ceramic
	case "glass":
		return .Glass
	case "wood", "wood.sheet":
		return .Wood
	case "metal", "metal.sheet":
		return .Metal
	}
	switch style {
	case .Glass:
		return .Glass
	case .Wood:
		return .Wood
	case .Metal:
		return .Metal
	case .Auto, .Stone, .Parts, .Cuts:
	}
	return .Stone
}

FRACTURE_INSIDE_SIZE :: 256

// The colour and the normal map, tiling both ways.
fracture_inside_images :: proc(kind: Fracture_Inside, allocator := context.allocator) -> (color, normal: Image) {
	N :: FRACTURE_INSIDE_SIZE
	look := FRACTURE_LOOKS[kind]
	height := make([]f32, N * N, context.temp_allocator)
	lattice :: proc "contextless" (x, y, w, h, octave: int) -> f32 {
		r := Frac_Random{u64((x % w + w) % w) * 0x8da6b343 ~ u64((y % h + h) % h) * 0xd8163841 ~ u64(octave) * 0x9e3779b97f4a7c15}
		_ = frac_next(&r)
		return f32(frac_next(&r))
	}
	for y in 0 ..< N {
		for x in 0 ..< N {
			total, weight, reach: f32 = 0, 1, 0
			cells := look.cells
			for octave in 0 ..< 4 {
				u, v := f32(x) / N * f32(cells.x), f32(y) / N * f32(cells.y)
				i, j := int(u), int(v)
				s, t := u - f32(i), v - f32(j)
				s, t = s * s * (3 - 2 * s), t * t * (3 - 2 * t)
				a := math.lerp(lattice(i, j, cells.x, cells.y, octave), lattice(i + 1, j, cells.x, cells.y, octave), s)
				b := math.lerp(lattice(i, j + 1, cells.x, cells.y, octave), lattice(i + 1, j + 1, cells.x, cells.y, octave), s)
				total += weight * math.lerp(a, b, t)
				reach += weight
				weight *= 0.55
				cells *= 2
			}
			height[y * N + x] = clamp((total / reach - 0.5) * 1.7 + 0.5, 0, 1)
		}
	}
	color = {name = FRACTURE_INSIDE_NAMES[kind], width = N, height = N, pixels = make([]u8, N * N * 4, allocator)}
	normal = {name = FRACTURE_INSIDE_NAMES[kind], width = N, height = N, pixels = make([]u8, N * N * 4, allocator)}
	for y in 0 ..< N {
		for x in 0 ..< N {
			at := y * N + x
			c := linalg.lerp(look.low, look.high, height[at])
			dx := height[y * N + (x + 1) % N] - height[y * N + (x + N - 1) % N]
			dy := height[(y + 1) % N * N + x] - height[(y + N - 1) % N * N + x]
			n := linalg.normalize([3]f32{-dx * look.bump, dy * look.bump, 1}) * 0.5 + 0.5
			for k in 0 ..< 3 {
				color.pixels[at * 4 + k] = u8(clamp(c[k], 0, 1) * 255 + 0.5)
				normal.pixels[at * 4 + k] = u8(clamp(n[k], 0, 1) * 255 + 0.5)
			}
			color.pixels[at * 4 + 3], normal.pixels[at * 4 + 3] = 255, 255
		}
	}
	return
}

// Kilograms a cubic metre of what a surface is made of; 0 when it does not say.
fracture_density :: proc(surface: string) -> f32 {
	switch surface {
	case "glass":
		return 2500
	case "wood", "wood.sheet":
		return 600
	case "ceramic", "concrete":
		return 2300
	case "metal", "metal.sheet":
		return 7800
	case "plastic", "plastic.sheet", "flesh", "water":
		return 1000
	case "rubber":
		return 1200
	case "dirt", "grass":
		return 1500
	case "cardboard", "fabric":
		return 250
	}
	return 0
}

// The surface for a style when no material names one.
fracture_style_surface :: proc(style: Fracture_Style) -> string {
	switch style {
	case .Glass:
		return "glass"
	case .Wood:
		return "wood"
	case .Metal:
		return "metal"
	case .Stone:
		return "concrete"
	case .Auto, .Parts, .Cuts:
	}
	return "default"
}
