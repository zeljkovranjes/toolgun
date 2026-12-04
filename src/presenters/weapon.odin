package presenters

import "core:fmt"
import "core:slice"
import "core:strings"

import weapon "../domain/weapon"
import "../jsondoc"
import "../usecases"

// The Weapon Importer's words, shared by `toolgun weapon` and its window.

@(private = "file")
v3 :: proc(v: weapon.Vec3) -> string {
	return fmt.tprintf("(%.1f, %.1f, %.1f)", v.x, v.y, v.z)
}

// The roles the setup plays, in the editor's order, with their clips.
weapon_role_rows :: proc(setup: ^weapon.Weapon_Setup, allocator := context.allocator) -> [][2]string {
	out := make([dynamic][2]string, allocator)
	for role in weapon.ROLES_ALL {
		binding, ok := setup.weapon_animations[role]
		if !ok || binding.clip == "" {
			continue
		}
		clip := binding.clip
		if len(binding.variants) > 0 {
			clip = fmt.aprintf("%s (+%d variants)", clip, len(binding.variants), allocator = allocator)
		}
		append(&out, [2]string{weapon.role_label_for(role, setup.type), clip})
	}
	return out[:]
}

weapon_grip_text :: proc(session: ^usecases.Weapon_Session) -> string {
	if !session.has_grip {
		return "no grip (no firing-hand grip found)"
	}
	g := &session.grip
	q := g.right_quality
	text := fmt.tprintf("right hand %d fingers touching, %d floating, wrist bend %.0f°", q.touching_fingers, q.floating_fingers, g.right_bend)
	if lq, ok := g.left_quality.?; ok {
		text = fmt.tprintf("%s; left hand %d touching, %d floating, wrist bend %.0f°%s", text, lq.touching_fingers, lq.floating_fingers, g.left_bend, g.left_reach.reached ? "" : ", out of reach")
	}
	return text
}

// The analysis, setup and grip as `toolgun weapon` prints them.
weapon_summary :: proc(session: ^usecases.Weapon_Session, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	a := session.analysis
	setup := &session.setup
	fmt.sbprintfln(&b, "%s", session.path)
	fmt.sbprintfln(&b, "weapon   %s (%s, %.0f%%), %.1f in long, scale %.4g (%s)", setup.name, weapon.weapon_type_label(setup.type), a.type.confidence * 100, weapon.analysis_length(a), a.scale, a.scale_reason)
	fmt.sbprintfln(&b, "mesh     %d triangles (%d weapon), %d bones (%d arm bones), %d clips", weapon.triangle_count(a.asset.mesh), len(a.weapon_triangles), len(a.asset.skeleton.bones), a.arm_count, len(a.asset.clips))
	fmt.sbprintfln(&b, "facing   %s (%.0f%%)", a.orientation.reason, a.orientation.confidence * 100)
	for p in a.parts {
		fmt.sbprintfln(&b, "part     %s: %s %.0f%% (%s)", weapon.part_kind_name(p.kind), p.bone, p.confidence * 100, p.reason)
	}
	if len(a.asset.clips) > 0 {
		names := make([dynamic]string, context.temp_allocator)
		for c in a.asset.clips {
			append(&names, fmt.tprintf("%s (%d)", c.name, weapon.frame_count(c)))
		}
		fmt.sbprintfln(&b, "clips    %s", strings.join(names[:], ", ", context.temp_allocator))
	}
	if m, ok := a.muzzle.?; ok {
		fmt.sbprintfln(&b, "muzzle   %s on %s (%s)", v3(m.model.pos), m.bone, m.reason)
	}
	if e, ok := a.eject.?; ok {
		fmt.sbprintfln(&b, "eject    %s on %s (%s)", v3(e.model.pos), e.bone, e.reason)
	}
	if p, ok := a.primary.?; ok {
		fmt.sbprintfln(&b, "grip     %v at %s (%s)", p.style, v3(p.surface.contact), p.reason)
	}
	if p, ok := a.support.?; ok {
		fmt.sbprintfln(&b, "support  %v at %s (%s)", p.style, v3(p.surface.contact), p.reason)
	}
	for row in weapon_role_rows(setup, context.temp_allocator) {
		fmt.sbprintfln(&b, "clip     %s: %s", row[0], row[1])
	}
	fmt.sbprintfln(&b, "hold     %s on %s, %s", weapon.hold_label(weapon.effective_hold_type(setup)), session.character.model, setup.use_support_hand ? "two hands" : "one hand")
	if len(session.holds) > 1 {
		parts := make([dynamic]string, context.temp_allocator)
		for h in session.holds {
			append(&parts, fmt.tprintf("%s %.2f", weapon.hold_label(h.hold), h.score))
		}
		fmt.sbprintfln(&b, "holds    %s", strings.join(parts[:], ", ", context.temp_allocator))
	}
	fmt.sbprintfln(&b, "hands    %s", weapon_grip_text(session))
	for n in a.notes {
		fmt.sbprintfln(&b, "note     %s", n)
	}
	for c in session.checks {
		if c.severity != .Ok {
			fmt.sbprintfln(&b, "check    %v %s: %s", c.severity, c.name, c.message)
		}
	}
	return strings.to_string(b)
}

