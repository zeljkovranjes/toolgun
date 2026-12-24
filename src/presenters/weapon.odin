package presenters

import "core:fmt"
import "core:path/filepath"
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

// The roles the weapon plays, in the editor's order, with their clips: the
// setup's, and those made for the first-person arms.
weapon_role_rows :: proc(session: ^usecases.Weapon_Session, allocator := context.allocator) -> [][2]string {
	out := make([dynamic][2]string, allocator)
	setup := &session.setup
	animations := session.arms != nil ? session.arms.animations : setup.weapon_animations
	for role in weapon.ROLES_ALL {
		binding, ok := animations[role]
		if !ok || binding.clip == "" {
			continue
		}
		clip := weapon.clip_label(binding.clip)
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
	rig := &session.rig
	// A round handle by the fist's hole, any other grip by the palm's grip point.
	axis_offset :: proc(rig: ^weapon.Hand_Rig, pose: ^weapon.Hand_Pose, r: ^weapon.Grasp_Request) -> f32 {
		return r.style == .Handle ? weapon.fist_axis_offset(rig, pose, r.surface) : weapon.grip_axis_offset(rig, pose.wrist, r.surface)
	}
	text := fmt.tprintf("right hand %d fingers touching, %d floating, wrist bend %.0f°, fist %.2f in off the grip's axis", q.touching_fingers, q.floating_fingers, g.right_bend, axis_offset(&rig.right, &g.right, &g.right_request))
	if lq, ok := g.left_quality.?; ok {
		text = fmt.tprintf("%s; left hand %d touching, %d floating, wrist bend %.0f°%s", text, lq.touching_fingers, lq.floating_fingers, g.left_bend, g.left_reach.reached ? "" : ", out of reach")
		l, has_left := g.left.?
		req, has_request := g.left_request.?
		if has_left && has_request && rig.has_left {
			lp := l
			lr := req
			text = fmt.tprintf("%s, fist %.2f in off the grip's axis", text, axis_offset(&rig.left, &lp, &lr))
		}
	}
	if !usecases.weapon_offset_moved(session.setup.ik.weapon_offset) && usecases.weapon_offset_moved(session.held_offset) {
		text = fmt.tprintf("%s; moved %.1f in to rest on the shoulder", text, weapon.length(session.held_offset.pos))
	}
	if session.has_body_gap {
		gap := session.body_gap
		short := gap.over < 0 ? fmt.tprintf(", %.1f in inside its %.1f in margin", -gap.over, weapon.BODY_MARGIN[gap.part]) : ""
		text = fmt.tprintf("%s; %.1f in from the %s at the closest%s", text, gap.gap, weapon.body_part_label(gap.part), short)
	}
	return text
}

// The stat sheet in one line, those set by hand marked; "" for an item.
weapon_stats_text :: proc(setup: ^weapon.Weapon_Setup) -> string {
	values := weapon.setup_stats(setup)
	parts := make([dynamic]string, context.temp_allocator)
	for info, stat in weapon.STATS {
		if weapon.stat_applies(setup.type, setup.throw_kind, stat) {
			append(&parts, fmt.tprintf("%s=%s%s", info.key, stat_text(stat, values[stat]), stat in setup.stats_set ? "*" : ""))
		}
	}
	return strings.join(parts[:], " ", context.temp_allocator)
}

// A stat's value as a person writes it: on, 30, 0.09.
stat_text :: proc(stat: weapon.Weapon_Stat, value: f32) -> string {
	#partial switch weapon.STATS[stat].kind {
	case .Switch:
		return value > 0 ? "on" : "off"
	case .Whole:
		return fmt.tprintf("%d", int(value))
	}
	text := fmt.tprintf("%.3f", value)
	return strings.trim_right(strings.trim_right(text, "0"), ".")
}

// What a sheet comes to: attacks a minute, damage a second, and how long a
// target with 100 health stands.
weapon_stats_summary :: proc(setup: ^weapon.Weapon_Setup) -> (rate, kill: string) {
	if setup.type == .Throwable {
		s := weapon.setup_stats(setup)
		rate = fmt.tprintf("%d to throw, %.0f in/s each", max(int(s[.Reserve]), 1), s[.Speed])
		switch setup.throw_kind {
		case .Explode:
			when_text := s[.Fuse] > 0 ? fmt.tprintf("%s s after it is readied", short_number(s[.Fuse])) : "where it lands"
			kill = fmt.tprintf("Goes off %s: %.0f damage in the middle, none %.0f in away.", when_text, s[.Damage], s[.Blast])
		case .Burn:
			kill = fmt.tprintf("Burns %.0f in around for %s s, %.0f damage in all.", s[.Blast], short_number(s[.Burn_Time]), s[.Damage] * s[.Burn_Time])
		case .Stick:
			kill = fmt.tprintf("%.0f damage to what it hits.", s[.Damage])
		}
		return
	}
	s := weapon.stats_summary(setup.type, weapon.setup_stats(setup))
	gun := weapon.is_firearm(setup.type)
	rate = fmt.tprintf("%.0f %s a minute, %.0f damage a second", s.per_minute, gun ? "shots" : "attacks", s.per_second)
	kill = s.attacks == 0 ? "Does no damage." : fmt.tprintf("100 health: %s, %s s", plural(s.attacks, gun ? "shot" : "hit", gun ? "shots" : "hits"), short_number(s.seconds))
	return
}

