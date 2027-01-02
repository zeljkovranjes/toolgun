package tests

import "core:fmt"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/usecases"

// A made body (made_body) in inches, with a tail of three bones and a pair of
// claws if asked: an arm of two bones, a palm and two fingers that close on
// each other. No name says what it is.
@(private = "file")
made_creature :: proc(pairs: int, tail := false, claws := false) -> (skeleton: domain.Skeleton, mesh: domain.Mesh) {
	base, meshes := made_body(pairs, .6)
	bones := slice.clone_to_dynamic(base.bones)
	m := meshes[0]
	positions, joints := slice.clone_to_dynamic(m.positions), slice.clone_to_dynamic(m.joints)
	weights, indices := slice.clone_to_dynamic(m.weights), slice.clone_to_dynamic(m.indices)
	world := make([]model.Transform, len(bones))
	model.rest_world(base, world)
	places := make([dynamic][3]f32)
	for w in world {
		append(&places, w.translation)
	}
	bone :: proc(bones: ^[dynamic]domain.Bone, places: ^[dynamic][3]f32, name: string, parent: int, at: [3]f32) -> int {
		append(bones, domain.Bone{name = strings.clone(name), parent = parent, rest = {at - places[parent], 1, {1, 1, 1}}})
		append(places, at)
		return len(bones) - 1
	}
	box :: proc(positions: ^[dynamic][3]f32, joints: ^[dynamic][4]u16, weights: ^[dynamic][4]f32, indices: ^[dynamic]u32, bone: int, low, high: [3]f32) {
		first := u32(len(positions))
		for corner in 0 ..< 8 {
			append(positions, [3]f32{corner & 1 != 0 ? high.x : low.x, corner & 2 != 0 ? high.y : low.y, corner & 4 != 0 ? high.z : low.z})
			append(joints, [4]u16{u16(bone), 0, 0, 0})
			append(weights, [4]f32{1, 0, 0, 0})
		}
		for face in ([12][3]u32{{0, 2, 1}, {1, 2, 3}, {4, 5, 6}, {5, 7, 6}, {0, 1, 4}, {1, 5, 4}, {2, 6, 3}, {3, 6, 7}, {0, 4, 2}, {2, 4, 6}, {1, 3, 5}, {3, 7, 5}}) {
			append(indices, first + face.x, first + face.y, first + face.z)
		}
	}
	length := (f32(pairs) * 20 + 20) * .6
	if tail {
		at := [3]f32{-length / 2, 0, 40}
		parent := 0
		for k in 0 ..< 3 {
			parent = bone(&bones, &places, fmt.tprintf("rear_%d", k + 1), parent, at)
			box(&positions, &joints, &weights, &indices, parent, at - {9, 2, 2}, at + {.5, 2, 2})
			at.x -= 8.5
		}
	}
	if claws {
		for side in ([2]f32{1, -1}) {
			tag := side > 0 ? "L" : "R"
			shoulder := [3]f32{length / 2 - 2, side * 5, 42}
			elbow, palm := shoulder + {6, side * 10, 3}, shoulder + {16, side * 10, 5}
			a := bone(&bones, &places, fmt.tprintf("part_a_%s", tag), 0, shoulder)
			b := bone(&bones, &places, fmt.tprintf("part_b_%s", tag), a, elbow)
			c := bone(&bones, &places, fmt.tprintf("part_c_%s", tag), b, palm)
			box(&positions, &joints, &weights, &indices, a, linalg.min(shoulder, elbow) - 1.5, linalg.max(shoulder, elbow) + 1.5)
			box(&positions, &joints, &weights, &indices, b, linalg.min(elbow, palm) - 1.5, linalg.max(elbow, palm) + 1.5)
			box(&positions, &joints, &weights, &indices, c, palm - {1, 2, 3}, palm + {4, 2, 3})
			for up in ([2]f32{1, -1}) {
				at := palm + {4, 0, up * 2}
				d := bone(&bones, &places, fmt.tprintf("part_%s_%s", up > 0 ? "d" : "e", tag), c, at)
				box(&positions, &joints, &weights, &indices, d, at - {.5, 1, .8}, at + {7, 1, .8})
			}
		}
	}
	m.positions, m.joints, m.weights, m.indices = positions[:], joints[:], weights[:], indices[:]
	m.parts = make([]domain.Mesh_Part, 1)
	m.parts[0].count = len(indices)
	m.normals = make([][3]f32, len(positions))
	slice.fill(m.normals, [3]f32{0, 0, 1})
	return {bones = bones[:], up_axis = .Z, unit_meters = domain.INCH_METERS}, m
}

