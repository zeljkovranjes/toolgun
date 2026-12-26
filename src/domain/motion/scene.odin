package motion

import "core:encoding/base64"
import "core:encoding/endian"
import "core:math/linalg"
import "core:strings"

import "../../domain"
import "../../jsondoc"

// What the 3D view shows, as MotionBricks gives it: the figure of every pose,
// the object with what stands around it, and a motion that was played, frame by
// frame. Inches, +Z up. Long lists of numbers come as base64.

Bone :: struct {
	name:   string,
	parent: int,
}

// A figure's bones in the space of its model.
Figure :: struct {
	node:  int,
	bones: []domain.Transform,
}

Figures :: struct {
	revision: int,
	model:    string,
	bones:    []Bone,
	list:     []Figure,
	// The bone each part of the body is moved by, -1 for none.
	parts:    [Part]int,
	// The character's legs to those of MotionBricks' own skeleton, in whose
	// size a moved part's place is given.
	leg_ratio: f32,
}

// A piece of the scene; positions are in its own space.
Scene_Mesh :: struct {
	// The game object it belongs to.
	object:    string,
	name:      string,
	// Part of the motion's object, not of what stands around it.
	own:       bool,
	place:     domain.Transform,
	tint:      [4]f32,
	positions: [][3]f32,
	triangles: [][3]u32,
}

Scene :: struct {
	meshes:    []Scene_Mesh,
	// The height of the ground.
	ground:    Maybe(f32),
	// There is more around the object than was sent.
	truncated: bool,
	hash:      string,
}

// A hand or foot on a point of the object, or a foot on the ground, for a time.
Held :: struct {
	part:     Part,
	// The contact point; 0 for the ground.
	node:     int,
	from, to: f32,
}

// A part of a played motion: the frames from the one asked for.
Recording :: struct {
	fps:     f32,
	bones:   []Bone,
	// Where the character's model stands in the scene.
	anchor:  domain.Transform,
	frames:  [][]domain.Transform,
	// The frame to ask for next.
	next:    int,
	done:    bool,
	refusal: string,
	reached: []Reached,
	held:    []Held,
	feet:    []Held,
	// How long the character stood still once it was on its way.
	stood:   f32,
}

@(private = "file")
BONE_FLOATS :: 7

figures_read :: proc(object: jsondoc.Object, allocator := context.allocator) -> (figures: Figures) {
	context.allocator = allocator
	figures.revision = int(number(object, "revision"))
	figures.model = strings.clone(domain.string_member(object, "model"))
	figures.bones = bones_read(object)
	figures.leg_ratio = number(object, "legLengthRatio")
	if figures.leg_ratio <= 0 {
		figures.leg_ratio = 1
	}
	parts := domain.object_member(object, "parts")
	for key, part in PART_KEYS {
		_, given := jsondoc.get(parts, key)
		at := int(number(parts, key))
		figures.parts[part] = given && at >= 0 && at < len(figures.bones) ? at : -1
	}
	list := make([dynamic]Figure)
	for item in array(object, "poses") {
		pose, is_object := item.(jsondoc.Object)
		if !is_object {
			continue
		}
		bones := transforms(domain.string_member(pose, "pose"))
		if len(bones) == len(figures.bones) && len(bones) > 0 {
			append(&list, Figure{int(number(pose, "node")), bones})
		}
	}
	figures.list = list[:]
	return
}

scene_read :: proc(object: jsondoc.Object, allocator := context.allocator) -> (scene: Scene) {
	context.allocator = allocator
	scene.truncated = flag(object, "truncated", false)
	scene.hash = strings.clone(domain.string_member(object, "hash"))
	if ground, _ := jsondoc.get(object, "ground"); ground != nil {
		if _, is_number := ground.(jsondoc.Number); is_number {
			scene.ground = as_number(ground)
		}
	}
	meshes := make([dynamic]Scene_Mesh)
	next: for item in array(object, "meshes") {
		m, is_object := item.(jsondoc.Object)
		if !is_object {
			continue
		}
		values := floats(domain.string_member(m, "positions"))
		mesh := Scene_Mesh {
			object    = strings.clone(domain.string_member(m, "objectId")),
			name      = strings.clone(domain.string_member(m, "name")),
			own       = flag(m, "own", false),
			place     = place_read(m, "transform"),
			tint      = {1, 1, 1, 1},
			positions = make([][3]f32, len(values) / 3),
		}
		for &p, i in mesh.positions {
			p = {values[i * 3], values[i * 3 + 1], values[i * 3 + 2]}
		}
		if tint := array(m, "tint"); len(tint) == 4 {
			for value, i in tint {
				mesh.tint[i] = as_number(value)
			}
		}
		data, _ := base64.decode(domain.string_member(m, "indices"), allocator = context.temp_allocator)
		mesh.triangles = make([][3]u32, len(data) / 12)
		for &t, i in mesh.triangles {
			for &corner, k in t {
				corner, _ = endian.get_u32(data[i * 12 + k * 4:], .Little)
				if int(corner) >= len(mesh.positions) {
					continue next
				}
			}
		}
		if len(mesh.triangles) > 0 {
			append(&meshes, mesh)
		}
	}
	scene.meshes = meshes[:]
	return
}

