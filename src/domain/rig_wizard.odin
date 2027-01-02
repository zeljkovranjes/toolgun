// The rigging session (Wizard): import, centerline, body, each hand, generate,
// validation. Every step leaves the session consistent; revision counts
// changes so background work can tell whether its copy is still current.
package domain

import "base:runtime"
import "core:fmt"
import "core:strings"

rig_wizard_make :: proc(profile: ^Rig_Profile, allocator := context.allocator) -> ^Rig_Wizard {
	w := new(Rig_Wizard, allocator)
	w.profile = profile
	w.finger_counts = {.L = -1, .R = -1}
	w.prepared_from_revision = -1
	return w
}

// Wizard.SetFingerCounts: -1 detects; 0 to 5 is a confirmed count.
rig_wizard_set_finger_counts :: proc(w: ^Rig_Wizard, left, right: int) -> string {
	if left < -1 || left > 5 || right < -1 || right > 5 {
		return "Finger counts must be between zero and five."
	}
	if left == w.finger_counts[.L] && right == w.finger_counts[.R] {
		w.finger_counts_confirmed = true
		return ""
	}
	w.finger_counts = {.L = left, .R = right}
	w.finger_counts_confirmed = true
	wizard_invalidate(w)
	return ""
}

// Wizard.CopyForContinuation: a copy background work may change; the
// landmarks are copied, the character shared.
rig_wizard_copy_for_continuation :: proc(w: ^Rig_Wizard, allocator := context.allocator) -> ^Rig_Wizard {
	c := new(Rig_Wizard, allocator)
	c^ = w^
	if w.anatomy != nil {
		c.anatomy = rig_anatomy_copy(w.anatomy, allocator)
	}
	c.prepared_from_revision = w.revision
	c.prepared_from_step = w.step
	return c
}

rig_wizard_can_accept :: proc(w, prepared: ^Rig_Wizard) -> bool {
	// Redetecting a creature rebuilds its geometry-derived profile.
	same_profile := prepared.profile == w.profile || w.creature != .None && prepared.creature == w.creature
	return prepared.prepared_from_revision == w.revision && prepared.prepared_from_step == w.step && prepared.character == w.character && same_profile
}

// Wizard.AcceptContinuation: takes a prepared copy's results.
rig_wizard_accept_continuation :: proc(w, prepared: ^Rig_Wizard) -> string {
	if !rig_wizard_can_accept(w, prepared) || prepared.revision != prepared.prepared_from_revision + 1 {
		return "Prepared rigging results are out of date."
	}
	w.anatomy = prepared.anatomy
	w.creature, w.creature_bones, w.profile = prepared.creature, prepared.creature_bones, prepared.profile
	w.rig = prepared.rig
	w.step = prepared.step
	w.centerline_changed = prepared.centerline_changed
	w.revision += 1
	return ""
}

@(private = "file")
head_bleeds_in :: proc(r: Rig_Validation_Report) -> bool {
	for issue in r.issues {
		if issue.error && issue.code == "head-weight-bleeding" {
			return true
		}
	}
	return false
}

// Wizard.Load: a detected character replaces the session.
rig_wizard_load :: proc(w: ^Rig_Wizard, character: ^Rig_Character, allocator := context.allocator, presets: []Preset = nil) -> string {
	previous := rig_progress_enter(w.progress)
	defer rig_progress_leave(previous)
	exact := rig_exact_enter(w.exact)
	defer rig_exact_leave(exact)
	rig_progress_stage(.Body)
	// What detection measures in passing goes with it (on a dense mesh,
	// hundreds of megabytes).
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	source := rig_source_pose(character, presets, allocator)
	anatomy, error := rig_body_detector_detect(character, .Auto, nil, allocator, source)
	if rig_cancelled() {
		return RIG_CANCELLED
	}
	if error != "" {
		return error
	}
	if w.exact || anatomy.source == nil || !rig_extras_prepare(character, presets, anatomy.source) {
		rig_extras_release(character)
	}
	if rig_cancelled() {
		return RIG_CANCELLED
	}
	w.character = character
	w.anatomy = anatomy
	w.requested_pose = .Auto
	w.rig = nil
	w.centerline_changed = false
	w.step = .Centerline
	w.finger_counts = {.L = -1, .R = -1}
	w.finger_counts_confirmed = false
	w.revision += 1
	return ""
}

