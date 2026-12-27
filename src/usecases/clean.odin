package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:slice"
import "core:strings"

import "../domain"

// A character's movement out of the open movie made clean: feet that slide
// are pinned where they stand, and shaking is calmed. The editor writes
// moves.json and moves.f32 beside the character's skeleton.json (as
// send_write does), and shows clean.json and clean.f32.

Clean_Result :: struct {
	// How often a foot stands, and how far it slides while it does, in inches.
	steps:         int,
	slid, slides:  f32,
}

// feet and calm: 0 (left as they are) to 1.
clean_motion :: proc(s: Services, folder: string, feet, calm: f32, engine := "", allocator := context.allocator) -> (r: Clean_Result, error: string) {
	keep := allocator
	// The passes keep what they find out about a body until the last of them is
	// done; the temporary allocator is emptied between them.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return r, "There is not enough memory."
	}
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	_ = s.files.remove_all(join({folder, "clean.json"}, context.temp_allocator))
	target, target_error := send_target(s, folder, engine, meshes = false)
	if target_error != "" {
		return r, strings.clone(target_error, keep)
	}
	onto, onto_error := retarget_rig(target, retarget_presets(s, context.allocator))
	if onto_error != "" {
		return r, strings.clone(onto_error, keep)
	}
	clip, clip_error := moves_read(s, folder, target.skeleton)
	if clip_error != "" {
		return r, strings.clone(clip_error, keep)
	}
	if calm > 0 {
		calm_clip(&clip, min(calm, 1), target.skeleton)
	}
	if feet > 0 {
		came := clip
		came.translations = slice.clone(clip.translations)
		came.rotations = slice.clone(clip.rotations)
		job := domain.Retarget_Job {
			source          = target.skeleton,
			source_clip     = came,
			source_profile  = onto.profile,
			source_standing = target.standing,
			target          = target.skeleton,
			target_profile  = onto.profile,
			target_standing = target.standing,
			options         = domain.DEFAULT_RETARGET_OPTIONS,
		}
		// Half is how the Retargeter does it; more also takes feet that slide fast for standing ones.
		more := math.pow(f32(3), (min(feet, 1) - .5) * 2)
		job.options.contacts.toe_speed_scale *= more
		job.options.contacts.heel_speed *= more
		// The ground of a movie stands still, and may have stairs.
		job.options.contacts.treadmill = max(f32)
		job.options.contacts.uneven, job.options.contacts.uneven_held = true, .25
		job.options.contacts.plant, job.options.contacts.keep_above = false, false
		report: domain.Retarget_Report
		domain.foot_contacts_pass(&job, &clip, &report)
		// It is measured in millimetres.
		r = {report.foot_contacts.contacts, report.foot_contacts.slide_before / 25.4, report.foot_contacts.slide_after / 25.4}
	}
	return r, strings.clone(send_write(s, folder, "clean", feet > 0 ? clean_line(r) : "", target.skeleton, clip), keep)
}

// Every bone smoothed over time, where it only trembles: a movement that goes
// further than shaking does is left as sharp as it is.
@(private = "file")
calm_clip :: proc(clip: ^domain.Clip, amount: f32, skeleton: domain.Skeleton) {
	n, frames := clip.bone_count, clip.frames
	sigma := (.015 + .085 * amount) * clip.fps
	around := .12 * clip.fps
	low, high := math.to_radians(f32(1 + 3 * amount)), math.to_radians(f32(4 + 8 * amount))
	unit := skeleton.unit_meters > 0 ? skeleton.unit_meters / .0254 : 1
	at := make([]quaternion128, frames)
	pos := make([][3]f32, frames)
	even := make([]quaternion128, frames)
	flat := make([][3]f32, frames)
	off := make([]f32, frames)
	far := make([]f32, frames)
	reach := int(math.ceil(sigma * 3))
	wide := int(math.ceil(around * 3))
	for b in 0 ..< n {
		for f in 0 ..< frames {
			at[f], pos[f] = clip.rotations[f * n + b], clip.translations[f * n + b]
		}
		for f in 0 ..< frames {
			q: [4]f32
			p: [3]f32
			total: f32
			for k in f - reach ..= f + reach {
				// Past an end it goes on as it came, so the ends stay where they are.
				end := k < 0 ? 0 : frames - 1
				i := k < 0 ? -k : k >= frames ? 2 * (frames - 1) - k : k
				i = clamp(i, 0, frames - 1)
				turn, place := at[i], pos[i]
				if k < 0 || k >= frames {
					turn, place = at[end] * conj(turn) * at[end], 2 * pos[end] - place
				}
				w := math.exp(-.5 * f32((k - f) * (k - f)) / (sigma * sigma))
				v := [4]f32{turn.x, turn.y, turn.z, turn.w}
				if linalg.dot(v, [4]f32{at[f].x, at[f].y, at[f].z, at[f].w}) < 0 {
					v = -v
				}
				q += v * w
				p += place * w
				total += w
			}
			q = linalg.normalize(q)
			even[f] = quaternion(x = q.x, y = q.y, z = q.z, w = q.w)
			flat[f] = p / total
			// A turn, or for a bone that moves a way of so many inches.
			d := linalg.angle_between(even[f], at[f])
			off[f] = max(d, linalg.length(flat[f] - pos[f]) * unit * math.to_radians(f32(4)))
		}
		for f in 0 ..< frames {
			sum, total: f32
			for k in max(0, f - wide) ..= min(frames - 1, f + wide) {
				w := math.exp(-.5 * f32((k - f) * (k - f)) / (around * around))
				sum += off[k] * off[k] * w
				total += w
			}
			far[f] = math.sqrt(sum / total)
		}
		for f in 0 ..< frames {
			w := 1 - math.smoothstep(low, high, far[f])
			clip.rotations[f * n + b] = linalg.quaternion_slerp(at[f], even[f], w)
			clip.translations[f * n + b] = linalg.lerp(pos[f], flat[f], w)
		}
	}
}

// What the editor says about it.
clean_line :: proc(r: Clean_Result) -> string {
	if r.steps == 0 {
		return "No foot stands still long enough to be held."
	}
	return fmt.tprintf("Feet slid %.1f inches in a step, now %.1f.", r.slid, r.slides)
}
