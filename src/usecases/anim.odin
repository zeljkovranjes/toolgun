// The animation tools' files: opens a model with its clips (and clips from
// other files), reads and writes what the user says about it (NAME.anim.json
// beside the model), and runs the checks.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"

Anim_Session :: struct {
	source:   Retarget_Source,
	ragdoll:  domain.Ragdoll,
	mapping:  domain.Bone_Mapping,
	body:     domain.Anim_Body,
	// How many of source's clips, its last, came from other files, and whether
	// any such file was named.
	added:    int,
	more:     bool,
	// Where the contract is, or would be; found says it is there.
	contract: string,
	found:    bool,
	// As the file has it, in millimetres.
	said:     domain.Anim_Contract,
	notes:    []string,
}

ANIM_CONTRACT_EXTENSION :: ".anim.json"

// Where what the user says of a model is kept: beside it.
anim_contract_path :: proc(path: string, allocator := context.allocator) -> string {
	return strings.concatenate({path[:len(path) - len(filepath.ext(path))], ANIM_CONTRACT_EXTENSION}, allocator)
}

// What the contract beside a model says of its clips; nothing without one.
@(private)
anim_rules_said :: proc(s: Services, model_path: string, allocator := context.allocator) -> (rules: []domain.Anim_Rule, error: string) {
	path := anim_contract_path(model_path, context.temp_allocator)
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return
	}
	contract, contract_error := anim_contract_read(string(data), allocator)
	if contract_error != "" {
		return nil, fmt.aprintf("%s: %s", filepath.base(path), contract_error, allocator = allocator)
	}
	return contract.clips, ""
}

// Whether the clip of one of these names loops, if that is said.
@(private)
anim_rule_loops :: proc(rules: []domain.Anim_Rule, names: []string) -> Maybe(bool) {
	for rule in rules {
		if anim_has_name(names, rule.name) && rule.loops != nil {
			return rule.loops
		}
	}
	return nil
}

// Opens a model, its ragdoll for the weights, and the clips in extra files or
// folders besides its own; images reads its textures as well, to draw it.
// new_contract lets contract_path name a file that is to be made.
anim_open :: proc(s: Services, path: string, clip_files: []string, contract_path, engine_path: string, allocator := context.allocator, images := false, new_contract := false) -> (session: Anim_Session, error: string) {
	context.allocator = allocator
	opened: Ragdoll_Session
	if strings.equal_fold(filepath.ext(path), ".bvh") {
		// Bones alone: looked at without weights or skin.
		opened.source, error = retarget_open(s, path, images = false)
		opened.mapping, _ = retarget_detect(s, opened.source.skeleton, retarget_presets(s, context.temp_allocator))
		opened.unit_meters = opened.source.skeleton.unit_meters
	} else {
		opened, error = ragdoll_open(s, path, engine_path, images = images)
	}
	if error != "" {
		return {}, error
	}
	session.source, session.mapping = opened.source, opened.mapping
	notes := make([dynamic]string)
	// The skeleton's unit as the ragdoll took it: a VMDL's and a DMX's do not
	// say.
	session.source.skeleton.unit_meters = opened.unit_meters
	own := len(session.source.clips)
	for file in clip_files {
		if clip_error := anim_add_clips(s, &session.source, file, &notes); clip_error != "" {
			return {}, clip_error
		}
	}
	session.added, session.more = len(session.source.clips) - own, len(clip_files) > 0
	session.contract = contract_path
	if session.contract == "" {
		// The source's path is whole: the one given may be a bare name.
		session.contract = anim_contract_path(session.source.path)
	}
	contract: domain.Anim_Contract
	data, ok := s.files.read_file(session.contract, context.temp_allocator)
	if ok {
		contract, error = anim_contract_read(string(data))
		if error != "" {
			return {}, fmt.aprintf("%s: %s", filepath.base(session.contract), error)
		}
		session.found = true
	} else if contract_path != "" && !(new_contract && s.files.kind(contract_path) == .Missing) {
		return {}, fmt.aprintf("cannot read %s", contract_path)
	}
	if len(opened.source.meshes) == 0 {
		append(&notes, strings.clone("no skin: only the bones are looked at"))
	} else {
		// The weight its own ragdoll has, else what toolgun body would give it.
		options := domain.Ragdoll_Options {
			no_hitboxes = true,
		}
		for m in opened.source.physics.markups {
			options.total_mass += m.mass
		}
		fit_error: string
		if options.limbs, fit_error = body_limbs_said(opened.source, opened.mapping, contract); fit_error == "" {
			session.ragdoll, _, fit_error = ragdoll_fit(opened, options)
		}
		if fit_error != "" {
			append(&notes, fmt.aprintf("no weights: %s", fit_error))
		}
	}
	session.said = contract
	anim_read_body(&session, contract)
	if session.found {
		append(&notes, ..anim_contract_strangers(session, string(data)))
	}
	session.notes = notes[:]
	return
}