rig_wizard_set_profile :: proc(w: ^Rig_Wizard, profile: ^Rig_Profile) -> string {
	if e := rig_profile_validate(profile); e != "" {
		return e
	}
	w.profile = profile
	wizard_invalidate(w)
	return ""
}

// Wizard.Reset: detection again with a requested rest pose.
rig_wizard_reset :: proc(w: ^Rig_Wizard, pose: Rig_Character_Pose = .Auto, allocator := context.allocator) -> string {
	if w.character == nil {
		return "No character loaded."
	}
	if w.creature != .None {
		return rig_creature_detect(w, w.character, w.creature, allocator)
	}
	previous := rig_progress_enter(w.progress)
	defer rig_progress_leave(previous)
	exact := rig_exact_enter(w.exact)
	defer rig_exact_leave(exact)
	rig_progress_stage(.Body)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	anatomy, error := rig_body_detector_detect(w.character, pose, nil, allocator, w.anatomy.source)
	if rig_cancelled() {
		return RIG_CANCELLED
	}
	if error != "" {
		return error
	}
	w.anatomy = anatomy
	w.requested_pose = pose
	w.rig = nil
	w.centerline_changed = false
	w.step = .Centerline
	w.revision += 1
	return ""
}

rig_wizard_correct :: proc(w: ^Rig_Wizard, role: string, position: [3]f32) -> string {
	if w.anatomy == nil {
		return "Import a character first."
	}
	if !rig_finite(position) {
		return "Invalid landmark position."
	}
	if w.creature != .None {
		i := rig_landmark_index(w.anatomy.points[:], role)
		if i < 0 {
			return "Unknown joint."
		}
		p := &w.anatomy.points[i]
		p.position, p.corrected, p.confidence = position, true, 1
	} else if !rig_anatomy_correct(w.anatomy, role, position) {
		return "Unknown landmark."
	}
	wizard_invalidate(w)
	return ""
}

rig_wizard_correct_centerline :: proc(w: ^Rig_Wizard, x: f32) -> string {
	if w.step != .Centerline || w.anatomy == nil {
		return "Open the centerline step first."
	}
	if !rig_finite_f(x) {
		return "Invalid centerline position."
	}
	w.anatomy.symmetry_plane_x = x
	w.anatomy.centerline_corrected = true
	w.centerline_changed = true
	w.rig = nil
	w.revision += 1
	return ""
}

@(private = "file")
wizard_invalidate :: proc(w: ^Rig_Wizard) {
	w.rig = nil
	if w.step == .Generating || w.step == .Validation || w.step == .Finish {
		w.step = .Body
	}
	w.revision += 1
}

