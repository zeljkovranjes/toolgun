package domain

import "base:runtime"
import "core:mem/virtual"

// The retargeting pipeline: one source clip carried onto a target skeleton by
// an ordered list of passes, each correcting the target clip in place.
//
//   1. Baseline        rest alignment, world-space rotation deltas, spine
//                      spread, twist bones, root motion (retarget_baseline.odin)
//   2. Foot_Contacts   planted feet pinned, legs re-solved (step 2)
//   3. Contacts        sphere proxies and contact terms (steps 3-4)
//   4. Penetration     limb-torso penetration post-pass (step 5): the sphere
//                      proxies' (retarget_penetration.odin) or Retarget
//                      Guard's (retarget_guard_pass.odin), as
//                      Retarget_Options.penetration_method picks
//   5. Final_Check     per-frame verification, never changes the clip
//
// For rigs with different limb slots, Patch_Match (step 6) takes Contacts'
// place and runs right after the baseline: it rebuilds the whole clip from the
// target's examples, so the foot contacts are pinned on what it makes.
//
// A pass not built yet has no proc in RETARGET_PASSES and is skipped.

Retarget_Pass :: enum u8 {
	Baseline,
	// Limb reach (after toyxyz-blender-retargeter), off by default
	// (retarget_reach.odin).
	Reach,
	// Egocentric mapping of the arms' surface relations (step 1c, after
	// Molla et al. 2018; retarget_egocentric.odin), off by default.
	Egocentric,
	Foot_Contacts,
	Contacts,
	Patch_Match,
	Penetration,
	Final_Check,
}

// Corrects clip (local poses on job.target, job.source_clip's frames and fps)
// in place, adding what it found to report.
Retarget_Pass_Proc :: #type proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report)

// Each pass's proc; a pass not built yet has none.
RETARGET_PASSES := #partial [Retarget_Pass]Retarget_Pass_Proc {
	.Baseline      = baseline_pass,
	.Reach         = reach_pass,
	.Egocentric    = egocentric_pass,
	.Foot_Contacts = foot_contacts_round_pass,
	.Patch_Match   = patch_match_pass,
	.Contacts      = contacts_pass,
	.Penetration   = penetration_step,
	.Final_Check   = final_check_pass,
}

// Supplies the target's starting motion instead of the baseline: a pretrained
// skeleton-agnostic model (it assumes a T pose and ignores the mesh), so the
// passes after the baseline still run on what it gives. start writes every
// frame of clip (target bone count, the source clip's frames) and returns
// false when it cannot, for the baseline to run instead.
Pose_Provider :: struct {
	data:  rawptr,
	start: proc(data: rawptr, job: ^Retarget_Job, clip: ^Clip) -> bool,
}

// Every threshold and weight of every pass. Each pass adds its own block.
Retarget_Options :: struct {
	passes:   bit_set[Retarget_Pass],
	// Mends a clip that goes onto its own body too (foot contacts, contacts
	// and penetration); otherwise it is copied (retarget_own.odin).
	mend_own: bool,
	// Patch matching (step 6) in place of Contacts, for different limb slots.
	patch:    bool,
	baseline: Baseline_Options,
	provider: Pose_Provider,
	contacts: Foot_Contact_Options,
	patch_match: Patch_Options,
	// Steps 3-5 and the final check: the fitted bodies, the sphere proxies
	// and sensors, the contact terms, the post-pass and the check.
	body:        Body_Options,
	proxies:     Proxy_Options,
	terms:       Term_Options,
	penetration: Penetration_Options,
	// Which step 5 runs, and Retarget Guard's options for it.
	penetration_method: Penetration_Method,
	guard:       Guard_Options,
	check:       Check_Options,
	// The source's own contacts, kept on the target (step 5, the check).
	source_contacts: Source_Contact_Options,
	// Limb reach: travel, ankle and wrist reach, floor markers, strength.
	reach:       Reach_Options,
	egocentric:  Egocentric_Options,
	// A support hand held on its place (a two-handed weapon's), before the
	// final check; off unless enabled.
	support:     Support_Hand_Options,
}

DEFAULT_RETARGET_OPTIONS :: Retarget_Options {
	passes   = {.Baseline, .Foot_Contacts, .Contacts, .Patch_Match, .Penetration, .Final_Check},
	baseline = DEFAULT_BASELINE,
	contacts = DEFAULT_FOOT_CONTACTS,
	patch_match = PATCH_DEFAULTS,
	body        = DEFAULT_BODY,
	proxies     = DEFAULT_PROXIES,
	terms       = DEFAULT_TERMS,
	penetration = DEFAULT_PENETRATION,
	penetration_method = .Legacy,
	guard       = DEFAULT_GUARD,
	check       = DEFAULT_CHECK,
	source_contacts = DEFAULT_SOURCE_CONTACTS,
	reach       = DEFAULT_REACH,
	egocentric  = DEFAULT_EGOCENTRIC,
}

