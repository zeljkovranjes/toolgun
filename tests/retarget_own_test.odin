package tests

import "core:math/linalg"
import "core:mem/virtual"
import "core:testing"

import "../src/domain"
import "../src/formats/model"

// A person with a box of skin round every bone, in units of a centimetre over
// size and with an axis up of its own. bulk makes the boxes as much thicker.
@(private = "file")
boxed_person :: proc(size: f32, z_up: bool, bulk: f32 = 1) -> (skeleton: domain.Skeleton, mapping: domain.Bone_Mapping, meshes: []domain.Mesh) {
	template := humanoid_template()
	mapping = domain.mapping_empty()
	stand: quaternion128 = z_up ? linalg.quaternion_angle_axis_f32(linalg.PI / 2, [3]f32{1, 0, 0}) : 1
	mesh := domain.Mesh{name = "skin"}
	positions := make([dynamic][3]f32)
	joints := make([dynamic][4]u16)
	weights := make([dynamic][4]f32)
	indices := make([dynamic]u32)
	for b, i in template {
		mapping.bones[b.role], mapping.confidence[b.role] = i, 1
	}
	for b, i in template {
		// As thick as a limb, from the joint to the next one.
		thick := (b.role == .Hips || b.role == .Spine_1 || b.role == .Spine_2 || b.role == .Spine_3 ? 12 : f32(4)) * bulk
		end := b.position
		for c in template[i + 1:] {
			if c.parent == i {
				end = c.position
				break
			}
		}
		first := u32(len(positions))
		for corner in 0 ..< 8 {
			at := corner & 4 != 0 ? end : b.position
			at += {corner & 1 != 0 ? thick : -thick, corner & 2 != 0 ? thick : -thick, corner & 4 != 0 ? thick : -thick}
			append(&positions, model.rotate(stand, at) / size)
			append(&joints, [4]u16{u16(i), 0, 0, 0})
			append(&weights, [4]f32{1, 0, 0, 0})
		}
		for face in ([12][3]u32{{0, 2, 1}, {1, 2, 3}, {4, 5, 6}, {5, 7, 6}, {0, 1, 4}, {1, 5, 4}, {2, 6, 3}, {3, 6, 7}, {0, 4, 2}, {2, 4, 6}, {1, 3, 5}, {3, 7, 5}}) {
			append(&indices, first + face.x, first + face.y, first + face.z)
		}
	}
	for &b in template {
		b.position = model.rotate(stand, b.position) / size
	}
	skeleton = template_skeleton(template, proc(role: domain.Role, _: rawptr) -> string {return domain.ROLE_NAMES[role]}, nil)
	skeleton.up_axis, skeleton.unit_meters = z_up ? .Z : .Y, .01 * size
	mesh.positions, mesh.joints, mesh.weights, mesh.indices = positions[:], joints[:], weights[:], indices[:]
	mesh.parts = make(type_of(mesh.parts), 1)
	mesh.parts[0] = {count = len(indices)}
	meshes = make([]domain.Mesh, 1)
	meshes[0] = mesh
	return
}

// A clip taken onto its own body stays as it was made, though an arm goes
// through the chest and the feet slide, whatever unit and axes the model has.
// On a body with other bones or a thicker one it is mended.
@(test)
a_clip_on_its_own_body_is_copied :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	source, mapping, skin := boxed_person(1, false)
	n := len(source.bones)
	clip := domain.clip_for(source, {name = "roll", fps = 24, frames = 20})
	for f in 0 ..< clip.frames {
		x := f32(f) / 19
		at := f * n
		clip.translations[at] += {0, -20 * x, 2 * x}
		clip.rotations[at + mapping.bones[.Upper_Arm_L]] = linalg.quaternion_angle_axis_f32(-2.4 * x, {0, 1, 0})
		clip.rotations[at + mapping.bones[.Thigh_R]] = linalg.quaternion_angle_axis_f32(-.5 * x, {1, 0, 0})
	}
	job_onto :: proc(source: domain.Skeleton, mapping: domain.Bone_Mapping, skin: []domain.Mesh, clip: domain.Clip, target: domain.Skeleton, target_skin: []domain.Mesh) -> domain.Retarget_Job {
		return {
			source = source, target = target, source_mapping = mapping, target_mapping = mapping,
			source_profile = domain.build_profile(source, mapping), target_profile = domain.build_profile(target, mapping),
			source_meshes = skin, target_meshes = target_skin,
			source_clip = clip, options = domain.DEFAULT_RETARGET_OPTIONS,
		}
	}

	own, _, own_skin := boxed_person(2.54, true)
	stand := linalg.quaternion_angle_axis_f32(linalg.PI / 2, [3]f32{1, 0, 0})
	for meshes in ([2][]domain.Mesh{skin, nil}) {
		job := job_onto(source, mapping, meshes, clip, own, own_skin)
		out, report := domain.retarget_run(&job)
		testing.expectf(t, report.copied, "%d meshes: the same body is not seen", len(meshes))
		was, is := make([]domain.Transform, n), make([]domain.Transform, n)
		worst: f32
		for f in 0 ..< clip.frames {
			domain.global_pose(source, clip, f, was)
			domain.global_pose(own, out, f, is)
			for i in 0 ..< n {
				worst = max(worst, linalg.length(model.rotate(stand, was[i].translation) / 2.54 - is[i].translation))
			}
		}
		testing.expectf(t, worst < .01, "%d meshes: a joint is %f in from where it was made", len(meshes), worst)
	}

	_, _, thick := boxed_person(2.54, true, 2)
	job := job_onto(source, mapping, skin, clip, own, thick)
	_, fat := domain.retarget_run(&job)
	testing.expect(t, !fat.copied && .Penetration in fat.passes_run, "a thicker body is another one")

	long, _, long_skin := boxed_person(2.54, true)
	long.bones[mapping.bones[.Hand_L]].rest.translation *= 1.3
	job = job_onto(source, mapping, skin, clip, long, long_skin)
	_, longer := domain.retarget_run(&job)
	testing.expect(t, !longer.copied, "a longer arm makes another body")

	job = job_onto(source, mapping, skin, clip, own, own_skin)
	job.options.mend_own = true
	_, mended := domain.retarget_run(&job)
	testing.expect(t, !mended.copied && .Penetration in mended.passes_run, "asked for, it is mended")
}
