package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/fbx"
import "../src/usecases"

// A closed box: 8 corners, 12 triangles.
@(private)
box_mesh :: proc(center, half: [3]f32) -> domain.Rig_Mesh_Part {
	vertices := make([][3]f32, 8)
	for i in 0 ..< 8 {
		vertices[i] = center + {i & 1 == 0 ? -half.x : half.x, i & 2 == 0 ? -half.y : half.y, i & 4 == 0 ? -half.z : half.z}
	}
	triangles := []i32{0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5}
	return {name = "box", vertices = vertices, triangles = slice.clone(triangles), kind = .Body}
}

// A left hand pointing down with the back of the hand facing +Z, every
// finger joint present: a palm box and a finger box below it.
@(private = "file")
box_hand :: proc() -> (character: ^domain.Rig_Character, anatomy: ^domain.Rig_Anatomy, centers: [2][3]f32) {
	wrist := [3]f32{40, 100, 0}
	centers = {wrist + {0, -4, 0.3}, wrist + {0.5, -9, 0.1}}
	character = new(domain.Rig_Character)
	meshes := make([]domain.Rig_Mesh_Part, 2)
	meshes[0] = box_mesh(centers[0], {2, 3, 0.8})
	meshes[1] = box_mesh(centers[1], {0.5, 1.5, 0.4})
	character.meshes = meshes
	anatomy = domain.rig_anatomy_new()
	anatomy.height = 170
	anatomy.hands[.L] = domain.Rig_Hand_Frame{forward = {0, -1, 0}, normal = {0, 0, 1}, confidence = 1}
	domain.rig_anatomy_set(anatomy, "Hand.L", wrist, 1)
	for finger, f in domain.RIG_FINGERS {
		for joint, j in ([4]string{"1", "2", "3", "Tip"}) {
			domain.rig_anatomy_set(anatomy, fmt.aprintf("%s%s.L", finger, joint), wrist + {f32(f) - 2, -2 - f32(j), 0}, 1)
		}
	}
	return
}

@(test)
rig_wide_hand_finds_wrist_behind_separate_fingers :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	c := domain.Rig_Character{meshes = {
		box_mesh({31, 60, 0}, {5, 6, 6}),
		box_mesh({37, 60, 0}, {1, 4.5, 4.5}),
		box_mesh({41, 60, 0}, {3, 4, 8}),
		box_mesh({48, 60, -4}, {4, 1, 1}),
		box_mesh({48, 60, 0}, {4, 1, 1}),
		box_mesh({48, 60, 4}, {4, 1, 1}),
	}}
	a := domain.rig_anatomy_new()
	a.height = 100
	domain.rig_anatomy_set(a, "LowerArm.L", {26, 60, 0}, .6)
	domain.rig_anatomy_set(a, "Hand.L", {48, 60, 0}, .6)
	wrist, ok := domain.rig_wrist_fitting_detect(&c, a, .L).?
	testing.expectf(t, ok && domain.rig_distance(wrist, {37, 60, 0}) < 1.1, "expected the wrist, got %v", wrist)
	c.meshes = c.meshes[:3]
	testing.expect(t, domain.rig_wrist_fitting_detect(&c, a, .L) == nil, "a wide cuff alone is not a hand")
}

// Each view lifts the pixel a box's centre projects to back onto that centre,
// halfway between the box's front and back faces, from every side the views
// look from.
@(test)
rig_hand_view_lifts_the_surface_under_a_pixel :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	character, anatomy, centers := box_hand()
	views := domain.rig_hand_view_render(character, anatomy, .L)
	testing.expect_value(t, len(views), 6)
	for &view in views {
		for center in centers {
			pixel := domain.rig_hand_view_project(&view, center)
			point, ok := domain.rig_hand_view_lift(&view, pixel)
			testing.expect(t, ok)
			// Depth is read at the pixel's centre: within a pixel of it.
			testing.expectf(t, domain.rig_distance(point, center) < view.extent / domain.HAND_VIEW_RESOLUTION, "lifted %v, centre %v", point, center)
			index := (int(pixel.y) * domain.HAND_VIEW_RESOLUTION + int(pixel.x)) * 3
			testing.expect(t, view.rgb[index] > 0.3, "the hand is drawn lit")
		}
		_, outside := domain.rig_hand_view_lift(&view, {1, 1, 0})
		testing.expect(t, !outside, "nothing to lift outside the silhouette")
	}
}

