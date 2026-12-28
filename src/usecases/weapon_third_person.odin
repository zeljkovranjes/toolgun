// The Weapon Importer's third-person animations, baked into stock assets: the
// optional stock animations (StockAnimations, the library's release zip), the
// clips of other rigs retargeted onto the character (RetargeterBridge, here
// toolgun's own retargeter) and the character that plays them. The library
// played them at game time over the character with its WeaponHold component;
// here the character gets a model of its own, a copy of the character's
// ModelDoc with the clips added (s&box has no node that includes another
// model's sequences, so the stock ones are recovered from their compiled
// model and retargeted onto the character) and its graph copied with a state
// machine over the upper body, keyed by the weapon's holdtype and driven by
// the parameters CitizenAnimationHelper already sets (b_attack, b_reload,
// b_deploy).
package usecases

import "core:archive/zip"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:path/slashpath"
import "core:slice"
import "core:strings"

import "../domain"
import weapon "../domain/weapon"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/resource"
import "../formats/vmdl"

WEAPON_STOCK_URL :: "https://github.com/zeljkovranjes/sbox-weapon-importer/releases/download/stock-animations-v1/weapon_importer_stock_animations.zip"
// Under Assets: the only folder the zip may write to.
WEAPON_STOCK_FOLDER :: "weapon_importer/stock"

// The character's own graph, as its model names it.
WEAPON_CHARACTER_GRAPHS := [weapon.Character_Kind]string {
	.Citizen = "models/citizen/citizen.vanmgrph",
	.Human   = "models/citizen_human/animgraphs/human.vanmgrph",
}

// The body model's support hand target (an attachment on the firing hand)
// and the hands closed on the weapon (a single-frame sequence over the
// fingers' weight list).
WEAPON_LEFT_ATTACHMENT :: "wi_hand_L"
WEAPON_GRIP_POSE :: "wi_grip"
WEAPON_GRIP_WEIGHTS :: "wi_grip_fingers"
// A launcher's fire gesture: the character's own, at a quarter of its
// strength (whole, it tips the launcher up by 45 degrees).
WEAPON_LAUNCHER_ATTACK :: "RPG_2H_Attack_Standing_01_delta"
WEAPON_LAUNCHER_ATTACK_WEIGHT :: 0.25

// A project folder (or its .sbproj) as its Assets folder.
@(private = "file")
assets_of :: proc(s: Services, project: string) -> string {
	p := s.files.absolute_path(project, context.temp_allocator)
	if strings.has_suffix(strings.to_lower(p, context.temp_allocator), ".sbproj") {
		p = filepath.dir(p)
	}
	return join({p, "Assets"}, context.temp_allocator)
}

// The stock sequences installed in the project (wi_*, from the compiled stock
// model), none when they are not.
weapon_stock_sequences :: proc(s: Services, project: string, allocator := context.allocator) -> []string {
	if project == "" {
		return nil
	}
	path := join({assets_of(s, project), strings.concatenate({weapon.STOCK_MODEL, "_c"}, context.temp_allocator)}, context.temp_allocator)
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil
	}
	m, error := resource.read_model(data, context.temp_allocator)
	if error != "" {
		return nil
	}
	out := make([dynamic]string, allocator)
	for a in m.animations {
		if strings.has_prefix(a.name, "wi_") {
			append(&out, strings.clone(a.name, allocator))
		}
	}
	return out[:]
}

// Downloads the stock animations (the library's release zip) and unpacks them
// into the project's Assets/weapon_importer/stock (nothing outside it);
// returns the sequences installed.
weapon_stock_install :: proc(s: Services, project: string, allocator := context.allocator) -> (sequences: []string, error: string) {
	assets := assets_of(s, project)
	if s.files.kind(assets) != .Directory {
		return nil, fmt.aprintf("%s has no Assets folder; give the project folder.", project)
	}
	responses := s.http.get_all({WEAPON_STOCK_URL}, context.temp_allocator)
	if len(responses) != 1 || responses[0].error != "" {
		return nil, fmt.aprintf("Download failed: %s", len(responses) == 1 ? responses[0].error : "no response")
	}
	return weapon_stock_unpack(s, assets, responses[0].body, allocator)
}

// Unpacks a stock animation zip into assets (members under weapon_importer/stock only).
weapon_stock_unpack :: proc(s: Services, assets: string, archive: []byte, allocator := context.allocator) -> (sequences: []string, error: string) {
	r: zip.Reader
	if err := zip.open_from_bytes(&r, archive, allocator = context.temp_allocator); err != nil {
		return nil, fmt.aprintf("The download is not a valid stock animation zip: %v", err)
	}
	defer zip.close(&r)
	it := zip.iterator_create(&r)
	defer zip.iterator_destroy(&it)
	model := false
	for fi in zip.iterate(&it) {
		if fi.type != .Regular {
			continue
		}
		// A zip has forward slashes, on Windows too.
		clean := slashpath.clean(fi.path, context.temp_allocator)
		if !strings.has_prefix(clean, WEAPON_STOCK_FOLDER + "/") || strings.contains(clean, "..") {
			continue
		}
		data := make([dynamic]u8, context.temp_allocator)
		if err := zip.extract_current(&it, &data); err != nil {
			return nil, fmt.aprintf("The download is not a valid stock animation zip: %s: %v", fi.path, err)
		}
		target := join({assets, clean}, context.temp_allocator)
		if !s.files.make_directory(filepath.dir(target)) || !s.files.write_file(target, data[:]) {
			return nil, fmt.aprintf("Could not write %s.", target)
		}
		model ||= clean == weapon.STOCK_MODEL + "_c"
	}
	if !model {
		return nil, "The zip holds no stock model."
	}
	project := filepath.dir(assets)
	sequences = weapon_stock_sequences(s, project, allocator)
	if len(sequences) == 0 {
		return nil, "The stock animations were unpacked but their model has no sequence."
	}
	return sequences, ""
}

