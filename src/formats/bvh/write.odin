package bvh

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

import "../model"

// A skeleton and one clip on it as BVH. A joint has no turn of its own at
// rest, so each one's motion is its turn from there, and the joints that move
// against their parents have positions too. The skeleton is Y up; lengths are
// written as they are. No clip writes the rest pose as one frame.
write :: proc(skeleton: model.Skeleton, clip: Maybe(model.Clip), allocator := context.allocator) -> string {
	n := len(skeleton.bones)
	rest := make([]model.Transform, n, context.temp_allocator)
	model.rest_world(skeleton, rest)
	motion, moving := clip.?
	frames := moving ? motion.frames : 1
	fps := moving ? motion.fps : 30

	// Each frame's place against the parent and turn from the rest, along the
	// world's axes as they are at rest.
	places := make([][3]f32, frames * n, context.temp_allocator)
	turns := make([]quaternion128, frames * n, context.temp_allocator)
	moves := make([]bool, n, context.temp_allocator)
	world := make([]model.Transform, n, context.temp_allocator)
	turned := make([]quaternion128, n, context.temp_allocator)
	offsets := make([][3]f32, n, context.temp_allocator)
	extent: f32
	for b, i in skeleton.bones {
		offsets[i] = rest[i].translation - (b.parent >= 0 ? rest[b.parent].translation : 0)
		extent = max(extent, linalg.length(rest[i].translation))
	}
	for f in 0 ..< frames {
		for b, i in skeleton.bones {
			local := b.rest
			if moving {
				at := f * n + i
				local = {motion.translations[at], motion.rotations[at], motion.scales[at]}
			}
			world[i] = b.parent >= 0 ? model.transform_mul(world[b.parent], local) : local
			turned[i] = linalg.normalize(world[i].rotation * conj(rest[i].rotation))
			at := f * n + i
			if b.parent >= 0 {
				back := conj(turned[b.parent])
				places[at] = model.rotate(back, world[i].translation - world[b.parent].translation)
				turns[at] = linalg.normalize(back * turned[i])
			} else {
				places[at], turns[at] = world[i].translation, turned[i]
			}
			moves[i] ||= b.parent < 0 || linalg.length(places[at] - offsets[i]) > extent * 1e-4
		}
	}

	children := make([][dynamic]int, n, context.temp_allocator)
	for &c in children {
		c = make([dynamic]int, context.temp_allocator)
	}
	for b, i in skeleton.bones {
		if b.parent >= 0 {
			append(&children[b.parent], i)
		}
	}
	// A tip read from an End Site goes back to being one.
	ends := make([]bool, n, context.temp_allocator)
	for b, i in skeleton.bones {
		ends[i] = b.parent >= 0 && len(children[i]) == 0 && !moves[i] && strings.has_suffix(b.name, "_End") && b.name[:len(b.name) - 4] == skeleton.bones[b.parent].name
	}

	out := strings.builder_make(allocator)
	order := make([dynamic]int, 0, n, context.temp_allocator)
	joint :: proc(out: ^strings.Builder, order: ^[dynamic]int, skeleton: model.Skeleton, children: [][dynamic]int, ends, moves: []bool, offsets: [][3]f32, i, depth: int) {
		indent :: proc(out: ^strings.Builder, depth: int) {
			for _ in 0 ..< depth {
				strings.write_byte(out, '\t')
			}
		}
		offset :: proc(out: ^strings.Builder, depth: int, v: [3]f32) {
			indent(out, depth)
			fmt.sbprintfln(out, "OFFSET %.6f %.6f %.6f", v.x, v.y, v.z)
		}
		end_site :: proc(out: ^strings.Builder, depth: int, v: [3]f32) {
			indent(out, depth)
			strings.write_string(out, "End Site\n")
			indent(out, depth)
			strings.write_string(out, "{\n")
			offset(out, depth + 1, v)
			indent(out, depth)
			strings.write_string(out, "}\n")
		}
		append(order, i)
		indent(out, depth)
		strings.write_string(out, depth == 0 ? "ROOT " : "JOINT ")
		for r in skeleton.bones[i].name {
			strings.write_rune(out, strings.is_space(r) ? '_' : r)
		}
		strings.write_byte(out, '\n')
		indent(out, depth)
		strings.write_string(out, "{\n")
		offset(out, depth + 1, offsets[i])
		indent(out, depth + 1)
		strings.write_string(out, moves[i] ? "CHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation\n" : "CHANNELS 3 Zrotation Xrotation Yrotation\n")
		for c in children[i] {
			if ends[c] {
				end_site(out, depth + 1, offsets[c])
			} else {
				joint(out, order, skeleton, children, ends, moves, offsets, c, depth + 1)
			}
		}
		if len(children[i]) == 0 {
			// A joint needs a tip: on from its parent, half as far.
			end_site(out, depth + 1, offsets[i] * 0.5)
		}
		indent(out, depth)
		strings.write_string(out, "}\n")
	}
	strings.write_string(&out, "HIERARCHY\n")
	for b, i in skeleton.bones {
		if b.parent < 0 {
			joint(&out, &order, skeleton, children, ends, moves, offsets, i, 0)
		}
	}
	fmt.sbprintfln(&out, "MOTION\nFrames: %d\nFrame Time: %.9f", frames, 1 / f64(fps))
	last := make([][3]f64, n, context.temp_allocator)
	for f in 0 ..< frames {
		first := true
		for i in order {
			at := f * n + i
			if moves[i] {
				p := places[at]
				fmt.sbprintf(&out, "%s%.6f %.6f %.6f", first ? "" : " ", p.x, p.y, p.z)
				first = false
			}
			a := angles_zxy(turns[at], last[i])
			last[i] = a
			fmt.sbprintf(&out, "%s%.6f %.6f %.6f", first ? "" : " ", a.x, a.y, a.z)
			first = false
		}
		strings.write_byte(&out, '\n')
	}
	return strings.to_string(out)
}

// Degrees about Z, then X, then Y, nearest the ones before: a curve through
// them does not jump.
@(private)
angles_zxy :: proc(rotation: quaternion128, last: [3]f64) -> [3]f64 {
	x, y, z, w := f64(rotation.x), f64(rotation.y), f64(rotation.z), f64(rotation.w)
	k := 2 / (x * x + y * y + z * z + w * w)
	m00, m01 := 1 - k * (y * y + z * z), k * (x * y - z * w)
	m10, m11 := k * (x * y + z * w), 1 - k * (x * x + z * z)
	m20, m21, m22 := k * (x * z - y * w), k * (y * z + x * w), 1 - k * (x * x + y * y)
	near :: proc(angle, to: f64) -> f64 {
		return angle - math.round((angle - to) / 360) * 360
	}
	tilt := math.asin(clamp(m21, -1, 1))
	if abs(m21) > 1 - 1e-9 {
		// X at a quarter turn: Z and Y turn the same way, and Y holds.
		both := math.to_degrees(math.atan2(m10, m00))
		return {near(both - math.sign(m21) * last.z, last.x), near(math.to_degrees(tilt), last.y), last.z}
	}
	a := [3]f64{math.to_degrees(math.atan2(-m01, m11)), math.to_degrees(tilt), math.to_degrees(math.atan2(-m20, m22))}
	b := [3]f64{a.x + 180, 180 - a.y, a.z + 180}
	for i in 0 ..< 3 {
		a[i], b[i] = near(a[i], last[i]), near(b[i], last[i])
	}
	da, db := a - last, b - last
	return da.x * da.x + da.y * da.y + da.z * da.z <= db.x * db.x + db.y * db.y + db.z * db.z ? a : b
}