// One source clip and the two rigs it goes between, with what the passes share.
Retarget_Job :: struct {
	source:          Skeleton,
	target:          Skeleton,
	// Each rig posed in a standing frame when its rest does not stand (bones
	// nil otherwise), as Retarget_Source.standing.
	source_standing: Skeleton,
	target_standing: Skeleton,
	source_mapping:  Bone_Mapping,
	target_mapping:  Bone_Mapping,
	source_profile:  Body_Profile,
	target_profile:  Body_Profile,
	// Skinned meshes in each skeleton's rest pose and model space; the
	// source's may be empty (a BVH).
	source_meshes:   []Mesh,
	target_meshes:   []Mesh,
	// The target's twist bones (its preset's, or found by name).
	target_twists:   []Twist_Target,
	// Local poses on source.
	source_clip:     Clip,
	// Where each rig's fitted collision body is kept between clips (steps
	// 3-5 and the check); nil fits them for this job alone.
	source_bodies:   ^Body_Cache,
	target_bodies:   ^Body_Cache,
	// Clips on target to rebuild the motion from (step 6).
	examples:        []Clip,
	options:         Retarget_Options,
	// While retarget_run runs: what the passes share, kept in scratch (the
	// source's contacts, found by the first pass that needs them). Passes
	// run on their own find them each time.
	scratch:         runtime.Allocator,
	source_contacts: Maybe(Source_Contacts),
	// Where the report keeps per-frame flags. Defaults to the clip's
	// allocator unless the report needs to outlive the clip.
	allocator:       runtime.Allocator,
	// How hard step 2 holds each foot on each frame, for step 5 to leave
	// planted feet where they are (empty when step 2 did not run).
	planted_feet:    Planted_Feet,
}

// A twist bone of the target and the limb role whose twist it shares.
Twist_Target :: struct {
	bone: int,
	role: Role,
}

// What the passes found. Each pass adds its own fields.
Retarget_Report :: struct {
	passes_run: bit_set[Retarget_Pass],
	// Set when the pose provider gave the starting motion.
	provided:   bool,
	// The clip went onto its own body and was copied.
	copied:     bool,
	baseline:   Baseline_Report,
	foot_contacts: Foot_Report,
	patch_match: Patch_Report,
	proxies:     Proxy_Report,
	terms:       Term_Report,
	penetration: Penetration_Pass_Report,
	guard:       Guard_Report,
	// The check on the clip as it came to steps 3-5, and on the result.
	check_before: Penetration_Report,
	check:        Penetration_Report,
	// How the result keeps the source's contacts.
	contacts:     Source_Contact_Report,
	reach:        Reach_Report,
	egocentric:   Egocentric_Report,
	support:      Support_Hand_Report,
}

// The pass order: with options.patch, Patch_Match in place of Contacts and
// before the foot contacts. Limb reach follows the baseline.
retarget_pass_order :: proc(options: Retarget_Options) -> [7]Retarget_Pass {
	if options.patch {
		return {.Baseline, .Reach, .Egocentric, .Patch_Match, .Foot_Contacts, .Penetration, .Final_Check}
	}
	return {.Baseline, .Reach, .Egocentric, .Foot_Contacts, .Contacts, .Penetration, .Final_Check}
}

// Carries job.source_clip onto job.target through every enabled pass, in order.
// The clip's arrays come from allocator; the passes' scratch from the temp one.
retarget_run :: proc(job: ^Retarget_Job, allocator := context.allocator) -> (clip: Clip, report: Retarget_Report) {
	clip = clip_for(job.target, job.source_clip, allocator)
	saved_allocator := job.allocator
	if saved_allocator.procedure == nil {
		job.allocator = allocator
	}
	shared: virtual.Arena
	if virtual.arena_init_growing(&shared) == nil {
		job.scratch = virtual.arena_allocator(&shared)
	}
	defer {
		job.scratch = {}
		job.allocator = saved_allocator
		job.source_contacts = nil
		job.planted_feet = {}
		virtual.arena_destroy(&shared)
	}
	report.copied = !job.options.patch && !job.options.mend_own && job.options.provider.start == nil && on_own_body(job)
	clip.copied = report.copied
	held := false
	for pass in retarget_pass_order(job.options) {
		if pass not_in job.options.passes {
			continue
		}
		if report.copied && pass in (bit_set[Retarget_Pass]{.Foot_Contacts, .Contacts, .Penetration}) {
			continue
		}
		// Under Retarget Guard steps 3-4 add nothing it keeps (they put
		// limbs into the body it then cannot take out): they are skipped.
		if pass == .Contacts && job.options.penetration_method == .Guard && .Penetration in job.options.passes {
			continue
		}
		if pass == .Baseline && job.options.provider.start != nil && job.options.provider.start(job.options.provider.data, job, &clip) {
			report.provided = true
			report.passes_run += {pass}
			continue
		}
		if pass == .Final_Check && (job.options.support.enabled || len(job.options.support.clear.points) > 0) {
			report.support = hold_support_hand(job.target, job.target_mapping, job.target_profile, &clip, job.options.support)
			held = true
		}
		if run := RETARGET_PASSES[pass]; run != nil {
			run(job, &clip, &report)
			report.passes_run += {pass}
		}
	}
	if !held && (job.options.support.enabled || len(job.options.support.clear.points) > 0) {
		report.support = hold_support_hand(job.target, job.target_mapping, job.target_profile, &clip, job.options.support)
	}
	return
}

// An empty clip on skeleton with another clip's name, frames and fps, every
// bone at rest.
clip_for :: proc(skeleton: Skeleton, like: Clip, allocator := context.allocator) -> Clip {
	n := len(skeleton.bones)
	total := like.frames * n
	clip := Clip {
		name         = like.name,
		fps          = like.fps,
		frames       = like.frames,
		bone_count   = n,
		translations = make([][3]f32, total, allocator),
		rotations    = make([]quaternion128, total, allocator),
		scales       = make([][3]f32, total, allocator),
	}
	for f in 0 ..< like.frames {
		for bone, i in skeleton.bones {
			clip.translations[f * n + i] = bone.rest.translation
			clip.rotations[f * n + i] = bone.rest.rotation
			clip.scales[f * n + i] = bone.rest.scale
		}
	}
	return clip
}