// Wizard.Continue: the next step's work. A cancelled step leaves the step
// where it was and returns RIG_CANCELLED; its partial work is undefined, so
// background work runs it on a copy (rig_wizard_copy_for_continuation).
rig_wizard_continue :: proc(w: ^Rig_Wizard, allocator := context.allocator) -> string {
	if w.character == nil || w.anatomy == nil {
		return "Import a character first."
	}
	previous := rig_progress_enter(w.progress)
	defer rig_progress_leave(previous)
	exact := rig_exact_enter(w.exact)
	defer rig_exact_leave(exact)
	if rig_cancelled() {
		return RIG_CANCELLED
	}
	if w.creature != .None {
		if w.step != .Body {
			return "Look at the bones before you go on."
		}
		return creature_generate(w, allocator)
	}
	switch w.step {
	case .Centerline:
		if w.centerline_changed {
			rig_progress_stage(.Body)
			runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
			fitted, error := rig_body_detector_detect(w.character, w.requested_pose, w.anatomy.symmetry_plane_x, allocator, w.anatomy.source)
			if rig_cancelled() {
				return RIG_CANCELLED
			}
			if error != "" {
				return error
			}
			fitted.centerline_corrected = true
			for p in w.anatomy.points {
				if p.corrected {
					// Restore dependent landmarks (spine, palm) as a drag
					// would. Finger points do not exist yet on a new fit.
					if w.exact || !rig_anatomy_correct(fitted, p.role, p.position) {
						rig_anatomy_put(fitted, p)
					}
				}
			}
			w.anatomy = fitted
			w.centerline_changed = false
		}
		w.step = .Body
	case .Body:
		rig_wizard_detect_hand(w, .L)
		if rig_cancelled() {
			return RIG_CANCELLED
		}
		w.step = .Left_Hand
	case .Left_Hand:
		rig_wizard_detect_hand(w, .R)
		if rig_cancelled() {
			return RIG_CANCELLED
		}
		w.step = .Right_Hand
	case .Right_Hand:
		w.step = .Generating
		// A dense character is detected on its own mesh, whose vertices the
		// detectors' statistics expect evenly spread, and rigged on its
		// proxy (rig_proxy.odin), except on the library's exact path.
		// A skinned file keeps its artist's weights on the profile's
		// skeleton (rig_extras.odin): nothing to solve.
		kept := w.exact ? nil : rig_extras_of(w.character)
		if kept != nil && kept.skinned && !w.new_skin {
			context.allocator = allocator
			created, error := rig_skeleton_solver_create(w.anatomy, w.profile, allocator)
			if error != "" {
				w.step = .Right_Hand
				return error
			}
			w.rig = rig_extras_finish(kept, created, w.drop_extras)
			w.step = .Finish
			break
		}
		// For new weights its tail, hair or skirt bones still keep the
		// skin they came with: the fit sees the character without it.
		whole := w.character
		anatomy := w.anatomy
		if fit := kept != nil ? rig_extras_fit(kept) : nil; fit != nil {
			whole = fit
			anatomy = rig_anatomy_copy(w.anatomy, allocator)
			anatomy.source = kept.source
		} else {
			kept = nil
		}
		proxy := w.exact ? nil : rig_proxy_of(whole)
		subject := proxy != nil ? proxy.character : whole
		if proxy != nil {
			// The full mesh's detection caches (its welded surfaces and
			// visibility) are rebuilt if detection runs again: the index
			// starts over bare before the proxy is rigged.
			rig_sections_register(w.character)
			if kept != nil {
				rig_sections_register(whole)
			}
		}
		// A proxy's rig is only needed until its weights reach the dense
		// mesh: it is fitted on a heap of its own, freed after the transfer.
		scratch: Rig_Scratch
		fit_allocator := allocator
		if proxy != nil {
			fit_allocator = rig_scratch_open(&scratch)
		}
		rig, error := rig_skeleton_solver_fit(subject, anatomy, w.profile, fit_allocator)
		// Off the library's path: a face left on the torso is tried once
		// more with Neck at the narrowest part of the neck (rig_neck.odin).
		authored := anatomy.source != nil && anatomy.source.head_share != nil
		if error == "" && !w.exact && !authored && !rig_cancelled() && head_bleeds_in(rig.report) {
			if raised, rise, moved := rig_neck_raised(whole, anatomy, allocator); moved {
				retry, retry_error := rig_skeleton_solver_fit(subject, raised, w.profile, fit_allocator)
				if retry_error == "" && !rig_cancelled() && rig_report_passed(retry.report) {
					context.allocator = fit_allocator
					add_issue(&retry.report, "neck-raised", fmt.aprintf("Neck was moved up %.1f cm to the narrowest part of the neck, so the face follows the head.", rise), false, "Neck")
					rig = retry
				}
			}
		}
		if proxy != nil {
			context.allocator = allocator
			if error == "" && !rig_cancelled() {
				rig = rig_proxy_finish(proxy, rig)
			}
			error = strings.clone(error)
			rig_scratch_close(&scratch)
		} else if authored && error == "" && !rig_cancelled() {
			context.allocator = allocator
			rig_finish_source_head(whole, rig)
		}
		if !w.exact && error == "" && !rig_cancelled() && rig_report_passed(rig.report) {
			context.allocator = allocator
			refine_limb_weights(whole, rig)
			if w.joint_volume && !rig_cancelled() {
				if changed := fit_joint_volume(whole, rig); changed > 0 {
					add_issue(&rig.report, "joint-volume", fmt.aprintf("s&box's helper bones keep elbows and knees round at %d points. They work in a VMDL only.", changed), false)
				} else {
					add_issue(&rig.report, "joint-volume", "Elbows and knees have the usual skin. Rounder ones did not bend well here.", false)
				}
			}
		} else if w.joint_volume && error == "" && !rig_cancelled() {
			context.allocator = allocator
			add_issue(&rig.report, "joint-volume", "Round elbows and knees need a skin without errors. Move the points and make it again.", false)
		}
		if kept != nil && error == "" && !rig_cancelled() {
			context.allocator = allocator
			rig = rig_extras_finish(kept, rig, w.drop_extras)
			if rig.anatomy != nil {
				rig.anatomy.source = w.anatomy.source
			}
		}
		if rig_cancelled() {
			w.step = .Right_Hand
			return RIG_CANCELLED
		}
		if error != "" {
			w.step = .Right_Hand
			return error
		}
		w.rig = rig
		if rig.anatomy != nil {
			w.anatomy = rig.anatomy
		}
		w.step = rig_report_passed(rig.report) ? .Finish : .Validation
	case .Import, .Generating, .Validation, .Finish:
		return "Cannot continue from this step."
	}
	if w.rig != nil && !w.exact {
		context.allocator = allocator
		if source := w.anatomy.source; source != nil {
			if source.repair_warning != "" {
				add_issue(&w.rig.report, "source-review", source.repair_warning, false)
			}
		} else if w.character.has_existing_skin {
			add_issue(&w.rig.report, "source-review", RIG_SOURCE_UNVERIFIED_WARNING, false)
		}
	}
	w.revision += 1
	return ""
}

