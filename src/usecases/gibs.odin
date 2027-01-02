// Gibs: opens a model, cuts it into pieces, gives each its
// collision, surface and mass, and writes them: a model per piece in a gibs
// folder beside the prop, and into the prop's VMDL its health and the list of
// pieces, which s&box's Prop component does the rest from. The settings and
// the files written are kept beside the model, so it opens as it was left and
// writing it again replaces what the last time wrote.
package usecases

import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"
import "../domain/importer"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/texture"
import "../formats/vmdl"
import "../jsondoc"

Gibs_Session :: struct {
	using lod: Lod_Session,
	// The meshes in s&box's space, with normals; cut.scale inches a unit.
	whole:     []domain.Mesh,
	// What the model itself says of breaking.
	own:       vmdl.Break_Model,
	// Its settings: those kept beside it, else the defaults with the model's
	// own health and blast.
	settings:  Gibs_Settings,
	// The settings came from the file beside the model.
	saved:     bool,
	// What they would be without that file.
	fresh:     Gibs_Settings,
	// A character's joint cuts at each level; the finer ones for a window.
	limbs:     [GIBS_LIMB_LEVELS][]domain.Fracture_Slice,
	// Its limbs by name, which its parts are called after.
	named:     []domain.Named_Limb,
	mapping:   domain.Bone_Mapping,
	// Its bounds, inches.
	lo, hi:    [3]f32,
}

gibs_open :: proc(s: Services, path, engine_path: string, images := false, allocator := context.allocator) -> (session: Gibs_Session, error: string) {
	context.allocator = allocator
	session.lod, error = lod_open(s, path, engine_path, images)
	if error != "" {
		return
	}
	source := session.source
	session.whole = make([]domain.Mesh, len(source.meshes))
	session.lo, session.hi = max(f32), min(f32)
	for m, i in source.meshes {
		mesh := lod_engine_mesh(source, i, m)
		session.whole[i] = mesh
		for p in mesh.positions {
			q := p * session.inches
			session.lo = {min(session.lo.x, q.x), min(session.lo.y, q.y), min(session.lo.z, q.z)}
			session.hi = {max(session.hi.x, q.x), max(session.hi.y, q.y), max(session.hi.z, q.z)}
		}
	}
	session.settings = gibs_defaults()
	if source.kind == .VMDL {
		data, ok := s.files.read_file(source.path, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", source.path)
		}
		session.own, error = vmdl.break_read(string(data))
		if error != "" {
			return
		}
		if d := session.own.data; session.own.has_data {
			t := &session.settings
			t.health = d.health > 0 ? d.health : t.health
			t.impact_speed = d.min_impact_speed > 0 ? d.min_impact_speed : t.impact_speed
			t.impact_damage = d.impact_damage
			t.flammable, t.explosive = d.flammable, d.explosive
			if d.explosive {
				t.explosive_damage = d.explosive_damage > 0 ? d.explosive_damage : t.explosive_damage
				t.explosive_radius = d.explosive_radius > 0 ? d.explosive_radius : t.explosive_radius
				t.explosive_force = d.explosive_force > 0 ? d.explosive_force : t.explosive_force
			}
		}
	}
	if gibs_has_limbs(session) {
		session.mapping, _ = retarget_detect(s, source.skeleton, retarget_presets(s, context.temp_allocator))
		limb_error: string
		if session.named, limb_error = body_limbs_of(s, source, session.mapping); limb_error != "" {
			session.notes = slice.concatenate([][]string{session.notes, {limb_error}})
		}
		// A character comes apart at its joints.
		for &slices, i in session.limbs {
			if i == 0 || images {
				slices = gibs_limb_slices(s, session, i + 1)
			}
		}
		if slices := session.limbs[0]; len(slices) > 0 {
			session.settings.cut.style, session.settings.cut.slices = .Cuts, slices
			// Hair and cloth are thinner than a prop's boards.
			session.settings.cut.thickness = max(f32(int(linalg.length(session.hi - session.lo) * 0.2)) / 100, 0.02)
		}
	}
	session.fresh = session.settings
	if source.kind == .VMDL {
		if saved, _, found := gibs_saved(s, source.path); found {
			session.settings, session.saved = saved, true
		}
	}
	for t in ([?]^Gibs_Settings{&session.settings, &session.fresh}) {
		t.cut.surfaces = session.own.surfaces
		t.cut.name = strings.clone(filepath.stem(path))
	}
	return
}

// ---- the file beside the model --------------------------------------------------------------

GIBS_FILE :: ".breakable.json"

// What the last write left beside a model.
@(private)
Gibs_Record :: struct {
	// The file the model was made of, "" when it was a model already.
	source:    string,
	// The files of the pieces, relative to the model's folder.
	files:     []string,
	// The collision in the model is this tool's.
	collision: bool,
	prefab:    string,
}

@(private)
gibs_record_path :: proc(model_path: string, allocator := context.allocator) -> string {
	return strings.concatenate({model_path[:len(model_path) - len(filepath.ext(model_path))], GIBS_FILE}, allocator)
}

// The settings and the record kept beside a model.
gibs_saved :: proc(s: Services, model_path: string, allocator := context.allocator) -> (settings: Gibs_Settings, record: Gibs_Record, found: bool) {
	data, ok := s.files.read_file(gibs_record_path(model_path, context.temp_allocator), context.temp_allocator)
	if !ok {
		return
	}
	value, _, parsed := jsondoc.parse(string(data), context.temp_allocator)
	doc, is_object := value.(jsondoc.Object)
	if !parsed || !is_object {
		return
	}
	settings = gibs_defaults()
	saved, _ := jsondoc.get(doc, "settings")
	for member in saved.(jsondoc.Object) or_else nil {
		// A setting another version wrote and this one lacks is passed over.
		if text, is_text := member.value.(string); is_text {
			_ = gibs_set(&settings, member.key, text, allocator)
		}
	}
	text :: proc(doc: jsondoc.Object, key: string, allocator: mem.Allocator) -> string {
		v, _ := jsondoc.get(doc, key)
		return strings.clone(v.(string) or_else "", allocator)
	}
	record.source, record.prefab = text(doc, "source", allocator), text(doc, "prefab", allocator)
	collision, _ := jsondoc.get(doc, "collision")
	record.collision = collision.(bool) or_else false
	files := make([dynamic]string, allocator)
	list, _ := jsondoc.get(doc, "files")
	for f in list.(jsondoc.Array) or_else nil {
		name := f.(string) or_else ""
		// Only what lies beside the model was this tool's to write.
		if name != "" && !strings.contains(name, "..") && !filepath.is_abs(name) {
			append(&files, strings.clone(name, allocator))
		}
	}
	record.files = files[:]
	return settings, record, true
}

