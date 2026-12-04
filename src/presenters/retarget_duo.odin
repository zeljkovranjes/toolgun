package presenters

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

DUO_SIDE_NAMES := [domain.Duo_Side]string {
	.A = "A",
	.B = "B",
}

// What a two-character retarget did: each slot's track, rigs and model, the
// shared world, and each slot's passes and check.
duo_text :: proc(request: usecases.Duo_Request, result: usecases.Duo_Result, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	for side in domain.Duo_Side {
		want := request.slots[side]
		r := result.slots[side]
		if r.tracks == 0 {
			continue
		}
		name := DUO_SIDE_NAMES[side]
		track := r.tracks > 1 ? fmt.tprintf(", character %s of %d", r.track, r.tracks) : ""
		fmt.sbprintfln(&b, "slot %s   %s%s (%s)", name, want.source, track, r.source_preset != "" ? r.source_preset : "detected")
		if r.identity {
			fmt.sbprintfln(&b, "         onto itself: motion unchanged")
		} else {
			fmt.sbprintfln(&b, "         onto %s (%s)", want.target, r.target_preset != "" ? r.target_preset : "detected")
			fmt.sbprint(&b, compatibility_text(r.compatibility))
		}
	}
	if result.frames == 0 {
		return strings.to_string(b)
	}
	w := result.report.world
	fmt.sbprintfln(&b, "world    shared scale %.3f; root scales A %.3f, B %.3f; hips moved A %.2f, B %.2f units", w.scale, w.root_scales[.A], w.root_scales[.B], w.moved[.A], w.moved[.B])
	fmt.sbprint(&b, duo_contacts_text(result.report.contacts, result.fps))
	pr := result.report.point
	fmt.sbprintfln(&b, "mode     %s%s", result.report.mode == .Mesh ? "interaction mesh" : "point contacts", result.report.chosen ? " (chosen from the contacts)" : " (as asked)")
	if result.report.mode == .Mesh {
		m := result.report.mesh
		fmt.sbprintfln(&b, "mesh     %d joints, %.1f tetrahedra a frame; %d keyframes, %d windows; Laplacian error %.3f -> %.3f, bone length error %.4f, feet off their pins %.4f units", m.joints, m.tetrahedra, m.keyframes, m.windows, m.laplacian_before, m.laplacian_after, m.length_after, m.feet_after)
	}
	if pr.contacts > 0 {
		fmt.sbprintfln(&b, "%s %d frames solved; contact miss %.3f -> %.3f units (worst %.3f); spine/knees on %d frames (lean %d, crouch %d), hips shifted on %d", result.report.mode == .Mesh ? "held    " : "point   ", pr.goals, pr.miss_before, pr.miss_after, pr.worst_after, max(pr.leaned, pr.crouched), pr.leaned, pr.crouched, pr.shifted)
	}
	cb, ca := result.report.check_before, result.report.check
	fmt.sbprintfln(&b, "between  hands inside the other character on %d -> %d of %d frames (deepest %.3f units)", cb.penetrating, ca.penetrating, ca.frames, ca.worst_depth)
	for side in domain.Duo_Side {
		report := result.report.slots[side]
		name := DUO_SIDE_NAMES[side]
		if result.slots[side].identity {
			continue
		}
		fmt.sbprintfln(&b, "slot %s   passes %s", name, set_text(report.passes_run, RETARGET_PASS_NAMES))
		if .Final_Check in report.passes_run {
			c := report.check
			fmt.sbprintfln(&b, "         check: %d of %d frames penetrate (limb-body %d, limb-limb %d, ground %d)", c.penetrating, c.frames, c.limb_body, c.limb_limb, c.ground)
		}
	}
	fmt.sbprintfln(&b, "solve    %d frames at %.0f fps in %.2f ms (setup %.2f ms)", result.frames, result.fps, result.solve_seconds * 1000, result.setup_seconds * 1000)
	for side in domain.Duo_Side {
		r := result.slots[side]
		if r.model != "" {
			fmt.sbprintfln(&b, "write    %s: %s%s", DUO_SIDE_NAMES[side], r.model, request.dry_run ? " (dry run)" : "")
		}
		for c in r.written.clips {
			fmt.sbprintfln(&b, "         clip %s", c.name)
		}
	}
	return strings.to_string(b)
}

// The contacts between the two characters, one a line.
duo_contacts_text :: proc(contacts: []domain.Duo_Contact, fps: f32, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	rate := fps > 0 ? fps : 30
	fmt.sbprintfln(&b, "contacts %d", len(contacts))
	for c in contacts {
		fmt.sbprintfln(&b, "         A %s - B %s, frames %d-%d (%.2f-%.2f s), closest %.2f at %d", domain.DUO_PART_NAMES[c.a], domain.DUO_PART_NAMES[c.b], c.first, c.last, f32(c.first) / rate, f32(c.last + 1) / rate, c.closest, c.closest_frame)
	}
	return strings.to_string(b)
}
