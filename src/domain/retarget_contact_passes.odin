package domain

import "base:runtime"

// Steps 3-5 and the final check as the pipeline runs them. Each takes the
// rigs' fitted bodies from their caches (fitting them on first use; in the
// temp allocator when the job has none) and its scratch from the temp
// allocator, freed after.

// A flag per frame in the job's result allocator, for a check to keep; nil
// when the job has none (a pass run on its own).
@(private = "file")
frame_flags :: proc(job: ^Retarget_Job, frames: int) -> []bool {
	if job.allocator.procedure == nil {
		return nil
	}
	return make([]bool, frames, job.allocator)
}

// Steps 3 (sphere proxies and sensors) then 4 (contact terms), the turns
// they add made continuous over frames together.
contacts_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	setup, ok := contact_setup(job, job.options.body, context.temp_allocator)
	if !ok {
		return
	}
	context.allocator = context.temp_allocator
	report.check_before = penetration_check(setup.target, clip^, job.options.check, frame_flags(job, clip.frames), setup.contacts.hands)
	loop := plays_round(setup.target.skeleton, clip^)
	bones, before := limb_turns(setup.target, clip^)
	report.proxies = retarget_proxies(&setup, job.source_clip, clip, job.options.proxies)
	report.terms = retarget_terms(&setup, job.source_clip, clip, job.options.terms)
	correction_continuity(clip, bones, before, job.options.proxies.smooth * max(clip.fps, 1) / 30, loop)
}

// Step 5.
penetration_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	setup, ok := contact_setup(job, job.options.body, context.temp_allocator)
	if !ok {
		return
	}
	context.allocator = context.temp_allocator
	if .Contacts not_in report.passes_run {
		report.check_before = penetration_check(setup.target, clip^, job.options.check, frame_flags(job, clip.frames), setup.contacts.hands)
	}
	report.penetration = retarget_penetration(&setup, clip, job.options.penetration, job.options.check, job.options.source_contacts)
}

// The zero-penetration check on the result, and how it keeps the source's
// contacts; never changes the clip.
final_check_pass :: proc(job: ^Retarget_Job, clip: ^Clip, report: ^Retarget_Report) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if len(job.target_profile.trunk) == 0 {
		return
	}
	context.allocator = context.temp_allocator
	setup, ok := contact_setup(job, job.options.body, context.temp_allocator)
	if !ok {
		options := job.options.body
		body := body_cached(job.target_bodies, job.target, job.target_profile, job.target_meshes, options, limb_sphere_count(job.target_profile, options))
		report.check = penetration_check(body, clip^, job.options.check, frame_flags(job, clip.frames))
		return
	}
	report.check = penetration_check(setup.target, clip^, job.options.check, frame_flags(job, clip.frames), setup.contacts.hands)
	report.contacts = source_contact_check(setup.target, clip^, setup.contacts, job.options.source_contacts, setup.threads)
}