// The first-person arms added to a weapon without any; "" when none are.
weapon_arms_text :: proc(session: ^usecases.Weapon_Session) -> string {
	if session.arms_error != "" {
		return fmt.tprintf("none added: %s", session.arms_error)
	}
	arms := session.arms
	if arms == nil {
		return ""
	}
	g := &arms.grip
	text := fmt.tprintf("s&box's first-person arms: right hand %d fingers touching, wrist bend %.0f°", g.right_quality.touching_fingers, g.right_bend)
	if q, ok := g.left_quality.?; ok {
		text = fmt.tprintf("%s; left hand %d touching, wrist bend %.0f°", text, q.touching_fingers, g.left_bend)
	}
	if len(arms.made) > 0 {
		text = fmt.tprintf("%s; made %s", text, strings.join(arms.made[:], ", ", context.temp_allocator))
	}
	return arms.reload != "" ? fmt.tprintf("%s; reload: %s", text, arms.reload) : text
}

// The clips of a third-person file that play nothing, by reason.
Unused_Clips :: struct {
	reason: string,
	names:  []string,
}

weapon_unused_clips :: proc(session: ^usecases.Weapon_Session, path: string) -> []Unused_Clips {
	out := make([dynamic]Unused_Clips, context.temp_allocator)
	for clip, i in session.character_clips {
		if clip.path != path || clip.reason == "" {
			continue
		}
		said := false
		for unused in out {
			said |= unused.reason == clip.reason
		}
		if said {
			continue
		}
		names := make([dynamic]string, context.temp_allocator)
		for other in session.character_clips[i:] {
			if other.path == path && other.reason == clip.reason {
				append(&names, other.name)
			}
		}
		append(&out, Unused_Clips{clip.reason, names[:]})
	}
	return out[:]
}

