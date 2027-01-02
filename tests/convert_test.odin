package tests

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/bvh"
import "../src/formats/model"
import "../src/presenters"
import "../src/usecases"

// The file converter: what a file has is there in the next one.

@(private = "file")
turn :: proc(degrees: f32, axis: [3]f32) -> quaternion128 {
	return linalg.quaternion_angle_axis_f32(math.to_radians(degrees), linalg.normalize(axis))
}

// A bent limb of four bones with turned and scaled rests, skinned, with a
// morph and two clips that move, turn and scale it.
@(private = "file")
limb :: proc() -> (skeleton: model.Skeleton, meshes: []model.Mesh, clips: []model.Clip) {
	bones := make([]model.Bone, 4)
	bones[0] = {name = "root", parent = -1, rest = {{1, 2, 3}, turn(30, {0, 0, 1}), 2}}
	bones[1] = {name = "upper arm", parent = 0, rest = {{0, 5, 0}, turn(-50, {1, 0, 1}), 1}}
	bones[2] = {name = "lower", parent = 1, rest = {{0, 4, 0.5}, turn(80, {0, 1, 1}), 1}}
	bones[3] = {name = "tip", parent = 2, rest = {{0, 3, 0}, 1, 1}}
	skeleton = {bones = bones, up_axis = .Z, unit_meters = 0.0254, unit_stated = true}
	rest := make([]model.Transform, 4)
	model.rest_world(skeleton, rest)
	n := 4 * 3
	m := model.Mesh{name = "limb", positions = make([][3]f32, n), normals = make([][3]f32, n), uvs = make([][2]f32, n), joints = make([][4]u16, n), weights = make([][4]f32, n), indices = make([]u32, n)}
	m.morphs = make([]model.Morph, 1)
	m.morphs[0] = {name = "swell", deltas = make([][3]f32, n)}
	for i in 0 ..< n {
		b := i / 3
		m.positions[i] = model.transform_point(rest[b], {f32(i % 3), f32(i % 2), 1})
		m.normals[i] = {0, 0, 1}
		m.uvs[i] = {f32(i) / 12, 0.25}
		m.joints[i] = {u16(b), u16(max(b - 1, 0)), 0, 0}
		m.weights[i] = b == 0 ? {1, 0, 0, 0} : {0.75, 0.25, 0, 0}
		m.indices[i] = u32(i)
		m.morphs[0].deltas[i] = {0.5, 0, f32(i) * 0.1}
	}
	m.parts = make([]model.Mesh_Part, 1)
	m.parts[0] = {0, n, 0}
	meshes = make([]model.Mesh, 1)
	meshes[0] = m
	clips = make([]model.Clip, 2)
	for &c, k in clips {
		frames := 12 + k * 7
		c = {name = k == 0 ? "wave" : "turn over", fps = k == 0 ? 30 : 24, frames = frames, bone_count = 4, translations = make([][3]f32, frames * 4), rotations = make([]quaternion128, frames * 4), scales = make([][3]f32, frames * 4)}
		for f in 0 ..< frames {
			for b, i in bones {
				t := b.rest
				t.rotation *= turn(f32(f) * 35 * f32(i % 2 * 2 - 1), {1, f32(i), f32(k)})
				if i == 0 {
					t.translation += {f32(f), 0, 0.3 * f32(f)}
				}
				if i == 2 && k == 1 {
					t.scale = 1 + f32(f) * 0.05
				}
				c.translations[f * 4 + i], c.rotations[f * 4 + i], c.scales[f * 4 + i] = t.translation, t.rotation, t.scale
			}
		}
	}
	clips[0].morphs = make([]model.Morph_Track, 1)
	clips[0].morphs[0] = {0, 0, make([]f32, clips[0].frames)}
	for &w, f in clips[0].morphs[0].weights {
		w = f32(f) / 11
	}
	return
}

