// A full body in one go: a ragdoll whose joints suit the creature's limbs,
// the pieces it comes apart into with a cut at every limb, sway for what
// dangles when asked, and NAME.limbs.json, which tells a game which limb is
// which. The steps are the tools' own, one after the other on files held in
// memory, so a step that fails leaves everything as it was.
package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/vmdl"
import "../jsondoc"

LIMBS_FILE :: ".limbs.json"
LIMBS_VERSION :: 1
LIMBS_READER :: #load("../../library/body/ToolgunLimbs.cs")
@(private = "file")
LIMBS_READER_FILE :: "Code/Toolgun/ToolgunLimbs.cs"

Body_Request :: struct {
	// A new .vmdl to make; "" writes into the model.
	to:         string,
	no_gibs:    bool,
	sway:       bool,
	// Only NAME.limbs.json, of the bodies and pieces the model has.
	limbs_only: bool,
	dry_run:    bool,
	no_backup:  bool,
	// The ragdoll's own settings; its limbs and poses are filled in.
	ragdoll:    domain.Ragdoll_Options,
	reference:  Ragdoll_Reference_Choice,
	edits:      []Ragdoll_Body_Edit,
	hitboxes:   []Ragdoll_Hitbox_Change,
}

// A limb as NAME.limbs.json has it.
Body_Limb :: struct {
	name:   string,
	role:   string,
	side:   domain.Side,
	// The bone it begins with, its last one and all that are on it, by the
	// names s&box knows them by.
	bone:   string,
	end:    string,
	bones:  []string,
	inches: f32,
	// Its ragdoll bodies' together, 0 without.
	kilos:  f32,
	stands: bool,
	// The part Gibs takes off, "" for none, and that part's body groups.
	piece:  string,
	groups: []string,
	bodies: []string,
}

Body_Result :: struct {
	model_file: string,
	limbs_file: string,
	limbs:      []Body_Limb,
	humanoid:   bool,
	bodies:     int,
	joints:     int,
	pieces:     int,
	// Chains that sway.
	swayed:     int,
	kilos:      f32,
	files:      []Output_File,
	removed:    []string,
	notes:      []string,
	written:    bool,
	// Nothing on the disk had to change.
	unchanged:  bool,
	// The ragdoll's, the pieces', sway's and everything's.
	seconds:    [4]f64,
}

// Clips and poses of each that the joints are measured by.
@(private = "file")
BODY_CLIPS :: 24
@(private = "file")
BODY_POSES :: 24

// What the user says of a model beside it (NAME.anim.json); nothing without one.
@(private)
body_said :: proc(s: Services, source: Retarget_Source, allocator := context.allocator) -> (contract: domain.Anim_Contract, error: string) {
	path := anim_contract_path(source.path, context.temp_allocator)
	if data, ok := s.files.read_file(path, context.temp_allocator); ok {
		if contract, error = anim_contract_read(string(data), allocator); error != "" {
			error = fmt.aprintf("%s: %s", filepath.base(path), error, allocator = allocator)
		}
	}
	return
}

// The limbs of a model under the names it gives them, corrected by what the
// user says.
@(private)
body_limbs_said :: proc(source: Retarget_Source, mapping: domain.Bone_Mapping, contract: domain.Anim_Contract, allocator := context.allocator) -> (limbs: []domain.Named_Limb, error: string) {
	profile := retarget_profile(source, mapping, allocator)
	domain.anim_limb_jobs(source.skeleton, &profile, contract)
	limbs, error = domain.body_limbs(source.skeleton, source.meshes, profile, mapping, contract.limbs, allocator)
	if error != "" {
		return nil, fmt.aprintf("%s: %s", filepath.base(anim_contract_path(source.path, context.temp_allocator)), error, allocator = allocator)
	}
	return
}

body_limbs_of :: proc(s: Services, source: Retarget_Source, mapping: domain.Bone_Mapping, allocator := context.allocator) -> (limbs: []domain.Named_Limb, error: string) {
	contract: domain.Anim_Contract
	if contract, error = body_said(s, source, allocator); error != "" {
		return
	}
	return body_limbs_said(source, mapping, contract, allocator)
}