@(private = "file")
creature_limbs :: proc(skeleton: domain.Skeleton, mesh: domain.Mesh, said: []domain.Limb_Said = nil) -> ([]domain.Named_Limb, string) {
	mapping, _ := domain.detect_mapping(skeleton, nil)
	return domain.body_limbs(skeleton, {mesh}, domain.build_profile(skeleton, mapping), mapping, said)
}

// The creature as a model in a project of its own.
@(private = "file")
creature_project :: proc(t: ^testing.T, pairs: int, tail := false, claws := false) -> (root, path: string) {
	root = temp_folder(t)
	skeleton, mesh := made_creature(pairs, tail, claws)
	put_file(t, join(root, "game.sbproj"), "{}")
	put_file(t, join(root, "Assets", "models", "thing.dmx"), string(dmx.write_model(skeleton, {mesh}, {"skin"}, "thing", .Text)))
	path = join(root, "Assets", "models", "thing.vmdl")
	put_file(t, path, `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "RenderMeshList"
				children = 
				[
					{
						_class = "RenderMeshFile"
						name = "body"
						filename = "models/thing.dmx"
						import_scale = 1.0
					},
				]
			},
		]
		base_model_name = ""
	}
}
`)
	return
}

// Every file under a folder and what is in it.
@(private = "file")
snapshot :: proc(folder: string) -> map[string]string {
	out := make(map[string]string)
	w := os.walker_create(folder)
	defer os.walker_destroy(&w)
	for info in os.walker_walk(&w) {
		if info.type == .Regular {
			out[strings.clone(info.fullpath)] = read_text(info.fullpath)
		}
	}
	return out
}

@(private = "file")
expect_same :: proc(t: ^testing.T, before, after: map[string]string, what: string, loc := #caller_location) {
	for path, text in after {
		was, there := before[path]
		testing.expectf(t, there, "%s: %s is new", what, filepath.base(path), loc = loc)
		testing.expectf(t, !there || was == text, "%s: %s changed", what, filepath.base(path), loc = loc)
	}
	testing.expect_value(t, len(after), len(before), loc = loc)
}

@(test)
body_limbs_have_plain_names :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	LEGS := [5][]string {
		1 = {"left leg", "right leg"},
		2 = {"front-left leg", "front-right leg", "back-left leg", "back-right leg"},
		3 = {"leg-1-left", "leg-1-right", "leg-2-left", "leg-2-right", "leg-3-left", "leg-3-right"},
		4 = {"leg-1-left", "leg-1-right", "leg-2-left", "leg-2-right", "leg-3-left", "leg-3-right", "leg-4-left", "leg-4-right"},
	}
	for pairs in 1 ..= 4 {
		for more in 0 ..< 2 {
			tail, claws := more == 1, more == 1 && pairs > 1
			skeleton, mesh := made_creature(pairs, tail, claws)
			limbs, error := creature_limbs(skeleton, mesh)
			testing.expect_value(t, error, "")
			want := make([dynamic]string)
			append(&want, "head")
			append(&want, ..LEGS[pairs])
			if tail {
				append(&want, "tail")
			}
			if claws {
				append(&want, "left claw", "right claw")
			}
			names := make([dynamic]string)
			for limb in limbs {
				append(&names, limb.name)
				kind := domain.Limb_Kind.Leg
				switch {
				case limb.name == "head":
					kind = .Head
				case limb.name == "tail":
					kind = .Tail
				case strings.has_suffix(limb.name, "claw"):
					kind = .Arm
					testing.expect_value(t, len(limb.grips), 2)
				}
				testing.expectf(t, limb.kind == kind && limb.stands == (kind == .Leg), "%d pairs: %s is %v", pairs, limb.name, limb.kind)
			}
			testing.expectf(t, len(names) == len(want), "%d pairs: %v", pairs, names[:])
			for name in want {
				testing.expectf(t, slice.contains(names[:], name), "%d pairs: no %s in %v", pairs, name, names[:])
			}
		}
	}
}

