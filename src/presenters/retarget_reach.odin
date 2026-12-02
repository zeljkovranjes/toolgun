package presenters

import "core:fmt"

import "../domain"

TRAVEL_NAMES := [domain.Travel_Mode]string {
	.Proportional    = "proportional",
	.Source_Distance = "source",
}

HAND_REACH_NAMES := [domain.Hand_Reach_Mode]string {
	.Chest      = "chest",
	.Calibrated = "calibrated",
}

FLOOR_NAMES := [domain.Floor_Mode]string {
	.Soles  = "soles",
	.Origin = "origin",
}

// What limb reach did: "reach: travel x1.05, ankles 38.6 -> 31.2 mm from the
// scaled source path, under the floor 4.1 -> 0.0 mm, wrists ...".
reach_text :: proc(r: domain.Reach_Report) -> string {
	if r.skipped != "" {
		return fmt.tprintf("reach: skipped, %s", r.skipped)
	}
	text := fmt.tprintf("reach: leg spans x%.3f, travel x%.3f; ankles %.1f -> %.1f mm from the scaled source path; under the floor %.1f -> %.1f mm", r.gain, r.planar, r.ankle_before, r.ankle_after, r.below_before, r.below_after)
	if r.arms > 0 {
		text = fmt.tprintf("%s; %d wrist%s %.1f -> %.1f mm from the source's", text, r.arms, r.arms == 1 ? "" : "s", r.wrist_before, r.wrist_after)
	}
	return text
}