weapon_bake_text :: proc(r: ^usecases.Weapon_Bake_Result, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	fmt.sbprintfln(&b, "baked    %s (%d files)", r.folder, len(r.files))
	fmt.sbprintfln(&b, "model    %s, %d sequences: %s", r.model, len(r.sequences), strings.join(r.sequences, ", ", context.temp_allocator))
	if r.graph != "" {
		fmt.sbprintfln(&b, "graph    %s", r.graph)
	}
	fmt.sbprintfln(&b, "prefab   %s", r.prefab)
	if r.character_prefab != "" {
		fmt.sbprintfln(&b, "prefab   %s", r.character_prefab)
	}
	if r.fp_model != "" {
		fmt.sbprintfln(&b, "fp       %s, %d sequences", r.fp_model, len(r.fp_sequences))
		fmt.sbprintfln(&b, "prefab   %s", r.fp_prefab)
	}
	fmt.sbprintfln(&b, "setup    %s", r.setup)
	for n in r.notes {
		fmt.sbprintfln(&b, "note     %s", n)
	}
	return strings.to_string(b)
}

weapon_json :: proc(session: ^usecases.Weapon_Session, bake: ^usecases.Weapon_Bake_Result) -> jsondoc.Value {
	o := make(jsondoc.Object)
	a := session.analysis
	setup := &session.setup
	num :: proc(v: f32) -> jsondoc.Value {return jsondoc.Number(fmt.tprintf("%.4g", v))}
	vec :: proc(v: weapon.Vec3) -> jsondoc.Value {
		arr := make(jsondoc.Array)
		for x in v {
			append(&arr, jsondoc.Number(fmt.tprintf("%.3f", x)))
		}
		return arr
	}
	vec4 :: proc(v: [4]f32) -> jsondoc.Value {
		arr := make(jsondoc.Array)
		for x in v {
			append(&arr, jsondoc.Number(fmt.tprintf("%.4f", x)))
		}
		return arr
	}
	grip :: proc(g: weapon.Grip_Candidate) -> jsondoc.Value {
		go := make(jsondoc.Object)
		jsondoc.set(&go, "style", fmt.tprintf("%v", g.style))
		jsondoc.set(&go, "contact", vec(g.surface.contact))
		return go
	}
	jsondoc.set(&o, "weapon_triangles", jsondoc.Number(fmt.tprintf("%d", len(a.weapon_triangles))))
	if m, ok := a.muzzle.?; ok {
		jsondoc.set(&o, "muzzle", vec(m.model.pos))
	}
	if e, ok := a.eject.?; ok {
		jsondoc.set(&o, "eject", vec(e.model.pos))
	}
	if p, ok := a.primary.?; ok {
		jsondoc.set(&o, "primary", grip(p))
	}
	if p, ok := a.support.?; ok {
		jsondoc.set(&o, "support", grip(p))
	}
	if session.has_grip {
		jsondoc.set(&o, "weapon_in_hold", vec(session.grip.weapon_in_hold.pos))
		jsondoc.set(&o, "right_wrist", vec(session.grip.right.wrist.pos))
		jsondoc.set(&o, "right_touching", jsondoc.Number(fmt.tprintf("%d", session.grip.right_quality.touching_fingers)))
		jsondoc.set(&o, "right_floating", jsondoc.Number(fmt.tprintf("%d", session.grip.right_quality.floating_fingers)))
		if l, ok := session.grip.left.?; ok {
			jsondoc.set(&o, "left_wrist", vec(l.wrist.pos))
		}
		jsondoc.set(&o, "right_bend", num(session.grip.right_bend))
		jsondoc.set(&o, "left_bend", num(session.grip.left_bend))
		r := session.grip.weapon_in_hold.rot
		jsondoc.set(&o, "weapon_in_hold_rot", vec4({r.x, r.y, r.z, r.w}))
	}
	if fp, ok := weapon.first_person_build(a, nil, context.temp_allocator); ok {
		fo := make(jsondoc.Object)
		jsondoc.set(&fo, "eye", vec(fp.eye.pos))
		jsondoc.set(&fo, "eye_rot", vec4({fp.eye.rot.x, fp.eye.rot.y, fp.eye.rot.z, fp.eye.rot.w}))
		jsondoc.set(&fo, "source", fp.eye_source)
		jsondoc.set(&fo, "camera", fp.camera_bone)
		jsondoc.set(&fo, "origin", vec(a.source_origin))
		jsondoc.set(&o, "fp", fo)
	}
	jsondoc.set(&o, "file", session.path)
	jsondoc.set(&o, "name", setup.name)
	jsondoc.set(&o, "type", weapon.weapon_type_name(setup.type))
	jsondoc.set(&o, "type_confidence", num(a.type.confidence))
	jsondoc.set(&o, "length", num(weapon.analysis_length(a)))
	jsondoc.set(&o, "scale", num(a.scale))
	jsondoc.set(&o, "triangles", jsondoc.Number(fmt.tprintf("%d", weapon.triangle_count(a.asset.mesh))))
	jsondoc.set(&o, "arm_bones", jsondoc.Number(fmt.tprintf("%d", a.arm_count)))
	parts := make(jsondoc.Array)
	for p in a.parts {
		po := make(jsondoc.Object)
		jsondoc.set(&po, "kind", weapon.part_kind_name(p.kind))
		jsondoc.set(&po, "bone", p.bone)
		jsondoc.set(&po, "confidence", num(p.confidence))
		append(&parts, po)
	}
	jsondoc.set(&o, "parts", parts)
	roles := make(jsondoc.Object)
	keys := make([dynamic]weapon.Animation_Role, context.temp_allocator)
	for r in setup.weapon_animations {
		append(&keys, r)
	}
	slice.sort(keys[:])
	for r in keys {
		jsondoc.set(&roles, weapon.role_key(r), setup.weapon_animations[r].clip)
	}
	jsondoc.set(&o, "animations", roles)
	jsondoc.set(&o, "hold_type", jsondoc.Number(fmt.tprintf("%d", weapon.effective_hold_type(setup))))
	jsondoc.set(&o, "two_handed", setup.use_support_hand)
	if session.has_grip {
		jsondoc.set(&o, "grip", weapon_grip_text(session))
	}
	timings := make(jsondoc.Object)
	for t in session.timings {
		jsondoc.set(&timings, t.stage, jsondoc.Number(fmt.tprintf("%.1f", t.ms)))
	}
	if bake != nil {
		for t in bake.timings {
			jsondoc.set(&timings, strings.concatenate({"bake ", t.stage}, context.temp_allocator), jsondoc.Number(fmt.tprintf("%.1f", t.ms)))
		}
		bo := make(jsondoc.Object)
		jsondoc.set(&bo, "model", bake.model)
		jsondoc.set(&bo, "graph", bake.graph)
		jsondoc.set(&bo, "prefab", bake.prefab)
		jsondoc.set(&bo, "character_prefab", bake.character_prefab)
		jsondoc.set(&bo, "fp_model", bake.fp_model)
		jsondoc.set(&bo, "fp_prefab", bake.fp_prefab)
		files := make(jsondoc.Array)
		for f in bake.files {
			append(&files, f)
		}
		jsondoc.set(&bo, "files", files)
		jsondoc.set(&o, "bake", bo)
	}
	jsondoc.set(&o, "timings_ms", timings)
	return o
}
