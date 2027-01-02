// The animation tools' files: opens a model with its clips (and clips from
// other files), reads and writes what the user says about it (NAME.anim.json
// beside the model), and runs the checks.
package usecases

import "core:fmt"
import "core:math"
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
	// How many of source's clips, its last, came from other files.
	added:    int,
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
	return fmt.aprintf("%s/%s%s", filepath.dir(path), filepath.stem(path), ANIM_CONTRACT_EXTENSION, allocator = allocator)
}

// Opens a model, its ragdoll for the weights, and the clips in extra files or
// folders besides its own; images reads its textures as well, to draw it.
anim_open :: proc(s: Services, path: string, clip_files: []string, contract_path, engine_path: string, allocator := context.allocator, images := false) -> (session: Anim_Session, error: string) {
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
	session.added = len(session.source.clips) - own
	session.contract = contract_path
	if session.contract == "" {
		session.contract = anim_contract_path(path)
	}
	contract: domain.Anim_Contract
	if data, ok := s.files.read_file(session.contract, context.temp_allocator); ok {
		contract, error = anim_contract_read(string(data))
		if error != "" {
			return {}, fmt.aprintf("%s: %s", filepath.base(session.contract), error)
		}
		session.found = true
	} else if contract_path != "" {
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

// Loads the clips named (all without names), each worked out on the body. A
// clip that is added onto others is left out unless additive is set: then it is
// taken as its file has it.
anim_takes :: proc(s: Services, session: Anim_Session, only: []string, allocator := context.allocator, additive := false) -> (takes: []domain.Anim_Take, notes: []string, error: string) {
	context.allocator = allocator
	list := make([dynamic]domain.Anim_Take)
	said := make([dynamic]string)
	for name in only {
		known := false
		for c in session.source.clips {
			known ||= strings.equal_fold(c.name, name)
		}
		if !known {
			return nil, nil, fmt.aprintf("no clip named %s", name)
		}
	}
	for c, i in session.source.clips {
		if len(only) > 0 && !anim_listed(only, c.name) {
			continue
		}
		from := session.source.clip_sources[i]
		if from.additive && !additive {
			append(&said, fmt.aprintf("%s is added onto other clips: not checked by itself", c.name))
			continue
		}
		clip, clip_error := retarget_load_clip(s, session.source, i, own_rate = true)
		if clip_error != "" {
			append(&said, fmt.aprintf("%s: %s", c.name, clip_error))
			continue
		}
		clip.name = c.name
		if from.fps > 0 {
			clip.fps = from.fps
		}
		if clip.fps <= 0 {
			clip.fps = 30
		}
		append(&list, domain.anim_take(session.body, clip, from.looping || domain.anim_comes_round(session.body, clip)))
	}
	return list[:], said[:], ""
}

@(private = "file")
anim_listed :: proc(names: []string, name: string) -> bool {
	for n in names {
		if strings.equal_fold(n, name) {
			return true
		}
	}
	return false
}

// Every clip by itself, then how they join.
anim_check_all :: proc(session: Anim_Session, takes: []domain.Anim_Take, allocator := context.allocator) -> []domain.Anim_Finding {
	found := make([dynamic]domain.Anim_Finding, allocator)
	for take in takes {
		append(&found, ..domain.anim_check(session.body, take, allocator))
		free_all(context.temp_allocator)
	}
	append(&found, ..domain.anim_joins(session.body, takes, allocator))
	return found[:]
}

// ---- NAME.anim.json

// In the order of domain.Anim_Kind.
@(private)
LIMIT_KEYS := [?]string{"shake_mm", "jolt_mm", "slide_mm", "float_mm", "twist_deg", "floor_mm", "through_mm", "seam_mm", "join_mm", "balance_weights", "fall_mps2"}

@(private)
limit_values :: proc(l: ^domain.Anim_Limits) -> [len(LIMIT_KEYS)]^f32 {
	return {&l.shake, &l.jolt, &l.slide, &l.float, &l.twist, &l.floor, &l.through, &l.seam, &l.join, &l.balance, &l.fall}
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
// holds, the weight, the limits in this model's millimetres and each clip.
anim_contract_text :: proc(session: Anim_Session, takes: []domain.Anim_Take, allocator := context.allocator) -> string {
	context.allocator = context.temp_allocator
	body := session.body
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%v", math.round(v * 100) / 100))
	}
	names :: proc(body: domain.Anim_Body, ends: []domain.Anim_Foot) -> jsondoc.Value {
		list: jsondoc.Array
		for e in ends {
			append(&list, body.skeleton.bones[e.bone].name)
		}
		return list
	}
	doc: jsondoc.Object
	jsondoc.set(&doc, "feet", names(body, body.feet))
	jsondoc.set(&doc, "hands", names(body, body.hands))
	if len(body.contract.neither) > 0 {
		neither: jsondoc.Array
		for name in body.contract.neither {
			append(&neither, name)
		}
		jsondoc.set(&doc, "neither", neither)
	}
	jsondoc.set(&doc, "weight_kg", number(body.kilos))
	inside: jsondoc.Array
	for pair in body.contract.inside {
		append(&inside, jsondoc.Array(slice.clone_to_dynamic([]jsondoc.Value{pair[0], pair[1]})))
	}
	jsondoc.set(&doc, "inside", inside)
	// Only limits of the user's own: one that stands here is meant as said.
	limits := body.contract.limits
	size := domain.anim_mm(body, body.size)
	for v in ([?]^f32{&limits.shake, &limits.jolt, &limits.slide, &limits.float, &limits.floor, &limits.through, &limits.seam, &limits.join}) {
		v^ *= size
	}
	table: jsondoc.Object
	for value, i in limit_values(&limits) {
		if value^ > 0 {
			jsondoc.set(&table, LIMIT_KEYS[i], number(value^))
		}
	}
	jsondoc.set(&doc, "limits", table)
	clips: jsondoc.Object
	for take in takes {
		about: jsondoc.Object
		jsondoc.set(&about, "loops", take.loops)
		if !take.loops {
			jsondoc.set(&about, "starts", take.rule.starts)
			jsondoc.set(&about, "ends", take.rule.ends)
		}
		if take.rule.uneven {
			jsondoc.set(&about, "uneven", true)
		}
		if take.rule.ignore != {} {
			ignore: jsondoc.Array
			for k in take.rule.ignore {
				append(&ignore, strings.to_lower(fmt.tprint(k)))
			}
			jsondoc.set(&about, "ignore", ignore)
		}
		jsondoc.set(&clips, take.clip.name, about)
	}
	jsondoc.set(&doc, "clips", clips)
	limbs: jsondoc.Object
	found, _ := domain.body_limbs(body.skeleton, session.source.meshes, body.profile, session.mapping, body.contract.limbs)
	for limb in found {
		about: jsondoc.Object
		jsondoc.set(&about, "name", limb.name)
		jsondoc.set(&about, "role", domain.LIMB_KIND_NAMES[limb.kind])
		jsondoc.set(&limbs, body.skeleton.bones[limb.chain[0]].name, about)
	}
	jsondoc.set(&doc, "limbs", limbs)
	return jsondoc.to_string(doc, allocator)
}