// Wizard.DetectHand: geometric detection, then the optional prior; the
// geometric points the prior moved are kept for the final comparison.
rig_wizard_detect_hand :: proc(w: ^Rig_Wizard, side: Rig_Side) {
	a := w.anatomy
	suffix := side == .L ? ".L" : ".R"
	for i := len(a.geometric_hand_points) - 1; i >= 0; i -= 1 {
		if strings.has_suffix(a.geometric_hand_points[i].role, suffix) {
			ordered_remove(&a.geometric_hand_points, i)
		}
	}
	rig_progress_stage(.Hands)
	a.hand_refinements[side] = nil
	{
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		if rig_hand_detector_detect(w.character, a, side, w.finger_counts[side]) {
			a.hand_refinements[side] = Rig_Hand_Refinement_Report{status = "Used the imported finger joints"}
			return
		}
	}
	if w.hand_refiner.refine == nil || rig_cancelled() {
		return
	}
	geometry := make([dynamic]Rig_Landmark, 0, 16, context.temp_allocator)
	for p in a.points {
		if rig_is_finger_role(p.role, side) {
			append(&geometry, p)
		}
	}
	a.hand_refinements[side] = w.hand_refiner.refine(w.hand_refiner.data, w.character, a, side)
	for point in geometry {
		refined, ok := rig_anatomy_find(a, point.role)
		if !point.corrected && ok && !refined.corrected && refined.position != point.position {
			rig_geometric_hand_point_put(a, point)
		}
	}
}

rig_wizard_back :: proc(w: ^Rig_Wizard) -> string {
	if w.creature != .None {
		if w.step != .Validation && w.step != .Finish {
			return "Cannot go back."
		}
		wizard_invalidate(w)
		return ""
	}
	#partial switch w.step {
	case .Body:
		w.step = .Centerline
	case .Left_Hand:
		w.step = .Body
	case .Right_Hand:
		w.step = .Left_Hand
	case .Validation, .Finish:
		w.step = .Right_Hand
	case:
		return "Cannot go back."
	}
	w.rig = nil
	w.revision += 1
	return ""
}

rig_wizard_restart :: proc(w: ^Rig_Wizard) {
	w.creature, w.creature_bones = .None, nil
	w.character = nil
	w.anatomy = nil
	w.rig = nil
	w.centerline_changed = false
	w.requested_pose = .Auto
	w.step = .Import
	w.finger_counts = {.L = -1, .R = -1}
	w.finger_counts_confirmed = false
	w.revision += 1
}