// Works the body out again after the contract changed.
anim_read_body :: proc(session: ^Anim_Session, contract: domain.Anim_Contract, allocator := context.allocator) {
	context.allocator = allocator
	source := session.source
	profile := retarget_profile(source, session.mapping)
	hips := session.mapping.bones[.Hips]
	if hips < 0 {
		hips = len(profile.trunk) > 0 && len(profile.trunk[0].bones) > 0 ? profile.trunk[0].bones[0] : 0
	}
	session.body = domain.anim_body(source.skeleton, source.standing, source.meshes, profile, hips, session.ragdoll, contract, source.kind == .VMDL)
	// The file has millimetres of this model; the rules have shares of it.
	if size := domain.anim_mm(session.body, session.body.size); size > 0 {
		l := &session.body.contract.limits
		for v in ([?]^f32{&l.shake, &l.jolt, &l.slide, &l.float, &l.floor, &l.through, &l.seam, &l.join}) {
			v^ /= size
		}
	}
}

// The session with the feet that are apart from their legs hung on them, for a
// tool that puts feet somewhere; apart is false when none are. What is made on
// it goes back with domain.anim_unjoin.
anim_joined :: proc(session: Anim_Session, allocator := context.allocator) -> (on: Anim_Session, join: domain.Anim_Join, apart: bool) {
	context.allocator = allocator
	on = session
	join, apart = domain.anim_join_feet(session.body)
	if !apart {
		return
	}
	on.source.skeleton = join.skeleton
	on.source.meshes = domain.anim_join_meshes(join, session.source.meshes)
	if len(session.source.standing.bones) > 0 {
		on.source.standing = domain.anim_join_pose(join, session.source.standing)
	}
	for &bone in on.mapping.bones {
		bone = bone < 0 ? bone : join.to[bone]
	}
	on.ragdoll.bodies = slice.clone(session.ragdoll.bodies)
	for &b in on.ragdoll.bodies {
		b.bone = join.to[b.bone]
	}
	anim_read_body(&on, session.said)
	return
}

@(private = "file")
CLIP_FILES :: []string{".dmx", ".fbx", ".bvh", ".glb", ".gltf"}

@(private = "file")
anim_add_clips :: proc(s: Services, source: ^Retarget_Source, path: string, notes: ^[dynamic]string) -> (error: string) {
	files := make([dynamic]string, context.temp_allocator)
	if s.files.kind(path) == .Directory {
		entries, _ := s.files.list_directory(path, context.temp_allocator)
		for e in entries {
			if slice.contains(CLIP_FILES, strings.to_lower(filepath.ext(e.name), context.temp_allocator)) {
				append(&files, fmt.tprintf("%s/%s", path, e.name))
			}
		}
		slice.sort(files[:])
	} else {
		append(&files, path)
	}
	clips := slice.clone_to_dynamic(source.clips)
	sources := slice.clone_to_dynamic(source.clip_sources)
	for file in files {
		other, open_error := retarget_open(s, file, images = false)
		if open_error != "" {
			return open_error
		}
		if other.kind == .DMX || other.kind == .BVH {
			match_written_bones(other.skeleton, source.skeleton)
		}
		if len(other.clips) > 0 {
			note, problem := clips_move(other.skeleton, file, source.skeleton, source.path)
			if problem != "" {
				return problem
			}
			if note != "" {
				append(notes, fmt.aprintf("%s: %s", filepath.base(file), note))
			}
		}
		scale := source.model_scale
		if unit := other.skeleton.unit_meters; unit > 0 && source.skeleton.unit_meters > 0 {
			scale = unit / source.skeleton.unit_meters
		}
		for c, i in other.clips {
			info := c
			// Most files name their one clip after the program that wrote it.
			if len(other.clips) == 1 {
				info.name = strings.clone(filepath.stem(file))
			}
			append(&clips, info)
			append(&sources, Clip_Source{file = strings.clone(file), take = i, start = -1, end = -1, scale = scale})
		}
		if len(other.clips) == 0 {
			append(notes, fmt.aprintf("%s has no clip", filepath.base(file)))
		}
	}
	source.clips, source.clip_sources = clips[:], sources[:]
	return ""
}

