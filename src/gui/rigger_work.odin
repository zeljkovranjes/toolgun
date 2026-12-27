package main

import "core:math/linalg"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"

// The rigger's work as the window drives it: the session is the library's
// Wizard (domain.rig_wizard_*), changed on the window's thread for quick
// edits and on a job's copy for the slow steps; the use cases read the file,
// the profiles and write the result. Procs named for a job run on its thread
// and allocate with context.allocator (the job's arena).

// A file read into a new session with its body points, the preview's
// textures and the save's defaults (rig_wizard_load, ExportRequest.Default).
rigger_load_run :: proc(s: usecases.Services, job: ^Job) {
	r := &job.rigger
	character, error := usecases.rig_open_character(s, job.path, strip_rig = r.strip_rig, creature = r.creature, facing = r.facing, up = r.up)
	if error != "" {
		job.error = error
		return
	}
	if usecases.progress_cancelled(&job.progress) {
		usecases.rig_close_character(character)
		return
	}
	w := domain.rig_wizard_make(nil)
	w.progress = &r.progress
	if r.creature != .None {
		error = usecases.rig_load_creature(w, character, r.creature, r.facing)
	} else {
		w.hand_refiner = r.refiner
		error = usecases.rig_load_landmarks(s, w, character)
	}
	// The window's session reports nowhere; each job's copy into its own.
	w.progress = nil
	if error != "" {
		usecases.rig_close_character(character)
		job.error = error
		return
	}
	engine := job.engine.? or_else {}
	images := usecases.rig_preview_images(s, character, engine_path = engine.path)
	r.mesh = rigger_mesh_build(character, images)
	rigger_prepare_fixes(&r.fixes, s, w)
	folder := filepath.dir(job.path)
	if assets := usecases.rig_export_assets_root(s, folder); assets != "" {
		r.request = usecases.rig_export_default(s, character, assets)
	} else {
		r.request = {strings.concatenate({domain.rig_export_default_name(character.name), "_rigged"}), folder, domain.RIG_EXPORT_DEFAULT_FORMATS}
	}
	r.wizard = w
	job.ok = true
}

// The session one step on, or detected again, on a copy (Wizard.Continue,
// Wizard.Reset). Hands wait for the hand model when it is on and loading.
rigger_continue_run :: proc(s: usecases.Services, job: ^Job) {
	r := &job.rigger
	w := r.wizard
	w.progress = &r.progress
	defer w.progress = nil
	if r.prior != nil && w.creature == .None && (w.step == .Body || w.step == .Left_Hand) {
		_, _ = usecases.rig_hand_prior_wait(r.prior)
	}
	if usecases.progress_cancelled(&job.progress) {
		return
	}
	if r.reset {
		job.error = domain.rig_wizard_reset(w, w.requested_pose)
	} else {
		job.error = domain.rig_wizard_continue(w)
	}
	job.ok = job.error == ""
}

// Quick edits on the window's thread, each through the Wizard.

rw_correct :: proc(w: ^domain.Rig_Wizard, role: string, p: [3]f32) -> bool {
	return domain.rig_wizard_correct(w, role, p) == ""
}

// A point as an undo or redo leaves it: moved there with what a move changes
// around it (the spine, the hand's frame), then its landmark as it was (its
// confidence, and whether it was adjusted) and, for an undo, the geometric
// hand point the move replaced.
rw_restore_point :: proc(w: ^domain.Rig_Wizard, point: domain.Rig_Landmark, geometric: Maybe(domain.Rig_Landmark)) {
	if !rw_correct(w, point.role, point.position) {
		return
	}
	for &p in w.anatomy.points {
		if p.role == point.role {
			p = point
			break
		}
	}
	if g, ok := geometric.?; ok {
		domain.rig_geometric_hand_point_put(w.anatomy, g)
	}
}

rw_correct_centerline :: proc(w: ^domain.Rig_Wizard, x: f32) {
	_ = domain.rig_wizard_correct_centerline(w, x)
}

rw_set_fingers :: proc(w: ^domain.Rig_Wizard, counts: [domain.Rig_Side]int) {
	_ = domain.rig_wizard_set_finger_counts(w, counts[.L], counts[.R])
}

