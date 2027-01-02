// Sway opens a rigged model, finds loose chains and writes their physics
// bodies and joints to its VMDL (backed up first) or a new model.
package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/vmdl"

SWAY_RUNTIME_NOTE :: "For native sway in play mode, put this model on a child SkinnedModelRenderer. Set its BoneMergeTarget to the animated parent renderer. The parent must share the anchor bones but omit the loose bones; a standalone renderer will not simulate them."

// A model opened for its sway: the file, its humanoid mapping and the
// loose-bone bodies and joints its own VMDL already has.
Sway_Session :: struct {
	source:       Retarget_Source,
	mapping:      domain.Bone_Mapping,
	preset:       string,
	// Metres per model unit, and model units per mesh-file unit: what
	// ModelDoc's nodes are divided by.
	unit_meters:  f32,
	node_scale:   f32,
	// The model's own loose-bone nodes.
	existing:     vmdl.Sway,
	notes:        []string,
	open_seconds: f64,
}

// Opens path (a VMDL, FBX, glTF/GLB, VRM or DMX) with its skin and maps its
// bones to the humanoid. images false leaves textures undecoded (the CLI).
sway_open :: proc(s: Services, path: string, engine_path: string, images := false, allocator := context.allocator) -> (session: Sway_Session, error: string) {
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
	notes := make([dynamic]string)
	for n in source.notes {
		append(&notes, n)
	}
	skinned := false
	for m in source.meshes {
		skinned ||= len(m.joints) > 0
	}
	if !skinned {
		append(&notes, fmt.aprintf("%s has no skinned mesh: detected chains may not move any geometry", filepath.base(path)))
	}
	preset: string
	session.mapping, preset = retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
	session.preset = strings.clone(preset)
	session.source = source
	unit := source.kind == .VMDL ? domain.INCH_METERS : source.skeleton.unit_meters
	if unit <= 0 {
		extent := domain.model_extent(source.skeleton, source.meshes)
		unit = domain.body_unit(source.skeleton, max(extent.x, extent.y, extent.z), s.unit)
	}
	session.unit_meters = unit
	session.node_scale = source.kind == .VMDL && source.model_scale > 0 ? source.model_scale : 1
	if source.kind == .VMDL {
		data, ok := s.files.read_file(source.path, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read existing sway in %s", source.path)
		}
		read_error: string
		if session.existing, read_error = vmdl.read_sway(string(data)); read_error != "" {
			return {}, read_error
		}
	}
	session.notes = notes[:]
	session.open_seconds = time.duration_seconds(time.tick_since(start))
	return session, ""
}

// The bones with a body of the model's own, which chains can hang from and lie
// on: those with a shape besides the ones in the loose-bone folders.
@(private = "file")
sway_own_bodies :: proc(physics: vmdl.Physics, existing: vmdl.Sway, allocator := context.allocator) -> []string {
	tools := make(map[string]int, context.temp_allocator)
	for a in existing.anchors {
		tools[a.bone] += 1
	}
	for g in existing.groups {
		for shape in g.shapes {
			tools[shape.bone] += 1
		}
	}
	bodies := make([dynamic]string, allocator)
	for shape in physics.shapes {
		if tools[shape.bone] > 0 {
			tools[shape.bone] -= 1
			continue
		}
		append(&bodies, shape.bone)
	}
	for mesh in physics.meshes {
		append(&bodies, mesh.bone)
	}
	return bodies[:]
}