@(private = "file")
gibs_record_text :: proc(settings: Gibs_Settings, record: Gibs_Record) -> string {
	context.allocator = context.temp_allocator
	doc := make(jsondoc.Object)
	jsondoc.set(&doc, "tool", string("toolgun gibs"))
	jsondoc.set(&doc, "source", record.source)
	saved := make(jsondoc.Object)
	for key in GIBS_KEYS {
		jsondoc.set(&saved, key, gibs_get(settings, key))
	}
	jsondoc.set(&doc, "settings", saved)
	jsondoc.set(&doc, "collision", record.collision)
	jsondoc.set(&doc, "prefab", record.prefab)
	files := make(jsondoc.Array)
	for f in record.files {
		append(&files, f)
	}
	jsondoc.set(&doc, "files", files)
	return jsondoc.to_string(doc)
}

// ---- cutting --------------------------------------------------------------------------------

// What a piece is as a thing in the game, beside its mesh.
Gibs_Body :: struct {
	surface: string,
	// Kilograms.
	mass:    f32,
	shapes:  []domain.Collision_Shape,
	// Made on each player's own machine.
	local:   bool,
	pieces:  []Gibs_Body,
}

Gibs_Result :: struct {
	cut:          domain.Fracture_Result,
	// One per piece of cut.
	bodies:       []Gibs_Body,
	mass:         f32,
	triangles:    int,
	hulls:        int,
	// Pieces of the second break, and how many pieces have one.
	second:       int,
	breaking:     int,
	local:        int,
	// The pieces' volume against the model's, as a share.
	volume_error: f64,
	// The insides the pieces have, and which is each one's.
	slots:        []Gibs_Slot,
	slot_of:      []int,
	// It is written as a character that comes apart, not as a prop.
	character:    bool,
	notes:        []string,
	error:        string,
	seconds:      f64,
	cut_seconds:  f64,
}

gibs_build :: proc(session: Gibs_Session, settings: Gibs_Settings, allocator := context.allocator) -> (result: Gibs_Result) {
	context.allocator = allocator
	start := time.tick_now()
	o := settings.cut
	o.surfaces, o.name = session.settings.cut.surfaces, session.settings.cut.name
	// Only what bends is a body, solid under its skin.
	if len(o.slices) > 0 && gibs_has_limbs(session) {
		o.skin = gibs_skin(session, context.temp_allocator)
	}
	result.cut = domain.fracture_build(session.whole, session.source.materials, session.inches, o)
	result.cut_seconds = time.duration_seconds(time.tick_since(start))
	if result.cut.error != "" {
		result.error = result.cut.error
		return
	}
	notes := make([dynamic]string)
	append(&notes, ..result.cut.notes)
	result.character = settings.made_for == .Character || settings.made_for == .Auto && settings.cut.style == .Cuts && gibs_has_limbs(session)

	// Every piece, those of the second break too, in one list.
	Item :: struct {
		piece: ^domain.Fracture_Piece,
		body:  ^Gibs_Body,
	}
	items := make([dynamic]Item, context.temp_allocator)
	result.bodies = make([]Gibs_Body, len(result.cut.pieces))
	total: f64
	surfaces := make(map[string]bool, context.temp_allocator)
	surface_of :: proc(session: Gibs_Session, settings: Gibs_Settings, p: domain.Fracture_Piece, notes: ^[dynamic]string, seen: ^map[string]bool) -> (surface: string, density: f32) {
		chosen := settings.surface
		if p.choice >= 0 && settings.cut.choices[p.choice].surface != "" {
			chosen = settings.cut.choices[p.choice].surface
		}
		if chosen != "" {
			surface = chosen
		} else {
			if p.material >= 0 && p.material < len(session.source.materials) {
				surface = domain.surface_guess(session.source.materials[p.material].name)
			}
			if (surface == "" || surface == "default" || surface == "fabric") && p.style == .Cuts && gibs_has_limbs(session) {
				// A body under its clothes, or a machine by its name.
				surface = "flesh"
				name := strings.to_lower(session.settings.cut.name, context.temp_allocator)
				for word in ([?]string{"robot", "android", "droid", "cyborg", "mech", "turret", "machine"}) {
					if strings.contains(name, word) {
						surface = "metal"
					}
				}
			}
			if surface == "" || surface == "default" {
				style := p.style == .Parts ? .Auto : p.style
				surface = domain.fracture_style_surface(style)
				for own in session.own.surfaces {
					if own_style, known := domain.fracture_surface_style(own); known && (own_style == style || surface == "default") {
						surface = own
						break
					}
				}
			}
		}
		density = domain.fracture_density(surface)
		if density == 0 {
			density = domain.fracture_density(domain.fracture_style_surface(p.style))
		}
		if density == 0 {
			density = 1000
		}
		if session.surfaces != nil && !slice.contains(session.surfaces, surface) && chosen == "" {
			if !seen[surface] {
				seen[surface] = true
				append(notes, fmt.aprintf("this s&box has no %s surface: its pieces are given the default one and weigh what %s does", surface, surface))
			}
			surface = "default"
		}
		return
	}
	densities := make([dynamic]f32, context.temp_allocator)
	for &p, i in result.cut.pieces {
		body := &result.bodies[i]
		density: f32
		body.surface, density = surface_of(session, settings, p, &notes, &surfaces)
		append(&items, Item{&p, body})
		append(&densities, density)
		total += p.volume
		result.triangles += len(p.mesh.indices) / 3
		size := domain.fracture_size(p)
		body.local = size < settings.local_below
		result.local += body.local ? 1 : 0
		body.pieces = make([]Gibs_Body, len(p.pieces))
		for &q, k in p.pieces {
			inner := &body.pieces[k]
			inner.surface = body.surface
			// What a local piece breaks into is local whatever it says.
			inner.local = body.local || domain.fracture_size(q) < settings.local_below
			append(&items, Item{&q, inner})
			append(&densities, density)
		}
		if len(p.pieces) > 0 {
			result.second += len(p.pieces)
			result.breaking += 1
		}
	}
	result.volume_error = result.cut.volume > 0 ? abs(total - result.cut.volume) / result.cut.volume : 0
	INCH3 :: 0.0254 * 0.0254 * 0.0254
	for item, i in items {
		item.body.mass = f32(item.piece.volume * INCH3) * densities[i]
	}
	for b in result.bodies {
		result.mass += b.mass
	}
	// The mass chosen, or the one the model already gives itself.
	want := settings.mass > 0 ? settings.mass : session.own.mass
	if want > 0 && result.mass > 0 {
		k := want / result.mass
		for item in items {
			item.body.mass *= k
		}
		result.mass = want
		if settings.mass <= 0 {
			append(&notes, fmt.aprintf("the pieces share the %g kg the model gives itself", want))
		}
	}
	for item in items {
		item.body.mass = max(item.body.mass, 0.01)
	}

	Work :: struct {
		items:  []Item,
		hulls:  int,
		output: mem.Allocator,
		count:  int,
	}
	shared: mem.Mutex_Allocator
	mem.mutex_allocator_init(&shared, allocator)
	work := Work{items[:], settings.hulls, mem.mutex_allocator(&shared), 0}
	threads := o.threads > 0 ? o.threads : domain.rig_cpu_count
	domain.parallel_for(len(items), domain.parallel_workers(len(items), threads, 1), &work, proc(data: rawptr, worker, index: int) {
		w := (^Work)(data)
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			return
		}
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		context.temp_allocator = context.allocator
		item := w.items[index]
		options := domain.COLLISION_DEFAULTS
		options.mode = w.hulls <= 1 ? .Hull : .Hulls
		options.max_hulls, options.max_vertices, options.resolution = w.hulls, 32, 12_000
		options.surface = item.body.surface
		shapes := domain.collision_build({item.piece.mesh}, nil, options)
		out := make([]domain.Collision_Shape, len(shapes), w.output)
		for shape, i in shapes {
			out[i] = shape
			out[i].points = slice.clone(shape.points, w.output)
			out[i].triangles = slice.clone(shape.triangles, w.output)
			out[i].surface = item.body.surface
		}
		item.body.shapes = out
		sync.atomic_add(&w.count, len(out))
	})
	result.hulls = work.count
	slots := make([dynamic]Gibs_Slot)
	result.slot_of = make([]int, len(result.cut.pieces))
	for p, i in result.cut.pieces {
		slot := gibs_slot(settings, p, result.bodies[i].surface)
		at := -1
		for other, k in slots {
			if other == slot {
				at = k
			}
		}
		if at < 0 {
			at = len(slots)
			append(&slots, slot)
		}
		result.slot_of[i] = at
	}
	result.slots = slots[:]

	// What s&box will do that the user may not expect.
	if !result.character && (session.skinned || session.own.joints > 0) {
		append(&notes, "the model is rigged: it is cut in its rest pose, and breaks from there whatever pose it is in")
	}
	if session.own.body_groups > 0 {
		append(&notes, "the pieces are cut from the body groups the model shows by default: s&box does not tell pieces which ones a prop has on")
	}
	if session.own.lods > 1 {
		append(&notes, "the pieces are cut from the model's nearest level of detail and have none of their own")
	}
	result.notes = notes[:]
	result.seconds = time.duration_seconds(time.tick_since(start))
	return
}

