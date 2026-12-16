package tests

import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// Both knees, in both directions, at angles not used by the fitter. The
// strain measure counts compression as well as stretch, in bind-area units.
@(private = "file")
knee_strain :: proc(c: ^domain.Rig_Character, rig: ^domain.Rig_Generated) -> (strain: f64) {
	points := domain.make_pose_buffers(c)
	faces := domain.rig_validation_faces(domain.rig_validation_geometry_make(c))
	for role in ([2]string{"LowerLeg.L", "LowerLeg.R"}) {
		for angle in ([4]f32{-82, -48, 48, 82}) {
			pose := domain.Rig_Stress_Pose{role = role, axis_space = .Bone_Bend, degrees = angle}
			transforms := domain.rig_deformation_pose_transforms(rig, pose)
			domain.rig_deformation_apply_transforms(c, rig, transforms.positions, transforms.rotations, points)
			for mesh, p in c.meshes {
				if mesh.kind != .Body {
					continue
				}
				for f in faces[p] {
					for edge in 0 ..< 3 {
						a, b, length := domain.rig_bind_triangle_edge(f, edge)
						if length > 1e-4 {
							delta := f64(domain.rig_distance(points[p][a], points[p][b]) / length) - 1
							strain += f64(f.area) * delta * delta
						}
					}
				}
			}
		}
	}
	return
}

@(test)
rig_automatic_weights_reduce_knee_strain_without_new_influences :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := engine_with_citizen(s)
	path := "/tmp/toolgun-fixtures/rigger/non_dense/stripped/CesiumMan.glb"
	if engine == "" || !os.exists(path) {
		return
	}
	result, error := usecases.rig_run(s, {path = path, profile = .Human_Male, fingers = {.L = -1, .R = -1}, engine_path = engine})
	if !testing.expect_value(t, error, "") {
		return
	}
	w := result.wizard
	defer usecases.rig_close_character(w.character)
	base, fit_error := domain.rig_skeleton_solver_fit(w.character, w.anatomy, w.profile)
	if !testing.expect_value(t, fit_error, "") {
		return
	}
	testing.expect(t, domain.rig_report_passed(w.rig.report))
	before, after := knee_strain(w.character, base), knee_strain(w.character, w.rig)
	testing.expectf(t, after < .99 * before, "no meaningful knee improvement: %v -> %v", before, after)
	for part, p in w.rig.weights {
		for row, v in part {
			total: f32
			for influence in row {
				found := false
				for old in base.weights[p][v] {
					found ||= influence.bone == old.bone
				}
				testing.expect(t, found && influence.weight > 0, "weight crossed an anatomical boundary")
				total += influence.weight
			}
			testing.expect(t, abs(total - 1) < .0001)
		}
	}
}

@(test)
rig_open_collar_keeps_face_controls_off_the_body :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := engine_with_citizen(s)
	path := "/tmp/toolgun-fixtures/rigger/non_dense/stripped/picasso_citizen.glb"
	if engine == "" || !os.exists(path) {
		return
	}
	result, error := usecases.rig_run(s, {path = path, profile = .Citizen, fingers = {.L = -1, .R = -1}, engine_path = engine})
	if !testing.expect_value(t, error, "") {
		return
	}
	w := result.wizard
	defer usecases.rig_close_character(w.character)
	testing.expectf(t, domain.rig_report_passed(w.rig.report), "%v", w.rig.report.issues)
	testing.expect(t, domain.rig_anatomy_get(w.anatomy, "Neck").y > .9 * w.anatomy.height, "waist mistaken for neck")
	testing.expect(t, domain.rig_bone_of_role(w.rig, "Reference:face_lid_upper_R") >= 0, "the modular face skeleton was lost")
	for part in w.rig.weights {
		for row in part {
			for wgt in row {
				bone := w.rig.bones[wgt.bone]
				testing.expect(t, bone.role == "Head" || domain.rig_reference_owner(w.rig, int(wgt.bone)) != "Head", "a face control moves the torso")
			}
		}
	}
}
