package main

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
	character, error := usecases.rig_open_character(s, job.path, strip_rig = r.strip_rig)
	if error != "" {
		job.error = error
		return
	}
	if usecases.progress_cancelled(&job.progress) {
		usecases.rig_close_character(character)
		return
	}
	w := domain.rig_wizard_make(nil)
	w.hand_refiner = r.refiner
	w.progress = &r.progress
	error = usecases.rig_load_landmarks(s, w, character)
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
	if r.prior != nil && (w.step == .Body || w.step == .Left_Hand) {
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

// The window's pose for the test step: the rig's joints posed and the mesh
// skinned into positions (every mesh's vertices one after another), bones'
// positions into joints. Fails when the pose needs both arms and the rig
// lacks one.
rw_pose :: proc(w: ^domain.Rig_Wizard, pose: presenters.Rig_Preview_Pose, bends: []domain.Rig_Role_Rotation, meshes: [][][3]f32, joints: [][3]f32) -> string {
	rotations, error := domain.rig_pose_preview_with(w.rig, presenters.rig_preview_character_pose(pose), bends, context.temp_allocator)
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
	rotations, error := domain.rig_pose_preview_with(w.rig, presenters.rig_preview_character_pose(pose), bends[:], context.temp_allocator)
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