// The chains as nodes for a model with this text: beside the bodies it has.
@(private)
sway_nodes :: proc(s: Services, source: Retarget_Source, mapping: domain.Bone_Mapping, node_scale, unit_meters: f32, text: string, chains: []domain.Sway_Chain, height: f32, allocator := context.allocator) -> (nodes: vmdl.Sway, error: string) {
	content := Content{s, source.roots}
	doc: vmdl.Model
	if doc, error = vmdl.read(text, {load_prefab, &content}, context.temp_allocator); error != "" {
		return
	}
	existing: vmdl.Sway
	if existing, error = vmdl.read_sway(text, context.temp_allocator); error != "" {
		return
	}
	parts := domain.sway_parts(source.skeleton, source.meshes, chains, mapping, context.temp_allocator)
	return domain.sway_modeldoc(chains, source.skeleton, height, node_scale, sway_own_bodies(doc.physics, existing, context.temp_allocator), allocator, parts, unit_meters), ""
}

SWAY_OLD_NOTE :: "An older Toolgun wrote this model's sway. Click Save sway once to put it right."

// The same for the command line, which says it when it has not written.
SWAY_OLD_NOTE_DRY :: "An older Toolgun wrote this model's sway. Run it without --dry-run to repair it."

SWAY_UNSCALED_NOTE :: "An older Toolgun wrote this model's sway at the wrong size, so it moves wrongly in s&box. Write it again to fix it."

// What is to be said of the sway a model has, until it is written again; "" for
// nothing. dry is the command line's, which has no button to click.
sway_outdated :: proc(session: Sway_Session, dry := false) -> string {
	if session.existing.unscaled && session.node_scale != 1 {
		return SWAY_UNSCALED_NOTE
	}
	if !domain.sway_outdated(session.existing) {
		return ""
	}
	return dry ? SWAY_OLD_NOTE_DRY : SWAY_OLD_NOTE
}

// The model's chains: what its own nodes say when it has any, else what
// detection suggests. height is the body's, in model units.
sway_chains :: proc(session: Sway_Session, allocator := context.allocator) -> (chains: [dynamic]domain.Sway_Chain, height: f32) {
	chains, height = domain.sway_detect(session.source.skeleton, session.source.meshes, session.mapping, allocator)
	if len(session.existing.groups) > 0 {
		domain.sway_apply_existing(&chains, session.existing, session.source.skeleton, session.source.meshes, height, session.node_scale, allocator)
	}
	return
}

// A change to one chain, by its first bone's name: a preset, then any of its
// settings (a negative number leaves one as it is).
Sway_Chain_Edit :: struct {
	bone:       string,
	has_preset: bool,
	preset:     domain.Sway_Preset,
	stiffness:  f32,
	damping:    f32,
	// What the chain is called, and its colour; an empty name and no
	// colour go back to the bone's name and the preset's colour.
	has_label:  bool,
	label:      string,
	has_tint:   bool,
	tinted:     bool,
	tint:       [3]u8,
	// The joint that holds it, and that joint's own settings.
	has_joint:  bool,
	joint:      domain.Sway_Joint,
	spring:     Maybe(bool),
	axis:       Maybe(domain.Sway_Axis),
	swing:      Maybe(f32),
	twist:      Maybe(f32),
	low:        Maybe(f32),
	high:       Maybe(f32),
	// The bone its far end is fastened to, "" to let it go.
	has_end:    bool,
	end:        string,
}

SWAY_EDIT_UNSET :: Sway_Chain_Edit{stiffness = -1, damping = -1}