// ---- writing --------------------------------------------------------------------------------

Gibs_Request :: struct {
	// A new .vmdl to make; "" writes into the model.
	to:        string,
	dry_run:   bool,
	no_backup: bool,
	// Only the pieces, each a model of its own, and the materials they need:
	// nothing in the model or the project tells of them. to then names a model
	// they are called after and lie beside, which is not written.
	pieces_only:   bool,
	// The settings file is written with them all the same.
	keep_settings: bool,
}

Gibs_Written :: struct {
	model_file: string,
	prefab:     string,
	// Each piece's own model; none for a character, whose parts are one model.
	pieces:     []string,
	files:      []Output_File,
	// Files of the last time that are gone.
	removed:    []string,
	notes:      []string,
	written:    bool,
	// The model's text did not change.
	unchanged:  bool,
	seconds:    f64,
}

gibs_write :: proc(s: Services, session: Gibs_Session, settings: Gibs_Settings, result: Gibs_Result, request: Gibs_Request, engine_path: string, allocator := context.allocator) -> (written: Gibs_Written, error: string) {
	start := time.tick_now()
	written, error = gibs_write_files(s, session, settings, result, request, engine_path, allocator)
	written.seconds = time.duration_seconds(time.tick_since(start))
	return
}

@(private = "file")
gibs_write_files :: proc(s: Services, session: Gibs_Session, settings: Gibs_Settings, result: Gibs_Result, request: Gibs_Request, engine_path: string, allocator := context.allocator) -> (written: Gibs_Written, error: string) {
	context.allocator = allocator
	if result.error != "" || len(result.bodies) == 0 {
		return {}, result.error != "" ? result.error : "nothing to write: no pieces"
	}
	source := session.source
	from := s.files.absolute_path(source.path, allocator)
	into := request.to == "" || source.kind == .VMDL && s.files.absolute_path(request.to, context.temp_allocator) == from
	if into && source.kind != .VMDL {
		return {}, fmt.aprintf(request.pieces_only ? "%s is no s&box model: name the .vmdl its pieces are called after (--to)" : "%s is no s&box model: name the .vmdl to make of it", filepath.base(from))
	}
	out := into ? from : s.files.absolute_path(request.to, allocator)
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
		return {}, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
	}
	if reason := into ? protected(s, out, engine_path) : retarget_write_problem(s, out, engine_path); reason != "" {
		return {}, reason
	}
	layout := output_layout(out)
	folder := filepath.dir(out)
	stem := strings.to_lower(filepath.stem(out))
	files := make([dynamic]Output_File)
	notes := make([dynamic]string)

	// What stands there now.
	exists := s.files.kind(out) != .Missing
	_, record, ours := gibs_saved(s, out)
	kept := record
	// What a character comes apart through is more than its pieces.
	whole_body := result.character && !request.pieces_only
	pieces_note := fmt.tprintf("A piece of %s, written by toolgun gibs --pieces-only.", stem)
	if request.pieces_only {
		// Nothing was noted of the last time: its pieces say so themselves.
		// Those of a break the model has are not theirs to replace.
		record = {files = gibs_loose_files(s, folder, pieces_note)}
	} else if exists && !into && !(ours && record.source == from) {
		return {}, fmt.aprintf("%s exists and was not made from %s: choose a new name, or open it to write into it", out, filepath.base(from))
	}

	// The model's text before the break: its own, the last time's, or a new
	// model made of the mesh file.
	text := ""
	names := make([]string, len(source.materials) + len(result.slots), context.temp_allocator)
	unassigned: []string
	planned: Planned_Materials
	drawn: Retarget_Source
	if source.kind != .VMDL && request.pieces_only {
		// The session has no pictures; the materials are made of them.
		if drawn, error = retarget_open(s, source.path, engine_path = engine_path, static_meshes = true); error != "" {
			return
		}
		own := strings.concatenate({"gibs/", stem}, context.temp_allocator)
		planned = plan_materials(s, drawn, join({folder, own}), sbox_path({layout.prefix, own}), keep_colors = true)
		copy(names, planned.names)
		unassigned = planned.unassigned
		for f in planned.files {
			if f.kind != .Material {
				continue
			}
			if there, ok := s.files.read_file(f.path, context.temp_allocator); ok && !strings.contains(string(there), "Written by toolgun") {
				return {}, fmt.aprintf("%s exists and is not from Gibs: rename it, or choose a new model name", f.path)
			}
		}
		append(&notes, ..planned.notes)
	} else if source.kind != .VMDL {
		mesh_folder := join({folder, stem}, context.temp_allocator)
		slots := plan_materials(s, source, mesh_folder, sbox_path({layout.prefix, stem}, context.temp_allocator), keep_colors = true, names_only = true)
		copy(names, slots.names)
		unassigned = slots.unassigned
		if !exists {
			export, export_error := retarget_export(s, source.path, out, {dry_run = request.dry_run, static_meshes = true, no_clips = !gibs_has_limbs(session)}, engine_path)
			if export_error != "" {
				return {}, export_error
			}
			for f in export.files {
				if f.path != out {
					append(&files, f)
				}
			}
			for n in export.notes {
				if !slice.contains(session.notes, n) {
					append(&notes, n)
				}
			}
			// The model is there and is this tool's, whatever stops the rest.
			if !request.dry_run {
				_ = write_bytes(s, gibs_record_path(out, context.temp_allocator), transmute([]byte)gibs_record_text(settings, {source = from}))
			}
		}
	} else {
		for m, i in source.materials {
			names[i] = m.name
		}
	}
	base_file := exists && !request.pieces_only ? out : from
	fresh := source.kind != .VMDL && !exists
	if !(fresh && request.dry_run) && !(request.pieces_only && source.kind != .VMDL) {
		data, ok := s.files.read_file(fresh ? out : base_file, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", fresh ? out : base_file)
		}
		text = string(data)
	}
	before, read_error := vmdl.break_read(text == "" ? EMPTY_MODEL : text, context.temp_allocator)
	if read_error != "" {
		return {}, read_error
	}
	bodies: Model_Bodies
	if source.kind == .VMDL && text != "" {
		if bodies, read_error = model_bodies(s, source.roots, text, context.temp_allocator); read_error != "" {
			return {}, read_error
		}
	}
	if !ours && !request.pieces_only && len(before.pieces) + before.embedded > 0 {
		append(&notes, fmt.aprintf("the model's own %d break piece%s replaced; their files stay", len(before.pieces) + before.embedded, len(before.pieces) + before.embedded == 1 ? " is" : "s are"))
	}

	// The names the pieces take: free, or the last time's.
	mine :: proc(record: Gibs_Record, name: string) -> bool {
		return slice.contains(record.files, name)
	}
	prefix := strings.concatenate({stem, "_gib"}, context.temp_allocator)
	piece_name :: proc(prefix: string, i, k: int) -> string {
		return k < 0 ? fmt.aprintf("%s_%02d", prefix, i + 1) : fmt.aprintf("%s_%02d_%02d", prefix, i + 1, k + 1)
	}
	for suffix := 1;; suffix += 1 {
		taken := false
		for b, i in result.bodies {
			for k in -1 ..< len(b.pieces) {
				for ext in ([2]string{".vmdl", ".dmx"}) {
					name := strings.concatenate({"gibs/", piece_name(prefix, i, k), ext}, context.temp_allocator)
					taken ||= !mine(record, name) && s.files.kind(join({folder, name}, context.temp_allocator)) != .Missing
				}
			}
		}
		if !taken {
			break
		}
		prefix = suffix == 1 ? strings.concatenate({stem, "_break_gib"}, context.temp_allocator) : fmt.tprintf("%s_break%d_gib", stem, suffix)
	}
	list := make([dynamic]string)
	pending := make([dynamic]Gibs_Pending, context.temp_allocator)
	put :: proc(list: ^[dynamic]string, pending: ^[dynamic]Gibs_Pending, files: ^[dynamic]Output_File, folder, name: string, data: []byte, kind: Output_File_Kind, note := "") {
		append(list, strings.clone(name))
		append(pending, Gibs_Pending{name, data})
		append(files, Output_File{path = join({folder, name}), kind = kind, note = note})
	}

	// The inside of each style cut, as a face set's name and the material it
	// stands for.
	remaps := make([dynamic]vmdl.Material_Remap, context.temp_allocator)
	append(&remaps, ..planned.remaps)
	// Pieces alone never share the inside of a break the model has.
	inside := request.pieces_only ? prefix : stem
	for slot, i in result.slots {
		if slot.from == "outside" {
			continue
		}
		label := domain.FRACTURE_INSIDE_NAMES[slot.kind]
		target := forward(slot.from)
		if strings.has_suffix(strings.to_lower(target, context.temp_allocator), ".vmat") && filepath.is_abs(slot.from) {
			if target = asset_path_of(s, slot.from); target == "" {
				return {}, fmt.aprintf("%s is in no project's Assets folder, where s&box would find it", slot.from)
			}
		}
		if slot.from == "" || gibs_is_picture(slot.from) {
			look := domain.FRACTURE_LOOKS[slot.kind]
			color, normal := domain.fracture_inside_images(slot.kind, context.temp_allocator)
			if slot.from != "" {
				picture, read := gibs_picture(s, session, slot.from, allocator = context.temp_allocator)
				if !read {
					return {}, fmt.aprintf("cannot read the picture for the cuts, %s", slot.from)
				}
				// Its own colours, on a face that is even and not metal.
				color, label = picture, fmt.tprintf("own%d", i + 1)
				flat := [4]u8{128, 128, 255, 255}
				for &x, k in normal.pixels {
					x = flat[k % 4]
				}
				look.metal, look.rough = 0, 0.7
			}
			base := strings.concatenate({"gibs/materials/", inside, "_inside_", label}, context.temp_allocator)
			put(&list, &pending, &files, folder, strings.concatenate({base, "_color.png"}), texture.encode_png(color, allocator = context.temp_allocator, rgb = true), .Texture)
			put(&list, &pending, &files, folder, strings.concatenate({base, "_normal.png"}), texture.encode_png(normal, allocator = context.temp_allocator, rgb = true), .Texture)
			put(&list, &pending, &files, folder, strings.concatenate({base, ".vmat"}), transmute([]byte)gibs_inside_text(sbox_path({layout.prefix, base}, context.temp_allocator), look), .Material, "the inside")
			target = sbox_path({layout.prefix, strings.concatenate({base, ".vmat"}, context.temp_allocator)})
		} else {
			label = fmt.tprintf("own%d", i + 1)
		}
		name := fmt.tprintf("%s_inside_%s.vmat", inside, label)
		names[len(source.materials) + i] = name
		append(&remaps, vmdl.Material_Remap{from = name, to = target})
	}

	// A material no group of the model names is found by its mesh file's
	// folder; from the gibs folder it has to be named.
	groups := text == "" ? nil : vmdl.material_group_list(text, context.temp_allocator)
	if source.kind == .VMDL {
		content := Content{s, source.roots}
		doc, _ := vmdl.read(text, {load_prefab, &content}, context.temp_allocator)
		for m in source.materials {
			file := strings.to_lower(strings.concatenate({m.name, ".vmat"}, context.temp_allocator), context.temp_allocator)
			named := false
			for r in doc.material_remaps {
				named ||= strings.equal_fold(base_name(r.from), base_name(file))
			}
			if named {
				// A prefab's groups are not in this text: its remaps are copied.
				if groups == nil {
					for r in doc.material_remaps {
						if strings.equal_fold(base_name(r.from), base_name(file)) {
							append(&remaps, vmdl.Material_Remap{from = r.from, to = r.to})
							break
						}
					}
				}
				continue
			}
			for origin in source.mesh_origins {
				near := filepath.dir(origin.render.filename)
				for candidate in ([3]string{join({near, file}, context.temp_allocator), join({near, "materials", file}, context.temp_allocator), file}) {
					if !named && resolve(s, source.roots, candidate) != "" {
						named = true
						// As s&box writes it, on Windows too.
						to, _ := strings.replace_all(candidate, "\\", "/")
						append(&remaps, vmdl.Material_Remap{from = file, to = to})
					}
				}
			}
		}
	}

	// The pieces.
	Writing :: struct {
		session:  Gibs_Session,
		result:   Gibs_Result,
		settings: Gibs_Settings,
		at:       string,
		names:    []string,
		groups:   kv3.Value,
		remaps:   []vmdl.Material_Remap,
		note:     string,
	}
	w := Writing{session, result, settings, sbox_path({layout.prefix, "gibs"}, context.temp_allocator), names, groups, remaps[:], request.pieces_only ? pieces_note : ""}
	piece_files :: proc(w: ^Writing, name: string, index: int, p: domain.Fracture_Piece, b: Gibs_Body, inner: []vmdl.Break_Piece, fallback: string) -> (dmx_data, vmdl_data: []byte) {
		mesh := gibs_piece_mesh(w.session, w.result, index, p)
		mesh.name = name
		// A piece of a prop is one rigid thing.
		mesh.joints, mesh.weights = nil, nil
		unassigned := []string{fallback}
		dmx_data = dmx.write_model({up_axis = .Z, unit_meters = domain.INCH_METERS}, {mesh}, w.names, name, allocator = context.temp_allocator, forward_parity = 1, unassigned = unassigned)
		m := vmdl.Piece_Model {
			name      = name,
			mesh_file = sbox_path({w.at, strings.concatenate({name, ".dmx"}, context.temp_allocator)}, context.temp_allocator),
			materials = w.groups,
			remaps    = w.remaps,
			physics   = domain.collision_modeldoc(b.shapes, 1, name, context.temp_allocator),
			mass      = b.mass,
			pieces    = inner,
			note      = w.note,
		}
		if len(inner) > 0 {
			m.data = vmdl.Prop_Data {
				health           = w.settings.second_health,
				min_impact_speed = w.settings.impact_speed,
				impact_damage    = w.settings.impact_damage,
				flammable        = w.settings.flammable,
			}
		}
		vmdl_data = transmute([]byte)vmdl.write_piece_model(m, context.temp_allocator)
		return
	}
	fallback := ""
	for name in unassigned {
		fallback = name != "" ? name : fallback
	}
	component := ""
	if whole_body {
		if len(source.physics.hitboxes) == 0 {
			append(&notes, "the model has no hitboxes: a shot takes off the limb nearest to where it lands. For exact hits, write hitboxes into it with Ragdoll and hitboxes")
		}
		body, body_error := gibs_body_files(s, session, settings, result, sbox_path({layout.prefix, filepath.base(out)}), layout.prefix, stem, names, fallback, groups, remaps[:], &notes)
		if body_error != "" {
			return {}, body_error
		}
		for f in body {
			if !mine(record, f.name) && s.files.kind(join({folder, f.name}, context.temp_allocator)) != .Missing {
				return {}, fmt.aprintf("%s exists and is not from Gibs: rename it, or choose a new model name", join({folder, f.name}, context.temp_allocator))
			}
			put(&list, &pending, &files, folder, f.name, f.data, f.kind, f.note)
			if strings.has_suffix(f.name, ".prefab") {
				written.prefab = join({folder, f.name})
			}
		}
		component = project_code_path(s, layout, GIBS_COMPONENT_FILE)
		if component == "" {
			append(&notes, "the model is in no s&box project, so the Gibs component is not added to one: export into a project's Assets folder")
		} else if now, ok := s.files.read_file(component, context.temp_allocator); !ok || string(now) != string(GIBS_COMPONENT) {
			append(&files, Output_File{path = component, kind = .Model, note = "the Gibs component"})
		} else {
			component = ""
		}
	}
	broken := make([]vmdl.Break_Piece, whole_body ? 0 : len(result.bodies), context.temp_allocator)
	own_models := make([]string, len(broken))
	for b, i in result.bodies {
		if whole_body {
			break
		}
		p := result.cut.pieces[i]
		inner := make([]vmdl.Break_Piece, len(b.pieces), context.temp_allocator)
		for q, k in b.pieces {
			name := piece_name(prefix, i, k)
			inner[k] = {sbox_path({w.at, strings.concatenate({name, ".vmdl"}, context.temp_allocator)}, context.temp_allocator), settings.fade, q.local}
			mesh_data, model_data := piece_files(&w, name, i, p.pieces[k], q, nil, fallback)
			put(&list, &pending, &files, folder, strings.concatenate({"gibs/", name, ".dmx"}), mesh_data, .Mesh)
			put(&list, &pending, &files, folder, strings.concatenate({"gibs/", name, ".vmdl"}), model_data, .Model, fmt.aprintf("%.3g kg", q.mass))
		}
		name := piece_name(prefix, i, -1)
		broken[i] = {sbox_path({w.at, strings.concatenate({name, ".vmdl"}, context.temp_allocator)}, context.temp_allocator), settings.fade, b.local}
		own_models[i] = join({folder, strings.concatenate({"gibs/", name, ".vmdl"}, context.temp_allocator)})
		mesh_data, model_data := piece_files(&w, name, i, p, b, inner, fallback)
		put(&list, &pending, &files, folder, strings.concatenate({"gibs/", name, ".dmx"}), mesh_data, .Mesh)
		put(&list, &pending, &files, folder, strings.concatenate({"gibs/", name, ".vmdl"}), model_data, .Model, fmt.aprintf("%.3g kg%s", b.mass, len(inner) > 0 ? fmt.tprintf(", breaks into %d", len(inner)) : ""))
	}

	written.pieces = own_models
	if request.pieces_only {
		removed := make([dynamic]string)
		for name in record.files {
			if !slice.contains(list[:], name) {
				append(&removed, join({folder, name}))
			}
		}
		append(&files, ..planned.files)
		record_path := gibs_record_path(out)
		if request.keep_settings {
			append(&files, Output_File{path = record_path, kind = .Model, note = "the settings"})
		}
		if strings.to_lower(filepath.base(layout.root), context.temp_allocator) != "assets" {
			append(&notes, fmt.aprintf("%s is not in a project's Assets folder: s&box finds the pieces' meshes only once the folder is in one, at the same path", join({folder, "gibs"}, context.temp_allocator)))
		}
		written.files, written.notes, written.removed, written.unchanged = files[:], notes[:], removed[:], true
		if request.dry_run {
			return
		}
		if source.kind != .VMDL {
			if error = write_materials(s, drawn, planned, &written.files, &written.notes); error != "" {
				return
			}
		}
		if error = gibs_put(s, folder, pending[:]); error != "" {
			return
		}
		gibs_remove(s, removed[:])
		if request.keep_settings {
			if !ours {
				kept.source = source.kind == .VMDL ? "" : from
			}
			if !write_bytes(s, record_path, transmute([]byte)gibs_record_text(settings, kept)) {
				return written, fmt.aprintf("cannot write %s", record_path)
			}
		}
		written.written = true
		return
	}

	// The prop's collision, when it is this tool's to make, with a surface
	// that sounds as it breaks.
	// Its last collision may be a ragdoll by now.
	collide := !result.character && (settings.collision == .Make || settings.collision == .Auto && before.joints + bodies.joints == 0 && (!before.has_shapes && bodies.shapes == 0 || ours && record.collision))
	silent := false
	shapes: []domain.Collision_Shape
	if collide {
		surface := result.bodies[0].surface
		if settings.break_sound != "none" {
			sound := settings.break_sound == "auto" ? gibs_sound(result.cut.pieces[0].style, surface) : settings.break_sound
			if data, ok := gibs_surface(s, engine_path, surface, sound); ok {
				name := strings.concatenate({stem, "_break"}, context.temp_allocator)
				put(&list, &pending, &files, folder, strings.concatenate({"gibs/", name, ".surface"}), data, .Material, "the sound it breaks with")
				surface = name
			} else {
				silent = true
			}
		}
		options := domain.COLLISION_DEFAULTS
		options.surface = surface
		made_shapes := domain.collision_build(session.whole, source.materials, options)
		for &shape in made_shapes {
			shape.surface = surface
		}
		shapes = made_shapes
	} else if settings.break_sound != "none" && !result.character {
		silent = true
	}
	if silent {
		append(&notes, collide ? "it breaks without a sound: no s&box install to take its surface from" : "the model keeps its own collision, so it breaks with its own surface's sound, and s&box's surfaces have none. Make its collision here to give it one")
	}

	data := vmdl.Prop_Data {
		health           = settings.health,
		min_impact_speed = settings.impact_speed,
		impact_damage    = settings.impact_damage,
		flammable        = settings.flammable,
		explosive        = settings.explosive,
		explosive_damage = settings.explosive_damage,
		explosive_radius = settings.explosive_radius,
		explosive_force  = settings.explosive_force,
	}
	spliced := text
	if text != "" && !result.character {
		spliced, error = vmdl.splice_break(text, data, broken)
		if error == "" && collide {
			spliced, error = vmdl.splice_physics(spliced, domain.collision_modeldoc(shapes, session.node_scale, stem, context.temp_allocator), {.Shapes})
		}
		if error == "" && collide && (before.mass == 0 || ours && record.collision) {
			spliced, error = vmdl.splice_mass(spliced, result.mass)
		}
		if error != "" {
			return
		}
	}
	if text != "" && result.character && ours && len(before.pieces) + before.embedded > 0 {
		// It was a prop the last time, whose pieces go now.
		if spliced, error = vmdl.clear_break(text, record.collision && before.joints + bodies.joints == 0); error != "" {
			return
		}
	}

	// The prefab: a Prop with this model. A Prop read from a file keeps the
	// health written there, so it is.
	prefab_name := ""
	if settings.prefab && !result.character {
		prefab_name = record.prefab != "" ? record.prefab : strings.concatenate({stem, ".prefab"})
		if record.prefab == "" && s.files.kind(join({folder, prefab_name}, context.temp_allocator)) != .Missing {
			prefab_name = strings.concatenate({stem, "_breakable.prefab"})
		}
		asset := sbox_path({layout.prefix, filepath.base(out)}, context.temp_allocator)
		mask: u64
		if text != "" {
			content := Content{s, source.roots}
			doc, _ := vmdl.read(text, {load_prefab, &content}, context.temp_allocator)
			mask = doc.body_groups
		}
		append(&pending, Gibs_Pending{prefab_name, transmute([]byte)gibs_prefab(asset, filepath.stem(out), settings, mask)})
		append(&files, Output_File{path = join({folder, prefab_name}), kind = .Model, note = "a Prop with the model"})
		written.prefab = join({folder, prefab_name})
	}

	// What the last time wrote and this time does not.
	removed := make([dynamic]string)
	for name in record.files {
		if !slice.contains(list[:], name) {
			append(&removed, join({folder, name}))
		}
	}
	if record.prefab != "" && record.prefab != prefab_name {
		append(&removed, join({folder, record.prefab}))
	}
	written.unchanged = exists && spliced == text
	backup := ""
	if exists && !written.unchanged && !request.no_backup {
		backup = backup_path(s, out, backup_stamp())
		append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(out)})
	}
	if result.character {
		if !exists || !written.unchanged {
			append(&files, Output_File{path = out, kind = .Model, note = exists ? "no prop any more" : "the character"})
		}
	} else {
		append(&files, Output_File{path = out, kind = .Model, note = fmt.aprintf("%d pieces, %g health", len(result.bodies), settings.health)})
	}
	record_path := gibs_record_path(out)
	append(&files, Output_File{path = record_path, kind = .Model, note = "the settings"})
	written.model_file = out
	if strings.to_lower(filepath.base(layout.root), context.temp_allocator) != "assets" {
		append(&notes, fmt.aprintf("%s is not in a project's Assets folder: s&box finds the pieces only once the folder is in one, at the same path", out))
	}
	written.files, written.notes, written.removed = files[:], notes[:], removed[:]
	if request.dry_run {
		return
	}

	if backup != "" && !s.files.copy_file(out, backup) {
		return written, fmt.aprintf("cannot back %s up to %s; the model is unchanged", out, backup)
	}
	if error = gibs_put(s, folder, pending[:]); error != "" {
		return
	}
	if component != "" && !write_bytes(s, component, GIBS_COMPONENT) {
		return written, fmt.aprintf("cannot write %s", component)
	}
	if !written.unchanged && !write_bytes(s, out, transmute([]byte)spliced) {
		return written, fmt.aprintf("cannot write %s", out)
	}
	gibs_remove(s, removed[:])
	keep := Gibs_Record {
		source    = source.kind == .VMDL ? (into ? record.source : from) : from,
		files     = list[:],
		collision = collide,
		prefab    = prefab_name,
	}
	if !write_bytes(s, record_path, transmute([]byte)gibs_record_text(settings, keep)) {
		return written, fmt.aprintf("cannot write %s", record_path)
	}
	written.written = true
	return
}