// A chest that lacks a leg is the body's still: the neck goes on from it, and
// the other legs are what they were.
@(test)
body_goes_on_past_a_missing_leg :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for pairs in 2 ..= 4 {
		for row in 0 ..< pairs {
			for side in ([2]f32{1, -1}) {
				bones := make([dynamic]domain.Bone)
				places := make([dynamic][3]f32)
				bone :: proc(bones: ^[dynamic]domain.Bone, places: ^[dynamic][3]f32, name: string, parent: int, at: [3]f32) -> int {
					append(bones, domain.Bone{name = strings.clone(name), parent = parent, rest = {parent >= 0 ? at - places[parent] : at, 1, {1, 1, 1}}})
					append(places, at)
					return len(bones) - 1
				}
				// Rows of legs from the back to the front, a trunk bone over each.
				over := make([]int, pairs)
				at := -1
				for &b, i in over {
					at = bone(&bones, &places, i == 0 ? "hips" : i == pairs - 1 ? "chest" : fmt.tprintf("spine_%d", i), at, {f32(i) * 12, 0, 20})
					b = at
				}
				neck := bone(&bones, &places, "neck", at, places[at] + {6, 0, 4})
				bone(&bones, &places, "head", neck, places[neck] + {4, 0, 3})
				for b, i in over {
					for s in ([2]f32{1, -1}) {
						if i == row && s == side {
							continue
						}
						tag := s > 0 ? "L" : "R"
						hip := places[b] + {0, s * 4, -2}
						thigh := bone(&bones, &places, fmt.tprintf("thigh_%d_%s", i + 1, tag), b, hip)
						shin := bone(&bones, &places, fmt.tprintf("shin_%d_%s", i + 1, tag), thigh, hip - {-1, 0, 8})
						bone(&bones, &places, fmt.tprintf("foot_%d_%s", i + 1, tag), shin, hip - {0, 0, 16})
					}
				}
				skeleton := domain.Skeleton{bones = bones[:], up_axis = .Z, unit_meters = domain.INCH_METERS}
				limbs, error := creature_limbs(skeleton, {})
				testing.expect_value(t, error, "")
				heads, legs := 0, 0
				for limb in limbs {
					#partial switch limb.kind {
					case .Head:
						heads += 1
						testing.expect_value(t, bones[limb.chain[0]].name, "head")
					case .Leg:
						legs += 1
						testing.expectf(t, strings.has_prefix(bones[limb.chain[0]].name, "thigh"), "%d pairs, %d gone: %s begins at %s", pairs, row, limb.name, bones[limb.chain[0]].name)
					case:
						testing.expectf(t, false, "%d pairs, %d gone: %s is %v", pairs, row, limb.name, limb.kind)
					}
				}
				testing.expectf(t, heads == 1 && legs == pairs * 2 - 1, "%d pairs, %d gone: %d heads, %d legs", pairs, row, heads, legs)
			}
		}
	}
}

@(test)
body_limbs_are_corrected_by_the_user :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton, mesh := made_creature(2, claws = true)
	contract, error := usecases.anim_contract_read(`{"limbs": {"part_a_L": {"name": "crusher"}, "thigh_1_L": {"role": "arm"}, "neck": {"name": "stalk", "role": "other"}}}`)
	testing.expect_value(t, error, "")
	limbs: []domain.Named_Limb
	limbs, error = creature_limbs(skeleton, mesh, contract.limbs)
	testing.expect_value(t, error, "")
	crusher, arm, stalk := false, false, false
	for limb in limbs {
		crusher ||= limb.name == "crusher" && limb.said && limb.claw
		arm ||= limb.name == "front-left leg" && limb.kind == .Arm
		stalk ||= limb.name == "stalk" && limb.kind == .Other
	}
	testing.expect(t, crusher && arm && stalk)
	_, error = creature_limbs(skeleton, mesh, {{bone = "nobody", name = "x"}})
	testing.expect(t, strings.contains(error, "nobody"))
	_, error = creature_limbs(skeleton, mesh, {{bone = "part_a_L", name = "right claw"}})
	testing.expect(t, strings.contains(error, "two limbs"))
	_, error = usecases.anim_contract_read(`{"limbs": {"a": {"role": "fin"}}}`)
	testing.expect(t, strings.contains(error, "fin"))
}

