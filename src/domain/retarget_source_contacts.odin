package domain

import "base:runtime"
import "core:math/linalg"
import "../formats/model"

// Contacts the source has: a forearm or hand touching another part (the
// other hand in a clap, the hip with hands on hips, the chest with arms
// folded). They are goals on the target, not penetrations: step 5 keeps the
// two surfaces touching (pressed in no deeper than the check allows, apart by
// no more than a gap) and the final check measures how far apart they end.
// Found on the source's fitted body; paired with the target's by part and by
// link from where the limb leaves the body.

Source_Contact_Options :: struct {
	// Fractions of the source's height: surfaces this near touch (a full
	// goal), and a goal fades out to none this far apart.
	touch:   f32,
	release: f32,
	// The farthest apart (metres) a touching pair may end on the target
	// before the final check counts it lost.
	keep:    f32,
	// A fraction of the source's height: a contact this near where a thigh
	// joins the hips is on the hips.
	crease:  f32,
	// Frames in a row a pair must touch at full weight for the final check
	// to count it as an intended contact; shorter touches (a swinging hand
	// brushing a thigh) are brushes, reported apart and never lost.
	sustain: int,
}

DEFAULT_SOURCE_CONTACTS :: Source_Contact_Options {
	touch   = 0.004,
	release = 0.03,
	keep    = 0.01,
	crease  = 0.15,
	sustain = 12,
}

// On frame, the target's segment a (a forearm or hand) is to touch its part
// b, or part also when that is not -1 (where a thigh joins the hips, either
// is the hip), fully at weight 1.
Source_Contact :: struct {
	frame:  i32,
	a:      i32,
	b:      i32,
	also:   i32,
	weight: f32,
}

// The source's contacts on the target, frame by frame: contacts[start[f]:
// start[f + 1]] are frame f's.
Source_Contacts :: struct {
	contacts: []Source_Contact,
	start:    []i32,
	// Frame-major per target part: how strongly a hand rests at its side.
	hands:    []f32,
}

Source_Contact_Report :: struct {
	// Frame and pair goals at full weight held for options.sustain frames,
	// the frames with any goal, and those whose surfaces end farther apart
	// than keep.
	contacts:    int,
	frames:      int,
	lost:        int,
	// Shorter touches at full weight, and those ending apart.
	brushes:      int,
	brushes_open: int,
	// The widest gap at full weight (metres; negative when every pair is
	// pressed in), its frame and the slots of the two parts.
	worst_gap:   f32,
	worst_frame: int,
	worst_part:  string,
	worst_other: string,
}

// A target segment a source contact may hold: an arm's forearm or hand.
@(private = "file")
contact_segment :: proc(body: Contact_Body, s: int) -> bool {
	seg := body.segments[s]
	chain := body.parts[seg.part]
	return seg.part > 0 && chain.role == .Arm && seg.link > chain.attach_link
}