// Retargets third-person clips of any humanoid rig (files, folders or globs:
// FBX, glTF, BVH, DMX...) onto the character with toolgun's retargeter, into
// <folder>/<name>_<character>_clips.vmdl (the character's model with the
// clips added), and sets them as the weapon's third-person actions by their
// names (Fire, Reload, Draw, Idle...): what the library's RetargeterBridge
// did through the Humanoid Retargeter. clear moves the weapon in the swings
// out of the head (weapon_swing_support); the bake's first pass, whose
// frames the grip is solved in, leaves it.
weapon_third_person_retarget :: proc(s: Services, session: ^Weapon_Session, project, folder, engine: string, dry_run := false, clear := true) -> (model: string, notes: []string, error: string) {
	if engine == "" {
		return "", nil, "Third-person clips need the s&box install (the character's model to retarget onto); none was found."
	}
	roots := make([dynamic]string, context.temp_allocator)
	addon_roots(s, engine, &roots)
	c := session.character
	target := resolve(s, roots[:], c.model)
	if target == "" {
		return "", nil, fmt.aprintf("%s is not in the s&box install at %s.", c.model, engine)
	}
	name := weapon.engine_sequence(session.setup.name)
	model = strings.concatenate({folder, "/", name, "_", weapon.CHARACTER_NAMES[c.kind], "_clips.vmdl"})
	assets := assets_of(s, project)
	out := join({assets, model}, context.temp_allocator)
	if !dry_run {
		// A rebake writes them again: the model and its folder of clips.
		_ = s.files.remove_all(out)
		_ = s.files.remove_all(strings.concatenate({strings.trim_suffix(out, ".vmdl"), "_animations"}, context.temp_allocator))
		if !s.files.make_directory(filepath.dir(out)) {
			return "", nil, fmt.aprintf("Could not write %s.", out)
		}
	}
	sources := make([dynamic]Batch_Source, context.temp_allocator)
	played := make([dynamic]Weapon_Character_Clip, context.temp_allocator)
	names := make(map[string]bool, 16, context.temp_allocator)
	support, swings_held := weapon_swing_support(session, clear)
	for clip in session.character_clips {
		if clip.reason != "" {
			continue
		}
		stem := weapon.engine_sequence(clip.name)
		as := stem
		for n := 2; names[as]; n += 1 {
			as = fmt.aprintf("%s_%d", stem, n)
		}
		names[as] = true
		clips := make([]Append_Clip, 1, context.temp_allocator)
		clips[0] = {clip = clip.take, as_name = as}
		source := Batch_Source{path = clip.path, clips = clips}
		// A two-handed melee weapon's swings keep the support hand on the
		// handle where the arm reaches it.
		if swings_held && weapon_role_is_attack(clip.role) {
			source.support = support
		}
		append(&sources, source)
		append(&played, clip)
	}
	batch, batch_error := retarget_convert_batch(s, {sources = sources[:], convert = {target = target, to = out, options = domain.DEFAULT_RETARGET_OPTIONS, dry_run = dry_run}}, engine)
	if batch_error != "" {
		return "", nil, batch_error
	}
	out_notes := make([dynamic]string)
	setup := &session.setup
	// Clips taken over for a role this time; a role's first clip plays,
	// the rest are its variants.
	taken := make(map[weapon.Animation_Role]bool, 8, context.temp_allocator)
	for item, k in batch.items {
		if item.error != "" {
			append(&out_notes, fmt.aprintf("%s: %s", filepath.base(item.source), item.error))
			continue
		}
		for clip in item.result.converted {
			if note, ok := support_note(clip, played[k].name, support); ok {
				append(&out_notes, note)
			}
		}
		for clip in item.result.written.clips {
			role := played[k].role
			if taken[role] {
				tp := &setup.third_person[role]
				append(&tp.variants, strings.clone(clip.name))
				continue
			}
			taken[role] = true
			setup.third_person[role] = {source = .Sequence, model = model, sequence = strings.clone(clip.name), variants = make([dynamic]string), manual = true}
			append(&out_notes, fmt.aprintf("Third person %s: %s, retargeted from %s.", weapon.role_label(role), clip.name, filepath.base(item.source)))
		}
	}
	return model, out_notes[:], ""
}

