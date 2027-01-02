// Ragdoll and hitboxes: opens a rigged model, fits physics bodies, joints and
// hitboxes to it with s&box's Human ragdoll as the reference, and writes them
// into the model's VMDL as ModelDoc nodes (backed up first), or into a new
// VMDL that pulls the model in.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/vmdl"

// The stock ragdoll limits are mapped from.
Ragdoll_Reference_Choice :: enum u8 {
	Human,
	Citizen,
}

RAGDOLL_REFERENCE_PATHS := [Ragdoll_Reference_Choice]string {
	.Human   = "models/citizen_human/human.vmdl",
	.Citizen = "models/citizen/citizen.vmdl",
}

// The surface a model's own body on a bone is of.
Ragdoll_Surface :: struct {
	bone, surface: string,
}

// A model opened for its ragdoll: the file, its humanoid mapping and the
// reference read from the install.
Ragdoll_Session :: struct {
	source:      Retarget_Source,
	mapping:     domain.Bone_Mapping,
	preset:      string,
	reference:   domain.Ragdoll_Reference,
	// Metres per model unit.
	unit_meters: f32,
	// Model units per mesh-file unit: what ModelDoc's nodes are divided by.
	node_scale:  f32,
	// The bones Sway has bodies on in the model.
	swayed:      []int,
	// Its limbs by name, and the kilograms the user gives it in NAME.anim.json
	// (0 for none): what it weighs, whichever tool asks.
	limbs:       []domain.Named_Limb,
	weight:      f32,
	// The rest pose of each bone, and the character's forward, left and up.
	rig:          domain.Rig,
	axes:         domain.Ragdoll_Axes,
	// The hitboxes in the model's own file (not those its prefabs bring), and
	// the surfaces a body or hitbox can be of.
	own_hitboxes: []domain.Ragdoll_Hitbox,
	own_surfaces: []Ragdoll_Surface,
	surfaces:     []string,
	notes:       []string,
	open_seconds: f64,
	map_seconds:  f64,
}

// Opens path (a VMDL, FBX, glTF/GLB or DMX) with its skin, maps its bones to
// the humanoid and reads the reference ragdoll from the install at
// engine_path (the built-in copy of the Human's values without one).
// images false leaves textures undecoded (the CLI).
ragdoll_open :: proc(s: Services, path: string, engine_path: string, reference := Ragdoll_Reference_Choice.Human, images := false, allocator := context.allocator) -> (session: Ragdoll_Session, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".dmx":
	case:
		return {}, fmt.aprintf("%s: choose a rigged model, a .vmdl, .fbx, .glb, .gltf or .dmx", filepath.base(path))
	}
	source, open_error := retarget_open(s, path, allocator, engine_path, images)
	if open_error != "" {
		return {}, open_error
	}
	session.open_seconds = time.duration_seconds(time.tick_since(start))
	notes := make([dynamic]string)
	for n in source.notes {
		append(&notes, n)
	}
	skinned := false
	for m in source.meshes {
		skinned ||= len(m.joints) > 0
	}
	if !skinned {
		append(&notes, fmt.aprintf("%s has no skinned mesh: bodies are sized from the bones alone", filepath.base(path)))
	}
	mapped := time.tick_now()
	preset: string
	session.mapping, preset = retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
	session.preset = strings.clone(preset)
	session.map_seconds = time.duration_seconds(time.tick_since(mapped))
	session.source = source
	// A VMDL's model space is s&box's: inches, whatever its mesh files state
	// (a DMX states none).
	unit := source.kind == .VMDL ? domain.INCH_METERS : source.skeleton.unit_meters
	if unit <= 0 {
		extent := domain.model_extent(source.skeleton, source.meshes)
		unit = domain.body_unit(source.skeleton, max(extent.x, extent.y, extent.z), s.unit)
	}
	session.unit_meters = unit
	session.node_scale = source.kind == .VMDL ? source.model_scale : 1
	if session.node_scale <= 0 {
		session.node_scale = 1
	}
	session.rig = domain.analyze(source.skeleton)
	session.axes = {session.rig.forward, session.rig.left, session.rig.up}
	ragdoll_read_swayed(s, &session)
	// What is wrong in the user's file is told by the tools that are about it.
	if said, said_error := body_said(s, source); said_error == "" {
		session.weight = said.kilos
		session.limbs, _ = body_limbs_said(source, session.mapping, said)
	}
	session.surfaces = ragdoll_surfaces(s, {source.path}, engine_path)
	if source.kind == .VMDL {
		if data, ok := s.files.read_file(source.path, context.temp_allocator); ok {
			content := Content{s, source.roots}
			own := vmdl.own_hitboxes(string(data), {load_prefab, &content}, context.temp_allocator)
			missed: int
			session.own_hitboxes, missed = domain.ragdoll_own_hitboxes(own, source.skeleton, session.node_scale)
			if missed > 0 {
				append(&notes, fmt.aprintf("%d of the model's hitboxes are on bones it does not have: they are left out", missed))
			}
		}
	}
	if note := ragdoll_drag_note(session); note != "" {
		append(&notes, note)
	}
	surfaces := make([dynamic]Ragdoll_Surface)
	for shape in source.physics.shapes {
		if shape.bone != "" && shape.surface != "" {
			append(&surfaces, Ragdoll_Surface{shape.bone, shape.surface})
		}
	}
	session.own_surfaces = surfaces[:]
	reference_note: string
	session.reference, reference_note = ragdoll_reference(s, engine_path, reference)
	if reference_note != "" {
		append(&notes, reference_note)
	}
	session.notes = notes[:]
	return session, ""
}