// Measure the uncorrected motion: a hand swinging past a thigh, or reaching
// across the body, isn't resting on that side. Work in the hips' frame so
// walking or turning with the hands down doesn't count as an arm swing.
@(private)
resting_hands :: proc(setup: ^Contact_Setup, clip: Clip, allocator: runtime.Allocator) -> []f32 {
	body := &setup.source
	parts := len(setup.pairs)
	frames := clip.frames
	if frames == 0 {
		return nil
	}
	world := setup.source_pose.world
	hands: []f32
	previous := make([][3]f32, parts, context.temp_allocator)
	for f in 0 ..< frames {
		global_pose(body.skeleton, clip, f, world)
		turn := conj(body_turn(body^, world))
		for q, p in setup.pairs {
			if q <= 0 {
				continue
			}
			chain := &body.parts[q]
			if chain.role != .Arm || len(chain.bones) <= chain.attach_link + 2 {
				continue
			}
			if hands == nil {
				hands = make([]f32, frames * parts, allocator)
			}
			shoulder := world[chain.bones[chain.attach_link]].translation
			elbow := world[chain.bones[chain.attach_link + 1]].translation
			wrist := world[chain.bones[chain.attach_link + 2]].translation
			forearm := model.rotate(turn, elbow - wrist)
			pos := model.rotate(turn, wrist - world[body.root].translation) / body.height
			down := linalg.dot(unit_or(forearm, {}), body.up)
			left := linalg.dot(model.rotate(turn, shoulder - world[body.root].translation), body.left) > 0
			side := linalg.dot(pos, body.left) * (left ? 1 : -1) - abs(linalg.dot(pos, body.forward))
			speed := f > 0 ? linalg.length(pos - previous[p]) * clip.fps : 0
			previous[p] = pos
			// Ease from a hanging forearm to a lifted one (15 to 30
			// degrees), or from a resting wrist to one moving past.
			w := min(clamp((down - 0.866) / 0.1, 0, 1), clamp(side / 0.04, 0, 1), clamp((0.15 - speed) / 0.1, 0, 1))
			hands[f * parts + p] = w * w * (3 - 2 * w)
		}
		if hands == nil {
			return nil
		}
	}
	// A hand holding the other arm is a coupled contact, even when the
	// forearm happens to point down. Leave both arms to the contact solve.
	for c in setup.contacts.contacts {
		if setup.target.parts[c.b].role == .Arm {
			i := int(c.frame) * parts
			hands[i + setup.target.segments[c.a].part] = 0
			hands[i + int(c.b)] = 0
		}
	}
	// Ease the release over the neighbouring frames: a swing pauses
	// momentarily at each end, but that isn't a resting hand either.
	loop := plays_round(body.skeleton, clip)
	release := make([]f32, frames, context.temp_allocator)
	for arm, p in setup.target.parts {
		if arm.role != .Arm {
			continue
		}
		for &r, f in release {
			r = 1 - hands[f * parts + p]
		}
		peak_ease(release, max(1, int(clip.fps * 0.15)), context.temp_allocator, loop)
		for r, f in release {
			hands[f * parts + p] = 1 - r
		}
	}
	return hands
}

