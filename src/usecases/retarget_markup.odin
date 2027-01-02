// Clip markup for a model's clips, as s&box's stock clips carry it: a
// footstep event where each foot comes down (from step 2's contacts,
// detected on the clip as written) and, for an AnimGraph2 clip, the
// foot-down markers clips of different lengths sync on.
package usecases

import "core:strings"

import "../domain"
import "../formats/vmdl"

// What marking a model's clips needs, read once: how its rig maps and its
// body plan, and its attachments.
Clip_Markup :: struct {
	skeleton:    domain.Skeleton,
	standing:    domain.Skeleton,
	mapping:     domain.Bone_Mapping,
	profile:     domain.Body_Profile,
	attachments: []string,
}

clip_markup_for :: proc(target: Retarget_Source, presets: []domain.Preset, allocator := context.allocator) -> (m: Clip_Markup) {
	m.skeleton = target.skeleton
	m.standing = target.standing
	m.mapping, _ = domain.detect_mapping(target.skeleton, presets)
	m.profile = retarget_profile(target, m.mapping, allocator)
	m.attachments = target.attachments
	return
}

// The hips: the bone the motion is extracted from; -1 for none.
clip_markup_hips :: proc(m: ^Clip_Markup) -> int {
	if hips := m.mapping.bones[.Hips]; hips >= 0 {
		return hips
	}
	if len(m.profile.trunk) > 0 && len(m.profile.trunk[0].bones) > 0 {
		return m.profile.trunk[0].bones[0]
	}
	return -1
}

// A clip's footstep events (none when options turn them off) and, for a
// biped, its foot-down markers. Each sounds at the model's foot_L or
// foot_R attachment when it has one; an animal's carries its leg's slot. known
// is when the feet come down, where that need not be found.
clip_events :: proc(m: ^Clip_Markup, clip: domain.Clip, options: domain.Foot_Contact_Options, allocator := context.allocator, known: []domain.Footstep_Event = nil) -> (footsteps: []vmdl.Footstep, phases: []vmdl.Foot_Phase) {
	if !options.footsteps || domain.leg_count(m.profile) == 0 || clip.frames < 2 {
		return
	}
	events := known
	if events == nil {
		contacts := domain.detect_foot_contacts(m.skeleton, clip, m.profile, options, m.standing, context.temp_allocator)
		events = domain.footstep_events(contacts, context.temp_allocator)
	}
	biped := m.profile.kind == .Humanoid || domain.leg_count(m.profile) == 2
	footsteps = make([]vmdl.Footstep, len(events), allocator)
	phase_list := make([dynamic]vmdl.Foot_Phase, allocator)
	for e, i in events {
		footsteps[i] = {
			frame      = f32(e.frame),
			foot       = e.side,
			volume     = options.footstep_volume,
			attachment = foot_attachment(m.attachments, e.side, biped),
		}
		if !biped {
			footsteps[i].leg = strings.clone(e.slot, allocator)
			continue
		}
		append(&phase_list, vmdl.Foot_Phase{f32(e.frame), e.side == 0 ? .Left_Foot_Down : .Right_Foot_Down})
	}
	return footsteps, phase_list[:]
}

// The model's attachment for a biped's left (side 0) or right foot, as the
// Citizen names them (foot_L, foot_R); "" for none: the event sounds at the
// model's origin.
@(private = "file")
foot_attachment :: proc(attachments: []string, side: int, biped: bool) -> string {
	if !biped {
		return ""
	}
	want := side == 0 ? "foot_l" : "foot_r"
	for a in attachments {
		if strings.equal_fold(a, want) {
			return a
		}
	}
	return ""
}