// Where every joint is, in centimetres with Y up, by its name.
@(private = "file")
joints_at :: proc(skeleton: model.Skeleton, clip: model.Clip, frame: int, y_up := true) -> map[string][3]f32 {
	world := make([]model.Transform, len(skeleton.bones))
	out := make(map[string][3]f32)
	for b, i in skeleton.bones {
		at := frame * clip.bone_count + i
		local := model.Transform{clip.translations[at], clip.rotations[at], clip.scales[at]}
		world[i] = b.parent < 0 ? local : model.transform_mul(world[b.parent], local)
		p := world[i].translation * skeleton.unit_meters * 100
		if skeleton.up_axis == .Z {
			p = {p.x, p.z, -p.y}
		}
		name, _ := strings.replace_all(b.name, " ", "_")
		out[name] = p
	}
	return out
}

@(test)
a_converted_scene_stands_and_moves_as_it_did :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, meshes, clips := limb()
	c, error := domain.convert_scene(skeleton, meshes, clips, "limb")
	testing.expect_value(t, error, "")
	for b in c.skeleton.bones {
		testing.expect_value(t, b.rest.scale, [3]f32{1, 1, 1})
	}
	for clip, k in clips {
		for f in 0 ..< clip.frames {
			was, is := joints_at(skeleton, clip, f), joints_at(c.skeleton, c.clips[k], f)
			for name, p in was {
				testing.expectf(t, linalg.distance(p, is[name]) < 0.01, "%s frame %d: %s is at %v, not %v", clip.name, f, name, is[name], p)
			}
		}
	}
	// Nothing here is one point twice, and every point keeps its weights.
	testing.expect_value(t, len(c.character.meshes[0].vertices), 12)
	for row in c.rig.weights[0] {
		sum: f32
		for w in row {
			sum += w.weight
		}
		testing.expect(t, abs(sum - 1) < 1e-5)
	}
}

// BVH has no axes of its own per joint and no scale; its joints are still
// where they were, through a quarter turn about X too.
@(test)
a_bvh_puts_the_joints_where_they_were :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, _, clips := limb()
	c, _ := domain.convert_scene(skeleton, nil, clips, "limb")
	for clip in c.clips {
		text := bvh.write(c.skeleton, clip)
		read, own, error := bvh.read_clip(text)
		testing.expect_value(t, error, "")
		testing.expect_value(t, read.frames, clip.frames)
		testing.expect(t, abs(read.fps - clip.fps) < 0.01)
		own.unit_meters = 0.01
		for f in 0 ..< clip.frames {
			was, is := joints_at(c.skeleton, clip, f), joints_at(own, read, f)
			for name, p in was {
				testing.expectf(t, name in is && linalg.distance(p, is[name]) < 0.01, "%s frame %d: %s is at %v, not %v", clip.name, f, name, is[name], p)
			}
		}
	}
	// Straight up, X is at its limit in every frame.
	bones := make([]model.Bone, 2)
	bones[0] = {name = "a", parent = -1, rest = model.TRANSFORM_IDENTITY}
	bones[1] = {name = "b", parent = 0, rest = {{0, 10, 0}, 1, 1}}
	stood := model.Skeleton{bones = bones, up_axis = .Y, unit_meters = 0.01}
	clip := model.Clip{fps = 30, frames = 20, bone_count = 2, translations = make([][3]f32, 40), rotations = make([]quaternion128, 40), scales = make([][3]f32, 40)}
	for f in 0 ..< 20 {
		clip.rotations[f * 2] = turn(f32(f) * 25, {0, 0, 1}) * turn(90, {1, 0, 0}) * turn(f32(f) * 13, {0, 1, 0})
		clip.rotations[f * 2 + 1], clip.translations[f * 2 + 1] = 1, {0, 10, 0}
		clip.scales[f * 2], clip.scales[f * 2 + 1] = 1, 1
	}
	read, own, _ := bvh.read_clip(bvh.write(stood, clip))
	own.unit_meters = 0.01
	for f in 0 ..< 20 {
		was, is := joints_at(stood, clip, f), joints_at(own, read, f)
		testing.expectf(t, linalg.distance(was["b"], is["b"]) < 0.01, "frame %d: %v, not %v", f, is["b"], was["b"])
	}
}