// A file to write, by its name beside the model.
@(private = "file")
Gibs_Pending :: struct {
	name: string,
	data: []byte,
}

@(private = "file")
gibs_put :: proc(s: Services, folder: string, pending: []Gibs_Pending) -> (error: string) {
	for p in pending {
		path := join({folder, p.name}, context.temp_allocator)
		// Left alone when it is the same: s&box compiles what is written.
		if now, ok := s.files.read_file(path, context.temp_allocator); ok && string(now) == string(p.data) {
			continue
		}
		if !write_bytes(s, path, p.data) {
			return fmt.aprintf("cannot write %s", path)
		}
	}
	return ""
}

// Files of the last time, with what s&box made of them.
@(private = "file")
gibs_remove :: proc(s: Services, paths: []string) {
	for path in paths {
		for suffix in ([3]string{"", "_c", ".meta"}) {
			file := strings.concatenate({path, suffix}, context.temp_allocator)
			if s.files.kind(file) == .File {
				_ = s.files.remove_all(file)
			}
		}
	}
}

// The files an earlier --pieces-only left beside a model: the pieces that carry
// its note, their meshes and their insides.
@(private = "file")
gibs_loose_files :: proc(s: Services, folder, note: string) -> []string {
	out := make([dynamic]string)
	prefixes := make([dynamic]string, context.temp_allocator)
	entries, _ := s.files.list_directory(join({folder, "gibs"}, context.temp_allocator), context.temp_allocator)
	for e in entries {
		if e.kind != .File || !strings.has_suffix(e.name, ".vmdl") {
			continue
		}
		text, ok := s.files.read_file(join({folder, "gibs", e.name}, context.temp_allocator), context.temp_allocator)
		if !ok || !strings.contains(string(text), note) {
			continue
		}
		name := strings.trim_suffix(e.name, ".vmdl")
		append(&out, strings.concatenate({"gibs/", name, ".vmdl"}), strings.concatenate({"gibs/", name, ".dmx"}))
		if at := strings.last_index(name, "_gib_"); at >= 0 {
			prefix := strings.concatenate({name[:at], "_gib_inside_"}, context.temp_allocator)
			if !slice.contains(prefixes[:], prefix) {
				append(&prefixes, prefix)
			}
		}
	}
	insides, _ := s.files.list_directory(join({folder, "gibs", "materials"}, context.temp_allocator), context.temp_allocator)
	for e in insides {
		for prefix in prefixes {
			if e.kind == .File && strings.has_prefix(e.name, prefix) && (strings.has_suffix(e.name, ".vmat") || strings.has_suffix(e.name, ".png")) {
				append(&out, strings.concatenate({"gibs/materials/", e.name}))
			}
		}
	}
	return out[:]
}