body_make :: proc(services: Services, path: string, request: Body_Request, engine_path: string, allocator := context.allocator) -> (result: Body_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	s := files_hold(services)
	defer files_let_go()
	notes := make([dynamic]string)
	from := s.files.absolute_path(path, allocator)
	into := request.to == "" || s.files.absolute_path(request.to, context.temp_allocator) == from
	is_model := strings.equal_fold(filepath.ext(from), ".vmdl")
	if s.files.kind(from) != .File {
		return {}, fmt.aprintf("cannot read %s", from)
	}
	at := from
	if request.limbs_only {
		if !into {
			return {}, "the list of limbs alone is written beside the model: leave out --to"
		}
	} else {
		if into && !is_model {
			return {}, fmt.aprintf("%s is no s&box model: add --to NEW.vmdl for the model to make of it", filepath.base(from))
		}
		if at, error = body_target(s, from, into ? from : request.to, is_model, engine_path, &notes); error != "" {
			return {}, error
		}
	}
	result.model_file = at
	result.limbs_file = limbs_path(at)

	if !request.limbs_only {
		step := time.tick_now()
		kept: vmdl.Sway
		if kept, error = body_ragdoll(s, at, filepath.base(from), request, engine_path, &result, &notes); error != "" {
			return {}, error
		}
		result.seconds[0] = time.duration_seconds(time.tick_since(step))
		step = time.tick_now()
		if !request.no_gibs {
			if error = body_gibs(s, at, engine_path, &result, &notes); error != "" {
				return {}, error
			}
		}
		result.seconds[1] = time.duration_seconds(time.tick_since(step))
		step = time.tick_now()
		if request.sway {
			if error = body_sway(s, at, kept, engine_path, &result, &notes); error != "" {
				return {}, error
			}
		}
		result.seconds[2] = time.duration_seconds(time.tick_since(step))
	}

	// Sway reads its own springs back and works them out again, which turns
	// their last digits: a model that is the same but for those stays.
	if before, there := services.files.read_file(at, context.temp_allocator); there && !request.limbs_only {
		if now, ok := s.files.read_file(at, context.temp_allocator); ok && alike(string(before), string(now)) {
			_ = s.files.write_file(at, before)
		}
	}
	made_of := filepath.base(from)
	if at == from {
		// Worked on in place, a model made of another file stays that file's.
		if earlier := body_made_of(s, at); earlier != "" {
			made_of = earlier
		}
	}
	if error = body_list(s, at, made_of, &result); error != "" {
		return {}, error
	}
	if !request.limbs_only {
		if doubt := body_doubt(result); doubt != "" {
			append(&notes, doubt)
		}
		for limb in result.limbs {
			if len(limb.bodies) == 0 {
				append(&notes, fmt.aprintf("%s has no body of its own: it moves with what it is on", limb.name))
			}
			if !request.no_gibs && result.pieces > 0 && limb.piece == "" {
				append(&notes, fmt.aprintf("no place was found to cut %s off: draw one in Gibs", limb.name))
			}
		}
	}
	layout := output_layout(at)
	if reader := project_code_path(s, layout, LIMBS_READER_FILE); reader != "" {
		_ = s.files.write_file(reader, LIMBS_READER)
	}

	written, removed := files_changed()
	files := make([dynamic]Output_File)
	// The model, and the cuts somebody may have drawn in it.
	backups := make([dynamic][2]string, context.temp_allocator)
	stamp := backup_stamp()
	for f in ([2]string{at, gibs_record_path(at)}) {
		if slice.contains(written, f) && services.files.kind(f) == .File && !request.no_backup {
			backup := backup_path(services, f, stamp)
			append(&backups, [2]string{f, backup})
			append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(f)})
		}
	}
	for f in written {
		kind := Output_File_Kind.Model
		switch strings.to_lower(filepath.ext(f), context.temp_allocator) {
		case ".dmx":
			kind = .Mesh
		case ".vmat":
			kind = .Material
		case ".png", ".jpg", ".tga":
			kind = .Texture
		}
		append(&files, Output_File{path = f, kind = kind})
	}
	result.files, result.removed = files[:], removed
	result.unchanged = len(written) + len(removed) == 0
	kept_notes := make([dynamic]string)
	for n in notes {
		if !slice.contains(kept_notes[:], n) {
			append(&kept_notes, n)
		}
	}
	result.notes = kept_notes[:]
	if !request.dry_run {
		for b in backups {
			if !services.files.copy_file(b[0], b[1]) {
				return result, fmt.aprintf("cannot back %s up to %s; the model is unchanged", b[0], b[1])
			}
		}
		if problem := files_commit(); problem != "" {
			return result, fmt.aprintf("cannot write %s; the model is unchanged", problem)
		}
		result.written = true
	}
	result.seconds[3] = time.duration_seconds(time.tick_since(start))
	return
}