// The analysis, setup and grip as `toolgun weapon` prints them.
weapon_summary :: proc(session: ^usecases.Weapon_Session, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	a := session.analysis
	setup := &session.setup
	fmt.sbprintfln(&b, "%s", session.path)
	automatic := abs(a.scale - a.auto_scale) > 1e-4 * max(a.auto_scale, 1e-6) ? fmt.tprintf("; automatic %.4g, %s", a.auto_scale, a.auto_scale_reason) : ""
	fmt.sbprintfln(&b, "weapon   %s (%s, %.0f%%), %.1f in long, scale %.4g (%s%s)", setup.name, weapon.weapon_type_label(setup.type), a.type.confidence * 100, weapon.analysis_length(a), a.scale, a.scale_reason, automatic)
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
	if e, ok := session.setup.eject.?; ok && weapon.is_firearm(session.setup.type) {
		reason := "set by hand"
		if found, has := a.eject.?; has && !e.manual {
			reason = found.reason
		}
		fmt.sbprintfln(&b, "eject    %s on %s (%s)", v3(e.canonical), e.bone, reason)
	}
	if p, ok := weapon.primary_grip(a, &session.setup).?; ok {
		fmt.sbprintfln(&b, "grip     %v at %s (%s)", p.style, v3(p.surface.contact), p.reason)
	}
	if p, ok := a.support.?; ok {
		fmt.sbprintfln(&b, "support  %v at %s (%s)", p.style, v3(p.surface.contact), p.reason)
	}
	for row in weapon_role_rows(session, context.temp_allocator) {
		fmt.sbprintfln(&b, "clip     %s: %s", row[0], row[1])
	}
	fmt.sbprintfln(&b, "hold     %s on %s, %s", weapon.hold_label(weapon.effective_hold_type(setup)), session.character.model, setup.use_support_hand && (!session.has_grip || session.grip.left != nil) ? "two hands" : "one hand")
	if len(session.holds) > 1 {
		parts := make([dynamic]string, context.temp_allocator)
		for h in session.holds {
			append(&parts, fmt.tprintf("%s %.2f", weapon.hold_label(h.hold), h.score))
		}
		fmt.sbprintfln(&b, "holds    %s", strings.join(parts[:], ", ", context.temp_allocator))
	}
	fmt.sbprintfln(&b, "hands    %s", weapon_grip_text(session))
	for part, i in setup.attachments {
		mount, read := session.mounts[part.slot], &session.attachments[i]
		change := weapon_attach_text(part)
		switch {
		case read.error != "":
			fmt.sbprintfln(&b, "attached %s left out: %s", part.name, read.error)
		case !mount.found:
			fmt.sbprintfln(&b, "attached %s left out: no place was found for it", part.name)
		case:
			fmt.sbprintfln(&b, "attached %s%s at %s (%s)%s%s", part.name, part.fitted ? "" : " (not fitted)", v3(mount.at + part.offset), mount.reason, change != "" ? ": " : "", change)
		}
	}
	if text := weapon_arms_text(session); text != "" {
		fmt.sbprintfln(&b, "arms     %s", text)
	}
	if setup.type == .Throwable {
		fmt.sbprintfln(&b, "thrown   %s", strings.to_lower(weapon.THROW_KINDS[setup.throw_kind][1], context.temp_allocator))
	}
	for choice, action in setup.sounds {
		if choice.use != .Auto && weapon.sound_applies(setup.type, action) {
			fmt.sbprintfln(&b, "sound    %s: %s", strings.to_lower(weapon.SOUND_ACTIONS[action].label, context.temp_allocator), choice.use == .Off ? "none" : strings.join(choice.files[:], ", ", context.temp_allocator))
		}
	}
	for skin, i in setup.skins {
		fmt.sbprintfln(&b, "skin     %s: %s", skin.name, weapon_skin_text(skin, session.skins[i].error))
	}
	last := ""
	for clip in session.character_clips {
		if clip.reason == "" {
			fmt.sbprintfln(&b, "own clip %s (%s) plays %s in third person", clip.name, filepath.base(clip.path), weapon.character_role_label(clip.role, session.setup.type))
		}
	}
	for clip in session.character_clips {
		if clip.path != last {
			last = clip.path
			for unused in weapon_unused_clips(session, clip.path) {
				fmt.sbprintfln(&b, "own clip not used in %s: %s: %s", filepath.base(clip.path), strings.join(unused.names, ", ", context.temp_allocator), unused.reason)
			}
		}
	}
	if text := weapon_stats_text(&session.setup); text != "" {
		fmt.sbprintfln(&b, "stats    %s", text)
		fmt.sbprintfln(&b, "category %s", weapon.setup_category(&session.setup))
	}
	for n in a.notes {
		fmt.sbprintfln(&b, "note     %s", n)
	}
	for n in session.asset.notes {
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
	if r.body != "" {
		fmt.sbprintfln(&b, "body     %s, graph %s", r.body, r.body_graph)
	}
	if r.clips_model != "" {
		fmt.sbprintfln(&b, "clips    %s", r.clips_model)
	}
	if r.fp_model != "" {
		fmt.sbprintfln(&b, "fp       %s, %d sequences", r.fp_model, len(r.fp_sequences))
		fmt.sbprintfln(&b, "prefab   %s", r.fp_prefab)
	}
	if r.weapon_prefab != "" {
		fmt.sbprintfln(&b, "weapon   %s", r.weapon_prefab)
	}
	if r.ammo != "" {
		fmt.sbprintfln(&b, "ammo     %s", r.ammo)
	}
	if r.entry != "" {
		fmt.sbprintfln(&b, "entry    %s, icon %s", r.entry, r.icon)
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
	if e, ok := session.setup.eject.?; ok && weapon.is_firearm(session.setup.type) {
		jsondoc.set(&o, "eject", vec(e.canonical))
	}
	if p, ok := weapon.primary_grip(a, &session.setup).?; ok {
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
	if arms := session.arms; arms != nil {
		ao := make(jsondoc.Object)
		jsondoc.set(&ao, "model", string(weapon.FIRST_PERSON_ARMS_MODEL))
		jsondoc.set(&ao, "right_touching", jsondoc.Number(fmt.tprintf("%d", arms.grip.right_quality.touching_fingers)))
		jsondoc.set(&ao, "right_bend", num(arms.grip.right_bend))
		if q, ok := arms.grip.left_quality.?; ok {
			jsondoc.set(&ao, "left_touching", jsondoc.Number(fmt.tprintf("%d", q.touching_fingers)))
			jsondoc.set(&ao, "left_bend", num(arms.grip.left_bend))
		}
		jsondoc.set(&ao, "eye", vec(arms.rig.eye.pos))
		made := make(jsondoc.Array)
		for name in arms.made {
			append(&made, name)
		}
		jsondoc.set(&ao, "made", made)
		jsondoc.set(&ao, "reload", arms.reload)
		jsondoc.set(&o, "arms", ao)
	}
	if fp, ok := weapon.first_person_build(a, nil, context.temp_allocator); ok {
		fo := make(jsondoc.Object)
		// The eye the bake places the viewmodel for; fp.eye is the camera
		// or pick before it was moved to frame the weapon.
		eye, eye_source, _ := weapon.first_person_eye(a)
		jsondoc.set(&fo, "eye", vec(eye.pos))
		jsondoc.set(&fo, "eye_rot", vec4({eye.rot.x, eye.rot.y, eye.rot.z, eye.rot.w}))
		jsondoc.set(&fo, "source", eye_source)
		jsondoc.set(&fo, "camera", fp.camera_bone)
		jsondoc.set(&fo, "origin", vec(a.source_origin))
		jsondoc.set(&fo, "eye_angles", vec(weapon.eye_angles(eye.rot)))
		eye_score, eye_problems := weapon.score_eye(a, eye, context.temp_allocator)
		jsondoc.set(&fo, "eye_score", num(eye_score))
		jsondoc.set(&fo, "eye_problems", eye_problems)
		upper, arms, subject, near := weapon.eye_shares(a, eye)
		shares := make(jsondoc.Object)
		jsondoc.set(&shares, "upper_arms", num(upper))
		jsondoc.set(&shares, "arms", num(arms))
		jsondoc.set(&shares, "hands_and_weapon", num(subject))
		jsondoc.set(&shares, "near", num(near))
		jsondoc.set(&fo, "eye_shares", shares)
		candidates := make(jsondoc.Array)
		if fp.camera_bone != "" {
			// The automatic rule run as if the camera were not usable, and
			// with no camera bones at all, against the authored camera.
			auto, auto_source := weapon.auto_eye(a)
			jsondoc.set(&fo, "auto", auto_source)
			jsondoc.set(&fo, "auto_from_camera", num(weapon.distance(auto.pos, fp.eye.pos)))
			jsondoc.set(&fo, "auto_angle_from_camera", num(weapon.q_angle_between(auto.rot, fp.eye.rot) * 180 / 3.14159265))
			plain := weapon.eye_candidates(a, false, context.temp_allocator)[0]
			jsondoc.set(&fo, "without_cameras", plain.name)
			jsondoc.set(&fo, "without_cameras_eye", vec(plain.eye.pos))
			jsondoc.set(&fo, "without_cameras_from_camera", num(weapon.distance(plain.eye.pos, fp.eye.pos)))
		}
		for c in weapon.eye_candidates(a, allocator = context.temp_allocator) {
			co := make(jsondoc.Object)
			jsondoc.set(&co, "name", c.name)
			jsondoc.set(&co, "eye", vec(c.eye.pos))
			jsondoc.set(&co, "angles", vec(weapon.eye_angles(c.eye.rot)))
			jsondoc.set(&co, "score", num(c.score))
			jsondoc.set(&co, "problems", c.problems)
			if fp.camera_bone != "" {
				jsondoc.set(&co, "from_camera", num(weapon.distance(c.eye.pos, fp.eye.pos)))
			}
			append(&candidates, co)
		}
		jsondoc.set(&fo, "candidates", candidates)
		jsondoc.set(&fo, "reference", fmt.tprintf("%s frame %d", a.reference_clip, a.reference_frame))
		mats := make(jsondoc.Array)
		for m in session.materials.materials {
			mo := make(jsondoc.Object)
			jsondoc.set(&mo, "name", m.name)
			jsondoc.set(&mo, "color", m.color_texture)
			jsondoc.set(&mo, "normal", m.normal_texture)
			append(&mats, mo)
		}
		jsondoc.set(&o, "source_materials", mats)
		world := weapon.rest_world(a)
		jsondoc.set(&fo, "bore", vec(a.bore_start))
		jsondoc.set(&fo, "bounds_min", vec(a.weapon_bounds.min))
		jsondoc.set(&fo, "bounds_max", vec(a.weapon_bounds.max))
		if origin, _, has := weapon.shoulder_frame(a, world); has {
			frame := weapon.eye_frame(a, world)
			jsondoc.set(&fo, "shoulders", vec(origin))
			jsondoc.set(&fo, "up", vec(weapon.file_up(a)))
			jsondoc.set(&fo, "forward", vec(weapon.rest_forward(a, world)))
			ref := weapon.reference_world(a)
			move := weapon.compose(world[a.root_bone], weapon.inverse(ref[a.root_bone]))
			jsondoc.set(&fo, "bore_rest", vec(weapon.transform_point(move, a.bore_start)))
			jsondoc.set(&fo, "muzzle_rest", vec(weapon.transform_point(move, a.bore_end)))
			c := weapon.b_center(a.weapon_bounds)
			jsondoc.set(&fo, "top_rest", vec(weapon.transform_point(move, {c.x, c.y, a.weapon_bounds.max.z})))
			jsondoc.set(&fo, "rear_rest", vec(weapon.transform_point(move, {a.weapon_bounds.min.x, c.y, c.z})))
			for side in weapon.Side {
				if hand, built := weapon.hand_rig_build(&a.asset.skeleton, side, context.temp_allocator); built {
					jsondoc.set(&fo, side == .Right ? "hand_r" : "hand_l", vec(world[hand.hand].pos))
				}
			}
			cams := make(jsondoc.Array)
			for b, i in a.asset.skeleton.bones {
				if weapon.is_camera_name(b.name) {
					co := make(jsondoc.Object)
					jsondoc.set(&co, "bone", b.name)
					jsondoc.set(&co, "position", vec(world[i].pos))
					jsondoc.set(&co, "from_shoulders", vec(weapon.rotate(weapon.conj(frame), world[i].pos - origin)))
					if view, has_view := a.asset.camera_views[b.name]; has_view {
						jsondoc.set(&co, "look", vec(weapon.rotate(world[i].rot, view.forward)))
						jsondoc.set(&co, "up", vec(weapon.rotate(world[i].rot, view.up)))
						jsondoc.set(&co, "fov", num(view.fov))
					}
					append(&cams, co)
				}
			}
			jsondoc.set(&fo, "camera_bones", cams)
		}
		jsondoc.set(&o, "fp", fo)
	}
	jsondoc.set(&o, "file", session.path)
	jsondoc.set(&o, "name", setup.name)
	jsondoc.set(&o, "type", weapon.weapon_type_name(setup.type))
	jsondoc.set(&o, "type_confidence", num(a.type.confidence))
	jsondoc.set(&o, "length", num(weapon.analysis_length(a)))
	jsondoc.set(&o, "scale", num(a.scale))
	jsondoc.set(&o, "scale_reason", a.scale_reason)
	jsondoc.set(&o, "scale_manual", setup.scale_manual)
	jsondoc.set(&o, "scale_fit", string(setup.scale_fit == .Character ? "character" : "real"))
	jsondoc.set(&o, "auto_scale", num(a.auto_scale))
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
	if weapon.stats_apply(setup.type) {
		stats := make(jsondoc.Object)
		by_hand := make(jsondoc.Array)
		values := weapon.setup_stats(setup)
		for info, stat in weapon.STATS {
			if weapon.stat_applies(setup.type, setup.throw_kind, stat) {
				jsondoc.set(&stats, info.key, jsondoc.Number(fmt.tprintf("%v", values[stat])))
				if stat in setup.stats_set {
					append(&by_hand, info.key)
				}
			}
		}
		jsondoc.set(&o, "stats", stats)
		jsondoc.set(&o, "stats_by_hand", by_hand)
		jsondoc.set(&o, "category", weapon.setup_category(setup))
	}
	own := make(jsondoc.Array)
	for clip in session.character_clips {
		c := make(jsondoc.Object)
		jsondoc.set(&c, "file", clip.path)
		jsondoc.set(&c, "clip", clip.name)
		jsondoc.set(&c, "plays", clip.reason == "" ? jsondoc.Value(weapon.character_role_label(clip.role, setup.type)) : nil)
		jsondoc.set(&c, "reason", clip.reason != "" ? jsondoc.Value(clip.reason) : nil)
		append(&own, c)
	}
	jsondoc.set(&o, "third_person_clips", own)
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
		jsondoc.set(&bo, "body", bake.body)
		jsondoc.set(&bo, "body_graph", bake.body_graph)
		jsondoc.set(&bo, "clips_model", bake.clips_model)
		jsondoc.set(&bo, "fp_model", bake.fp_model)
		jsondoc.set(&bo, "fp_prefab", bake.fp_prefab)
		jsondoc.set(&bo, "weapon_prefab", bake.weapon_prefab)
		jsondoc.set(&bo, "ammo", bake.ammo)
		jsondoc.set(&bo, "entry", bake.entry)
		jsondoc.set(&bo, "icon", bake.icon)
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

// What the Weapon Importer's window would run, as `toolgun weapon` flags.
// A type, holdtype or eye left nil is the analysis's own pick.
Weapon_Command :: struct {
	path:       string,
	project:    string,
	folder:     string,
	name:       string,
	character:  weapon.Character_Kind,
	type:       Maybe(weapon.Weapon_Type),
	hold:       Maybe(int),
	eye:        Maybe(weapon.Vec3),
	eye_angles: Maybe(weapon.Vec3),
	fov:        Maybe(f32),
	eye_auto:   bool,
	// The weapon's offset in the hand and the hands placed by hand.
	offset:        Maybe(weapon.Vec3),
	offset_angles: Maybe(weapon.Vec3),
	hand_right:    Maybe(weapon.Vec3),
	hand_left:     Maybe(weapon.Vec3),
	// First-person arms left off a gun that has none.
	arms_off:   bool,
	// The stats set by hand.
	stats:      weapon.Weapon_Stats,
	stats_set:  bit_set[weapon.Weapon_Stat],
	// Its attachments; an empty list set takes a setup's away.
	attachments:     []weapon.Attachment,
	attachments_set: bool,
	// What is heard and seen, where the casings come out, what a throwable
	// does, and the looks.
	sounds:     [weapon.Sound_Action]weapon.Sound_Choice,
	effects:    [weapon.Effect_Kind]weapon.Effect,
	eject:      Maybe(weapon.Vec3),
	throw:      Maybe(weapon.Throw_Kind),
	skins:      []weapon.Skin,
	// "" follows the type, as an automatic thumbnail's framing does.
	category:   string,
	thumbnail:  weapon.Thumbnail,
	// The third-person files chosen by hand, or that none are used.
	character_files_use: weapon.Character_Files,
	character_files:     []string,
	dry_run:    bool,
}

weapon_command :: proc(c: Weapon_Command) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "weapon", c.path != "" ? c.path : "FILE.fbx")
	if c.project != "" {
		append(&args, "--project", c.project)
	}
	if c.folder != "" {
		append(&args, "--folder", c.folder)
	}
	if c.name != "" {
		append(&args, "--name", c.name)
	}
	if c.character != .Citizen {
		append(&args, "--character", weapon.CHARACTER_NAMES[c.character])
	}
	if t, ok := c.type.?; ok {
		append(&args, "--type", strings.to_lower(weapon.weapon_type_name(t), context.temp_allocator))
	}
	if h, ok := c.hold.?; ok {
		append(&args, "--hold", fmt.tprint(h))
	}
	three :: proc(v: weapon.Vec3) -> string {
		return fmt.tprintf("%s,%s,%s", short_number(v.x), short_number(v.y), short_number(v.z))
	}
	if c.eye_auto {
		append(&args, "--eye-auto")
	}
	if e, ok := c.eye.?; ok {
		append(&args, "--eye", three(e))
	}
	if e, ok := c.eye_angles.?; ok {
		append(&args, "--eye-angles", three(e))
	}
	if f, ok := c.fov.?; ok {
		append(&args, "--fov", short_number(f))
	}
	grip_flags := [4]string{"--offset", "--offset-angles", "--hand-r", "--hand-l"}
	grip_values := [4]Maybe(weapon.Vec3){c.offset, c.offset_angles, c.hand_right, c.hand_left}
	for flag, k in grip_flags {
		if v, ok := grip_values[k].?; ok {
			append(&args, flag, three(v))
		}
	}
	if c.arms_off {
		append(&args, "--arms", "off")
	}
	if c.stats_set != {} {
		parts := make([dynamic]string, context.temp_allocator)
		for stat in c.stats_set {
			append(&parts, fmt.tprintf("%s=%s", weapon.STATS[stat].key, stat_text(stat, c.stats[stat])))
		}
		append(&args, "--stats", strings.join(parts[:], ",", context.temp_allocator))
	}
	if text := weapon_sounds_flag(c.sounds); text != "" {
		append(&args, "--sounds", text)
	}
	for effect, kind in c.effects {
		if effect.use != .Standard {
			append(&args, fmt.tprintf("--%s", weapon.EFFECT_KEYS[kind][0]), effect.use == .Off ? "off" : effect.prefab)
		}
	}
	if at, ok := c.eject.?; ok {
		append(&args, "--eject", three(at))
	}
	if kind, ok := c.throw.?; ok {
		append(&args, "--throw", weapon.THROW_KINDS[kind][0])
	}
	if len(c.skins) > 0 {
		append(&args, "--skins", weapon_skins_flag(c.skins))
	}
	if len(c.attachments) > 0 {
		attach, settings := weapon_attach_flags(c.attachments)
		append(&args, "--attach", attach)
		if settings != "" {
			append(&args, "--attach-set", settings)
		}
	} else if c.attachments_set {
		append(&args, "--attach", "none")
	}
	if c.character_files_use == .Off {
		append(&args, "--third-person", "off")
	} else if c.character_files_use == .Files && len(c.character_files) > 0 {
		append(&args, "--third-person", strings.join(c.character_files, ",", context.temp_allocator))
	}
	if c.category != "" {
		append(&args, "--category", c.category)
	}
	if c.thumbnail.image != "" {
		append(&args, "--thumbnail", c.thumbnail.image)
	}
	if c.thumbnail.views != {} {
		for flag, kind in ([weapon.Thumbnail_Kind]string{.Menu = "--thumbnail-menu", .Icon = "--thumbnail-icon"}) {
			parts := make([dynamic]string, context.temp_allocator)
			for info, value in weapon.THUMBNAIL_VALUES {
				if v := c.thumbnail.views[kind][value]; v != weapon.THUMBNAIL_DEFAULTS[kind][value] {
					append(&parts, fmt.tprintf("%s=%s", info.key, short_number(v)))
				}
			}
			if len(parts) > 0 {
				append(&args, flag, strings.join(parts[:], ",", context.temp_allocator))
			}
		}
	}
	if c.dry_run {
		append(&args, "--dry-run")
	}
	return toolgun_command(..args[:])
}

@(private = "file")
flag_quoted :: proc(path: string) -> string {
	return strings.contains_any(path, ",;") ? fmt.tprintf("\"%s\"", path) : path
}

// The sounds chosen by hand as --sounds takes them; "" for none.
weapon_sounds_flag :: proc(sounds: [weapon.Sound_Action]weapon.Sound_Choice) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for choice, action in sounds {
		switch {
		case choice.use == .Off:
			append(&parts, fmt.tprintf("%s=off", weapon.SOUND_ACTIONS[action].key))
		case choice.use == .Files && len(choice.files) > 0:
			files := make([dynamic]string, context.temp_allocator)
			for file in choice.files {
				append(&files, flag_quoted(file))
			}
			append(&parts, fmt.tprintf("%s=%s", weapon.SOUND_ACTIONS[action].key, strings.join(files[:], ",", context.temp_allocator)))
		}
	}
	return strings.join(parts[:], ";", context.temp_allocator)
}

// A weapon's looks as --skins takes them.
weapon_skins_flag :: proc(skins: []weapon.Skin) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for skin in skins {
		put := make([dynamic]string, context.temp_allocator)
		if skin.source != "" {
			append(&put, flag_quoted(skin.source))
		}
		if skin.tint != weapon.SKIN_WHITE || skin.source == "" {
			append(&put, fmt.tprintf("tint=%s %s %s", short_number(skin.tint.x), short_number(skin.tint.y), short_number(skin.tint.z)))
		}
		if skin.material != "" {
			append(&put, fmt.tprintf("material=%s", skin.material))
		}
		if skin.first {
			append(&put, "first")
		}
		append(&parts, fmt.tprintf("%s=%s", skin.name, strings.join(put[:], ",", context.temp_allocator)))
	}
	return strings.join(parts[:], ";", context.temp_allocator)
}