// Finds the source's contacts over every frame of source_clip, as goals on
// setup's target.
source_contacts :: proc(setup: ^Contact_Setup, source_clip: Clip, frames: int, options: Source_Contact_Options, allocator := context.allocator) -> (found: Source_Contacts) {
	source, target := &setup.source, &setup.target
	found.start = make([]i32, frames + 1, allocator)
	list := make([dynamic]Source_Contact, 0, 64, allocator)
	// The target part for each source part, and the target segment for
	// each source segment.
	back := make([]int, len(source.parts), context.temp_allocator)
	for &b in back {
		b = -1
	}
	for q, p in setup.pairs {
		if q >= 0 {
			back[q] = p
		}
	}
	seg_of := make([]i32, len(source.segments), context.temp_allocator)
	for seg, s in source.segments {
		seg_of[s] = -1
		p := back[seg.part]
		if p <= 0 {
			continue
		}
		from, to := source.parts[seg.part], target.parts[p]
		link := clamp(to.attach_link + (seg.link - from.attach_link), 0, to.segment_count - 1)
		if t := to.first_segment + link; contact_segment(target^, t) {
			seg_of[s] = i32(t)
		}
	}
	if source_clip.frames == 0 || len(source.sample_rest) == 0 {
		return
	}
	// Each frame's contacts, found on the threads, then gathered in order.
	PER_FRAME :: 32
	Find_Work :: struct {
		setup:          ^Contact_Setup,
		clip:           ^Clip,
		back:           []int,
		seg_of:         []i32,
		touch, release: f32,
		// How near a thigh's joint a contact is on the hips instead.
		crease:         f32,
		poses:          []Body_Pose,
		hits:           [][dynamic]Body_Hit,
		found:          []Source_Contact,
		count:          []u8,
	}
	workers := parallel_workers(frames, setup.threads, 16)
	source_clip := source_clip
	w := Find_Work {
		setup   = setup,
		clip    = &source_clip,
		back    = back,
		seg_of  = seg_of,
		touch   = options.touch * source.height,
		release = max(options.release, options.touch * 1.01) * source.height,
		crease  = options.crease * source.height,
		poses   = make([]Body_Pose, workers + 1, context.temp_allocator),
		hits    = make([][dynamic]Body_Hit, workers + 1, context.temp_allocator),
		found   = make([]Source_Contact, frames * PER_FRAME, context.temp_allocator),
		count   = make([]u8, frames, context.temp_allocator),
	}
	for i in 0 ..= workers {
		w.poses[i] = body_pose_make(source^, context.temp_allocator)
	}
	parallel_for(frames, workers, &w, proc(data: rawptr, worker, f: int) {
		w := (^Find_Work)(data)
		source, target := &w.setup.source, &w.setup.target
		pose, hits := &w.poses[worker], &w.hits[worker]
		// Each worker's own, from its thread's allocator: they grow.
		if hits.allocator.procedure == nil {
			hits^ = make([dynamic]Body_Hit, 0, 1024, context.temp_allocator)
		}
		body_pose_frame(source^, w.clip^, min(f, w.clip.frames - 1), pose)
		clear(hits)
		body_contacts(source^, pose, w.release, -1, true, hits)
		found := w.found[f * PER_FRAME:][:PER_FRAME]
		n := 0
		for hit in hits {
			a := w.seg_of[source.bone_segment[source.sample_bone[hit.sample]]]
			b := w.back[hit.inside]
			if a < 0 || b < 0 || b == target.segments[a].part {
				continue
			}
			// Where a thigh joins the hips, either is the hip: a hand there
			// is on the hip, wherever each rig's thigh happens to begin.
			also: i32 = -1
			for leg, l in source.parts {
				if l == 0 || leg.role != .Leg || (hit.inside != 0 && int(hit.inside) != l) {
					continue
				}
				joint := pose.world[leg.bones[leg.attach_link]].translation
				if linalg.length(pose.samples[hit.sample] - joint) < w.crease {
					also = i32(w.back[hit.inside == 0 ? l : 0])
					break
				}
			}
			// The hips (part 0) first, the thigh as the other part.
			if also >= 0 && int(also) < b {
				b, also = int(also), i32(b)
			}
			known := false
			for &c in found[:n] {
				if c.a == a && c.b == i32(b) && c.also == also {
					c.weight = min(c.weight, -hit.depth)
					known = true
					break
				}
			}
			if !known && n < PER_FRAME {
				// The weight holds the distance until the end.
				found[n] = {i32(f), a, i32(b), also, -hit.depth}
				n += 1
			}
		}
		kept := 0
		for c in found[:n] {
			// Eased in and out (smoothstep) as the gap closes and opens, so
			// a contact never switches on between frames.
			x := clamp((c.weight - w.touch) / (w.release - w.touch), 0, 1)
			if weight := 1 - x * x * (3 - 2 * x); weight > 0 {
				found[kept] = c
				found[kept].weight = weight
				kept += 1
			}
		}
		w.count[f] = u8(kept)
	})
	for f in 0 ..< frames {
		found.start[f] = i32(len(list))
		append(&list, ..w.found[f * PER_FRAME:][:w.count[f]])
	}
	found.start[frames] = i32(len(list))
	found.contacts = list[:]
	return
}

// contact_gap for a source contact: to its part, or its other part when
// that is nearer, and the part it is.
contact_nearest :: proc(body: Contact_Body, pose: ^Body_Pose, c: Source_Contact, reach: f32) -> (gap: f32, sample: int, out: [3]f32, segment: int, part: int) {
	gap, sample, out, segment = contact_gap(body, pose, int(c.a), int(c.b), reach)
	part = int(c.b)
	if c.also >= 0 {
		if g, s, o, seg := contact_gap(body, pose, int(c.a), int(c.also), min(reach, gap)); g < gap {
			gap, sample, out, segment, part = g, s, o, seg, int(c.also)
		}
	}
	return
}