// Whether two texts say the same, numbers to a hundred-thousandth.
@(private = "file")
alike :: proc(a, b: string) -> bool {
	a, b := a, b
	for {
		x, more := strings.fields_iterator(&a)
		y, also := strings.fields_iterator(&b)
		if !more || !also {
			return more == also
		}
		if x == y {
			continue
		}
		v, number := strconv.parse_f64(strings.trim_right(x, ","))
		w, other := strconv.parse_f64(strings.trim_right(y, ","))
		if !number || !other || abs(v - w) > 1e-5 * max(1, abs(v)) {
			return false
		}
	}
}

// The model the steps work on: the one given, or the new one, which is made
// here unless an earlier run made it of the same file.
@(private = "file")
body_target :: proc(s: Services, from, to: string, is_model: bool, engine_path: string, notes: ^[dynamic]string) -> (at, error: string) {
	at = s.files.absolute_path(to, context.allocator)
	if at == from {
		return at, protected(s, at, engine_path)
	}
	if !strings.has_suffix(strings.to_lower(at, context.temp_allocator), ".vmdl") {
		return "", fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(at))
	}
	if reason := retarget_write_problem(s, at, engine_path); reason != "" {
		return "", reason
	}
	if s.files.kind(at) != .Missing {
		if body_made_of(s, at) != filepath.base(from) {
			return "", fmt.aprintf("%s exists and was not made from %s: choose a new name, or open it to write into it", at, filepath.base(from))
		}
		append(notes, fmt.aprintf("%s was made before: its body is made again, its mesh and clips stay as they are", filepath.base(at)))
		return at, ""
	}
	if is_model {
		if output_layout(at).root != output_layout(from).root {
			return "", fmt.aprintf("%s and %s are in different projects: write the new model in the model's own project", filepath.base(at), filepath.base(from))
		}
		if !s.files.copy_file(from, at) {
			return "", fmt.aprintf("cannot read %s", from)
		}
	} else {
		export, export_error := retarget_export(s, from, at, {}, engine_path)
		if export_error != "" {
			return "", export_error
		}
		append(notes, ..export.notes)
	}
	// What the user says of the model goes with it.
	if said, own := anim_contract_path(from, context.temp_allocator), anim_contract_path(at, context.temp_allocator); s.files.kind(said) == .File && s.files.kind(own) == .Missing {
		_ = s.files.copy_file(said, own)
	}
	return at, ""
}

// The name of the file a model was made of, by the list of limbs beside it; ""
// without one.
@(private = "file")
body_made_of :: proc(s: Services, at: string) -> string {
	made, _ := jsondoc.get(limbs_listed(s, at), "made_of")
	return made.(string) or_else ""
}

// Where a model's limbs are listed: in lower case, as s&box asks for files.
@(private = "file")
limbs_path :: proc(at: string, allocator := context.allocator) -> string {
	return join({filepath.dir(at), strings.concatenate({strings.to_lower(filepath.stem(at), context.temp_allocator), LIMBS_FILE}, context.temp_allocator)}, allocator)
}

// The list beside a model, empty without one.
@(private = "file")
limbs_listed :: proc(s: Services, at: string) -> jsondoc.Object {
	data, _ := s.files.read_file(limbs_path(at, context.temp_allocator), context.temp_allocator)
	value, _, _ := jsondoc.parse(string(data))
	return value.(jsondoc.Object) or_else nil
}