// A middle joint goes from straight to folded and not past straight; what a
// clip shows narrows it.
@(test)
body_knees_bend_one_way :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for pairs in 1 ..= 4 {
		skeleton, mesh := made_creature(pairs, tail = true, claws = pairs > 1)
		limbs, _ := creature_limbs(skeleton, mesh)
		mapping, _ := domain.detect_mapping(skeleton, nil)
		n := len(skeleton.bones)
		rest := make([]domain.Transform, n)
		model.rest_world(skeleton, rest)
		// A clip that folds every shin by 30 degrees from rest.
		clip := domain.Clip{fps = 30, frames = 31, bone_count = n, translations = make([][3]f32, 31 * n), rotations = make([]quaternion128, 31 * n), scales = make([][3]f32, 31 * n)}
		poses := make([]domain.Transform, 31 * n)
		for f in 0 ..< 31 {
			for b, i in skeleton.bones {
				k := f * n + i
				clip.translations[k], clip.rotations[k], clip.scales[k] = b.rest.translation, 1, 1
				if strings.has_prefix(b.name, "shin") {
					foot := rest[i + 1].translation - rest[i].translation
					axis := linalg.normalize(linalg.cross(rest[i].translation - rest[b.parent].translation, foot))
					clip.rotations[k] = linalg.quaternion_angle_axis_f32(f32(f) * linalg.RAD_PER_DEG, axis)
				}
			}
			domain.global_pose(skeleton, clip, f, poses[f * n:][:n])
		}
		for seen in ([2][]domain.Transform{nil, poses}) {
			ragdoll, error := domain.ragdoll_build(skeleton, {mesh}, mapping, domain.ragdoll_reference_default(), {mode = .Chain, limbs = limbs, poses = seen}, domain.INCH_METERS)
			if !testing.expect_value(t, error, "") {
				return
			}
			knees, fingers := 0, 0
			for j in ragdoll.joints {
				c, p := ragdoll.bodies[j.child], ragdoll.bodies[j.parent]
				testing.expectf(t, max(c.mass, p.mass) <= min(c.mass, p.mass) * (domain.RAGDOLL_MASS_RATIO + .01), "%s weighs %v on %v", c.name, c.mass, p.mass)
				switch {
				case strings.has_prefix(c.name, "thigh"), strings.has_prefix(c.name, "rear"), strings.has_prefix(c.name, "part_a"):
					testing.expectf(t, j.kind == .Cone, "%s is no cone", c.name)
				case strings.has_prefix(c.name, "shin"):
					knees += 1
					testing.expectf(t, j.kind == .Hinge && j.min_angle + j.rest_bend > -.5 && j.max_angle > 20, "%s goes %v to %v, %v at rest", c.name, j.min_angle, j.max_angle, j.rest_bend)
					testing.expectf(t, seen == nil || j.max_angle > 45 && j.max_angle < 55, "%s folds to %v after a clip of 30", c.name, j.max_angle)
					// Folding goes on the way the limb is bent.
					frame := rest[p.bone].rotation * j.rotation
					way := rest[c.bone + 1].translation - rest[c.bone].translation
					upper := rest[c.bone].translation - rest[p.bone].translation
					folded := model.rotate(linalg.quaternion_angle_axis_f32(.3, model.rotate(frame, {0, 0, 1})), way)
					testing.expectf(t, linalg.dot(folded, upper) < linalg.dot(way, upper), "%s straightens as it folds", c.name)
				case strings.has_prefix(c.name, "part_d"), strings.has_prefix(c.name, "part_e"):
					fingers += 1
					testing.expectf(t, j.kind == .Hinge, "%s does not close", c.name)
					frame := rest[p.bone].rotation * j.rotation
					shut := model.rotate(linalg.quaternion_angle_axis_f32(.3, model.rotate(frame, {0, 0, 1})), [3]f32{1, 0, 0})
					testing.expectf(t, strings.has_prefix(c.name, "part_d") ? shut.z < 0 : shut.z > 0, "%s opens as it closes", c.name)
				}
			}
			testing.expect_value(t, knees, pairs * 2)
			testing.expect_value(t, fingers, pairs > 1 ? 4 : 0)
		}
	}
}