@(private = "file")
EMPTY_MODEL :: "{ rootNode = { _class = \"RootNode\" children = [ ] } }"

// The inside's material: its own colour and bumps, and none of the prop's
// tint.
@(private = "file")
gibs_inside_text :: proc(at: string, look: domain.Fracture_Look) -> string {
	return fmt.tprintf(
		"// Written by toolgun: the inside of a breakable prop.\nLayer0\n{{\n\tshader \"shaders/complex.shader\"\n\tg_flModelTintAmount \"0.000000\"\n\tTextureColor \"%s_color.png\"\n\tTextureNormal \"%s_normal.png\"\n\tg_flMetalness \"%.3f\"\n\tTextureRoughness \"[%.3f %.3f %.3f 0]\"\n}}\n",
		at,
		at,
		look.metal,
		look.rough,
		look.rough,
		look.rough,
	)
}

// The stock sound closest to a thing of this surface coming apart.
@(private = "file")
gibs_sound :: proc(style: domain.Fracture_Style, surface: string) -> string {
	switch surface {
	case "glass":
		return "sounds/impacts/melee/impact-melee-glass.sound"
	case "wood", "wood.sheet", "cardboard":
		return "sounds/impacts/melee/impact-melee-wood.sound"
	case "metal", "metal.sheet":
		return "sounds/impacts/melee/impact-melee-metal.sound"
	case "plastic", "plastic.sheet", "rubber":
		return "sounds/impacts/bullets/impact-bullet-plastic.sound"
	case "fabric", "flesh":
		return "sounds/impacts/melee/impact-melee-cloth.sound"
	}
	if style == .Wood {
		return "sounds/impacts/melee/impact-melee-wood.sound"
	}
	return "sounds/impacts/melee/impact-melee-concrete.sound"
}