// Whether the mesh moves with the bones: an unbound one hangs on a single bone,
// or on none.
@(private = "file")
body_bound :: proc(source: Retarget_Source) -> bool {
	if len(source.skeleton.bones) < 2 {
		return true
	}
	first := -1
	for m in source.meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		for weights, v in m.weights {
			for w, k in weights {
				if w <= 0 {
					continue
				}
				bone := int(m.joints[v][k])
				if first >= 0 && bone != first {
					return true
				}
				first = bone
			}
		}
	}
	return false
}

// What the limbs look like when the model lies on its side or its bones were
// read wrong, "" when nothing does: most of the weight in one of them, or every
// leg on one side.
@(private = "file")
body_doubt :: proc(result: Body_Result) -> string {
	ASK :: "Does the model stand on its feet, as it was drawn? If it does, name its limbs in NAME.anim.json (toolgun body --help)"
	legs, sides := 0, bit_set[domain.Side]{}
	for limb in result.limbs {
		leg := limb.role == domain.LIMB_KIND_NAMES[.Leg]
		if (leg || limb.role == domain.LIMB_KIND_NAMES[.Arm]) && limb.kilos > .5 * result.kilos {
			return fmt.aprintf("the %s has %.0f of %.0f kg: the body itself seems to be taken for a limb. %s", limb.name, limb.kilos, result.kilos, ASK)
		}
		if leg {
			legs += 1
			sides += {limb.side}
		}
	}
	if legs > 1 && (sides == {.Left} || sides == {.Right}) {
		return fmt.aprintf("all %d legs are on its %s side. %s", legs, sides == {.Left} ? "left" : "right", ASK)
	}
	return ""
}

// Writes the ragdoll. The sway the model had is taken out first when it is to
// be made again, and handed back: its bones are then the ragdoll's until they
// sway, as on a model that never did.
@(private = "file")
body_ragdoll :: proc(s: Services, at, made_of: string, request: Body_Request, engine_path: string, result: ^Body_Result, notes: ^[dynamic]string) -> (kept: vmdl.Sway, error: string) {
	if request.sway {
		data, ok := s.files.read_file(at, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", at)
		}
		if kept, error = vmdl.read_sway(string(data)); error != "" {
			return
		}
		if !vmdl.sway_empty(kept) {
			text: string
			if text, error = vmdl.splice_sway(string(data), {}); error != "" {
				return
			}
			_ = s.files.write_file(at, transmute([]byte)text)
		}
	}
	session: Ragdoll_Session
	if session, error = ragdoll_open(s, at, engine_path, request.reference); error != "" {
		return
	}
	if !body_bound(session.source) {
		return {}, fmt.aprintf("%s has %d bones but no skin: none of them moves the mesh. Bind it first: toolgun rig FILE --profile existing --to NEW.vmdl", made_of, len(session.source.skeleton.bones))
	}
	append(notes, ..session.notes)
	options := request.ragdoll
	if options.limbs, error = body_limbs_of(s, session.source, session.mapping); error != "" {
		return
	}
	options.poses = body_poses(s, session.source)
	ragdoll: domain.Ragdoll
	if ragdoll, _, error = ragdoll_fit(session, options, request.edits, request.hitboxes); error != "" {
		return
	}
	append(notes, ..ragdoll.notes)
	contract := filepath.base(anim_contract_path(at, context.temp_allocator))
	switch {
	case session.weight > 0 && options.total_mass > 0 && abs(session.weight - options.total_mass) > .01 * session.weight:
		append(notes, fmt.aprintf("it weighs %.4g kg now, but %s says %.4g kg, which the next run and the checks of its clips go by: correct \"weight_kg\" there", options.total_mass, contract, session.weight))
	case session.weight <= 0 && options.total_mass <= 0 && options.density <= 0 && !ragdoll.humanoid:
		winged := false
		for limb in options.limbs {
			winged ||= limb.kind == .Wing
		}
		append(notes, fmt.aprintf("its weight of %.4g kg is a guess from its size: %s. Give its own with --mass KG, or for good as \"weight_kg\" in %s", ragdoll.total_mass, winged ? "half of what so much flesh weighs, as it has wings" : "what so much flesh weighs. Much fur, a shell or a hollow body make it less", contract))
	}
	written: Ragdoll_Write_Result
	if written, error = ragdoll_write(s, session, ragdoll, {no_backup = true}, engine_path); error != "" {
		return
	}
	append(notes, ..written.notes)
	result.humanoid, result.kilos = ragdoll.humanoid, ragdoll.total_mass
	return
}