// What a skin changes, or why it changes nothing.
weapon_skin_text :: proc(skin: weapon.Skin, error: string) -> string {
	if error != "" {
		return fmt.tprintf("left out, %s", error)
	}
	parts := make([dynamic]string, context.temp_allocator)
	if skin.source != "" {
		append(&parts, weapon.file_name_of(skin.source))
	}
	if skin.tint != weapon.SKIN_WHITE {
		append(&parts, fmt.tprintf("tinted %s %s %s", short_number(skin.tint.x), short_number(skin.tint.y), short_number(skin.tint.z)))
	}
	if skin.material != "" {
		append(&parts, fmt.tprintf("on %s", skin.material))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}

// A list of attachments as --attach and --attach-set take it, only what
// differs from the part's own settings.
weapon_attach_flags :: proc(list: []weapon.Attachment) -> (attach, settings: string) {
	names := make([dynamic]string, context.temp_allocator)
	changed := make([dynamic]string, context.temp_allocator)
	on := weapon.attach_fitted(list)
	for part, i in list {
		stock, made := weapon.attach_made(part.source)
		if !made {
			stock = weapon.attach_from_file(part.source, context.temp_allocator)
		}
		text := part.source
		if part.slot != stock.slot {
			text = fmt.tprintf("%s:%s", text, weapon.ATTACH_SLOTS[part.slot].key)
			if !weapon.attach_effect_fits(part.slot, stock.effect) {
				stock.effect = .None
			}
		}
		// The first of a place is on it unless it is said not to be.
		first := true
		for other in list[:i] {
			first &&= other.slot != part.slot || !other.fitted
		}
		if first && on[part.slot] != i {
			text = fmt.tprintf("%s:off", text)
		}
		append(&names, text)
		put := make([dynamic]string, context.temp_allocator)
		number :: proc(put: ^[dynamic]string, key: string, v, stock: f32) {
			if abs(v - stock) > 1e-4 {
				append(put, fmt.tprintf("%s=%s", key, short_number(v)))
			}
		}
		for key, k in ([3]string{"x", "y", "z"}) {
			number(&put, key, part.offset[k], 0)
		}
		for key, k in ([3]string{"pitch", "yaw", "roll"}) {
			number(&put, key, part.angles[k], 0)
		}
		number(&put, "scale", part.scale, 1)
		number(&put, "aim", part.aim, 0)
		if part.view != stock.view {
			append(&put, fmt.tprintf("scope=%s", weapon.SCOPE_VIEWS[part.view][0]))
		}
		for key, k in ([3]string{"lens-x", "lens-y", "lens-z"}) {
			number(&put, key, part.lens_move[k], 0)
		}
		number(&put, "lens-size", part.lens_size, 0)
		quoted :: proc(path: string) -> string {
			return strings.contains_any(path, ",;") ? fmt.tprintf("\"%s\"", path) : path
		}
		if part.lens_file != "" {
			append(&put, fmt.tprintf("lens=%s", quoted(part.lens_file)))
		}
		if part.look.reticle == .Image {
			if part.look.image != "" {
				append(&put, fmt.tprintf("reticle=%s", quoted(part.look.image)))
			}
		} else if part.look.reticle != stock.look.reticle {
			append(&put, fmt.tprintf("reticle=%s", weapon.RETICLES[part.look.reticle][0]))
		}
		number(&put, "reticle-size", part.look.size, stock.look.size)
		number(&put, "reticle-line", part.look.line, stock.look.line)
		number(&put, "rim", part.look.rim, stock.look.rim)
		if part.look.tint != stock.look.tint {
			append(&put, fmt.tprintf("tint=%s %s %s", short_number(part.look.tint.x), short_number(part.look.tint.y), short_number(part.look.tint.z)))
		}
		if part.effect != stock.effect {
			append(&put, fmt.tprintf("effect=%s", weapon.ATTACH_EFFECTS[part.effect][0]))
		}
		if part.night != stock.night {
			style := weapon.night_style(part.night.style)
			if part.night.style != .Image {
				append(&put, fmt.tprintf("night=%s", weapon.NIGHT_STYLES[part.night.style][0]))
			} else if part.night.image != "" {
				append(&put, fmt.tprintf("night=%s", quoted(part.night.image)))
			}
			if part.night.color != style.color {
				append(&put, fmt.tprintf("night-color=%s %s %s", short_number(part.night.color.x), short_number(part.night.color.y), short_number(part.night.color.z)))
			}
			number(&put, "night-brightness", part.night.brightness, style.brightness)
			number(&put, "night-contrast", part.night.contrast, style.contrast)
			number(&put, "night-grain", part.night.grain, style.grain)
		}
		if part.sound != "" {
			append(&put, fmt.tprintf("sound=%s", quoted(part.sound)))
		}
		if part.color != stock.color {
			append(&put, fmt.tprintf("color=%s %s %s", short_number(part.color.x), short_number(part.color.y), short_number(part.color.z)))
		}
		for info, stat in weapon.ATTACH_STATS {
			number(&put, info.key, part.stats[stat], stock.stats[stat])
		}
		if len(put) > 0 {
			append(&changed, fmt.tprintf("%s:%s", made ? part.source : weapon.file_name_of(part.source), strings.join(put[:], ",", context.temp_allocator)))
		}
	}
	return strings.join(names[:], ",", context.temp_allocator), strings.join(changed[:], ";", context.temp_allocator)
}

// What an attachment changes, in a line: "+25% zoom" is "1.25x zoom".
weapon_attach_text :: proc(part: weapon.Attachment) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for info, stat in weapon.ATTACH_STATS {
		v := part.stats[stat]
		if stat == .Zoom {
			if part.slot == .Sight && v > 1 {
				append(&parts, fmt.tprintf("%sx zoom", short_number(v)))
			}
		} else if v != 0 {
			append(&parts, fmt.tprintf("%s%s%% %s", v > 0 ? "+" : "", short_number(v), strings.to_lower(info.label, context.temp_allocator)))
		}
	}
	if weapon.attach_through_lens(part) {
		append(&parts, "magnified in its own lens")
		if part.night.style != .Off {
			append(&parts, "night vision")
		}
	}
	if part.sound != "" {
		append(&parts, fmt.tprintf("shots sound like %s", weapon.file_name_of(part.sound)))
	}
	return strings.join(parts[:], ", ", context.temp_allocator)
}

// A number with at most two decimals and no trailing zeros: 12, 3.5, -0.25.
short_number :: proc(v: f32) -> string {
	text := fmt.tprintf("%.2f", v)
	if strings.contains_rune(text, '.') {
		text = strings.trim_right(text, "0")
		text = strings.trim_right(text, ".")
	}
	return text == "-0" ? "0" : text
}