// Through files, one after another: each reads what the last wrote. The
// session lives where the one that read it left it, as in the window's jobs.
@(test)
files_convert_to_every_format_and_back :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	skeleton, _, clips := limb()
	c, _ := domain.convert_scene(skeleton, nil, clips[:1], "limb")
	first := fmt.aprintf("%s/first.bvh", folder)
	_ = os.write_entire_file(first, bvh.write(c.skeleton, c.clips[0]))
	was: [12]map[string][3]f32
	for &w, f in was {
		w = joints_at(c.skeleton, c.clips[0], f)
	}
	from := first
	for name, i in ([]string{"a.fbx", "b.glb", "c.gltf", "d.fbx", "e.bvh", "f.glb", "g.bvh"}) {
		to := fmt.aprintf("%s/%s", folder, name)
		session, error := usecases.convert_open(s, from)
		if !testing.expectf(t, error == "", "%s: %s", from, error) {
			return
		}
		free_all(context.temp_allocator)
		written, write_error := usecases.convert_write(s, &session, {to = to})
		if !testing.expectf(t, write_error == "" && written.written && len(written.files) == (i == 2 ? 2 : 1), "%s: %s %v", name, write_error, written.files) {
			return
		}
		_, again := usecases.convert_write(s, &session, {to = to})
		testing.expectf(t, strings.has_suffix(again, " already exists."), "%s was written over: %s", name, again)
		back, back_error := usecases.convert_open(s, to)
		if !testing.expectf(t, back_error == "" && len(back.clips) == 1, "%s does not read back: %s", name, back_error) {
			return
		}
		testing.expect_value(t, back.clips[0].frames, 12)
		for f in 0 ..< 12 {
			is := joints_at(back.source.skeleton, back.clips[0], f)
			for joint, p in was[f] {
				testing.expectf(t, joint in is && linalg.distance(p, is[joint]) < 0.02, "%s frame %d: %s is at %v, not %v", name, f, joint, is[joint], p)
			}
		}
		from = to
	}
}

@(test)
what_a_format_cannot_hold_is_said :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	skeleton, meshes, clips := limb()
	session := usecases.Conversion {
		source    = {path = fmt.aprintf("%s/limb.fbx", folder), skeleton = skeleton, meshes = meshes, clips = make([]usecases.Clip_Info, 2)},
		clips     = clips,
		materials = make([]model.Source_Material, 1),
	}
	session.materials[0] = model.SOURCE_MATERIAL_DEFAULT
	session.materials[0].name = "skin"
	left := strings.join(usecases.convert_left_out(&session, .BVH), "\n")
	testing.expect(t, strings.contains(left, "mesh") && strings.contains(left, "1 material:") && strings.contains(left, "size"), left)
	testing.expect_value(t, len(usecases.convert_left_out(&session, .GLB)), 0)
	// One motion a file, and only the clips asked for.
	written, error := usecases.convert_write(s, &session, {to = fmt.aprintf("%s/out.bvh", folder)})
	testing.expect_value(t, error, "")
	testing.expect(t, len(written.files) == 2 && strings.has_suffix(written.files[1], "out_turn_over.bvh") && os.exists(written.files[1]))
	_, error = usecases.convert_write(s, &session, {to = fmt.aprintf("%s/one.fbx", folder), clips = {"nod"}})
	testing.expect(t, strings.contains(error, "no clip named nod"), error)
	// With its mesh, morph and both clips.
	for name in ([]string{"all.fbx", "all.glb"}) {
		to := fmt.aprintf("%s/%s", folder, name)
		_, error = usecases.convert_write(s, &session, {to = to})
		testing.expect_value(t, error, "")
		back, back_error := usecases.convert_open(s, to)
		if !testing.expectf(t, back_error == "", "%s: %s", name, back_error) {
			continue
		}
		testing.expectf(t, len(back.clips) == 2 && len(back.source.meshes) == 1 && len(back.source.meshes[0].morphs) == 1 && len(back.source.meshes[0].weights) > 0, "%s lost something", name)
		moved := false
		for clip in back.clips {
			for track in clip.morphs {
				moved ||= clip.name == "wave" && abs(track.weights[clip.frames - 1] - 1) < 0.01 && abs(track.weights[0]) < 0.01
			}
			if clip.name == "turn over" {
				// An FBX has one rate for all its takes.
				testing.expectf(t, abs(f32(clip.frames - 1) / clip.fps - 18.0 / 24) < 0.02 && (name != "all.glb" || clip.frames == 19), "%s: %d frames at %g", name, clip.frames, clip.fps)
			}
		}
		testing.expectf(t, moved, "%s: the morph does not move", name)
	}
	_, error = usecases.convert_open(s, fmt.aprintf("%s/scene.mmd", folder))
	testing.expect(t, strings.contains(error, ".pmx"), error)
}