// A third-person clip the character plays: a sequence of a model.
@(private)
Body_Clip :: struct {
	model:    string,
	sequence: string,
}

// The attack roles: what b_attack plays.
@(private)
weapon_role_is_attack :: proc(role: weapon.Animation_Role) -> bool {
	#partial switch role {
	case .Fire, .Throw, .Use, .Melee:
		return true
	}
	return false
}

// A melee weapon's swings: the weapon kept out of the head and neck (its
// surface on the firing hand, the parts as capsules, the hand moved out
// where a swing made for another body brings it too close), and a
// two-handed weapon's support hand held on the handle (the stock two-handed
// swings let go of it): its place on the firing hand, as the body model's
// attachment has it. Lengths are measured on the character's left arm.
// false for a firearm (the graph holds its support hand in the fire state).
// Without clear, the weapon is left where the swings take it.
@(private)
weapon_swing_support :: proc(session: ^Weapon_Session, clear := true) -> (support: domain.Support_Hand_Options, ok: bool) {
	rig := &session.rig
	if !session.has_grip || weapon.is_firearm(session.setup.type) {
		return {}, false
	}
	skeleton := &session.character.skeleton
	hand := weapon.hang_bone(rig)
	in_hand := weapon.compose(weapon_hold_local(session), session.grip.weapon_in_hold)
	rest := skeleton.rest_world
	arm_of :: proc(rest: []weapon.XForm, h: ^weapon.Hand_Rig) -> f32 {
		return weapon.distance(rest[h.lower_arm].pos, rest[h.upper_arm].pos) + weapon.distance(rest[h.hand].pos, rest[h.lower_arm].pos)
	}
	support = {anchor = skeleton.bones[hand].name, arm_length = arm_of(rest, rig.has_left ? &rig.left : &rig.right)}
	if clear {
		// At most a few hundred of the surface's points: each frame measures
		// every one against every part.
		step := max(1, len(session.body_points) / 300)
		points := make([dynamic][3]f32)
		for i := 0; i < len(session.body_points); i += step {
			append(&points, weapon.transform_point(in_hand, session.body_points[i]))
		}
		capsules := make([dynamic]domain.Held_Capsule)
		for part in ([]weapon.Body_Part{.Head, .Neck}) {
			c := weapon.BODY_CAPSULES[session.character.kind][part]
			append(&capsules, domain.Held_Capsule{c.bone, c.a, c.b, c.radius, weapon.BODY_MARGIN[part]})
		}
		support.clear = {points[:], capsules[:]}
	}
	if left, has := session.grip.left.?; has && session.setup.use_support_hand && rig.has_left {
		place := weapon.compose(in_hand, left.wrist)
		support.enabled = true
		support.offset = {place.pos, place.rot, {1, 1, 1}}
	}
	return support, true
}

// The weapon's third-person actions played over the character and the clips
// they play, or false when every action stays the character's graph and no
// hand needs locking: a support hand is held on its target after the
// character's own gestures and clips (they move the arms after its IK).
@(private)
weapon_character_overlay :: proc(setup: ^weapon.Weapon_Setup, lock_hands: bool) -> (overlay: vmdl.Character_Overlay, clips: []Body_Clip, ok: bool) {
	used := make([dynamic]Body_Clip, context.temp_allocator)
	// The first of roles with a clip, one the user set (a retargeted clip)
	// before a guessed one.
	pick :: proc(setup: ^weapon.Weapon_Setup, used: ^[dynamic]Body_Clip, roles: ..weapon.Animation_Role) -> []string {
		for manual in ([2]bool{true, false}) {
			for role in roles {
				tp, has := setup.third_person[role]
				if !has || tp.source != .Sequence || tp.sequence == "" || (manual && !tp.manual) {
					continue
				}
				out := make([dynamic]string, context.temp_allocator)
				append(&out, tp.sequence)
				for v in tp.variants {
					if v != tp.sequence {
						append(&out, v)
					}
				}
				for seq in out {
					clip := Body_Clip{tp.model, seq}
					if !slice.contains(used[:], clip) {
						append(used, clip)
					}
				}
				return out[:]
			}
		}
		return nil
	}
	actions := make([dynamic]vmdl.Overlay_Action, context.temp_allocator)
	if idle := pick(setup, &used, .Idle); len(idle) > 0 {
		overlay.idle = idle[0]
	}
	// What the helper's parameters start: an attack (or the throw, or the
	// use of an item), the reload and the draw. A firearm's fire keeps the
	// support hand on the weapon in the graph; a swing leaves it to its clip
	// (a two-handed swing's clip holds it on the handle where the arm
	// reaches: weapon_swing_support), and a throw, a reload and a draw let go.
	if seq := pick(setup, &used, .Fire, .Throw, .Use, .Melee); len(seq) > 0 {
		append(&actions, vmdl.Overlay_Action{"Attack", "b_attack", seq, weapon.is_firearm(setup.type)})
	}
	if seq := pick(setup, &used, .Reload, .Tactical_Reload, .Empty_Reload); len(seq) > 0 {
		append(&actions, vmdl.Overlay_Action{"Reload", "b_reload", seq, false})
	}
	if seq := pick(setup, &used, .Draw); len(seq) > 0 {
		append(&actions, vmdl.Overlay_Action{"Draw", "b_deploy", seq, false})
	}
	if overlay.idle == "" && len(actions) == 0 && !lock_hands {
		return {}, nil, false
	}
	overlay.hold_type = weapon.effective_hold_type(setup)
	overlay.actions = actions[:]
	return overlay, used[:], true
}