// ---- NAME.anim.json

// In the order of domain.Anim_Kind.
@(private)
LIMIT_KEYS := [?]string{"shake_mm", "jolt_mm", "flip_deg", "slide_mm", "float_mm", "twist_deg", "floor_mm", "through_mm", "seam_mm", "join_mm", "balance_weights", "fall_mps2"}

@(private)
limit_values :: proc(l: ^domain.Anim_Limits) -> [len(LIMIT_KEYS)]^f32 {
	return {&l.shake, &l.jolt, &l.flip, &l.slide, &l.float, &l.twist, &l.floor, &l.through, &l.seam, &l.join, &l.balance, &l.fall}
}

anim_contract_read :: proc(text: string, allocator := context.allocator) -> (contract: domain.Anim_Contract, error: string) {
	context.allocator = allocator
	root, parse_error, ok := jsondoc.parse(text)
	if !ok {
		return {}, parse_error
	}
	doc, is_object := root.(jsondoc.Object)
	if !is_object {
		return {}, "not a JSON object"
	}
	strings_of :: proc(doc: jsondoc.Object, key: string) -> []string {
		out := make([dynamic]string)
		value, _ := jsondoc.get(doc, key)
		if list, is_list := value.(jsondoc.Array); is_list {
			for v in list {
				if text, is_text := v.(string); is_text {
					append(&out, text)
				}
			}
		}
		return out[:]
	}
	number_of :: proc(doc: jsondoc.Object, key: string) -> f32 {
		value, _ := jsondoc.get(doc, key)
		number, _ := value.(jsondoc.Number)
		v, _ := strconv.parse_f32(string(number))
		return v
	}
	contract.feet, contract.hands, contract.neither = strings_of(doc, "feet"), strings_of(doc, "hands"), strings_of(doc, "neither")
	contract.kilos = number_of(doc, "weight_kg")
	if value, has := jsondoc.get(doc, "inside"); has {
		pairs := make([dynamic][2]string)
		list, _ := value.(jsondoc.Array)
		for v in list {
			pair, _ := v.(jsondoc.Array)
			if len(pair) != 2 {
				return {}, "inside is a list of pairs of parts"
			}
			a, _ := pair[0].(string)
			b, _ := pair[1].(string)
			append(&pairs, [2]string{a, b})
		}
		contract.inside = pairs[:]
	}
	if value, has := jsondoc.get(doc, "limits"); has {
		limits, _ := value.(jsondoc.Object)
		for m in limits {
			known := false
			for key, i in LIMIT_KEYS {
				if m.key == key {
					limit_values(&contract.limits)[i]^ = number_of(limits, key)
					known = true
				}
			}
			if !known {
				return {}, fmt.aprintf("unknown limit %s", m.key)
			}
		}
	}
	if value, has := jsondoc.get(doc, "clips"); has {
		rules := make([dynamic]domain.Anim_Rule)
		clips, _ := value.(jsondoc.Object)
		for m in clips {
			about, _ := m.value.(jsondoc.Object)
			rule := domain.Anim_Rule{name = m.key}
			if loops, said := jsondoc.get(about, "loops"); said {
				if yes, is_bool := loops.(bool); is_bool {
					rule.loops = yes
				}
			}
			starts, _ := jsondoc.get(about, "starts")
			rule.starts, _ = starts.(string)
			ends, _ := jsondoc.get(about, "ends")
			rule.ends, _ = ends.(string)
			uneven, _ := jsondoc.get(about, "uneven")
			rule.uneven, _ = uneven.(bool)
			for word in strings_of(about, "ignore") {
				kind, known := fmt_kind(word)
				if !known {
					return {}, fmt.aprintf("%s: unknown fault %s", m.key, word)
				}
				rule.ignore += {kind}
			}
			append(&rules, rule)
		}
		contract.clips = rules[:]
	}
	if value, has := jsondoc.get(doc, "limbs"); has {
		said := make([dynamic]domain.Limb_Said)
		limbs, _ := value.(jsondoc.Object)
		for m in limbs {
			about, _ := m.value.(jsondoc.Object)
			word := domain.Limb_Said{bone = m.key}
			name, _ := jsondoc.get(about, "name")
			word.name = strings.trim_space(name.(string) or_else "")
			if role, given := jsondoc.get(about, "role"); given {
				word_role, _ := role.(string)
				kind, known := domain.limb_kind_named(word_role)
				if !known {
					return {}, fmt.aprintf("%s: unknown role %s: choose head, arm, leg, wing, antenna, tail or other", m.key, word_role)
				}
				word.kind = kind
			}
			append(&said, word)
		}
		contract.limbs = said[:]
	}
	return
}