// Poses out of the model's clips, spread over them all.
@(private = "file")
body_poses :: proc(s: Services, source: Retarget_Source) -> []domain.Transform {
	n := len(source.skeleton.bones)
	poses := make([dynamic]domain.Transform)
	every := max((len(source.clips) + BODY_CLIPS - 1) / BODY_CLIPS, 1)
	for i := 0; i < len(source.clips); i += every {
		if source.clip_sources[i].additive {
			continue
		}
		// A clip that cannot be read says nothing of the joints.
		clip, problem := retarget_load_clip(s, source, i, context.temp_allocator)
		if problem != "" {
			continue
		}
		count := min(clip.frames, BODY_POSES)
		for k in 0 ..< count {
			first := len(poses)
			resize(&poses, first + n)
			domain.global_pose(source.skeleton, clip, count > 1 ? k * (clip.frames - 1) / (count - 1) : 0, poses[first:])
		}
	}
	return poses[:]
}

@(private = "file")
body_gibs :: proc(s: Services, at, engine_path: string, result: ^Body_Result, notes: ^[dynamic]string) -> (error: string) {
	session: Gibs_Session
	if session, error = gibs_open(s, at, engine_path); error != "" {
		return
	}
	append(notes, ..session.notes)
	slices := session.saved && len(session.settings.cut.slices) > 0 ? body_cuts(s, session, at, notes) : session.limbs[0]
	if len(slices) == 0 {
		append(notes, strings.clone("it has no limb to cut off: no pieces were made"))
		return
	}
	settings := session.settings
	settings.cut.slices, settings.cut.style, settings.made_for = slices, .Cuts, .Character
	// The pieces weigh together what the limp body does.
	settings.mass = f32(math.round(f64(result.kilos) * 1000) / 1000)
	built := gibs_build(session, settings)
	if built.error != "" {
		return fmt.aprintf("%s cannot be cut: %s", filepath.base(at), built.error)
	}
	append(notes, ..built.notes)
	written: Gibs_Written
	if written, error = gibs_write(s, session, settings, built, {no_backup = true}, engine_path); error != "" {
		return
	}
	append(notes, ..written.notes)
	result.pieces = len(built.bodies)
	return
}

// The cuts kept beside the model, drawn or changed in Gibs as they may be, and
// one for each limb that has none. A limb the user called something else since
// then gives its cut the new name.
@(private = "file")
body_cuts :: proc(s: Services, session: Gibs_Session, at: string, notes: ^[dynamic]string) -> []domain.Fracture_Slice {
	cuts := slice.clone_to_dynamic(session.settings.cut.slices)
	own := len(cuts)
	limbs := make([]int, own, context.temp_allocator)
	for cut, i in cuts {
		limbs[i] = gibs_limb_of_cut(session, cut)
	}
	renamed :: proc(listed: jsondoc.Object, bone, name: string) -> bool {
		list, _ := jsondoc.get(listed, "limbs")
		for v in list.(jsondoc.Array) or_else nil {
			o, _ := v.(jsondoc.Object)
			of, _ := jsondoc.get(o, "bone")
			was, _ := jsondoc.get(o, "name")
			if (of.(string) or_else "") == bone {
				return (was.(string) or_else name) != name
			}
		}
		return false
	}
	listed := limbs_listed(s, at)
	added := make([dynamic]string, context.temp_allocator)
	changed := own != len(session.limbs[0])
	for fresh in session.limbs[0] {
		limb := gibs_limb_of_cut(session, fresh)
		has := false
		for &cut, i in cuts[:own] {
			if limbs[i] != limb || limb < 0 && cut.bone != fresh.bone {
				continue
			}
			has = true
			if limb >= 0 && cut.bone == fresh.bone {
				named := session.named[limb]
				if renamed(listed, vmdl.bone_name(session.source.skeleton.bones[named.chain[0]].name, context.temp_allocator), named.name) {
					cut.name = fresh.name
				}
			}
			changed ||= cut.name != fresh.name || linalg.length(cut.at - fresh.at) > .01
		}
		if !has {
			append(&cuts, fresh)
			append(&added, fresh.name)
		}
	}
	switch {
	case len(added) > 0:
		append(notes, fmt.aprintf("the %d cuts kept from before stay, and new ones take off %s", own, strings.join(added[:], ", ", context.temp_allocator)))
	case changed:
		append(notes, fmt.aprintf("its cuts are the %d kept from Gibs: toolgun gibs MODEL --reset makes them anew", own))
	}
	return cuts[:]
}

