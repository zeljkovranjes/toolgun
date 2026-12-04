package main

import "core:fmt"

import "../domain"

// The Options tab's limb reach section (after toyxyz-blender-retargeter): the
// pass's switch and every setting of domain.Reach_Options, live.

// Whether each side of the feet and hands has its own reach weights.
@(private = "file")
reach_split: [2]bool

// Sets the reach fields from the options.
reach_fields_reset :: proc() {
	s := &app.retarget
	r := s.options.reach
	values := [?]struct {
		which: Number_Option,
		value: f32,
	} {
		{.Reach_Strength, r.strength},
		{.Reach_Travel_Multiplier, r.travel_multiplier},
		{.Reach_Hip_Offset, r.hip_offset},
		{.Reach_Foot_Position, r.feet[0].position},
		{.Reach_Foot_Rotation, r.feet[0].rotation},
		{.Reach_Foot_Position_R, r.feet[1].position},
		{.Reach_Foot_Rotation_R, r.feet[1].rotation},
		{.Reach_Hand_Position, r.hands[0].position},
		{.Reach_Hand_Rotation, r.hands[0].rotation},
		{.Reach_Hand_Position_R, r.hands[1].position},
		{.Reach_Hand_Rotation_R, r.hands[1].rotation},
		{.Reach_Knee_Extension, r.knee_extension},
		{.Reach_Knee_Bend, r.knee_bend},
		{.Reach_Foot_Stiffness, r.foot_stiffness},
		{.Reach_Source_Floor_Offset, r.source_floor_offset},
		{.Reach_Target_Floor_Offset, r.target_floor_offset},
		{.Reach_Heel_Up, r.heel_marker.y},
		{.Reach_Heel_Forward, r.heel_marker.z},
		{.Reach_Ball_Up, r.ball_marker.y},
		{.Reach_Ball_Forward, r.ball_marker.z},
	}
	for v in values {
		field_set(&s.option_fields[v.which], fmt.tprintf("%g", v.value))
	}
}