// What to know of bodies the model already has, its prefabs' among them, that a
// linear_damping holds back; "" without any. Sway's need theirs.
@(private = "file")
ragdoll_drag_note :: proc(session: Ragdoll_Session) -> string {
	names := make([dynamic]string, context.temp_allocator)
	count := 0
	next: for m in session.source.physics.markups {
		if m.drag <= vmdl.BODY_DRAG_LIMIT {
			continue
		}
		for b in session.swayed {
			if vmdl.bone_name(session.source.skeleton.bones[b].name, context.temp_allocator) == m.body {
				continue next
			}
		}
		count += 1
		if count <= 3 {
			append(&names, fmt.tprintf("%s %g", m.body != "" ? m.body : "the whole model", m.drag))
		}
	}
	if count == 0 {
		return ""
	}
	if count > len(names) {
		append(&names, fmt.tprintf("%d more", count - len(names)))
	}
	return fmt.aprintf("the model's bodies have a high linear_damping (%s), which slows them against the world: thrown they stop in the air, and lying on a moving platform they stay behind. s&box's own ragdolls have none. Masses written here bring none, and toolgun check --fix damping takes it out of the model", strings.join(names[:], ", ", context.temp_allocator))
}

// Reads again which bones Sway has bodies on: another window may have written or
// cleared it since the model was opened. changed says that a ragdoll fitted
// before is to be fitted again.
ragdoll_read_swayed :: proc(s: Services, session: ^Ragdoll_Session, allocator := context.allocator) -> (changed: bool) {
	if session.source.kind != .VMDL {
		return false
	}
	data, ok := s.files.read_file(session.source.path, context.temp_allocator)
	if !ok {
		return false
	}
	sway, _ := vmdl.read_sway(string(data), context.temp_allocator)
	names := vmdl.sway_bones(sway, context.temp_allocator)
	swayed := make([dynamic]int, context.temp_allocator)
	for b, i in session.source.skeleton.bones {
		if slice.contains(names, vmdl.bone_name(b.name, context.temp_allocator)) {
			append(&swayed, i)
		}
	}
	if slice.equal(swayed[:], session.swayed) {
		return false
	}
	session.swayed = slice.clone(swayed[:], allocator)
	return true
}