// Applies edits to the chains: a bone inside a chain is cut out of it and
// set alone (how one bone is switched off), and a bone no chain has becomes a
// chain of its own. error names a bone the model does not have.
sway_edit :: proc(session: Sway_Session, chains: ^[dynamic]domain.Sway_Chain, height: f32, edits: []Sway_Chain_Edit, allocator := context.allocator) -> (error: string) {
	skeleton := session.source.skeleton
	for e in edits {
		at := -1
		for c, i in chains {
			if strings.equal_fold(c.name, e.bone) {
				at = i
			}
		}
		if at < 0 {
			bone := -1
			for b, i in skeleton.bones {
				if strings.equal_fold(b.name, e.bone) {
					bone = i
				}
			}
			if bone < 0 {
				return fmt.aprintf("%s has no bone named %s", filepath.base(session.source.path), e.bone, allocator = allocator)
			}
			inside: for c, i in chains {
				for b, place in c.bones {
					if b == bone {
						at = domain.sway_isolate(chains, skeleton, i, place)
						break inside
					}
				}
			}
			if at < 0 {
				chain, ok := domain.sway_chain_from(skeleton, session.source.meshes, chains[:], bone, height, allocator)
				if !ok {
					return fmt.aprintf("%s cannot start a chain: choose a non-control bone with a parent to hang from", e.bone, allocator = allocator)
				}
				append(chains, chain)
				at = len(chains) - 1
				if !e.has_preset {
					domain.sway_set_preset(&chains[at], .Hair, height)
				}
			}
		}
		c := &chains[at]
		c.edited = true
		if e.has_preset {
			domain.sway_set_preset(c, e.preset, height)
		}
		if e.has_label {
			c.label = strings.clone(e.label, allocator)
		}
		if e.has_tint {
			c.tint, c.tinted = e.tint, e.tinted
		}
		if c.settings.on {
			if e.stiffness >= 0 && e.stiffness != c.settings.stiffness {
				c.settings.stiffness = clamp(e.stiffness, domain.SWAY_STIFFNESS_RANGE[0], domain.SWAY_STIFFNESS_RANGE[1])
				c.custom = true
			}
			if e.damping >= 0 && e.damping != c.settings.damping {
				c.settings.damping = clamp(e.damping, domain.SWAY_DAMPING_RANGE[0], domain.SWAY_DAMPING_RANGE[1])
				c.custom = true
			}
		}
		if problem := sway_edit_hold(c, skeleton, e); problem != "" {
			return fmt.aprintf("%s: %s", e.bone, problem, allocator = allocator)
		}
		if e.has_end {
			if e.end != "" && c.hold.joint == .Null {
				return fmt.aprintf("%s: end needs a joint: with joint=null nothing holds the chain", e.bone, allocator = allocator)
			}
			bone := -1
			for b, i in skeleton.bones {
				if e.end != "" && strings.equal_fold(b.name, e.end) {
					bone = i
				}
			}
			if e.end != "" && bone < 0 {
				return fmt.aprintf("%s has no bone named %s", filepath.base(session.source.path), e.end, allocator = allocator)
			}
			if problem := domain.sway_fasten(c, skeleton, bone, height, session.unit_meters); problem != "" {
				return strings.clone(problem, allocator)
			}
		}
	}
	return ""
}

// The joint's part of an edit; says which joint a setting belongs to when the
// chain has another.
@(private = "file")
sway_edit_hold :: proc(c: ^domain.Sway_Chain, skeleton: domain.Skeleton, e: Sway_Chain_Edit) -> string {
	h := &c.hold
	if e.has_joint && e.joint != h.joint {
		h^ = domain.sway_joint_hold(c^, e.joint)
	}
	moves := h.joint == .Revolute || h.joint == .Prismatic
	if spring, set := e.spring.?; set {
		if h.joint != .Conical && !moves {
			return "spring needs joint=conical, revolute or prismatic"
		}
		h.loose = !spring
	}
	if axis, set := e.axis.?; set {
		if !moves {
			return "axis needs joint=revolute or prismatic"
		}
		if axis == .Width && c.out == {} {
			return "axis=width needs a chain that is wide and flat"
		}
		domain.sway_turn_axis(c, skeleton, axis)
	}
	if swing, set := e.swing.?; set {
		if h.joint != .Conical {
			return "swing needs joint=conical"
		}
		h.swing = clamp(swing, domain.SWAY_SWING_RANGE[0], domain.SWAY_SWING_RANGE[1])
	}
	if twist, set := e.twist.?; set {
		if h.joint != .Conical {
			return "twist needs joint=conical"
		}
		h.twist = clamp(twist, domain.SWAY_TWIST_RANGE[0], domain.SWAY_TWIST_RANGE[1])
	}
	reach := domain.sway_reach(h.joint)
	if low, set := e.low.?; set {
		if !moves {
			return "min needs joint=revolute or prismatic"
		}
		h.low = clamp(low, -reach, 0)
	}
	if high, set := e.high.?; set {
		if !moves {
			return "max needs joint=revolute or prismatic"
		}
		h.high = clamp(high, 0, reach)
	}
	return ""
}