// Limb reach's settings, live: each change remakes the Target preview.
reach_options :: proc() {
	t := ui.theme
	s := &app.retarget
	r := &s.options.reach
	on := .Reach in s.options.passes

	if row() {
		option_label("Limb reach", true)
		if checkbox("retarget-reach", &on) {
			if on {
				s.options.passes += {.Reach}
			} else {
				s.options.passes -= {.Reach}
			}
			options_changed()
		}
		label("Solve the limbs as the Toyxyz Blender Retargeter does", t.text, SIZE_SMALL)
	}
	option_help("After the baseline, for two humanoids: the hips travel by the ratio of leg spans, each ankle follows the source's path scaled to the target, heel and ball markers stay above the floor, and the wrists can follow the source's.")
	if !on {
		return
	}

	if row() {
		option_label("Strength", true)
		number_field(.Reach_Strength, &r.strength, 0, 1)
	}
	option_help("0 keeps the baseline, 1 is the full solve; between, each corrected bone is blended, keeping bone lengths.")

	if row() {
		option_label("Root travel", true)
		travel := int(r.travel)
		if segmented("retarget-reach-travel", {"Leg spans", "Source distance"}, &travel) {
			r.travel = domain.Travel_Mode(travel)
			options_changed()
		}
	}
	option_help("Travel along the ground scaled by the ratio of leg spans (leg plus hip width), or the source's distance in metres. In place (above) drops it.")
	if row() {
		option_label("Travel multiplier", true)
		number_field(.Reach_Travel_Multiplier, &r.travel_multiplier, 0, 4)
	}
	if row() {
		option_label("Hip offset", true)
		number_field(.Reach_Hip_Offset, &r.hip_offset, -1, 1)
	}
	option_help("Metres the hips are raised (negative: lowered) during the solve.")

	// Feet, then hands: position and rotation reach, shared or per side.
	limbs := [2]struct {
		name:      string,
		weights:   ^[2]domain.Reach_Weights,
		fields:    [4]Number_Option,
		help:      string,
	} {
		{"Feet", &r.feet, {.Reach_Foot_Position, .Reach_Foot_Rotation, .Reach_Foot_Position_R, .Reach_Foot_Rotation_R}, "Position: how closely each ankle follows the source's path scaled to the target. Rotation: how much of the mapped ankle orientation it keeps after that."},
		{"Hands", &r.hands, {.Reach_Hand_Position, .Reach_Hand_Rotation, .Reach_Hand_Position_R, .Reach_Hand_Rotation_R}, "Position: how strongly each wrist follows the source's (0 by default). Rotation: how much of its mapped orientation it keeps."},
	}
	for limb, k in limbs {
		if row() {
			option_label(limb.name, true)
			if checkbox("retarget-reach-split", &reach_split[k], index = u32(k)) {
				if !reach_split[k] {
					limb.weights[1] = limb.weights[0]
					options_changed()
				}
			}
			label("Separate left and right", t.text, SIZE_SMALL)
		}
		sides := reach_split[k] ? 2 : 1
		for side in 0 ..< sides {
			prefix := sides == 1 ? "Position" : (side == 0 ? "Left position" : "Right position")
			if row() {
				option_label(prefix, true)
				number_field(limb.fields[2 * side], &limb.weights[side].position, 0, 1)
			}
			if row() {
				option_label(sides == 1 ? "Rotation" : (side == 0 ? "Left rotation" : "Right rotation"), true)
				number_field(limb.fields[2 * side + 1], &limb.weights[side].rotation, 0, 1)
			}
		}
		if !reach_split[k] {
			limb.weights[1] = limb.weights[0]
		}
		option_help(limb.help)
	}

	if row() {
		option_label("Wrist goal", true)
		mode := int(r.hand_mode)
		if segmented("retarget-reach-hand-mode", {"From the chest", "Calibrated"}, &mode) {
			r.hand_mode = domain.Hand_Reach_Mode(mode)
			options_changed()
		}
	}
	option_help("The source's wrist relative to its chest, or its path scaled to the target with the elbow guided by the reference pose.")

	if row() {
		option_label("Ankle solver", true)
		solver := r.staged ? 0 : 1
		if segmented("retarget-reach-solver", {"Staged", "Two-bone fit"}, &solver) {
			r.staged = solver == 0
			options_changed()
		}
	}
	option_help("Staged takes small damped joint steps that keep the FK posture; the two-bone fit places the ankle geometrically.")
	if row() {
		option_label("Knee extension", true)
		number_field(.Reach_Knee_Extension, &r.knee_extension, 0, 1)
	}
	option_help("Eases a leg into full extension, keeping some of the FK knee bend.")
	if row() {
		option_label("Knee bend", true)
		number_field(.Reach_Knee_Bend, &r.knee_bend, 0, 1)
	}
	option_help("An airborne leg follows the source's bend, easing into the floor correction.")

	if row() {
		option_label("Floor contact", true)
		if checkbox("retarget-reach-floor", &r.floor_contact) {
			options_changed()
		}
		label("No heel or ball below the floor", t.text, SIZE_SMALL)
	}
	if row() {
		option_label("Contact stiffness", r.floor_contact)
		number_field(.Reach_Foot_Stiffness, &r.foot_stiffness, 0, 1)
	}
	option_help("1 corrects the floor by moving the ankle alone; lower values also turn it to lay the sole flat.")
	floors := [2]struct {
		name:   string,
		id:     string,
		mode:   ^domain.Floor_Mode,
		offset: ^f32,
		field:  Number_Option,
	} {
		{"Source floor", "retarget-reach-source-floor", &r.source_floor, &r.source_floor_offset, .Reach_Source_Floor_Offset},
		{"Target floor", "retarget-reach-target-floor", &r.target_floor, &r.target_floor_offset, .Reach_Target_Floor_Offset},
	}
	for floor in floors {
		if row() {
			option_label(floor.name, true)
			mode := int(floor.mode^)
			if segmented(floor.id, {"Under the soles", "Origin"}, &mode) {
				floor.mode^ = domain.Floor_Mode(mode)
				options_changed()
			}
		}
		if row() {
			option_label(fmt.tprintf("%s offset", floor.name), true)
			number_field(floor.field, floor.offset, -2, 2)
		}
	}
	option_help("Each floor lies under that rig's lowest foot or toe joint at rest, or on its model's origin; offsets in metres raise it.")

	markers := [2]struct {
		name:          string,
		marker:        ^[3]f32,
		up, forward:   Number_Option,
	} {
		{"Heel marker", &r.heel_marker, .Reach_Heel_Up, .Reach_Heel_Forward},
		{"Ball marker", &r.ball_marker, .Reach_Ball_Up, .Reach_Ball_Forward},
	}
	for m in markers {
		if row() {
			option_label(fmt.tprintf("%s up", m.name), r.floor_contact)
			number_field(m.up, &m.marker.y, -0.5, 0.5)
		}
		if row() {
			option_label(fmt.tprintf("%s forward", m.name), r.floor_contact)
			number_field(m.forward, &m.marker.z, -0.5, 0.5)
		}
	}
	option_help("Metres added to where each foot meets the floor: the heel behind the ankle and the ball under the toe, both at the sole.")
}