// Only the skeleton and the clips, where they were, and never an empty file.
@(test)
an_animation_converts_without_its_mesh :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	skeleton, meshes, clips := limb()
	session := usecases.Conversion {
		source    = {path = fmt.aprintf("%s/limb.fbx", folder), skeleton = skeleton, meshes = meshes, clips = make([]usecases.Clip_Info, 2)},
		clips     = clips,
		materials = make([]model.Source_Material, 1),
	}
	session.materials[0] = model.SOURCE_MATERIAL_DEFAULT
	session.materials[0].name = "skin"
	session.materials[0].color_texture = "nowhere.png"
	for name in ([]string{"only.fbx", "only.glb", "only.gltf"}) {
		to := fmt.aprintf("%s/%s", folder, name)
		written, error := usecases.convert_write(s, &session, {to = to, animation_only = true})
		if !testing.expectf(t, error == "", "%s: %s", name, error) {
			continue
		}
		left := strings.join(written.left, "\n")
		testing.expectf(t, strings.contains(left, "mesh") && strings.contains(left, "morphs") && strings.contains(left, "textures") && !strings.contains(left, "nowhere"), "%s says it leaves out: %s", name, left)
		testing.expect(t, written.meshes == 0 && written.materials == 0 && written.morphs == 0 && written.clips == 2)
		testing.expectf(t, len(written.files) == (name == "only.gltf" ? 2 : 1), "%v", written.files)
		back, back_error := usecases.convert_open(s, to)
		if !testing.expectf(t, back_error == "" && len(back.clips) == 2, "%s does not read back: %s", name, back_error) {
			continue
		}
		testing.expectf(t, len(back.source.meshes) == 0 && len(back.materials) == 0, "%s has a mesh or a material", name)
		for clip in back.clips {
			testing.expect_value(t, len(clip.morphs), 0)
			if clip.name != "wave" {
				continue
			}
			for f in 0 ..< clip.frames {
				was, is := joints_at(skeleton, clips[0], f), joints_at(back.source.skeleton, clip, f)
				for joint, p in was {
					testing.expectf(t, joint in is && linalg.distance(p, is[joint]) < 0.02, "%s frame %d: %s is at %v, not %v", name, f, joint, is[joint], p)
				}
			}
		}
	}
	testing.expect(t, strings.has_suffix(presenters.convert_command("a.fbx", "b.glb", "", nil, true), " --animation-only"))
	testing.expect(t, !strings.contains(presenters.convert_command("a.fbx", "b.glb", "", nil, false), "animation"))
	// Whole again without it: the session is as it was.
	whole, _ := usecases.convert_write(s, &session, {to = fmt.aprintf("%s/whole.glb", folder)})
	testing.expect(t, whole.meshes == 1 && whole.morphs == 1)
	session.source.skeleton.bones, session.clips = nil, nil
	to := fmt.aprintf("%s/empty.glb", folder)
	_, error := usecases.convert_write(s, &session, {to = to, animation_only = true})
	testing.expect(t, strings.contains(error, "has no skeleton") && !os.exists(to), error)
}