// The reference ragdoll: the stock model's joints and hitboxes from the
// install, else the built-in copy of the Human's, with a note saying so.
ragdoll_reference :: proc(s: Services, engine_path: string, choice: Ragdoll_Reference_Choice) -> (reference: domain.Ragdoll_Reference, note: string) {
	if engine_path == "" {
		return domain.ragdoll_reference_default(), "no s&box install: the joint limits are the built-in copy of the Human's"
	}
	roots := make([dynamic]string, context.temp_allocator)
	addon_roots(s, engine_path, &roots)
	file := resolve(s, roots[:], RAGDOLL_REFERENCE_PATHS[choice])
	if file == "" {
		return domain.ragdoll_reference_default(), fmt.aprintf("%s is not in the install: the joint limits are the built-in copy of the Human's", RAGDOLL_REFERENCE_PATHS[choice])
	}
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return domain.ragdoll_reference_default(), fmt.aprintf("cannot read %s: the joint limits are the built-in copy of the Human's", file)
	}
	content := Content{s, roots[:]}
	doc, read_error := vmdl.read(string(data), {load_prefab, &content}, context.temp_allocator)
	if read_error != "" || len(doc.physics.joints) == 0 {
		return domain.ragdoll_reference_default(), fmt.aprintf("%s has no ragdoll to read: the joint limits are the built-in copy of the Human's", file)
	}
	return domain.ragdoll_reference_read(doc.physics, strings.clone(file)), ""
}

// A change to one body, by its bone's name.
Ragdoll_Body_Edit :: struct {
	bone: string,
	edit: domain.Ragdoll_Edit,
}

// A change to one hitbox by its key (or the first on the bone of that name),
// or a new one on the bone add_on, which then gets the key hitbox or one after
// its bone.
Ragdoll_Hitbox_Change :: struct {
	hitbox: string,
	add_on: string,
	edit:   domain.Ragdoll_Hitbox_Edit,
}

// Fits the ragdoll and applies the edits; error names an edit's unknown bone
// or hitbox.
ragdoll_fit :: proc(session: Ragdoll_Session, options: domain.Ragdoll_Options, edits: []Ragdoll_Body_Edit = nil, hitboxes: []Ragdoll_Hitbox_Change = nil, allocator := context.allocator) -> (ragdoll: domain.Ragdoll, seconds: f64, error: string) {
	start := time.tick_now()
	ragdoll, error = ragdoll_fit_bodies(session, options, allocator)
	if error == "" {
		ragdoll, error = ragdoll_apply(session, ragdoll, options, edits, hitboxes, allocator)
	}
	seconds = time.duration_seconds(time.tick_since(start))
	return
}

// The ragdoll as fitted, before anything changed by hand.
ragdoll_fit_bodies :: proc(session: Ragdoll_Session, options: domain.Ragdoll_Options, allocator := context.allocator) -> (ragdoll: domain.Ragdoll, error: string) {
	options := options
	options.swayed = session.swayed
	if options.total_mass <= 0 && options.density <= 0 {
		options.total_mass = session.weight
	}
	if options.total_mass <= 0 && len(options.limbs) == 0 && len(session.limbs) > 0 {
		// However its bodies lie, it weighs what toolgun body gives it.
		whole := options
		whole.limbs, whole.no_hitboxes, whole.own_hitboxes = session.limbs, true, false
		if weighed, problem := domain.ragdoll_build(session.source.skeleton, session.source.meshes, session.mapping, session.reference, whole, session.unit_meters, context.temp_allocator); problem == "" && !weighed.humanoid {
			options.total_mass = weighed.total_mass
		}
	}
	if options.own_hitboxes && !options.no_hitboxes && len(session.own_hitboxes) == 0 {
		return {}, fmt.aprintf("%s has no hitboxes of its own to keep", filepath.base(session.source.path), allocator = allocator)
	}
	ragdoll, error = domain.ragdoll_build(session.source.skeleton, session.source.meshes, session.mapping, session.reference, options, session.unit_meters, allocator)
	if error != "" {
		return
	}
	if options.own_hitboxes && !options.no_hitboxes {
		ragdoll.hitboxes = session.own_hitboxes
	} else {
		domain.ragdoll_hitbox_keys(ragdoll.hitboxes, allocator)
	}
	return
}