// The command on models of 2, 4, 6 and 8 legs: every limb has bodies and a
// piece, no body is held back, and a second run changes no byte.
@(test)
body_is_made_whole_and_again_the_same :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	for pairs in 1 ..= 4 {
		root, path := creature_project(t, pairs, tail = true, claws = pairs == 3)
		defer os.remove_all(root)
		original := read_text(path)
		start := snapshot(root)
		_, error := usecases.body_make(s, path, {dry_run = true}, "")
		testing.expect_value(t, error, "")
		expect_same(t, start, snapshot(root), "a dry run")

		made: usecases.Body_Result
		made, error = usecases.body_make(s, path, {sway = pairs == 2}, "")
		if !testing.expect_value(t, error, "") {
			continue
		}
		testing.expect_value(t, len(made.limbs), pairs * 2 + 2 + (pairs == 3 ? 2 : 0))
		for limb in made.limbs {
			testing.expectf(t, len(limb.bodies) > 0 && limb.kilos > 0, "%d pairs: %s has no body", pairs, limb.name)
			testing.expectf(t, limb.piece == limb.name, "%d pairs: %s comes off as %q", pairs, limb.name, limb.piece)
			testing.expectf(t, limb.inches > 3, "%d pairs: %s is %v in long", pairs, limb.name, limb.inches)
		}
		backups := 0
		for f in made.files {
			if f.kind == .Backup {
				backups += 1
				testing.expect(t, read_text(f.path) == original)
			}
		}
		testing.expect_value(t, backups, 1)
		doc, _ := vmdl.read(read_text(path), {})
		testing.expect(t, len(doc.physics.joints) > pairs * 2)
		sway, _ := vmdl.read_sway(read_text(path))
		swayed := vmdl.sway_bones(sway)
		testing.expect_value(t, len(swayed) > 0, pairs == 2)
		for m in doc.physics.markups {
			testing.expectf(t, m.drag == 0 || slice.contains(swayed, m.body), "%s is held back by %v", m.body, m.drag)
		}
		testing.expect(t, strings.contains(read_text(join(root, "Code", "Toolgun", "ToolgunLimbs.cs")), "class ToolgunLimbs"))

		// Every tool gives the model the same weight.
		looked, look_error := usecases.anim_open(s, path, nil, "", "")
		testing.expect_value(t, look_error, "")
		testing.expectf(t, abs(looked.body.kilos - made.kilos) < .01 * made.kilos, "%d pairs: %v kg, and %v to the check", pairs, made.kilos, looked.body.kilos)

		first := snapshot(root)
		made, error = usecases.body_make(s, path, {sway = pairs == 2}, "")
		testing.expect_value(t, error, "")
		testing.expect(t, made.unchanged)
		expect_same(t, first, snapshot(root), "a second run")
	}
}

// What somebody changed in Gibs stays when the body is made again, a limb
// without a cut gets one, and a limb called something else renames its own.
@(test)
body_keeps_the_cuts_somebody_drew :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	root, path := creature_project(t, 2, tail = true)
	defer os.remove_all(root)
	_, error := usecases.body_make(s, path, {}, "")
	testing.expect_value(t, error, "")
	record := join(root, "Assets", "models", "thing.breakable.json")
	session: usecases.Gibs_Session
	session, error = usecases.gibs_open(s, path, "")
	testing.expect_value(t, error, "")
	cuts := make([dynamic]domain.Fracture_Slice)
	moved: [3]f32
	for cut in session.settings.cut.slices {
		cut := cut
		switch cut.name {
		case "front-left leg":
			cut.name = "own name"
			cut.at.z -= 1
			moved = cut.at
		case "back-left leg":
			// Drawn by hand, a cut names no bone.
			cut.name, cut.bone = "by hand", ""
		case "back-right leg":
			continue
		}
		append(&cuts, cut)
	}
	was := usecases.gibs_get(session.settings, "slices")
	session.settings.cut.slices = cuts[:]
	text, _ := strings.replace_all(read_text(record), was, usecases.gibs_get(session.settings, "slices"))
	put_file(t, record, text)
	put_file(t, join(root, "Assets", "models", "thing.anim.json"), `{"limbs": {"rear_1": {"name": "whip"}}}`)

	made: usecases.Body_Result
	made, error = usecases.body_make(s, path, {}, "")
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(made.limbs), 6)
	for limb in made.limbs {
		want := limb.name
		switch limb.name {
		case "front-left leg":
			want = "own name"
		case "back-left leg":
			want = "by hand"
		case "tail":
			want = "whip"
		}
		testing.expectf(t, limb.piece == want, "%s comes off as %q, not %q", limb.name, limb.piece, want)
	}
	kept := false
	for f in made.files {
		kept ||= f.kind == .Backup && read_text(f.path) == text
	}
	testing.expect(t, kept, "the cuts were not backed up")
	session, error = usecases.gibs_open(s, path, "")
	testing.expect_value(t, len(session.settings.cut.slices), 6)
	for cut in session.settings.cut.slices {
		if cut.name == "own name" {
			testing.expect_value(t, cut.at, moved)
		}
	}
	made, error = usecases.body_make(s, path, {}, "")
	testing.expect_value(t, error, "")
	testing.expect(t, made.unchanged, "a third run changed something")
}