// The character model and graph playing the weapon's third-person clips,
// written beside the weapon (<folder>/<name>_<character>_body.vmdl and
// .vanmgrph): "" when every action stays the character's own. The model is
// the character's own ModelDoc with the graph swapped, the retargeted clips'
// AnimFiles added and the sequences of other models (the stock animations)
// retargeted onto it from their compiled clips. A support hand gets its
// target as an attachment on the firing hand (the graph solves it every
// tick), clips get the hands closed on the weapon over their fingers, and a
// launcher gets a damped fire gesture.
@(private)
weapon_character_body :: proc(b: ^Bake, engine: string, dry_run: bool) -> (body: string, error: string) {
	session := b.session
	left, support := session.grip.left.?
	lock := session.has_grip && support && session.setup.use_support_hand
	launcher := session.setup.type == .Launcher
	overlay, clips, ok := weapon_character_overlay(&session.setup, lock || launcher)
	if !ok {
		return "", ""
	}
	if lock {
		overlay.left_attachment = WEAPON_LEFT_ATTACHMENT
	}
	if launcher {
		overlay.attack_delta = WEAPON_LAUNCHER_ATTACK
		overlay.attack_weight = WEAPON_LAUNCHER_ATTACK_WEIGHT
	}
	grip := session.has_grip && len(clips) > 0 && len(session.grip.posed.locals) == len(session.character.skeleton.bones)
	if grip {
		overlay.grip_pose = WEAPON_GRIP_POSE
		overlay.grip_weights = WEAPON_GRIP_WEIGHTS
	}
	if engine == "" {
		return "", "The third-person animations need the s&box install (the character's model and graph to copy); none was found, so the character plays its own."
	}
	c := session.character
	roots := make([dynamic]string, context.temp_allocator)
	addon_roots(b.s, engine, &roots)
	character := resolve(b.s, roots[:], c.model)
	if character == "" {
		return "", fmt.aprintf("%s is not in the s&box install at %s; the character plays its own animations.", c.model, engine)
	}
	graph_file := resolve(b.s, roots[:], WEAPON_CHARACTER_GRAPHS[c.kind])
	if graph_file == "" {
		return "", fmt.aprintf("%s is not in the s&box install at %s; the character plays its own animations.", WEAPON_CHARACTER_GRAPHS[c.kind], engine)
	}
	graph_text, read_ok := b.s.files.read_file(graph_file, context.temp_allocator)
	if !read_ok {
		return "", fmt.aprintf("Cannot read %s.", graph_file)
	}
	stem := strings.concatenate({b.folder, "/", b.name, "_", weapon.CHARACTER_NAMES[c.kind], "_body"}, context.temp_allocator)
	graph := strings.concatenate({stem, ".vanmgrph"}, context.temp_allocator)

	// The retargeted clips' model is the character with the clips added: its
	// AnimFiles come along. The character's own sequences need nothing;
	// other models' are recovered and retargeted onto it.
	clips_model := strings.concatenate({b.folder, "/", b.name, "_", weapon.CHARACTER_NAMES[c.kind], "_clips.vmdl"}, context.temp_allocator)
	use_clips := false
	recovered := make([dynamic]Body_Clip, context.temp_allocator)
	for clip in clips {
		switch clip.model {
		case clips_model:
			use_clips = true
		case "", c.model:
		case:
			append(&recovered, clip)
		}
	}
	body = strings.concatenate({stem, ".vmdl"})
	out := join({b.assets, body}, context.temp_allocator)
	model_text: []byte
	if !dry_run {
		// A rebake writes them again: the model and its clips.
		_ = b.s.files.remove_all(out)
		_ = b.s.files.remove_all(join({b.assets, stem}, context.temp_allocator))
		_ = b.s.files.remove_all(join({b.assets, strings.concatenate({stem, "_animations"}, context.temp_allocator)}, context.temp_allocator))
	}
	if len(recovered) > 0 && !dry_run {
		// A two-handed melee weapon's swings keep the support hand on the
		// handle where the arm reaches it (the graph leaves the hand to the
		// clip there: forced on, it folded the arm into the back).
		support, swings_held := weapon_swing_support(session)
		held := make([dynamic]string, context.temp_allocator)
		if swings_held && support.enabled && overlay.idle != "" {
			// The hold too: the Citizen's left hand hung up to 4 in short.
			append(&held, overlay.idle)
		}
		for action in overlay.actions {
			if swings_held && action.parameter == "b_attack" {
				append(&held, ..action.sequences)
			}
		}
		holds := make(map[string]f32, 4, context.temp_allocator)
		if e := weapon_body_retarget(b, engine, roots[:], character, out, recovered[:], held[:], support, &holds); e != "" {
			return "", e
		}
		weapon_keep_two_handed_swings(b, &overlay, holds)
		model_text, read_ok = b.s.files.read_file(out, context.temp_allocator)
	} else {
		model_text, read_ok = b.s.files.read_file(character, context.temp_allocator)
	}
	// The graph, with the swings kept (weapon_keep_two_handed_swings).
	text, graph_error := vmdl.overlay_character_graph1(string(graph_text), overlay, context.temp_allocator)
	if graph_error != "" {
		return "", fmt.aprintf("%s: %s", WEAPON_CHARACTER_GRAPHS[c.kind], graph_error)
	}
	put_text(b, graph, text)
	if !read_ok {
		return "", fmt.aprintf("Cannot read %s.", len(recovered) > 0 && !dry_run ? out : character)
	}
	doc, parse_error := kv3.parse_document(string(model_text), context.temp_allocator)
	root := kv3.member(&doc.root, "rootNode")
	if parse_error != "" || root == nil {
		return "", fmt.aprintf("%s: %s", c.model, parse_error != "" ? parse_error : "no rootNode")
	}
	if use_clips {
		clips_text, clips_ok := b.s.files.read_file(join({b.assets, clips_model}, context.temp_allocator), context.temp_allocator)
		if !clips_ok {
			return "", fmt.aprintf("Cannot read %s; retarget the third-person clips again.", clips_model)
		}
		clips_doc, clips_error := kv3.parse_document(string(clips_text), context.temp_allocator)
		if clips_error != "" {
			return "", fmt.aprintf("%s: %s", clips_model, clips_error)
		}
		add_anim_files(root, kv3.member(&clips_doc.root, "rootNode"))
	}
	rig := &session.rig
	bones := c.skeleton.bones
	// Lengths go into the model in its source units: its ScaleAndMirror
	// scales attachment offsets and clips on the way to inches (the
	// Citizen's and the Human's sources are in centimetres, 0.3937). In
	// inches, the support hand's target landed at 1/2.54 of its place (13.4
	// in short of the remington's pump) and the closed fingers shrank, the
	// handle 2.8 in off the fist's hole.
	units, units_error := domain.smartport_source_scale(doc)
	if units_error != "" {
		return "", fmt.aprintf("%s: %s", c.model, units_error)
	}
	if lock {
		// Where the prefab hangs the weapon (the hold bone as solved, in its
		// parent) and the support hand on it.
		hand := bones[rig.hold_bone].parent
		target := weapon.compose(weapon.compose(weapon_hold_local(session), session.grip.weapon_in_hold), left.wrist)
		append(&model_list(root, "AttachmentList").items, vmdl.attachment_node({WEAPON_LEFT_ATTACHMENT, bones[hand].name, target.pos / units, target.rot}))
	}
	if grip {
		// The solved pose (both hands closed on the weapon) as one still
		// frame, laid over the clips' fingers, metacarpals included: the
		// stock clips' cupped metacarpals left the closed fingers 0.5 in off
		// the solve, the handle at the fingertips.
		fingers := make([dynamic]string, context.temp_allocator)
		add_hand :: proc(fingers: ^[dynamic]string, hand: ^weapon.Hand_Rig, bones: []weapon.Bone) {
			for &f in hand.fingers {
				if len(f.joints) == 0 {
					continue
				}
				for b := bones[f.joints[0]].parent; b >= 0 && b != hand.hand; b = bones[b].parent {
					if !slice.contains(fingers[:], bones[b].name) {
						append(fingers, bones[b].name)
					}
				}
				for j in f.joints {
					append(fingers, bones[j].name)
				}
			}
		}
		add_hand(&fingers, &rig.right, bones)
		if lock && rig.has_left {
			add_hand(&fingers, &rig.left, bones)
		}
		append(&model_list(root, "WeightListList").items, vmdl.weight_list_node(WEAPON_GRIP_WEIGHTS, fingers[:]))
		file := strings.concatenate({stem, "_animations/", WEAPON_GRIP_POSE, ".dmx"}, context.temp_allocator)
		append(&model_list(root, "AnimationList").items, vmdl.anim_file_node(WEAPON_GRIP_POSE, file, false))
		locals := session.grip.posed.locals
		n := len(locals)
		positions := make([][3]f32, 2 * n, context.temp_allocator)
		rotations := make([]quaternion128, 2 * n, context.temp_allocator)
		for x, k in locals {
			m := to_model_xform(x)
			positions[k], positions[n + k] = m.translation / units, m.translation / units
			rotations[k], rotations[n + k] = m.rotation, m.rotation
		}
		skeleton := export_skeleton_of(&c.skeleton)
		for &bone in skeleton.bones {
			bone.rest.translation /= units
		}
		skeleton.unit_meters *= units
		put_bytes(b, file, dmx.write_recovered_animation({skeleton = skeleton, fps = 30, frames = 2, positions = positions, rotations = rotations}, WEAPON_GRIP_POSE, context.temp_allocator))
	}
	kv3.set(root, "anim_graph_name", kv3.make_string(graph))
	put_text(b, body, kv3.write_document(doc, allocator = context.temp_allocator))
	return body, ""
}