@(private = "file")
body_sway :: proc(s: Services, at: string, kept: vmdl.Sway, engine_path: string, result: ^Body_Result, notes: ^[dynamic]string) -> (error: string) {
	session: Sway_Session
	if session, error = sway_open(s, at, engine_path); error != "" {
		return
	}
	session.existing = kept
	chains, height := sway_chains(session)
	if vmdl.sway_empty(kept) {
		// A tail and an antenna dangle whatever their bones are called.
		named: []domain.Named_Limb
		if named, error = body_limbs_of(s, session.source, session.mapping); error != "" {
			return
		}
		for limb in named {
			if limb.kind != .Tail && limb.kind != .Antenna {
				continue
			}
			sways := false
			for c in chains {
				sways ||= c.settings.on && len(c.bones) > 0 && slice.contains(limb.bones, c.bones[0])
			}
			if sways {
				continue
			}
			edit := SWAY_EDIT_UNSET
			edit.bone = session.source.skeleton.bones[limb.chain[0]].name
			edit.has_preset, edit.preset = true, limb.kind == .Tail ? .Tail : .Antenna
			if error = sway_edit(session, &chains, height, {edit}); error != "" {
				return
			}
		}
	}
	if _, bones := domain.sway_counts(chains[:]); bones == 0 {
		append(notes, strings.clone("nothing on it dangles: no sway was made. Sway takes chains by hand"))
		return
	}
	written: Sway_Write_Result
	if written, error = sway_write(s, session, chains[:], height, {no_backup = true}, engine_path); error != "" {
		return
	}
	append(notes, ..written.notes)
	result.swayed = written.swayed
	return
}

// Lists the limbs as the model is now and writes the list beside it.
@(private = "file")
body_list :: proc(s: Services, at, made_of: string, result: ^Body_Result) -> (error: string) {
	source: Retarget_Source
	if source, error = retarget_open(s, at, engine_path = "", images = false); error != "" {
		return
	}
	mapping, _ := retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
	named: []domain.Named_Limb
	if named, error = body_limbs_of(s, source, mapping); error != "" {
		return
	}
	unit := source.kind == .VMDL ? domain.INCH_METERS : source.skeleton.unit_meters
	if unit <= 0 {
		extent := domain.model_extent(source.skeleton, source.meshes)
		unit = domain.body_unit(source.skeleton, max(extent.x, extent.y, extent.z), s.unit)
	}
	bodies := make([dynamic]string, context.temp_allocator)
	for shape in source.physics.shapes {
		if shape.bone != "" && !slice.contains(bodies[:], shape.bone) {
			append(&bodies, shape.bone)
		}
	}
	result.bodies, result.joints = len(bodies), len(source.physics.joints)
	parts := body_parts(s, at)
	result.limbs = make([]Body_Limb, len(named))
	kilos: f32
	for m in source.physics.markups {
		kilos += m.mass
	}
	result.kilos = kilos
	for limb, i in named {
		out := &result.limbs[i]
		out^ = {
			name   = limb.name,
			role   = domain.LIMB_KIND_NAMES[limb.kind],
			side   = limb.side,
			inches = limb.length * unit / domain.INCH_METERS,
			stands = limb.stands,
		}
		out.bones = make([]string, len(limb.bones))
		for b, k in limb.bones {
			out.bones[k] = vmdl.bone_name(source.skeleton.bones[b].name)
		}
		out.bone = vmdl.bone_name(source.skeleton.bones[limb.chain[0]].name)
		out.end = vmdl.bone_name(source.skeleton.bones[limb.chain[len(limb.chain) - 1]].name)
		own := make([dynamic]string)
		for b in bodies {
			if slice.contains(out.bones, b) {
				append(&own, strings.clone(b))
			}
		}
		out.bodies = own[:]
		for m in source.physics.markups {
			if slice.contains(out.bones, m.body) {
				out.kilos += m.mass
			}
		}
		// The part cut nearest to where the limb begins.
		for b in out.bones {
			for part in parts {
				if out.piece == "" && part.bone == b && part.on >= 0 {
					out.piece, out.groups = part.name, part.groups
				}
			}
		}
	}
	text := limbs_text(s, at, made_of, result.limbs)
	if !write_bytes(s, result.limbs_file, transmute([]byte)text) {
		return fmt.aprintf("cannot write %s", result.limbs_file)
	}
	return
}

