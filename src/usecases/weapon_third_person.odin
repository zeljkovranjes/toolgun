// The Weapon Importer's third-person animations, baked into stock assets: the
// optional stock animations (StockAnimations, the library's release zip), the
// clips of other rigs retargeted onto the character (RetargeterBridge, here
// toolgun's own retargeter) and the character that plays them. The library
// played them at game time over the character with its WeaponHold component;
// here the character gets a model of its own, the stock one with the clips
// added and its graph copied with a state machine over the upper body, keyed
// by the weapon's holdtype and driven by the parameters CitizenAnimationHelper
// already sets (b_attack, b_reload, b_deploy).
package usecases

import "core:archive/zip"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import weapon "../domain/weapon"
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
		clean, _ := filepath.clean(fi.path, context.temp_allocator)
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
// did through the Humanoid Retargeter.
weapon_third_person_retarget :: proc(s: Services, session: ^Weapon_Session, project, folder, engine: string, files: []string, dry_run := false) -> (model: string, notes: []string, error: string) {
	if engine == "" {
		return "", nil, "Third-person clips need the s&box install (the character's model to retarget onto); none was found."
	}
	paths, expand_error := retarget_expand_sources(s, files)
	if expand_error != "" {
		return "", nil, expand_error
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
		_ = s.files.remove_all(strings.trim_suffix(out, ".vmdl"))
		if !s.files.make_directory(filepath.dir(out)) {
			return "", nil, fmt.aprintf("Could not write %s.", out)
		}
	}
	sources := make([]Batch_Source, len(paths), context.temp_allocator)
	for p, i in paths {
		sources[i] = {path = p}
	}
	batch, batch_error := retarget_convert_batch(s, {sources = sources, convert = {target = target, to = out, options = domain.DEFAULT_RETARGET_OPTIONS, dry_run = dry_run}}, engine)
	if batch_error != "" {
		return "", nil, batch_error
	}
	out_notes := make([dynamic]string)
	setup := &session.setup
	// Clips taken over for a role this time; a role's first clip plays,
	// the rest are its variants.
	taken := make(map[weapon.Animation_Role]bool, 8, context.temp_allocator)
	for item in batch.items {
		if item.error != "" {
			append(&out_notes, fmt.aprintf("%s: %s", filepath.base(item.source), item.error))
			continue
		}
		for clip in item.result.written.clips {
			guess := weapon.classify_animation(clip.name, nil, context.temp_allocator)
			role := guess.role
			if role == .Unknown {
				append(&out_notes, fmt.aprintf("%s: no action in its name; set it by hand.", clip.name))
				continue
			}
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

// The weapon's third-person actions played over the character, or false when
// every action stays the character's graph and no hand needs locking: a
// support hand on a firearm is held on its target after the character's own
// gestures (its attack moves the arms after its IK, the left hand left the
// Remington's pump by up to 6.3 in on each shot).
@(private)
weapon_character_overlay :: proc(setup: ^weapon.Weapon_Setup, lock_hands: bool) -> (overlay: vmdl.Character_Overlay, models: []string, ok: bool) {
	used := make([dynamic]string, context.temp_allocator)
	pick :: proc(setup: ^weapon.Weapon_Setup, used: ^[dynamic]string, roles: ..weapon.Animation_Role) -> []string {
		for role in roles {
			tp, has := setup.third_person[role]
			if !has || tp.source != .Sequence || tp.sequence == "" {
				continue
			}
			if !slice.contains(used[:], tp.model) {
				append(used, tp.model)
			}
			out := make([dynamic]string, context.temp_allocator)
			append(&out, tp.sequence)
			for v in tp.variants {
				if v != tp.sequence {
					append(&out, v)
				}
			}
			return out[:]
		}
		return nil
	}
	actions := make([dynamic]vmdl.Overlay_Action, context.temp_allocator)
	if idle := pick(setup, &used, .Idle); len(idle) > 0 {
		overlay.idle = idle[0]
	}
	// What the helper's parameters start: an attack (or the throw, or the
	// use of an item), the reload and the draw.
	if seq := pick(setup, &used, .Fire, .Throw, .Use, .Melee); len(seq) > 0 {
		append(&actions, vmdl.Overlay_Action{"Attack", "b_attack", seq})
	}
	if seq := pick(setup, &used, .Reload, .Tactical_Reload, .Empty_Reload); len(seq) > 0 {
		append(&actions, vmdl.Overlay_Action{"Reload", "b_reload", seq})
	}
	if seq := pick(setup, &used, .Draw); len(seq) > 0 {
		append(&actions, vmdl.Overlay_Action{"Draw", "b_deploy", seq})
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
// .vanmgrph): "" when every action stays the character's own.
@(private)
weapon_character_body :: proc(b: ^Bake, engine: string) -> (body: string, error: string) {
	session := b.session
	_, support := session.grip.left.?
	lock := session.has_grip && support && session.setup.use_support_hand && weapon.is_firearm(session.setup.type)
	overlay, models, ok := weapon_character_overlay(&session.setup, lock)
	if !ok {
		return "", ""
	}
	if engine == "" {
		return "", "The third-person animations need the s&box install (the character's graph to copy); none was found, so the character plays its own."
	}
	c := session.character
	roots := make([dynamic]string, context.temp_allocator)
	addon_roots(b.s, engine, &roots)
	graph_file := resolve(b.s, roots[:], WEAPON_CHARACTER_GRAPHS[c.kind])
	if graph_file == "" {
		return "", fmt.aprintf("%s is not in the s&box install at %s; the character plays its own animations.", WEAPON_CHARACTER_GRAPHS[c.kind], engine)
	}
	graph_text, read_ok := b.s.files.read_file(graph_file, context.temp_allocator)
	if !read_ok {
		return "", fmt.aprintf("Cannot read %s.", graph_file)
	}
	text, graph_error := vmdl.overlay_character_graph1(string(graph_text), overlay, context.temp_allocator)
	if graph_error != "" {
		return "", fmt.aprintf("%s: %s", WEAPON_CHARACTER_GRAPHS[c.kind], graph_error)
	}
	stem := strings.concatenate({b.folder, "/", b.name, "_", weapon.CHARACTER_NAMES[c.kind], "_body"}, context.temp_allocator)
	graph := strings.concatenate({stem, ".vanmgrph"}, context.temp_allocator)
	put_text(b, graph, text)
	// The retargeted clips' model is the character with the clips added: the
	// base. Other models (the stock animations) add their sequences.
	base := c.model
	includes := make([dynamic]string, context.temp_allocator)
	clips_model := strings.concatenate({b.folder, "/", b.name, "_", weapon.CHARACTER_NAMES[c.kind], "_clips.vmdl"}, context.temp_allocator)
	for m in models {
		if m == clips_model {
			base = m
		} else {
			append(&includes, m)
		}
	}
	body = strings.concatenate({stem, ".vmdl"})
	put_text(b, body, kv3.write_document(vmdl.character_body_document(base, graph, includes[:], context.temp_allocator), allocator = context.temp_allocator))
	return body, ""
}