@(test)
body_that_fails_leaves_the_model :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	root, path := creature_project(t, 2)
	defer os.remove_all(root)
	// Somebody's own file where the pieces' list goes: Gibs stops there, after
	// the ragdoll was made.
	put_file(t, join(root, "Assets", "models", "thing.gibs"), "mine")
	before := snapshot(root)
	_, error := usecases.body_make(s, path, {}, "")
	testing.expectf(t, strings.contains(error, "thing.gibs"), "%s", error)
	expect_same(t, before, snapshot(root), "a failed run")

	// Without the pieces it goes through, into a new model beside the old one.
	made: usecases.Body_Result
	out := join(root, "Assets", "models", "other.vmdl")
	made, error = usecases.body_make(s, path, {to = out, no_gibs = true}, "")
	testing.expect_value(t, error, "")
	testing.expect(t, made.pieces == 0 && os.exists(out) && os.exists(join(root, "Assets", "models", "other.limbs.json")))
	testing.expect(t, read_text(path) == before[path], "the original changed")
	// Worked on in place it is still the first one's, which makes it again.
	_, error = usecases.body_make(s, out, {no_gibs = true}, "")
	testing.expect_value(t, error, "")
	_, error = usecases.body_make(s, path, {to = out, no_gibs = true}, "")
	testing.expect_value(t, error, "")
}

// Bodies with no joint between them collide, so none of a limp body's are in
// each other when it goes limp.
@(test)
body_bodies_are_clear_of_each_other :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	s := adapters.os_services()
	for file in ([?]string{"quaternius/Spider.glb", "quaternius/Horse.glb", "quaternius/Dog.glb", "khronos/Fox.glb", "quaternius/Eagle.glb"}) {
		path := fmt.tprintf("/tmp/toolgun-fixtures/%s", file)
		if !os.exists(path) {
			continue
		}
		session, error := usecases.ragdoll_open(s, path, "")
		testing.expect_value(t, error, "")
		limbs: []domain.Named_Limb
		limbs, error = usecases.body_limbs_of(s, session.source, session.mapping)
		testing.expect_value(t, error, "")
		ragdoll, _, fit_error := usecases.ragdoll_fit(session, {limbs = limbs})
		testing.expect_value(t, fit_error, "")
		for n in ragdoll.notes {
			testing.expectf(t, !strings.contains(n, "overlap at rest"), "%s: %s", file, n)
		}
		for b, i in ragdoll.bodies {
			testing.expectf(t, b.parent < i && (b.parent >= 0) == (i > 0), "%s: %s hangs from %d", file, b.name, b.parent)
		}
	}
}

// Gibs by itself calls its parts by the limbs' names too.
@(test)
gibs_parts_are_called_by_their_limbs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root, path := creature_project(t, 2, tail = true)
	defer os.remove_all(root)
	put_file(t, join(root, "Assets", "models", "thing.anim.json"), `{"limbs": {"rear_1": {"name": "whip"}}}`)
	s := adapters.os_services()
	_, error := usecases.body_make(s, path, {no_gibs = true}, "")
	testing.expect_value(t, error, "")
	session: usecases.Gibs_Session
	session, error = usecases.gibs_open(s, path, "")
	testing.expect_value(t, error, "")
	names := make([dynamic]string)
	for cut in session.limbs[0] {
		append(&names, cut.name)
	}
	for name in ([?]string{"head", "front-left leg", "back-right leg", "whip"}) {
		testing.expectf(t, slice.contains(names[:], name), "no %s in %v", name, names[:])
	}
}