@(private = "file")
rw_creature_test_rotations :: proc(rig: ^domain.Rig_Generated) -> domain.Rig_Joint_Rotations {
	r := domain.Rig_Joint_Rotations {
		rotation = make([]quaternion128, len(rig.bones), context.temp_allocator),
		set      = make([]bool, len(rig.bones), context.temp_allocator),
	}
	if len(rig.bones) == 0 {
		return r
	}
	first_child := make([]int, len(rig.bones), context.temp_allocator)
	for &c in first_child {
		c = -1
	}
	for b, i in rig.bones {
		if b.parent >= 0 && b.parent < len(rig.bones) && first_child[b.parent] < 0 {
			first_child[b.parent] = i
		}
	}
	root_pos := rig.bones[0].position
	for b, i in rig.bones {
		if b.parent < 0 || first_child[i] < 0 || !domain.rig_geometry_can_pose(rig, i) {
			continue
		}
		child := first_child[i]
		from := rig.bones[child].position - b.position
		if linalg.length2(from) < 1e-8 {
			continue
		}
		dir := linalg.normalize0(from)
		side := b.position.x - root_pos.x
		axis: [3]f32
		angle: f32
		if abs(side) > 3 {
			if abs(dir.y) >= abs(dir.x) {
				axis = {1, 0, 0}
				angle = (i % 2 == 0 ? f32(1) : f32(-1)) * 0.28
			} else {
				axis = {0, 0, side > 0 ? f32(1) : f32(-1)}
				angle = 0.28
			}
		} else {
			axis = abs(dir.y) > 0.7 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
			angle = (i % 2 == 0 ? f32(1) : f32(-1)) * 0.18
		}
		if abs(linalg.dot(dir, axis)) > 0.9 {
			axis = abs(dir.x) < 0.8 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
		}
		r.rotation[i] = domain.rig_q_axis_angle(axis, angle)
		r.set[i] = true
	}
	return r
}

rw_preview_rotations :: proc(w: ^domain.Rig_Wizard, pose: presenters.Rig_Preview_Pose, bends: []domain.Rig_Role_Rotation) -> (r: domain.Rig_Joint_Rotations, error: string) {
	if w.creature != .None {
		if pose == .Original {
			r = {
				rotation = make([]quaternion128, len(w.rig.bones), context.temp_allocator),
				set      = make([]bool, len(w.rig.bones), context.temp_allocator),
			}
		} else {
			r = rw_creature_test_rotations(w.rig)
		}
		for o in bends {
			if b := domain.rig_bone_of_role(w.rig, o.role); b >= 0 {
				r.rotation[b] = o.rotation
				r.set[b] = true
			}
		}
		return r, ""
	}
	return domain.rig_pose_preview_with(w.rig, presenters.rig_preview_character_pose(pose), bends, context.temp_allocator)
}

// The window's pose for the test step: the rig's joints posed and the mesh
// skinned into positions (every mesh's vertices one after another), bones'
// positions into joints. Fails when the pose needs both arms and the rig
// lacks one.
rw_pose :: proc(w: ^domain.Rig_Wizard, pose: presenters.Rig_Preview_Pose, bends: []domain.Rig_Role_Rotation, meshes: [][][3]f32, joints: [][3]f32) -> string {
	rotations, error := rw_preview_rotations(w, pose, bends)
	if error != "" {
		return error
	}
	t := domain.rig_deformation_bone_transforms(w.rig, rotations, context.temp_allocator)
	copy(joints, t.positions)
	total := 0
	for mesh in w.character.meshes {
		total += len(mesh.vertices)
	}
	mesh := w.rig.adjusted != nil ? w.rig.adjusted : w.character
	domain.rig_deformation_apply_transforms(mesh, w.rig, t.positions, t.rotations, meshes, domain.rig_work_workers(total))
	return ""
}

// A bone turned by a drag of its child from one direction to another
// (RigPoseEditing.Rotate), kept as its joint rotation over the pose.
rw_bend :: proc(w: ^domain.Rig_Wizard, pose: presenters.Rig_Preview_Pose, bends: ^[dynamic]domain.Rig_Role_Rotation, bone: int, from, to: [3]f32) {
	rotations, error := rw_preview_rotations(w, pose, bends[:])
	if error != "" {
		return
	}
	before := rotations.rotation[bone]
	domain.rig_pose_editing_rotate(w.rig, &rotations, bone, from, to)
	if !rotations.set[bone] || rotations.rotation[bone] == before {
		return
	}
	role := w.rig.bones[bone].role
	for &b in bends {
		if b.role == role {
			b.rotation = rotations.rotation[bone]
			return
		}
	}
	append(bends, domain.Rig_Role_Rotation{role, rotations.rotation[bone]})
}