// A fitted ragdoll with its surfaces and what was changed by hand; the fitted
// one stays as it is.
ragdoll_apply :: proc(session: Ragdoll_Session, fitted: domain.Ragdoll, options: domain.Ragdoll_Options, edits: []Ragdoll_Body_Edit, hitboxes: []Ragdoll_Hitbox_Change, allocator := context.allocator) -> (ragdoll: domain.Ragdoll, error: string) {
	context.allocator = allocator
	skeleton := session.source.skeleton
	ragdoll = fitted
	ragdoll.bodies = slice.clone(fitted.bodies)
	ragdoll.joints = slice.clone(fitted.joints)
	ragdoll.hitboxes = slice.clone(fitted.hitboxes)
	domain.ragdoll_find_twins(&ragdoll, session.rig)
	for &b in ragdoll.bodies {
		b.surface = options.surface
		if b.surface == "" {
			bone := vmdl.bone_name(b.name, context.temp_allocator)
			for own in session.own_surfaces {
				if own.bone == bone || own.bone == b.name {
					b.surface = own.surface
					break
				}
			}
		}
		if b.surface == "" {
			b.surface = domain.RAGDOLL_SURFACE
		}
	}
	// A body's surface by hand is its hitboxes' too.
	by_hand := make([]string, len(ragdoll.bodies), context.temp_allocator)
	for e in edits {
		body := -1
		for b, i in ragdoll.bodies {
			if strings.equal_fold(b.name, e.bone) {
				body = i
			}
		}
		if body < 0 {
			names := make([dynamic]string, context.temp_allocator)
			for b in ragdoll.bodies {
				append(&names, b.name)
			}
			return ragdoll, fmt.aprintf("%s has no body (the bodies are %s)", e.bone, strings.join(names[:], ", ", context.temp_allocator))
		}
		domain.ragdoll_edit(&ragdoll, body, e.edit)
		if e.edit.surface != "" {
			by_hand[body] = e.edit.surface
		}
	}
	if options.no_hitboxes {
		return
	}

	surface_of :: proc(session: Ragdoll_Session, r: domain.Ragdoll, by_hand: []string, whole: string, h: domain.Ragdoll_Hitbox) -> string {
		if body := domain.ragdoll_body_above(r, session.source.skeleton, h.bone); body >= 0 && by_hand[body] != "" {
			return by_hand[body]
		}
		if whole != "" {
			return whole
		}
		if h.surface != "" {
			return h.surface
		}
		for own in session.own_hitboxes {
			if own.bone == h.bone && own.surface != "" {
				return own.surface
			}
		}
		return domain.RAGDOLL_SURFACE
	}
	for &h in ragdoll.hitboxes {
		h.surface = surface_of(session, ragdoll, by_hand, options.surface, h)
	}
	if len(hitboxes) == 0 {
		return
	}
	all := make([dynamic]domain.Ragdoll_Hitbox, 0, len(ragdoll.hitboxes) + len(hitboxes))
	append(&all, ..ragdoll.hitboxes)
	removed := make([dynamic]string, context.temp_allocator)
	for c in hitboxes {
		at := -1
		if c.add_on != "" {
			bone := -1
			for b, i in skeleton.bones {
				if strings.equal_fold(b.name, c.add_on) || strings.equal_fold(vmdl.bone_name(b.name, context.temp_allocator), c.add_on) {
					bone = i
					break
				}
			}
			if bone < 0 {
				return ragdoll, fmt.aprintf("the model has no bone %s to put a hitbox on", c.add_on)
			}
			so_far := ragdoll
			so_far.hitboxes = all[:]
			h := domain.ragdoll_new_hitbox(skeleton, session.source.meshes, so_far, session.reference, bone, session.rig.world, session.rig.height)
			h.key = domain.ragdoll_hitbox_key(all[:], c.hitbox != "" ? c.hitbox : h.name)
			h.name = h.key
			h.surface = surface_of(session, ragdoll, by_hand, options.surface, h)
			at = len(all)
			append(&all, h)
		} else {
			for h, i in all {
				if strings.equal_fold(h.key, c.hitbox) {
					at = i
					break
				}
			}
			if at < 0 {
				for h, i in all {
					if strings.equal_fold(skeleton.bones[h.bone].name, c.hitbox) {
						at = i
						break
					}
				}
			}
			if at < 0 {
				names := make([dynamic]string, context.temp_allocator)
				for h in all {
					append(&names, h.key)
				}
				return ragdoll, fmt.aprintf("there is no hitbox %s (the hitboxes are %s)", c.hitbox, strings.join(names[:], ", ", context.temp_allocator))
			}
		}
		h := &all[at]
		domain.ragdoll_edit_hitbox(h, c.edit, session.axes, session.rig.world[h.bone], session.unit_meters)
		if c.edit.removed {
			append(&removed, h.key)
		}
	}
	kept := 0
	for h in all {
		if !slice.contains(removed[:], h.key) {
			all[kept] = h
			kept += 1
		}
	}
	ragdoll.hitboxes = all[:kept]
	ragdoll.no_hitboxes_left = kept == 0 && len(all) > 0
	return
}