// Without ONNX Runtime the hands keep geometric detection, and the prior
// says why.
@(test)
rig_hand_prior_falls_back_without_the_runtime :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	character, anatomy, _ := box_hand()
	before := slice.clone(anatomy.points[:])
	s := adapters.os_services()
	s.inference.load_hand_model = proc(folder: string) -> (domain.Hand_Landmark_Model, string) {
		return {}, "cannot load libonnxruntime: no such file"
	}
	prior := usecases.rig_hand_prior_create(s, wait = true)
	defer usecases.rig_hand_prior_destroy(prior)
	refiner := usecases.rig_hand_prior_refiner(prior)
	report := refiner.refine(refiner.data, character, anatomy, .L)
	testing.expect_value(t, report.status, "Geometry fallback: hand model unavailable")
	testing.expect_value(t, report.adjusted_joints, 0)
	state, error := usecases.rig_hand_prior_state(prior)
	testing.expect_value(t, state, usecases.Rig_Hand_Prior_State.Unavailable)
	testing.expect_value(t, error, "cannot load libonnxruntime: no such file")
	testing.expect(t, slice.equal(anatomy.points[:], before), "the geometric points stay")
}

// Mixamo's finger joints of a side, by role: the bone heads the library's own
// hand-model check measures against (dev/HandModel).
@(private = "file")
mixamo_fingers :: proc(c: ^domain.Rig_Character, side: domain.Rig_Side) -> map[string][3]f32 {
	prefix := side == .L ? "mixamorig:LeftHand" : "mixamorig:RightHand"
	out := make(map[string][3]f32)
	for b in c.existing_bones {
		if strings.has_prefix(b.name, prefix) {
			out[fmt.aprintf("%s.%v", b.name[len(prefix):], side)] = b.position
		}
	}
	return out
}

// The hand model on a real character: the landmarks it reads off every view
// it accepts lie on the fingers, and the joints it moves come closer to the
// character's own finger bones, as the library requires of its own prior
// (dev/HandModel: a fifth off both the mean and the largest error). Needs
// the fixture and the model already in toolgun's cache: tests download
// nothing.
@(test)
rig_hand_prior_moves_finger_joints_onto_the_fingers :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	path := "/tmp/toolgun-fixtures/rigger/non_dense/SambaDancing.fbx"
	s := adapters.os_services()
	asset, pinned := domain.ort_asset(fmt.tprint(ODIN_OS), fmt.tprint(ODIN_ARCH))
	folder := usecases.rig_hand_model_folder(s)
	if !pinned || !os.exists(path) || !os.exists(join(folder, asset.library)) || !os.exists(join(folder, domain.HAND_MODEL_FILE)) {
		return
	}
	model, error := s.inference.load_hand_model(folder)
	testing.expect_value(t, error, "")
	if error != "" {
		return
	}
	defer s.inference.release_hand_model(model)

	data, _ := os.read_entire_file(path, context.allocator)
	character, read_error := fbx.read_character(data, "SambaDancing", path)
	testing.expect_value(t, read_error, "")
	domain.rig_sections_register(&character)
	defer usecases.rig_close_character(&character)
	anatomy, detect_error := domain.rig_body_detector_detect(&character)
	testing.expect_value(t, detect_error, "")
	for side in domain.Rig_Side {
		domain.rig_hand_detector_detect(&character, anatomy, side)
		truth := mixamo_fingers(&character, side)
		views, observations, observe_error := domain.rig_hand_prior_observe(&character, anatomy, side, model)
		testing.expect_value(t, observe_error, "")
		testing.expect_value(t, len(views), 6)
		testing.expectf(t, len(observations) >= 2, "%v: %d views accepted", side, len(observations))
		// Landmark 1 + 4 digit + joint is the digit's joint-th point. The
		// thumb is left out: MediaPipe's first thumb point is the
		// carpometacarpal joint at the wrist, 4-6 cm from Mixamo's Thumb1.
		for o in observations {
			for finger, digit in domain.RIG_FINGERS[1:] {
				for joint in 0 ..< 3 {
					expected, known := truth[fmt.tprintf("%s%d.%v", finger, joint + 1, side)]
					point, lifted := o.points[1 + (digit + 1) * 4 + joint].?
					if known && lifted {
						off := domain.rig_distance(point, expected)
						testing.expectf(t, off < anatomy.height * 0.012, "%v %s%d: %.2f cm off its bone", side, finger, joint + 1, off)
					}
				}
			}
		}

		before := make(map[string][3]f32)
		for p in anatomy.points {
			before[p.role] = p.position
		}
		report := domain.rig_hand_prior_refine(&character, anatomy, side, model)
		testing.expect_value(t, report.status, "Refined with mesh-supported hand prior")
		mean_before, mean_after, max_before, max_after: f32
		n := 0
		for role, expected in truth {
			old, has := before[role]
			if !has {
				continue
			}
			a := domain.rig_distance(old, expected)
			b := domain.rig_distance(domain.rig_anatomy_get(anatomy, role), expected)
			mean_before += a
			mean_after += b
			max_before = max(max_before, a)
			max_after = max(max_after, b)
			n += 1
		}
		testing.expect_value(t, n, 15)
		testing.expectf(t, mean_after < mean_before * 0.8 && max_after < max_before * 0.8, "%v: mean %.3f -> %.3f cm, largest %.3f -> %.3f cm", side, mean_before / f32(n), mean_after / f32(n), max_before, max_after)
	}
}