// The children of a ModelDoc root's list of this class (AnimationList,
// AttachmentList...), the list added when it has none.
@(private = "file")
model_list :: proc(root: ^kv3.Node, class: string) -> ^kv3.Node {
	children := kv3.member(root, "children")
	if children == nil {
		kv3.set(root, "children", kv3.make_array())
		children = kv3.member(root, "children")
	}
	for &n in children.items {
		if kv3.text_of(&n, "_class") == class {
			if list := kv3.member(&n, "children"); list != nil {
				return list
			}
			kv3.set(&n, "children", kv3.make_array())
			return kv3.member(&n, "children")
		}
	}
	list := kv3.make_object()
	kv3.set(&list, "_class", kv3.make_string(class))
	kv3.set(&list, "children", kv3.make_array())
	append(&children.items, list)
	return kv3.member(&children.items[len(children.items) - 1], "children")
}

// The AnimFiles of from's animation list that into lacks (by name), added to
// into's.
@(private = "file")
add_anim_files :: proc(into, from: ^kv3.Node) {
	source := from != nil ? model_list(from, "AnimationList") : nil
	if source == nil {
		return
	}
	target := model_list(into, "AnimationList")
	outer: for &n in source.items {
		if kv3.text_of(&n, "_class") != "AnimFile" {
			continue
		}
		name := kv3.text_of(&n, "name")
		for &m in target.items {
			if kv3.text_of(&m, "_class") == "AnimFile" && kv3.text_of(&m, "name") == name {
				continue outer
			}
		}
		append(&target.items, n)
	}
}