// How far a's samples come to part b's surface (negative: that deep inside),
// the nearest sample and the way out of b there, and b's segment there.
// Samples never tested against b are left out; gap is max(f32) when none is
// within reach.
contact_gap :: proc(body: Contact_Body, pose: ^Body_Pose, a, b: int, reach: f32) -> (gap: f32, sample: int, out: [3]f32, segment: int) {
	gap, sample, segment = max(f32), -1, -1
	seg := body.segments[a]
	if seg.sample_count == 0 {
		return
	}
	body_skin_segment(body, pose, a)
	bit := b < 64 ? u64(1) << u64(b) : 0
	chain := body.parts[b]
	for c in seg.first_cluster ..< seg.first_cluster + seg.cluster_count {
		center, radius := pose.cluster_center[c], pose.cluster_radius[c]
		for s in chain.first_segment ..< chain.first_segment + chain.segment_count {
			limit := min(gap, reach)
			bound := body.segments[s].bound * pose.scales[s] + limit + radius
			if linalg.length2(center - pose.centers[s]) > bound * bound {
				continue
			}
			if d, _ := segment_local(body, pose^, s, center, limit + radius); d == max(f32) {
				continue
			}
			for k in body.cluster_first[c] ..< body.cluster_first[c + 1] {
				if body.sample_skip[k] & bit != 0 {
					continue
				}
				if d, radial := segment_local(body, pose^, s, pose.samples[k], min(gap, reach)); d < gap {
					gap, sample, segment, out = d, int(k), s, radial
				}
			}
		}
	}
	if segment >= 0 {
		out = segment_outward(body, pose^, segment, out)
	}
	return
}

// How the target clip keeps the source's contacts, checked on threads.
source_contact_check :: proc(body: Contact_Body, clip: Clip, contacts: Source_Contacts, options: Source_Contact_Options, threads: int) -> (report: Source_Contact_Report) {
	report.worst_gap = -max(f32)
	report.worst_frame = -1
	unit := body.skeleton.unit_meters > 0 ? body.skeleton.unit_meters : INCH_METERS
	// Each contact's gap on the target (max(f32) for none within reach).
	Gap_Work :: struct {
		body:     ^Contact_Body,
		clip:     ^Clip,
		contacts: Source_Contacts,
		poses:    []Body_Pose,
		gaps:     []f32,
	}
	frames := min(clip.frames, len(contacts.start) - 1)
	workers := parallel_workers(frames, threads, 16)
	body, clip := body, clip
	w := Gap_Work {
		body     = &body,
		clip     = &clip,
		contacts = contacts,
		poses    = make([]Body_Pose, workers + 1, context.temp_allocator),
		gaps     = make([]f32, len(contacts.contacts), context.temp_allocator),
	}
	for i in 0 ..= workers {
		w.poses[i] = body_pose_make(body, context.temp_allocator)
	}
	parallel_for(frames, workers, &w, proc(data: rawptr, worker, f: int) {
		w := (^Gap_Work)(data)
		first, last := w.contacts.start[f], w.contacts.start[f + 1]
		if first == last {
			return
		}
		pose := &w.poses[worker]
		body_pose_frame(w.body^, w.clip^, f, pose)
		for c, i in w.contacts.contacts[first:last] {
			if c.weight >= 1 {
				w.gaps[int(first) + i], _, _, _, _ = contact_nearest(w.body^, pose, c, 0.1 * w.body.height)
			}
		}
	})
	reach := 0.1 * body.height
	sustained := contacts_sustained(contacts, frames, options.sustain)
	for f in 0 ..< frames {
		first, last := contacts.start[f], contacts.start[f + 1]
		if first == last {
			continue
		}
		report.frames += 1
		for c, i in contacts.contacts[first:last] {
			if c.weight < 1 {
				continue
			}
			gap := min(w.gaps[int(first) + i], reach)
			metres := gap * unit
			if !sustained[int(first) + i] {
				report.brushes += 1
				report.brushes_open += int(metres > options.keep)
				continue
			}
			report.contacts += 1
			if metres > options.keep {
				report.lost += 1
			}
			if metres > report.worst_gap {
				report.worst_gap, report.worst_frame = metres, f
				report.worst_part = body.parts[body.segments[c.a].part].slot
				report.worst_other = body.parts[c.b].slot
			}
		}
	}
	if report.contacts == 0 {
		report.worst_gap = 0
	}
	return
}