@(private = "file")
Body_Part :: struct {
	name, bone: string,
	on:         int,
	groups:     []string,
}

// The parts in the .gibs file beside the model, none without one.
@(private = "file")
body_parts :: proc(s: Services, at: string) -> []Body_Part {
	stem := strings.to_lower(filepath.stem(at), context.temp_allocator)
	data, ok := s.files.read_file(join({filepath.dir(at), strings.concatenate({stem, ".gibs"}, context.temp_allocator)}, context.temp_allocator), context.temp_allocator)
	if !ok {
		return nil
	}
	value, _, _ := jsondoc.parse(string(data))
	doc, _ := value.(jsondoc.Object)
	list, _ := jsondoc.get(doc, "Parts")
	out := make([dynamic]Body_Part)
	for v in list.(jsondoc.Array) or_else nil {
		o, _ := v.(jsondoc.Object)
		name, _ := jsondoc.get(o, "Name")
		bone, _ := jsondoc.get(o, "Bone")
		on, _ := jsondoc.get(o, "On")
		part := Body_Part {
			name = name.(string) or_else "",
			bone = bone.(string) or_else "",
			// -1 is the body, which nothing takes off.
			on   = string(on.(jsondoc.Number) or_else "-1") == "-1" ? -1 : 0,
		}
		groups := make([dynamic]string)
		pieces, _ := jsondoc.get(o, "Pieces")
		for p in pieces.(jsondoc.Array) or_else nil {
			piece, _ := p.(jsondoc.Object)
			group, _ := jsondoc.get(piece, "Group")
			append(&groups, group.(string) or_else "")
		}
		part.groups = groups[:]
		append(&out, part)
	}
	return out[:]
}

LIMB_SIDE_NAMES := [domain.Side]string {
	.None  = "middle",
	.Left  = "left",
	.Right = "right",
}

@(private = "file")
limbs_text :: proc(s: Services, at, made_of: string, limbs: []Body_Limb) -> string {
	context.allocator = context.temp_allocator
	names :: proc(list: []string) -> jsondoc.Array {
		out := make(jsondoc.Array)
		for n in list {
			append(&out, n)
		}
		return out
	}
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%v", math.round(f64(v) * 1000) / 1000))
	}
	doc := make(jsondoc.Object)
	jsondoc.set(&doc, "version", jsondoc.Number(fmt.tprintf("%d", LIMBS_VERSION)))
	jsondoc.set(&doc, "tool", string("toolgun body"))
	jsondoc.set(&doc, "made_of", made_of)
	jsondoc.set(&doc, "model", asset_path_of(s, at))
	list := make(jsondoc.Array)
	for limb in limbs {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "name", limb.name)
		jsondoc.set(&o, "role", limb.role)
		jsondoc.set(&o, "side", LIMB_SIDE_NAMES[limb.side])
		jsondoc.set(&o, "bone", limb.bone)
		jsondoc.set(&o, "end_bone", limb.end)
		jsondoc.set(&o, "bones", names(limb.bones))
		jsondoc.set(&o, "length_in", number(limb.inches))
		jsondoc.set(&o, "mass_kg", number(limb.kilos))
		jsondoc.set(&o, "stands", limb.stands)
		jsondoc.set(&o, "gib_part", limb.piece)
		jsondoc.set(&o, "gib_groups", names(limb.groups))
		jsondoc.set(&o, "bodies", names(limb.bodies))
		append(&list, o)
	}
	jsondoc.set(&doc, "limbs", list)
	return jsondoc.to_string(doc, context.temp_allocator)
}
