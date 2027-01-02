package main

import "core:fmt"
import "core:math"

import "../domain"
import "../presenters"

// The Fit tab's reach of arms and legs (after toyxyz-blender-retargeter): the
// pass's switch and every setting of domain.Reach_Options, live.

// Whether each side of the feet and hands has its own reach weights.
@(private)
reach_split: [2]bool

// Its settings, live: each change remakes the character's preview.
reach_options :: proc() {
	s := &app.retarget
	r := &s.options.reach
	on := .Reach in s.options.passes

	if check("retarget-reach", presenters.RETARGET_PASS_LABELS[.Reach], &on) {
		if on {
			s.options.passes += {.Reach}
		} else {
			s.options.passes -= {.Reach}
		}
		options_changed()
	}
	tip("For two bodies like a person's. The hips go as far as the legs allow, each foot goes where it went in the animation, and the hands can do the same.")
	if !on {
		return
	}

	if row() {
		option_label("Strength", true)
		number_field(.Reach_Strength, &r.strength, 0, 1)
	}
	tip("0 changes nothing, 1 does all of it.")

	if row() {
		option_label("Travel", true)
		travel := int(r.travel)
		if segmented("retarget-reach-travel", {"By the legs", "As drawn"}, &travel) {
			r.travel = domain.Travel_Mode(travel)
			options_changed()
		}
	}
	tip("By the legs: longer legs go further. As drawn: as many metres as in the animation.")
	if row() {
		option_label("Travel ×", true)
		number_field(.Reach_Travel_Multiplier, &r.travel_multiplier, 0, 4)
	}
	if row() {
		option_label("Hips up (cm)", true)
		number_cm(.Reach_Hip_Offset, &r.hip_offset, 100)
	}
	tip("Lifts the hips. Less than 0 lowers them.")

	// Feet, then hands: where and how they are turned, shared or per side.
	limbs := [2]struct {
		name:      string,
		weights:   ^[2]domain.Reach_Weights,
		fields:    [4]Number_Option,
		help:      string,
	} {
		{"Feet", &r.feet, {.Reach_Foot_Position, .Reach_Foot_Rotation, .Reach_Foot_Position_R, .Reach_Foot_Rotation_R}, "Place: how closely each foot goes where it went in the animation. Turn: how much it stays turned as it was there."},
		{"Hands", &r.hands, {.Reach_Hand_Position, .Reach_Hand_Rotation, .Reach_Hand_Position_R, .Reach_Hand_Rotation_R}, "Place: how closely each hand goes where it went in the animation, 0 for not at all. Turn: how much it stays turned as it was there."},
	}
	for limb, k in limbs {
		if row() {
			option_label(limb.name, true)
			if check("retarget-reach-split", "Left and right apart", &reach_split[k], index = u32(k)) {
				if !reach_split[k] {
					limb.weights[1] = limb.weights[0]
					options_changed()
				}
			}
		}
		sides := reach_split[k] ? 2 : 1
		for side in 0 ..< sides {
			if row() {
				option_label(sides == 1 ? "Place" : (side == 0 ? "Left place" : "Right place"), true)
				number_field(limb.fields[2 * side], &limb.weights[side].position, 0, 1)
			}
			if row() {
				option_label(sides == 1 ? "Turn" : (side == 0 ? "Left turn" : "Right turn"), true)
				number_field(limb.fields[2 * side + 1], &limb.weights[side].rotation, 0, 1)
			}
		}
		if !reach_split[k] {
			limb.weights[1] = limb.weights[0]
		}
		tip(limb.help)
	}

	if row() {
		option_label("Hands go by", true)
		mode := int(r.hand_mode)
		if segmented("retarget-reach-hand-mode", {"The chest", "The way"}, &mode) {
			r.hand_mode = domain.Hand_Reach_Mode(mode)
			options_changed()
		}
	}
	tip("The chest: each hand stays where it was in front of the chest. The way: it goes the same way through the room, longer or shorter with the body.")

	if row() {
		option_label("Legs bend", true)
		solver := r.staged ? 0 : 1
		if segmented("retarget-reach-solver", {"Bit by bit", "At once"}, &solver) {
			r.staged = solver == 0
			options_changed()
		}
	}
	tip("Bit by bit keeps more of the pose. At once puts the foot exactly in its place.")
	if row() {
		option_label("Soft knees", true)
		number_field(.Reach_Knee_Extension, &r.knee_extension, 0, 1)
	}
	tip("How softly a leg comes to its full length.")
	if row() {
		option_label("Knee bend", true)
		number_field(.Reach_Knee_Bend, &r.knee_bend, 0, 1)
	}
	tip("How much a leg in the air bends as it does in the animation.")

	if check("retarget-reach-floor", "Keep feet on the floor", &r.floor_contact) {
		options_changed()
	}
	if row() {
		option_label("Stiff ankle", r.floor_contact)
		number_field(.Reach_Foot_Stiffness, &r.foot_stiffness, 0, 1)
	}
	tip("1 only moves the foot. Less also turns it, so that the sole lies flat.")
	floors := [2]struct {
		name:   string,
		id:     string,
		mode:   ^domain.Floor_Mode,
		offset: ^f32,
		field:  Number_Option,
	} {
		{"Animation's floor", "retarget-reach-source-floor", &r.source_floor, &r.source_floor_offset, .Reach_Source_Floor_Offset},
		{"Character's floor", "retarget-reach-target-floor", &r.target_floor, &r.target_floor_offset, .Reach_Target_Floor_Offset},
	}
	for floor in floors {
		if row() {
			option_label(floor.name, true)
			mode := int(floor.mode^)
			if segmented(floor.id, {"At the feet", "At zero"}, &mode) {
				floor.mode^ = domain.Floor_Mode(mode)
				options_changed()
			}
		}
		if row() {
			option_label("Floor up (cm)", true)
			number_cm(floor.field, floor.offset, 200)
		}
	}
	tip("Where the floor is: under the feet as the file has them, or at height zero.")

	markers := [2]struct {
		name:          string,
		marker:        ^[3]f32,
		up, forward:   Number_Option,
	} {
		{"Heel", &r.heel_marker, .Reach_Heel_Up, .Reach_Heel_Forward},
		{"Ball", &r.ball_marker, .Reach_Ball_Up, .Reach_Ball_Forward},
	}
	for m in markers {
		if row() {
			option_label(fmt.tprintf("%s up (cm)", m.name), r.floor_contact)
			number_cm(m.up, &m.marker.y, 50)
		}
		if row() {
			option_label(fmt.tprintf("%s ahead (cm)", m.name), r.floor_contact)
			number_cm(m.forward, &m.marker.z, 50)
		}
	}
	tip("Moves the two points of each foot that touch the floor: the heel, and the ball behind the toes.")
}

// Metres, shown in centimetres as all lengths of the tool are.
@(private = "file")
number_cm :: proc(which: Number_Option, meters: ^f32, most: f32) {
	before := math.round(meters^ * 10000) / 100
	cm := before
	number_field(which, &cm, -most, most)
	if cm != before {
		meters^ = cm / 100
	}
}