// The surfaces a model's parts can be of, by name: the install's, and those
// in the surface folders of the projects the paths are in (where it is, where
// a new model goes). The ones s&box ships with without an
// install.
ragdoll_surfaces :: proc(s: Services, paths: []string, engine_path: string) -> []string {
	names := make([dynamic]string)
	append(&names, ..install_surfaces(s, engine_path))
	if len(names) == 0 {
		append(&names, ..domain.COLLISION_SURFACES[:])
	}
	for path in paths {
		if path == "" {
			continue
		}
		root := output_layout(s.files.absolute_path(path, context.temp_allocator)).root
		for folder in ([2]string{"surfaces", "surface"}) {
			add_surfaces(s, join({root, folder}, context.temp_allocator), &names)
		}
	}
	slice.sort(names[:])
	return names[:]
}

Ragdoll_Write_Request :: struct {
	// A new .vmdl to write; "" writes into the model's own VMDL.
	to:        string,
	// The lists written; every one when empty.
	lists:     vmdl.Physics_Lists,
	dry_run:   bool,
	no_backup: bool,
}

Ragdoll_Write_Result :: struct {
	model_file: string,
	files:    []Output_File,
	notes:    []string,
	// Lists the model had and that were replaced.
	replaced: vmdl.Physics_Lists,
	written:  bool,
	seconds:  f64,
}

RAGDOLL_ALL_LISTS :: vmdl.Physics_Lists{.Shapes, .Joints, .Markups, .Hitboxes}