// Recovers each clip from its model's compiled file (the project's, else the
// install's) as a DMX and retargets them onto the character into out (a copy
// of the character's model with the clips added), the support hand held as
// support has it in the sequences held; holds gets how much of the hold each
// of those took (Support_Hand_Report.mean_hold).
@(private = "file")
weapon_body_retarget :: proc(b: ^Bake, engine: string, roots: []string, character, out: string, clips: []Body_Clip, held: []string, support: domain.Support_Hand_Options, holds: ^map[string]f32) -> string {
	sources_dir := strings.concatenate({strings.trim_suffix(out, ".vmdl"), "_sources"}, context.temp_allocator)
	defer _ = b.s.files.remove_all(sources_dir)
	models := make(map[string]resource.Model, 4, context.temp_allocator)
	sources := make([dynamic]Batch_Source, context.temp_allocator)
	for clip in clips {
		m, have := models[clip.model]
		if !have {
			compiled := strings.concatenate({clip.model, "_c"}, context.temp_allocator)
			path := join({b.assets, compiled}, context.temp_allocator)
			if b.s.files.kind(path) != .File {
				path = resolve(b.s, roots, compiled)
			}
			data: []byte
			ok := false
			if path != "" {
				data, ok = b.s.files.read_file(path, context.temp_allocator)
			}
			if !ok {
				return fmt.aprintf("%s is not compiled in the project or the install; install the stock animations again, or pick another clip.", clip.model)
			}
			read_error: string
			if m, read_error = resource.read_model(data, context.temp_allocator); read_error != "" {
				return fmt.aprintf("%s: %s", compiled, read_error)
			}
			models[clip.model] = m
		}
		index := -1
		for a, i in m.animations {
			if strings.equal_fold(a.name, clip.sequence) {
				index = i
				break
			}
		}
		if index < 0 {
			return fmt.aprintf("%s has no sequence %s.", clip.model, clip.sequence)
		}
		file := join({sources_dir, strings.concatenate({clip.sequence, ".dmx"}, context.temp_allocator)}, context.temp_allocator)
		if written := write_clip(b.s, &m, m.animations[index], nil, 1, file); written.error != "" {
			return fmt.aprintf("%s: %s", clip.sequence, written.error)
		}
		names := make([]Append_Clip, 1, context.temp_allocator)
		names[0] = {as_name = clip.sequence}
		source := Batch_Source{path = file, clips = names}
		if slice.contains(held, clip.sequence) {
			source.support = support
		}
		append(&sources, source)
	}
	batch, batch_error := retarget_convert_batch(b.s, {sources = sources[:], convert = {target = character, to = out, options = domain.DEFAULT_RETARGET_OPTIONS}}, engine, context.temp_allocator)
	if batch_error != "" {
		return fmt.aprintf("Retargeting the third-person clips onto %s: %s", filepath.base(character), batch_error)
	}
	for item, i in batch.items {
		if item.error != "" {
			return fmt.aprintf("Retargeting %s onto %s: %s", filepath.base(item.source), filepath.base(character), item.error)
		}
		for clip in item.result.converted {
			if note, ok := support_note(clip, clips[i].sequence, support); ok {
				append(&b.result.notes, note)
			}
			if clip.report.support.frames > 0 {
				holds[clips[i].sequence] = clip.report.support.mean_hold
			}
		}
	}
	return ""
}