Sway_Write_Request :: struct {
	// A new .vmdl to make of a mesh file; "" writes into the model's own VMDL.
	to:        string,
	dry_run:   bool,
	no_backup: bool,
	// Soft bones to put in and take out; the session is the one with them in
	// (soft_session), before the one the model was read as.
	soft:      Soft_Request,
	before:    ^Sway_Session,
}

Sway_Write_Result :: struct {
	model_file: string,
	files:      []Output_File,
	notes:      []string,
	// What the model sways now: chains, and the bones in them.
	swayed:     int,
	bones:      int,
	// The model had loose-bone nodes, which were replaced or taken out.
	replaced:   bool,
	written:    bool,
	seconds:    f64,
}

// Writes the chains: into the model's own VMDL (backed up first; only its
// loose-bone folders change), or, for a mesh file (FBX, glTF, DMX), into a
// new model made of it with its materials and textures.
sway_write :: proc(s: Services, session: Sway_Session, chains: []domain.Sway_Chain, height: f32, request: Sway_Write_Request, engine_path: string, allocator := context.allocator) -> (result: Sway_Write_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	source := session.source
	result.swayed, result.bones = domain.sway_counts(chains)
	files := make([dynamic]Output_File)
	notes := make([dynamic]string)
	if result.bones > 0 {
		append(&notes, SWAY_RUNTIME_NOTE)
	}
	for most, i in domain.sway_most_swings(chains, source.skeleton, height, context.temp_allocator) {
		if most > 0 {
			append(&notes, fmt.aprintf("%s swings %.1f times a second at most in s&box, not %g: more would shake it.", domain.sway_title(chains[i]), most, chains[i].settings.stiffness))
		}
	}
	for c in chains {
		if c.settings.on && domain.sway_end_name(c) != "" && !c.hold.loose {
			append(&notes, fmt.aprintf("%s is fastened at both ends and springs back to its pose as well, which can fold it over at its end. Wire hangs between the two.", domain.sway_title(c)))
		}
	}

	if source.kind != .VMDL {
		if request.to == "" {
			return result, fmt.aprintf("%s is no s&box model: name the .vmdl to make of it", filepath.base(source.path))
		}
		if result.bones == 0 {
			return result, "nothing to write: every chain is switched off"
		}
		export, export_error := retarget_export(s, source.path, request.to, {dry_run = request.dry_run, soft = request.soft}, engine_path)
		if export_error != "" {
			return result, export_error
		}
		for f in export.files {
			append(&files, f)
		}
		for n in export.notes {
			append(&notes, n)
		}
		result.model_file, result.files, result.notes = export.vmdl, files[:], notes[:]
		if request.dry_run {
			return
		}
		text, ok := s.files.read_file(export.vmdl, context.temp_allocator)
		if !ok {
			return result, fmt.aprintf("cannot read %s", export.vmdl)
		}
		nodes, nodes_error := sway_nodes(s, source, session.mapping, session.node_scale, session.unit_meters, string(text), chains, height)
		if nodes_error != "" {
			return result, nodes_error
		}
		spliced, splice_error := vmdl.splice_sway(string(text), nodes)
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

	if request.to != "" {
		return result, fmt.aprintf("%s is an s&box model already: its sway is written into it (it is backed up first)", filepath.base(source.path))
	}
	data, ok := s.files.read_file(source.path, context.temp_allocator)
	if !ok {
		return result, fmt.aprintf("cannot read %s", source.path)
	}
	text := string(data)
	path := s.files.absolute_path(source.path, context.allocator)
	if reason := protected(s, path, engine_path); reason != "" {
		return result, reason
	}
	own, own_error := vmdl.read_sway(text, context.temp_allocator)
	if own_error != "" {
		return result, own_error
	}
	result.replaced = !vmdl.sway_empty(own)
	softened: []Soft_File
	if soft_asked(request.soft) {
		soft_error: string
		if text, softened, soft_error = soft_files(s, request.before^, request.soft, text, path, engine_path); soft_error != "" {
			return result, soft_error
		}
	}
	if result.bones == 0 && !result.replaced && len(softened) == 0 {
		return result, "nothing to write: every chain is switched off and the model sways nothing"
	}
	result.model_file = path
	backup := ""
	if !request.no_backup {
		backup = backup_path(s, path, backup_stamp())
		append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(path)})
	}
	append(&files, Output_File{path = path, kind = .Model, note = "loose-bone bodies and joints"})
	stamp := backup_stamp()
	old := make([]string, len(softened), context.temp_allocator)
	for f, i in softened {
		if f.exists && !request.no_backup {
			old[i] = backup_path(s, f.path, stamp)
			append(&files, Output_File{path = old[i], kind = .Backup, note = filepath.base(f.path)})
		}
		append(&files, Output_File{path = f.path, kind = .Mesh, note = "the skin with its soft bones"})
	}
	result.files, result.notes = files[:], notes[:]
	// A bone sways or is part of a ragdoll: its other body makes way.
	names := make([dynamic]string, context.temp_allocator)
	for c in chains {
		if c.settings.on && c.attach >= 0 {
			for b in c.bones {
				append(&names, vmdl.bone_name(source.skeleton.bones[b].name, context.temp_allocator))
			}
		}
	}
	cleared, dropped, drop_error := vmdl.drop_bodies(text, names[:])
	if drop_error != "" {
		return result, drop_error
	}
	if len(dropped) > 0 {
		append(&notes, fmt.aprintf("The ragdoll's bodies on %s made way for Sway's. To have them back, clear Sway and write the ragdoll again.", strings.join(dropped, ", ", context.temp_allocator)))
		result.notes = notes[:]
	}
	// What has a body is what the file says now: another window may have
	// written a ragdoll since the model was opened.
	nodes, nodes_error := sway_nodes(s, source, session.mapping, session.node_scale, session.unit_meters, cleared, chains, height)
	if nodes_error != "" {
		return result, nodes_error
	}
	spliced, splice_error := vmdl.splice_sway(cleared, nodes)
	if splice_error != "" {
		return result, splice_error
	}
	if request.dry_run {
		return
	}
	if backup != "" && !s.files.copy_file(path, backup) {
		return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", path, backup)
	}
	for f, i in softened {
		if old[i] != "" && !s.files.copy_file(f.path, old[i]) {
			return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", f.path, old[i])
		}
		if !write_bytes(s, f.path, f.data) {
			return result, fmt.aprintf("cannot write %s; the model is unchanged", f.path)
		}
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

// The Rigger's Save step: finds the chains of a model it has just written
// and writes what detection suggests for them into that same VMDL, with no
// backup: the file is new. bones is 0 when the model has nothing to sway.
sway_into_saved :: proc(s: Services, vmdl_path, engine_path: string, allocator := context.allocator) -> (result: Sway_Write_Result, error: string) {
	session, open_error := sway_open(s, vmdl_path, engine_path, false, allocator)
	if open_error != "" {
		return {}, open_error
	}
	chains, height := sway_chains(session, allocator)
	if _, bones := domain.sway_counts(chains[:]); bones == 0 {
		return {}, ""
	}
	return sway_write(s, session, chains[:], height, {no_backup = true}, engine_path, allocator)
}
