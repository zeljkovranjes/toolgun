package domain

import "core:math/linalg"
import "core:slice"
import "core:strings"

// What a written clip is marked up with, as s&box's stock clips are: a
// footstep where each foot comes down, and whether its root travels.

// A foot coming down at frame: the leg's slot, and its side (0 left, 1 right;
// 0 for a leg on neither side), the foot s&box's footstep sounds take.
Footstep_Event :: struct {
	frame: int,
	slot:  string,
	side:  int,
}

// The frames each leg's foot comes down, from contacts detected on the
// clip: a stance is the heel's and ball's contacts that touch or overlap, and
// each stance starting after the first frame is a footstep (one standing from
// the first frame was down already). Ordered by frame, legs in profile order.
footstep_events :: proc(contacts: Foot_Contacts, allocator := context.allocator) -> []Footstep_Event {
	events := make([dynamic]Footstep_Event, allocator)
	for leg in contacts.legs {
		runs := make([dynamic]Contact_Interval, 0, len(leg.heel) + len(leg.ball), context.temp_allocator)
		append(&runs, ..leg.heel)
		append(&runs, ..leg.ball)
		slice.sort_by(runs[:], proc(a, b: Contact_Interval) -> bool {return a.first < b.first})
		side := leg_side(leg.slot)
		last := -2
		for run in runs {
			if run.first > last + 1 && run.first > 0 {
				append(&events, Footstep_Event{run.first, leg.slot, side})
			}
			last = max(last, run.last)
		}
	}
	slice.stable_sort_by(events[:], proc(a, b: Footstep_Event) -> bool {return a.frame < b.frame})
	return events[:]
}

// 1 for a slot on the right (right, front-right, leg-2-right), else 0.
leg_side :: proc(slot: string) -> int {
	return strings.has_suffix(slot, "right") ? 1 : 0
}

// The clip's root travels along the ground: bone (the hips) moves from the
// first frame to the last by more than share of the body's height, up
// along up. Stock locomotion clips that travel have their motion extracted.
CLIP_TRAVEL :: 0.1

clip_travels :: proc(skeleton: Skeleton, clip: Clip, bone: int, profile: Body_Profile, share: f32 = CLIP_TRAVEL) -> bool {
	if bone < 0 || clip.frames < 2 || profile.height <= 0 {
		return false
	}
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	global_pose(skeleton, clip, 0, world)
	first := world[bone].translation
	global_pose(skeleton, clip, clip.frames - 1, world)
	moved := world[bone].translation - first
	moved -= profile.up * linalg.dot(moved, profile.up)
	return linalg.length(moved) > share * profile.height
}