// bones are those of an earlier part, for one that does not repeat them.
recording_read :: proc(object: jsondoc.Object, bones: []Bone = nil, allocator := context.allocator) -> (r: Recording) {
	context.allocator = allocator
	r.fps = number(object, "fps")
	r.bones = bones_read(object)
	if len(r.bones) == 0 {
		r.bones = bones
	}
	r.anchor = place_read(object, "anchor")
	r.next = int(number(object, "next"))
	r.done = flag(object, "done", false)
	r.refusal = strings.clone(domain.string_member(object, "refusal"))
	if all := transforms(domain.string_member(object, "frames")); len(r.bones) > 0 {
		r.frames = make([][]domain.Transform, len(all) / len(r.bones))
		for &frame, i in r.frames {
			frame = all[i * len(r.bones):][:len(r.bones)]
		}
	}
	reached := make([dynamic]Reached)
	for item in array(object, "keys") {
		if key, is_object := item.(jsondoc.Object); is_object {
			append(&reached, Reached{int(number(key, "node")), number(key, "time")})
		}
	}
	r.reached = reached[:]
	r.held = held_read(object, "held")
	r.feet = held_read(object, "feet")
	r.stood = number(object, "standSeconds")
	return
}

// The size of a mesh, and whether it is a plain block: every point a corner.
mesh_bounds :: proc(mesh: Scene_Mesh) -> (lo, hi: [3]f32, block: bool) {
	if len(mesh.positions) == 0 {
		return
	}
	lo, hi = mesh.positions[0], mesh.positions[0]
	for p in mesh.positions {
		lo, hi = linalg.min(lo, p), linalg.max(hi, p)
	}
	slack := max(hi.x - lo.x, hi.y - lo.y, hi.z - lo.z) * 1e-3
	for p in mesh.positions {
		for axis in 0 ..< 3 {
			if min(p[axis] - lo[axis], hi[axis] - p[axis]) > slack {
				return
			}
		}
	}
	return lo, hi, hi.x > lo.x && hi.y > lo.y && hi.z > lo.z
}

// Gives a mesh another size, in inches along its own sides, standing where it
// stood: the middle of its underside stays.
mesh_resize :: proc(mesh: ^Scene_Mesh, size: [3]f32) {
	lo, hi, _ := mesh_bounds(mesh^)
	foot := [3]f32{(lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z}
	stands := mesh.place.translation + linalg.quaternion128_mul_vector3(mesh.place.rotation, foot * mesh.place.scale)
	for axis in 0 ..< 3 {
		if hi[axis] > lo[axis] {
			mesh.place.scale[axis] = size[axis] / (hi[axis] - lo[axis])
		}
	}
	mesh.place.translation = stands - linalg.quaternion128_mul_vector3(mesh.place.rotation, foot * mesh.place.scale)
}

// The part held at a moment, for the timeline and the marks in the view.
held_at :: proc(list: []Held, part: Part, seconds: f32) -> bool {
	for held in list {
		if held.part == part && seconds >= held.from && seconds < held.to {
			return true
		}
	}
	return false
}

place_read :: proc(object: jsondoc.Object, key: string) -> domain.Transform {
	found, _ := jsondoc.get(object, key)
	at, _ := found.(jsondoc.Object)
	return transform_read(at)
}

@(private)
transform_read :: proc(at: jsondoc.Object) -> domain.Transform {
	place := domain.Transform{rotation = 1, scale = {1, 1, 1}}
	if len(at) == 0 {
		return place
	}
	place.translation = vector(at, "position")
	if r := array(at, "rotation_xyzw"); len(r) == 4 {
		place.rotation = quaternion(x = as_number(r[0]), y = as_number(r[1]), z = as_number(r[2]), w = as_number(r[3]))
	}
	if len(array(at, "scale")) == 3 {
		place.scale = vector(at, "scale")
	}
	return place
}

@(private = "file")
bones_read :: proc(object: jsondoc.Object) -> []Bone {
	bones := make([dynamic]Bone)
	for item in array(object, "bones") {
		if bone, is_object := item.(jsondoc.Object); is_object {
			append(&bones, Bone{strings.clone(domain.string_member(bone, "name")), int(number(bone, "parent"))})
		}
	}
	return bones[:]
}

@(private = "file")
held_read :: proc(object: jsondoc.Object, key: string) -> []Held {
	list := make([dynamic]Held)
	for item in array(object, key) {
		if h, is_object := item.(jsondoc.Object); is_object {
			if part, known := part_of(domain.string_member(h, "effector")); known {
				append(&list, Held{part, int(number(h, "node")), number(h, "from"), number(h, "to")})
			}
		}
	}
	return list[:]
}

@(private = "file")
transforms :: proc(text: string) -> []domain.Transform {
	values := floats(text)
	list := make([]domain.Transform, len(values) / BONE_FLOATS)
	for &t, i in list {
		v := values[i * BONE_FLOATS:]
		t = {translation = {v[0], v[1], v[2]}, rotation = quaternion(x = v[3], y = v[4], z = v[5], w = v[6]), scale = {1, 1, 1}}
	}
	return list
}

@(private = "file")
floats :: proc(text: string) -> []f32 {
	data, _ := base64.decode(text, allocator = context.temp_allocator)
	values := make([]f32, len(data) / 4, context.temp_allocator)
	for &v, i in values {
		v, _ = endian.get_f32(data[i * 4:], .Little)
	}
	return values
}