@(private = "file")
fmt_kind :: proc(word: string) -> (kind: domain.Anim_Kind, ok: bool) {
	for k in domain.Anim_Kind {
		if strings.equal_fold(fmt.tprint(k), word) {
			return k, true
		}
	}
	return
}

// The contract as found, for a user to correct: every limb that stands or
// holds, the weight, the limits in this model's millimetres and each clip. What
// text, the file as it is, says already stays as it stands there, known or not:
// only what it lacks is added.
anim_contract_text :: proc(session: Anim_Session, checked: []Anim_Checked, text := "", allocator := context.allocator) -> (out: string, error: string) {
	context.allocator = context.temp_allocator
	body := session.body
	doc: jsondoc.Object
	out = text
	if strings.trim_space(text) != "" {
		root, parse_error, ok := jsondoc.parse(text)
		if !ok {
			return "", strings.clone(parse_error, allocator)
		}
		doc, _ = root.(jsondoc.Object)
	} else {
		out = "{}"
	}
	names :: proc(body: domain.Anim_Body, ends: []domain.Anim_Foot) -> jsondoc.Value {
		list: jsondoc.Array
		for e in ends {
			append(&list, body.skeleton.bones[e.bone].name)
		}
		return list
	}
	fits := true
	add :: proc(out: ^string, fits: ^bool, within: jsondoc.Object, keys: []string, value: jsondoc.Value) {
		if _, has := jsondoc.get(within, keys[len(keys) - 1]); !has && fits^ {
			out^, fits^ = jsondoc.text_set(out^, keys, value)
		}
	}
	inner :: proc(doc: jsondoc.Object, key: string) -> (object: jsondoc.Object) {
		value, _ := jsondoc.get(doc, key)
		object, _ = value.(jsondoc.Object)
		return
	}
	add(&out, &fits, doc, {"feet"}, names(body, body.feet))
	add(&out, &fits, doc, {"hands"}, names(body, body.hands))
	add(&out, &fits, doc, {"weight_kg"}, anim_number(body.kilos))
	add(&out, &fits, doc, {"inside"}, jsondoc.Array{})
	// Only limits of the user's own: one that stands here is meant as said.
	add(&out, &fits, doc, {"limits"}, jsondoc.Object{})
	add(&out, &fits, doc, {"clips"}, jsondoc.Object{})
	clips := inner(doc, "clips")
	for c in checked {
		about: jsondoc.Object
		jsondoc.set(&about, "loops", c.loops)
		if !c.loops {
			jsondoc.set(&about, "starts", string(""))
			jsondoc.set(&about, "ends", string(""))
		}
		add(&out, &fits, clips, {"clips", c.name}, about)
	}
	add(&out, &fits, doc, {"limbs"}, jsondoc.Object{})
	limbs := inner(doc, "limbs")
	found, _ := domain.body_limbs(body.skeleton, session.source.meshes, body.profile, session.mapping, body.contract.limbs)
	for limb in found {
		about: jsondoc.Object
		jsondoc.set(&about, "name", limb.name)
		jsondoc.set(&about, "role", domain.LIMB_KIND_NAMES[limb.kind])
		// The user may have named another bone of it.
		named := false
		for m in limbs {
			for b in limb.chain {
				named ||= strings.equal_fold(body.skeleton.bones[b].name, m.key)
			}
		}
		if !named {
			add(&out, &fits, limbs, {"limbs", body.skeleton.bones[limb.chain[0]].name}, about)
		}
	}
	if !fits {
		return "", strings.clone(ANIM_CONTRACT_SHAPE, allocator)
	}
	return strings.clone(out, allocator), ""
}