// A stock surface with a break sound: a copy of it, falling back to it.
@(private = "file")
gibs_surface :: proc(s: Services, engine_path, surface, sound: string) -> (data: []byte, ok: bool) {
	if engine_path == "" {
		return
	}
	text := s.files.read_file(join({engine_path, "core/surfaces", strings.concatenate({surface, ".surface"}, context.temp_allocator)}, context.temp_allocator), context.temp_allocator) or_return
	context.allocator = context.temp_allocator
	value, _, parsed := jsondoc.parse(string(text))
	doc, is_object := value.(jsondoc.Object)
	if !parsed || !is_object {
		return
	}
	jsondoc.set(&doc, "BaseSurface", strings.concatenate({"surfaces/", surface, ".surface"}))
	held, _ := jsondoc.get(doc, "SoundCollection")
	sounds, _ := held.(jsondoc.Object)
	jsondoc.set(&sounds, "Break", sound)
	jsondoc.set(&doc, "SoundCollection", sounds)
	return transmute([]byte)jsondoc.to_string(doc), true
}

@(private = "file")
gibs_prefab :: proc(model_path, name: string, settings: Gibs_Settings, body_groups: u64) -> string {
	context.allocator = context.temp_allocator
	tree: importer.Scene_Tree
	root := importer.add_object(&tree, name, -1)
	c := make(jsondoc.Object)
	jsondoc.set(&c, "BodyGroups", jsondoc.Number(fmt.tprintf("%d", body_groups != 0 ? body_groups : max(u64))))
	jsondoc.set(&c, "Health", jsondoc.Number(fmt.tprintf("%g", settings.health)))
	jsondoc.set(&c, "IsStatic", settings.fixed)
	jsondoc.set(&c, "MaterialGroup", nil)
	jsondoc.set(&c, "Model", model_path)
	jsondoc.set(&c, "StartAsleep", false)
	jsondoc.set(&c, "Tint", importer.color_text({1, 1, 1, 1}))
	importer.add_component(&tree, root, "Sandbox.Prop", c)
	return importer.write_prefab(&tree, root, model_path)
}