// The poses the character plays the weapon's third-person clips in, as the
// weapon in its hand meets them (weapon.hold_frame), every third frame, the
// idle's frames marked as the weapon's rest. For the solve (baked false)
// the stock clips are retargeted onto the character here, swings with the
// support hand held but the weapon not yet moved out of the head, and
// those of other rigs read as weapon_third_person_retarget wrote them (also
// without); baked reads the clips as the bake wrote them, swings moved out
// of the head (keep_held_clear), for the bake's report. The solve keeps
// the weapon clear of the head and body in all of them: the stock idles
// hold the hand otherwise than the hold pose the grip is solved in (the
// katana's blade stood in front of the Citizen's face, the machete's lay
// along its forearm), and a swing from another rig took the sledgehammer's
// head into its face. None for a firearm (aimed, its clips the
// character's own) or a weapon whose clips are all the character's.
@(private)
weapon_clip_frames :: proc(b: ^Bake, engine: string, baked: bool) -> (frames: []weapon.Hold_Frame, error: string) {
	session := b.session
	if engine == "" || weapon.is_firearm(session.setup.type) {
		return nil, ""
	}
	overlay, clips, ok := weapon_character_overlay(&session.setup, false)
	if !ok {
		return nil, ""
	}
	c := session.character
	stem := strings.concatenate({b.folder, "/", b.name, "_", weapon.CHARACTER_NAMES[c.kind]}, context.temp_allocator)
	clips_model := strings.concatenate({stem, "_clips.vmdl"}, context.temp_allocator)
	recovered := make([dynamic]Body_Clip, context.temp_allocator)
	retargeted := false
	for clip in clips {
		switch clip.model {
		case clips_model:
			retargeted = true
		case "", c.model:
		case:
			append(&recovered, clip)
		}
	}
	all := make([dynamic]weapon.Hold_Frame)
	if len(recovered) > 0 && baked {
		read, e := weapon_frames_of(b, engine, join({b.assets, strings.concatenate({stem, "_body.vmdl"}, context.temp_allocator)}, context.temp_allocator), clips, overlay.idle)
		if e != "" {
			return nil, e
		}
		append(&all, ..read)
	} else if len(recovered) > 0 {
		roots := make([dynamic]string, context.temp_allocator)
		addon_roots(b.s, engine, &roots)
		character := resolve(b.s, roots[:], c.model)
		if character == "" {
			return nil, fmt.aprintf("%s is not in the s&box install at %s.", c.model, engine)
		}
		out := join({b.assets, strings.concatenate({stem, "_frames.vmdl"}, context.temp_allocator)}, context.temp_allocator)
		defer {
			_ = b.s.files.remove_all(out)
			_ = b.s.files.remove_all(strings.trim_suffix(out, ".vmdl"))
		}
		// The swings with the support hand held, as the body model plays
		// them; their notes come with the body model.
		support, swings_held := weapon_swing_support(session, clear = false)
		held := make([dynamic]string, context.temp_allocator)
		if swings_held && support.enabled && overlay.idle != "" {
			// The hold too: the Citizen's left hand hung up to 4 in short.
			append(&held, overlay.idle)
		}
		for action in overlay.actions {
			if swings_held && action.parameter == "b_attack" {
				append(&held, ..action.sequences)
			}
		}
		holds := make(map[string]f32, 1, context.temp_allocator)
		notes := len(b.result.notes)
		retarget_error := weapon_body_retarget(b, engine, roots[:], character, out, recovered[:], held[:], support, &holds)
		resize(&b.result.notes, notes)
		if retarget_error != "" {
			return nil, retarget_error
		}
		read, e := weapon_frames_of(b, engine, out, clips, overlay.idle)
		if e != "" {
			return nil, e
		}
		append(&all, ..read)
	}
	if retargeted {
		read, e := weapon_frames_of(b, engine, join({b.assets, clips_model}, context.temp_allocator), clips, overlay.idle)
		if e != "" {
			return nil, e
		}
		append(&all, ..read)
	}
	return all[:], ""
}