// Writes what was found into the session's contract, beside what it has; backup
// is the copy of a file that was there and changes.
anim_contract_save :: proc(s: Services, session: Anim_Session, checked: []Anim_Checked, engine_path: string) -> (backup: string, error: string) {
	path := s.files.absolute_path(session.contract, context.temp_allocator)
	if reason := protected(s, path, engine_path); reason != "" {
		return "", reason
	}
	data, _ := s.files.read_file(path, context.temp_allocator)
	text: string
	if text, error = anim_contract_text(session, checked, string(data)); error != "" {
		return "", fmt.aprintf("%s: %s", filepath.base(path), error)
	}
	return anim_contract_write(s, path, text)
}

// What a contract says that this model has nothing of: a slip of the pen would
// else go unseen.
@(private = "file")
anim_contract_strangers :: proc(session: Anim_Session, text: string) -> []string {
	KEYS :: []string{"feet", "hands", "neither", "weight_kg", "inside", "limits", "clips", "limbs", "comment", "note"}
	CLIP_KEYS :: []string{"loops", "starts", "ends", "uneven", "ignore", "comment", "note"}
	LIMB_KEYS :: []string{"name", "role", "comment", "note"}
	temp := context.temp_allocator
	notes := make([dynamic]string)
	file := filepath.base(session.contract)
	said := session.said
	say :: proc(notes: ^[dynamic]string, file, what: string, names: []string, why: string) {
		if len(names) > 0 {
			append(notes, fmt.aprintf("%s: %s %s: %s", file, what, strings.join(names, ", ", context.temp_allocator), why))
		}
	}
	unknown :: proc(object: jsondoc.Object, known: []string, out: ^[dynamic]string) {
		for m in object {
			if !anim_has_name(known, m.key) && !strings.has_prefix(m.key, "_") && !strings.has_prefix(m.key, "//") {
				append(out, m.key)
			}
		}
	}
	bones := make([]string, len(session.body.skeleton.bones), temp)
	for bone, i in session.body.skeleton.bones {
		bones[i] = bone.name
	}
	parts := make([]string, len(session.body.volumes.parts), temp)
	for &part, i in parts {
		part = domain.anim_part_name(session.body, i)
	}

	root, _, _ := jsondoc.parse(text, temp)
	doc, _ := root.(jsondoc.Object)
	keys := make([dynamic]string, temp)
	unknown(doc, KEYS, &keys)
	value, _ := jsondoc.get(doc, "clips")
	clips, _ := value.(jsondoc.Object)
	for m in clips {
		about, _ := m.value.(jsondoc.Object)
		unknown(about, CLIP_KEYS, &keys)
	}
	value, _ = jsondoc.get(doc, "limbs")
	limbs, _ := value.(jsondoc.Object)
	for m in limbs {
		about, _ := m.value.(jsondoc.Object)
		unknown(about, LIMB_KEYS, &keys)
	}
	say(&notes, file, "it says", keys[:], "nothing reads that")

	gone := make([dynamic]string, temp)
	for list in ([3][]string{said.feet, said.hands, said.neither}) {
		for name in list {
			if !anim_has_name(bones, name) {
				append(&gone, name)
			}
		}
	}
	for limb in said.limbs {
		if !anim_has_name(bones, limb.bone) {
			append(&gone, limb.bone)
		}
	}
	say(&notes, file, "it names the bones", gone[:], "the model has none of that name")
	clear(&gone)
	for rule in said.clips {
		known := false
		for c in session.source.clips {
			known ||= strings.equal_fold(c.name, rule.name)
		}
		if !known {
			append(&gone, rule.name)
		}
	}
	say(&notes, file, "it has rules for", gone[:], "there is no such clip")
	clear(&gone)
	if len(parts) > 0 {
		for pair in said.inside {
			for name in pair {
				if !anim_has_name(parts, name) {
					append(&gone, name)
				}
			}
		}
	}
	say(&notes, file, "inside names", gone[:], fmt.tprintf("the parts are %s", strings.join(parts, ", ", temp)))
	return notes[:]
}

@(private)
anim_has_name :: proc(names: []string, name: string) -> bool {
	for n in names {
		if strings.equal_fold(n, name) {
			return true
		}
	}
	return false
}