// Writes a ragdoll: into the model's own VMDL (backed up first; only the
// physics and hitbox lists change), into a new VMDL beside it that pulls the
// model in as a prefab, or, for a mesh file (FBX, glTF, DMX), into a new
// model made of it with its materials and textures (retarget export's).
ragdoll_write :: proc(s: Services, session: Ragdoll_Session, ragdoll: domain.Ragdoll, request: Ragdoll_Write_Request, engine_path: string, allocator := context.allocator) -> (result: Ragdoll_Write_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	lists := request.lists != {} ? request.lists : RAGDOLL_ALL_LISTS
	if len(ragdoll.hitboxes) == 0 && !(ragdoll.no_hitboxes_left && session.source.kind == .VMDL) {
		lists -= {.Hitboxes}
	}
	if lists == {} {
		return {}, "nothing to write: only hitboxes were requested but none were fitted"
	}
	source := session.source
	nodes := domain.ragdoll_modeldoc(ragdoll, source.skeleton, session.node_scale)
	files := make([dynamic]Output_File)
	notes := make([dynamic]string)

	if source.kind != .VMDL {
		if request.to == "" {
			return {}, fmt.aprintf("%s is no s&box model: name the .vmdl to make of it", filepath.base(source.path))
		}
		export, export_error := retarget_export(s, source.path, request.to, {dry_run = request.dry_run}, engine_path)
		if export_error != "" {
			return {}, export_error
		}
		for f in export.files {
			append(&files, f)
		}
		for n in export.notes {
			append(&notes, n)
		}
		result = {model_file = export.vmdl, files = files[:], notes = notes[:]}
		if request.dry_run {
			return
		}
		text, ok := s.files.read_file(export.vmdl, context.temp_allocator)
		if !ok {
			return result, fmt.aprintf("cannot read %s", export.vmdl)
		}
		spliced, splice_error := vmdl.splice_physics(string(text), nodes, lists)
		if splice_error != "" {
			return result, splice_error
		}
		if !write_bytes(s, export.vmdl, transmute([]byte)spliced) {
			return result, fmt.aprintf("cannot write %s", export.vmdl)
		}
		result.written = true
		result.seconds = time.duration_seconds(time.tick_since(start))
		return
	}

	data, ok := s.files.read_file(source.path, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", source.path)
	}
	text := string(data)
	own, own_error := vmdl.own_physics_lists(text)
	if own_error != "" {
		return {}, own_error
	}
	if len(ragdoll.hitboxes) == 0 && .Hitboxes not_in own {
		lists -= {.Hitboxes}
		if lists == {} {
			return {}, "nothing to write: every hitbox is taken out, and the model has none"
		}
	}

	if request.to == "" {
		path := s.files.absolute_path(source.path, context.allocator)
		if reason := protected(s, path, engine_path); reason != "" {
			return {}, reason
		}
		result.model_file = path
		result.replaced = own & lists
		backup := ""
		if !request.no_backup {
			backup = backup_path(s, path, backup_stamp())
			append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(path)})
		}
		append(&files, Output_File{path = path, kind = .Model, note = "physics and hitboxes"})
		inherited := vmdl.physics_shape_count(source.physics) > 0 && .Shapes not_in own
		if len(ragdoll.hitboxes) > 0 && .Hitboxes in lists && .Hitboxes not_in own && len(source.physics.hitboxes) > 0 {
			append(&notes, "the model's prefabs bring hitboxes of their own: s&box then has both; remove the prefab's list in ModelDoc if it is not wanted")
		}
		if inherited {
			append(&notes, "the model's prefabs bring a ragdoll of their own: ModelDoc then lists both; remove the prefab's lists in ModelDoc if it is not wanted")
		}
		result.files, result.notes = files[:], notes[:]
		spliced, splice_error := vmdl.splice_physics(text, nodes, lists)
		if splice_error != "" {
			return result, splice_error
		}
		// Loose-bone bodies and joints (sway) live in the lists just
		// replaced: the chains go back in with their joints as they were, and
		// the bones they hang from get what holds them to the ragdoll there is now.
		if kept, _ := vmdl.read_sway(text, context.temp_allocator); !vmdl.sway_empty(kept) && lists & {.Shapes, .Joints, .Markups} != {} {
			if spliced, _, splice_error = vmdl.drop_bodies(spliced, vmdl.sway_bones(kept, context.temp_allocator)); splice_error != "" {
				return result, splice_error
			}
			chains, height := sway_chains({source = source, mapping = session.mapping, node_scale = session.node_scale, existing = kept}, context.temp_allocator)
			nodes: vmdl.Sway
			if nodes, splice_error = sway_nodes(s, source, session.mapping, session.node_scale, session.unit_meters, spliced, chains[:], height); splice_error != "" {
				return result, splice_error
			}
			if domain.sway_outdated(kept) {
				// An older Toolgun's chains fly apart in a ragdoll.
				kept = nodes
				append(&notes, "An older Toolgun wrote this model's sway: it is repaired as well.")
				result.notes = notes[:]
			}
			kept.anchors, kept.anchor_joints, kept.anchor_markups = nodes.anchors, nodes.anchor_joints, nodes.anchor_markups
			// What the chains weigh goes by the ragdoll as well.
			for g in kept.groups {
				for &m in g.markups {
					for other in nodes.groups {
						for n in other.markups {
							if n.body == m.body {
								m.mass = n.mass
							}
						}
					}
				}
			}
			if spliced, splice_error = vmdl.splice_sway(spliced, kept); splice_error != "" {
				return result, splice_error
			}
		}
		if request.dry_run {
			return
		}
		if backup != "" && !s.files.copy_file(path, backup) {
			return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", path, backup)
		}
		if !write_bytes(s, path, transmute([]byte)spliced) {
			if backup == "" {
				return result, fmt.aprintf("cannot write %s", path)
			}
			return result, fmt.aprintf("cannot write %s; its backup is %s", path, backup)
		}
		result.written = true
		result.seconds = time.duration_seconds(time.tick_since(start))
		return
	}

	// A new model pulling the original in.
	out := s.files.absolute_path(request.to, context.allocator)
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
		return {}, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
	}
	if reason := protected(s, out, engine_path); reason != "" {
		return {}, reason
	}
	if s.files.kind(out) != .Missing {
		return {}, fmt.aprintf("%s exists; a new model never overwrites a file: choose a new name, or write into it", out)
	}
	if clash := own & lists; clash != {} {
		names := make([dynamic]string, context.temp_allocator)
		for list in clash {
			append(&names, vmdl.PHYSICS_LIST_CLASS[list])
		}
		return {}, fmt.aprintf("%s has its own %s, which a model pulling it in would list twice: write into it instead (it is backed up first)", filepath.base(source.path), strings.join(names[:], " and ", context.temp_allocator))
	}
	include := asset_path_of(s, source.path)
	if include == "" {
		return {}, fmt.aprintf("%s is not in a project's Assets folder, so another model cannot pull it in", source.path)
	}
	if output_layout(out).root != output_layout(s.files.absolute_path(source.path, context.temp_allocator)).root {
		return {}, fmt.aprintf("%s and %s are in different projects: write the new model in the model's own project", filepath.base(out), filepath.base(source.path))
	}
	settings, settings_error := vmdl.root_settings(text)
	if settings_error != "" {
		return {}, settings_error
	}
	append(&files, Output_File{path = out, kind = .Model, note = fmt.aprintf("pulls in %s", include)})
	result = {model_file = out, files = files[:], notes = notes[:]}
	if request.dry_run {
		return
	}
	written := vmdl.write_physics_model(include, settings, nodes, lists)
	if !write_bytes(s, out, transmute([]byte)written) {
		return result, fmt.aprintf("cannot write %s", out)
	}
	result.written = true
	result.seconds = time.duration_seconds(time.tick_since(start))
	return
}

// The Rigger's Save step: fits the ragdoll (the Human's limits, default
// settings) to a model it has just written and splices the physics shapes,
// joints, masses and hitboxes into that same VMDL, with no backup: the file
// is new.
ragdoll_into_saved :: proc(s: Services, vmdl_path, engine_path: string, allocator := context.allocator) -> (ragdoll: domain.Ragdoll, error: string) {
	session, open_error := ragdoll_open(s, vmdl_path, engine_path, .Human, false, allocator)
	if open_error != "" {
		return {}, open_error
	}
	fitted, _, fit_error := ragdoll_fit(session, {}, allocator = allocator)
	if fit_error != "" {
		return {}, fit_error
	}
	_, write_error := ragdoll_write(s, session, fitted, {no_backup = true}, engine_path, allocator)
	return fitted, write_error
}

// A file's s&box path (models/x/y.vmdl): relative to the Assets folder it is
// in, "" outside one.
@(private)
asset_path_of :: proc(s: Services, path: string) -> string {
	absolute := s.files.absolute_path(path, context.temp_allocator)
	layout := output_layout(absolute)
	if !strings.equal_fold(filepath.base(layout.root), "Assets") {
		return ""
	}
	return sbox_path({layout.prefix, filepath.base(absolute)})
}