// The hold frames of a model's clips that are among clips, every third
// frame (weapon_clip_frames). The model (the character's mesh with it) is
// read into a scratch arena of its own, freed before the next is read.
@(private = "file")
weapon_frames_of :: proc(b: ^Bake, engine, path: string, clips: []Body_Clip, idle: string) -> (frames: []weapon.Hold_Frame, error: string) {
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return nil, "Out of memory reading the clips back."
	}
	defer virtual.arena_destroy(&scratch)
	context.temp_allocator = virtual.arena_allocator(&scratch)
	session := b.session
	c := session.character
	rig := &session.rig
	source, open_error := retarget_open(b.s, path, context.temp_allocator, engine, images = false)
	if open_error != "" {
		return nil, fmt.aprintf("%s: %s", filepath.base(path), open_error)
	}
	n := len(source.skeleton.bones)
	names := make([]string, n, context.temp_allocator)
	for bone, i in source.skeleton.bones {
		names[i] = bone.name
	}
	reference := weapon.pose_world_of(&session.reference)
	facing := weapon.body_facing(&c.skeleton, reference, rig.forward, rig.up)
	hand := c.skeleton.bones[weapon.hang_bone(rig)].name
	forearm := c.skeleton.bones[rig.right.lower_arm].name
	// The model's units against the character's inches, by the forearm.
	rest := make([]weapon.XForm, n, context.temp_allocator)
	for bone, i in source.skeleton.bones {
		local := weapon.XForm{bone.rest.translation, bone.rest.rotation}
		rest[i] = bone.parent >= 0 ? weapon.compose(rest[bone.parent], local) : local
	}
	scale: f32 = 1
	for name, i in names {
		if name == forearm {
			for other, j in names {
				if other == c.skeleton.bones[rig.right.hand].name && weapon.distance(rest[i].pos, rest[j].pos) > 1e-6 {
					scale = weapon.distance(c.skeleton.rest_world[rig.right.lower_arm].pos, c.skeleton.rest_world[rig.right.hand].pos) / weapon.distance(rest[i].pos, rest[j].pos)
				}
			}
		}
	}
	out := make([dynamic]weapon.Hold_Frame)
	world := make([]weapon.XForm, n, context.temp_allocator)
	for info, index in source.clips {
		wanted := false
		for clip in clips {
			wanted ||= strings.equal_fold(clip.sequence, info.name)
		}
		if !wanted {
			continue
		}
		clip, load_error := retarget_load_clip(b.s, source, index, context.temp_allocator)
		if load_error != "" {
			return nil, fmt.aprintf("%s: %s", info.name, load_error)
		}
		for f := 0; f < clip.frames; f += 3 {
			for bone, i in source.skeleton.bones {
				k := f * clip.bone_count + i
				local := weapon.XForm{clip.translations[k], clip.rotations[k]}
				world[i] = bone.parent >= 0 ? weapon.compose(world[bone.parent], local) : local
			}
			if frame, frame_ok := weapon.hold_frame(c.kind, names, world, scale, hand, forearm, facing, strings.equal_fold(info.name, idle)); frame_ok {
				append(&out, frame)
			}
		}
	}
	return out[:], ""
}

// How much of the support hand's hold a two-handed swing must take (on
// average over its frames) to play beside other swings.
WEAPON_SWING_HOLD :: 0.85

// Of a two-handed weapon's swings, those that keep both hands on it: a swing
// that lets go of the handle for long (out of the left arm's reach) is left
// out while another holds; the best one plays when none does.
@(private)
weapon_keep_two_handed_swings :: proc(b: ^Bake, overlay: ^vmdl.Character_Overlay, holds: map[string]f32) {
	for &action in overlay.actions {
		if action.parameter != "b_attack" || len(action.sequences) < 2 {
			continue
		}
		kept := make([dynamic]string, context.temp_allocator)
		best, best_hold := "", f32(-1)
		for sequence in action.sequences {
			hold, has := holds[sequence]
			if !has || hold >= WEAPON_SWING_HOLD {
				append(&kept, sequence)
			}
			if has && hold > best_hold {
				best, best_hold = sequence, hold
			}
		}
		if len(kept) == 0 && best != "" {
			append(&kept, best)
		}
		if len(kept) == len(action.sequences) {
			continue
		}
		left_out := make([dynamic]string, context.temp_allocator)
		for sequence in action.sequences {
			if !slice.contains(kept[:], sequence) {
				append(&left_out, sequence)
			}
		}
		append(&b.result.notes, fmt.aprintf("Third person: the attack plays %s; %s left out, the left arm letting go of the handle for too long.", strings.join(kept[:], ", ", context.temp_allocator), strings.join(left_out[:], ", ", context.temp_allocator)))
		action.sequences = kept[:]
	}
}

// How a swing kept the support hand on the handle, for the bake's notes.
@(private)
support_note :: proc(clip: Converted_Clip, name: string, support: domain.Support_Hand_Options) -> (note: string, ok: bool) {
	r := clip.report.support
	label := clip.name != "" ? clip.name : name
	clear := ""
	if r.pushed_out > 0 {
		clear = fmt.tprintf("the weapon moved out from the head in %d of %d frames, by up to %.1f in", r.pushed_out, r.clear_frames, r.most_pushed * support.arm_length)
		if r.worst_clear < 0 {
			clear = fmt.tprintf("%s (it still comes %.1f in inside its margin)", clear, -r.worst_clear * support.arm_length)
		}
	}
	if r.frames == 0 {
		if clear == "" {
			return "", false
		}
		return fmt.aprintf("Third person %s: %s.", label, clear), true
	}
	note = fmt.tprintf("Third person %s: the support hand stays on the handle in %d of %d frames (worst gap %.2f in), the weapon brought in by up to %.1f in to keep it there", label, r.held, r.frames, r.worst_held_gap * support.arm_length, r.most_brought_in * support.arm_length)
	if r.let_go > 0 {
		note = fmt.tprintf("%s; it lets go in %d where the left arm cannot reach the handle without stretching or folding", note, r.let_go)
	}
	if clear != "" {
		note = fmt.tprintf("%s; %s", note, clear)
	}
	return fmt.aprintf("%s.", note), true
}