// Which full-weight contacts belong to a run of at least sustain frames in a
// row on which the same pair touches at full weight.
contacts_sustained :: proc(contacts: Source_Contacts, frames, sustain: int, allocator := context.temp_allocator) -> []bool {
	out := make([]bool, len(contacts.contacts), allocator)
	Key :: [3]i32
	// Each pair's current run: its last frame and the contacts in it.
	Run :: struct {
		last:  int,
		items: [dynamic]int,
	}
	runs := make(map[Key]Run, 16, context.temp_allocator)
	close_run :: proc(run: ^Run, sustain: int, out: []bool) {
		if len(run.items) >= sustain {
			for i in run.items {
				out[i] = true
			}
		}
		clear(&run.items)
	}
	for f in 0 ..< frames {
		for c, i in contacts.contacts[contacts.start[f]:contacts.start[f + 1]] {
			if c.weight < 1 {
				continue
			}
			key := Key{c.a, c.b, c.also}
			if key not_in runs {
				runs[key] = Run{last = -2, items = make([dynamic]int, 0, 32, context.temp_allocator)}
			}
			run := &runs[key]
			if run.last == f {
				continue
			}
			if run.last != f - 1 {
				close_run(run, sustain, out)
			}
			run.last = f
			append(&run.items, int(contacts.start[f]) + i)
		}
	}
	for _, &run in runs {
		close_run(&run, sustain, out)
	}
	return out
}

// The pairs of parts in contact on frame f: bit a * 8 + b and b * 8 + a for
// parts a and b (parts past 7 are left out).
contact_pairs :: proc(body: Contact_Body, contacts: Source_Contacts, f: int) -> (pairs: u64) {
	if f < 0 || f + 1 >= len(contacts.start) {
		return
	}
	for c in contacts.contacts[contacts.start[f]:contacts.start[f + 1]] {
		a := u64(body.segments[c.a].part)
		for b in ([2]i32{c.b, c.also}) {
			if b >= 0 && a < 8 && b < 8 {
				pairs |= 1 << (a * 8 + u64(b)) | 1 << (u64(b) * 8 + a)
			}
		}
	}
	return
}

// Whether parts a and b are in pairs (contact_pairs).
in_contact :: #force_inline proc "contextless" (pairs: u64, a, b: int) -> bool {
	return a >= 0 && b >= 0 && a < 8 && b < 8 && pairs & (1 << u64(a * 8 + b)) != 0
}

// Each part's strongest source contact on frame f (0 for none) into weights:
// steps 3 and 4 let go of a limb by as much while step 5 keeps its contact.
contact_part_weights :: proc(body: Contact_Body, contacts: Source_Contacts, f: int, weights: []f32) {
	for &w in weights {
		w = 0
	}
	if f < 0 || f + 1 >= len(contacts.start) {
		return
	}
	for c in contacts.contacts[contacts.start[f]:contacts.start[f + 1]] {
		a := body.segments[c.a].part
		weights[a] = max(weights[a], c.weight)
		weights[c.b] = max(weights[c.b], c.weight)
		if c.also >= 0 {
			weights[c.also] = max(weights[c.also], c.weight)
		}
	}
}

// How much of a solver point's correction steps 3 and 4 keep, from
// contact_part_weights: none on a limb half way into a source contact.
contact_release :: #force_inline proc(s: Joint_Solver, weights: []f32, p: Solver_Point) -> f32 {
	return p.a >= 0 ? clamp(1 - 2 * weights[s.part[p.a]], 0, 1) : 1
}