// Has an FBX say that its front is -Z, as one exported to face away does.
@(private = "file")
state_back :: proc(t: ^testing.T, path: string) {
	data := transmute([]byte)read_text(path)
	for name in ([2]string{"FrontAxisSign", "CoordAxisSign"}) {
		at := strings.index(string(data), name) + len(name)
		// Behind the name are its type, its label and its flags, each with its length.
		for _ in 0 ..< 3 {
			at += 5 + int(data[at + 1])
		}
		testing.expect_value(t, data[at], 'I')
		for &b in data[at + 1:][:4] {
			b = 0xff
		}
	}
	put_file(t, path, string(data))
}

// What a body faces is told by its toes, its sides and its head where they agree,
// whatever the file states, and a note says so; a body that does not tell faces
// as its file states.
@(test)
an_fbx_faces_as_its_body_does :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	Joint :: struct {
		name:   string,
		parent: int,
		at:     [3]f32,
	}
	joints := []Joint {
		{"pelvis", -1, {0, 95, 0}},
		{"spine_01", 0, {0, 110, 0}},
		{"head", 1, {0, 155, 2}},
		{"upperarm_l", 1, {18, 140, 0}},
		{"lowerarm_l", 3, {45, 140, 0}},
		{"upperarm_r", 1, {-18, 140, 0}},
		{"lowerarm_r", 5, {-45, 140, 0}},
		{"thigh_l", 0, {10, 90, 0}},
		{"calf_l", 7, {10, 48, 1}},
		{"foot_l", 8, {10, 8, -2}},
		{"toe_l", 9, {10, 2, 12}},
		{"thigh_r", 0, {-10, 90, 0}},
		{"calf_r", 11, {-10, 48, 1}},
		{"foot_r", 12, {-10, 8, -2}},
		{"toe_r", 13, {-10, 2, 12}},
	}
	for named in ([2]bool{true, false}) {
		bones := make([]model.Bone, len(joints))
		for j, i in joints {
			bones[i] = {name = named ? j.name : fmt.aprintf("b%c", 'a' + i), parent = j.parent, rest = {j.at - (j.parent < 0 ? 0 : joints[j.parent].at), 1, 1}}
		}
		skeleton := model.Skeleton{bones = bones, up_axis = .Y, unit_meters = .01, unit_stated = true}
		front, clear := domain.body_front(skeleton)
		testing.expectf(t, clear == named && (!clear || front == [3]f32{0, 0, 1}), "named %v: %v %v", named, front, clear)

		path := join(folder, named ? "named.fbx" : "plain.fbx")
		made := usecases.Conversion{source = {skeleton = skeleton, model_scale = 1}}
		_, error := usecases.convert_write(s, &made, {to = path})
		testing.expect_value(t, error, "")
		state_back(t, path)
		session, open_error := usecases.convert_open(s, path)
		testing.expect_value(t, open_error, "")
		out := join(folder, named ? "named.glb" : "plain.glb")
		written, write_error := usecases.convert_write(s, &session, {to = out})
		testing.expect_value(t, write_error, "")
		notes := strings.join(written.notes, "\n")
		testing.expect(t, strings.contains(notes, "faces +Z") == named, notes)

		back, _ := usecases.retarget_open(s, out, images = false)
		rest := make([]model.Transform, len(back.skeleton.bones))
		model.rest_world(back.skeleton, rest)
		foot, toe := model.find_bone(back.skeleton, bones[9].name), model.find_bone(back.skeleton, bones[10].name)
		left := rest[foot].translation.x
		testing.expectf(t, (rest[toe].translation.z > rest[foot].translation.z) == named && (left > 0) == named, "named %v: the foot is at %v, its toe at %v", named, rest[foot].translation, rest[toe].translation)
	}
}
