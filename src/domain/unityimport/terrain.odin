package unityimport

import "core:math"

import uf "../../formats/unity"
import "../importer"

// A splat map's pixels: RGBA8, rows bottom up (Unity's), four layers each.
Alpha_Map :: struct {
	width:  int,
	height: int,
	rgba:   []byte,
}

// A Unity terrain as a square s&box terrain. Unity's grid runs +X and +Z
// from the Terrain's object, s&box's +X and +Y from its own; Unity's +Z is
// s&box's +X and Unity's +X s&box's -Y, so s&box's row r reads Unity's
// grid from its far X edge, and the s&box object sits at that edge (offset,
// metres in Unity's space from the Terrain's object). The grid is resampled
// to a power of two (Unity's 2^n + 1 samples to 2^n) over the same span;
// heights keep Unity's range (0 to the terrain's height), so the object
// stays at the Terrain's height.
convert_terrain :: proc(d: ^uf.Terrain_Data, alpha: []Alpha_Map, materials: []string, allocator := context.allocator) -> (out: importer.Terrain, offset: [3]f32, ok: bool) {
	context.allocator = allocator
	w, h := d.width, d.height
	if w < 2 || h < 2 || len(d.heights) < w * h {
		return {}, {}, false
	}
	span_x := d.scale.x * f32(w - 1)
	span_z := d.scale.z * f32(h - 1)
	span := max(span_x, span_z)
	resolution := importer.terrain_resolution(max(w, h) - 1)
	cell := span / f32(resolution - 1)
	out.resolution = resolution
	out.size = cell * f32(resolution) * INCHES_PER_METRE
	out.height = max(d.scale.y, 0.001) * INCHES_PER_METRE
	out.heights = make([]u16, resolution * resolution)
	sample :: proc(d: ^uf.Terrain_Data, x, z: f32) -> f32 {
		w, h := d.width, d.height
		x0 := clamp(int(x), 0, w - 1)
		z0 := clamp(int(z), 0, h - 1)
		x1, z1 := min(x0 + 1, w - 1), min(z0 + 1, h - 1)
		fx, fz := clamp(x - f32(x0), 0, 1), clamp(z - f32(z0), 0, 1)
		a := math.lerp(f32(d.heights[z0 * w + x0]), f32(d.heights[z0 * w + x1]), fx)
		b := math.lerp(f32(d.heights[z1 * w + x0]), f32(d.heights[z1 * w + x1]), fx)
		return math.lerp(a, b, fz)
	}
	for r in 0 ..< resolution {
		ux := (span_x - f32(r) * cell) / d.scale.x
		for c in 0 ..< resolution {
			uz := f32(c) * cell / d.scale.z
			v: f32 = 0
			if ux >= -0.5 && uz <= f32(h - 1) + 0.5 {
				v = sample(d, max(ux, 0), uz)
			}
			out.heights[r * resolution + c] = u16(clamp(v / 32766 * 65535, 0, 65535))
		}
	}
	layers := min(len(materials), 32)
	out.materials = materials[:layers]
	out.splat = make([]u32, resolution * resolution)
	if layers > 0 && len(alpha) > 0 {
		weights := make([]f32, layers, context.temp_allocator)
		for r in 0 ..< resolution {
			x := (span_x - f32(r) * cell) / span_x
			for c in 0 ..< resolution {
				z := f32(c) * cell / span_z
				if x < 0 || z > 1 {
					continue
				}
				for k in 0 ..< layers {
					weights[k] = 0
					m := k / 4
					if m >= len(alpha) || alpha[m].width == 0 {
						continue
					}
					a := alpha[m]
					ax := clamp(int(math.round(x * f32(a.width - 1))), 0, a.width - 1)
					az := clamp(int(math.round(z * f32(a.height - 1))), 0, a.height - 1)
					weights[k] = f32(a.rgba[(az * a.width + ax) * 4 + k % 4]) / 255
				}
				out.splat[r * resolution + c] = importer.splat_texel(weights)
			}
		}
	}
	return out, {span_x, 0, 0}, true
}