// The materials and images a preview draws the pieces with: the model's own,
// then one for each inside (gibs_piece_mesh numbers a piece's so): the
// material or picture chosen when it can be read, else the one that would be
// made.
gibs_inside_looks :: proc(s: Services, session: Gibs_Session, settings: Gibs_Settings, result: Gibs_Result, allocator := context.allocator) -> (materials: []domain.Material, images: []domain.Image) {
	context.allocator = allocator
	source := session.source
	all := make([dynamic]domain.Material, 0, len(source.materials) + len(result.slots))
	append(&all, ..source.materials)
	pictures := make([dynamic]domain.Image)
	append(&pictures, ..source.images)
	for slot in result.slots {
		m := domain.Material {
			name       = "inside",
			base_color = 1,
			texture    = -1,
		}
		switch {
		case slot.from == "":
			color, _ := domain.fracture_inside_images(slot.kind)
			m.texture = len(pictures)
			append(&pictures, color)
		case slot.from == "outside":
		case gibs_is_picture(slot.from):
			if image, ok := gibs_picture(s, session, slot.from, texture.PREVIEW_SIZE); ok {
				m.texture = len(pictures)
				append(&pictures, image)
			}
		case:
			roots := source.roots != nil ? source.roots : content_roots(s, source.path, "")
			file := filepath.is_abs(slot.from) ? slot.from : resolve(s, roots, slot.from)
			if file == "" {
				break
			}
			data, read := s.files.read_file(file, context.temp_allocator)
			if !read {
				break
			}
			vmat, problem := vmdl.read_material(string(data), context.temp_allocator)
			if problem != "" {
				break
			}
			m.base_color = vmat.tint
			if image, ok := gibs_picture(s, session, vmat.color_texture, texture.PREVIEW_SIZE); ok {
				m.texture, m.base_color = len(pictures), 1
				append(&pictures, image)
			}
		}
		append(&all, m)
	}
	return all[:], pictures[:]
}
