// LODs and collision: opens a model (a VMDL, FBX, glTF/GLB, OBJ or DMX),
// simplifies its meshes into levels of detail (skinned ones keep their bones
// and weights) and fits convex collision to it, then writes both into the
// model's VMDL (backed up first; only its RenderMeshList, LODGroupList and
// PhysicsShapeList change), into a new VMDL that pulls the model in, or, for
// a mesh file, into a new model made of it.
package usecases

import "core:fmt"
import "core:math"
import "core:mem"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"
import "core:thread"
import "core:time"

import "../domain"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/gltf"
import "../formats/model"
import "../formats/vmdl"

// One level asked for: its share of the triangles, and its switch threshold
// (0 picks one from its error).
Lod_Level_Choice :: struct {
	ratio:     f32,
	threshold: f32,
}

LOD_DEFAULT_LEVELS :: [3]Lod_Level_Choice{{ratio = .5}, {ratio = .25}, {ratio = .12}}

Lod_Options :: struct {
	// Empty for LOD_DEFAULT_LEVELS.
	levels:      []Lod_Level_Choice,
	// No collapse moves the surface further than this share of the model's
	// size (its bounds' diagonal); 0 for no limit.
	max_error:   f32,
	// A threshold picked from a level's error puts its switch where that
	// error covers this many pixels on screen.
	pixel_error: f32,
	collision:   domain.Collision_Options,
	// Collision only: no levels are made or written.
	no_lods:     bool,
	// How far collision that follows the mesh may be off it, in metres; 0 picks
	// it by the model's size (domain.collision_within).
	within:      f64,
	// Words in the names of the model's own shapes that stay as they are when
	// the others make way (Follow; lod_read_collision first).
	keep:        []string,
	// Tells how far off the model's own collision and the new one are, in any
	// mode; Follow always does.
	measure:     bool,
}

LOD_PIXEL_ERROR :: f32(1)

// The default error limit: a share of the model's size.
LOD_MAX_ERROR :: f32(0.02)

// A level must keep at most this share of the one before's triangles.
LOD_LEAST_SAVING :: f32(0.9)

// A model opened for its levels and collision.
Lod_Session :: struct {
	source:       Retarget_Source,
	// A VMDL's own RenderMeshFiles and levels.
	lods:         vmdl.Lod_Model,
	// Mesh-file units per model unit (ModelDoc's ScaleAndMirror) that
	// physics nodes are divided by, and inches per model unit.
	node_scale:   f32,
	inches:       f32,
	unit_meters:  f32,
	skinned:      bool,
	// What a VMDL collides with now, and where those shapes are once
	// lod_read_collision was asked for them.
	bodies:       Model_Bodies,
	collision:    Model_Collision,
	triangles:    int,
	vertices:     int,
	// The bounds' diagonal, model units.
	size:         f32,
	// The meshes as the compiled model has them (s&box's axes, Z up, each
	// mesh's import turn applied), model units: what collision is fitted to.
	engine:       []domain.Mesh,
	// Surfaces the install has; nil when there is no install to ask.
	surfaces:     []string,
	notes:        []string,
	open_seconds: f64,
}

// What a model collides with: its own shapes and joints, its prefabs' and its
// base model's.
Model_Bodies :: struct {
	shapes: int,
	joints: int,
	// The bones the shapes are on, each once ("" for none).
	bones:  []string,
	// How many of them are Sway's.
	swayed_shapes: int,
	swayed_joints: int,
}

@(private)
model_bodies :: proc(s: Services, roots: []string, text: string, allocator := context.allocator) -> (bodies: Model_Bodies, error: string) {
	context.allocator = context.temp_allocator
	content := Content{s, roots}
	bones := make([dynamic]string, allocator)
	add :: proc(bones: ^[dynamic]string, bone: string, allocator: mem.Allocator) {
		if !slice.contains(bones[:], bone) {
			append(bones, strings.clone(bone, allocator))
		}
	}
	next := text
	// A base model can have one too; a circle stops here.
	for _ in 0 ..< 8 {
		doc, read_error := vmdl.read(next, {load_prefab, &content})
		if read_error != "" {
			return bodies, strings.clone(read_error, allocator)
		}
		bodies.shapes += vmdl.physics_shape_count(doc.physics)
		bodies.joints += len(doc.physics.joints)
		if sway, sway_error := vmdl.read_sway(next); sway_error == "" {
			bodies.swayed_shapes += len(sway.anchors)
			bodies.swayed_joints += len(sway.anchor_joints)
			for g in sway.groups {
				bodies.swayed_shapes += len(g.shapes)
				bodies.swayed_joints += len(g.joints)
			}
		}
		for shape in doc.physics.shapes {
			add(&bones, shape.bone, allocator)
		}
		for mesh in doc.physics.meshes {
			add(&bones, mesh.bone, allocator)
		}
		base, found := load_prefab(&content, doc.base_model)
		if !found {
			break
		}
		next = base
	}
	bodies.bones = bones[:]
	return
}

// Why new collision would break a model: its ragdoll, or bones that carry
// their own shapes along. "" when it would not.
lod_collision_problem :: proc(session: Lod_Session) -> string {
	b := session.bodies
	name := filepath.base(session.source.path)
	switch {
	case session.source.kind != .VMDL:
		return ""
	case b.joints > 0:
		return fmt.aprintf("%s has joints between its physics bodies (shapes: %d, joints: %d), as a ragdoll and Sway do: new collision would take the bodies away", name, b.shapes, b.joints)
	case session.skinned:
		return fmt.aprintf("%s: a skinned model's collision is its ragdoll (toolgun ragdoll)", name)
	}
	// One root bone is the whole model. More of them, or one under it, move
	// apart from it.
	named := make([dynamic]string, context.temp_allocator)
	moving := false
	for bone in b.bones {
		if bone == "" {
			continue
		}
		append(&named, bone)
		for sb in session.source.skeleton.bones {
			moving ||= sb.parent >= 0 && vmdl.bone_name(sb.name, context.temp_allocator) == bone
		}
	}
	if moving || len(named) > 1 {
		return fmt.aprintf("%s has collision on bones that move (%s): new collision would stand still", name, strings.join(named[:], ", ", context.temp_allocator))
	}
	return ""
}

// The collision made of a model when nothing is asked for: hulls for one
// without any, none where that would replace what it has.
lod_default_collision :: proc(session: Lod_Session) -> domain.Collision_Mode {
	return session.skinned || session.bodies.shapes > 0 || session.bodies.joints > 0 ? .None : .Hulls
}

// Opens a model with its meshes. images false leaves textures undecoded (the CLI).
lod_open :: proc(s: Services, path: string, engine_path: string, images := false, allocator := context.allocator) -> (session: Lod_Session, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".vmdl", ".fbx", ".glb", ".gltf", ".obj", ".dmx":
	case:
		return {}, fmt.aprintf("%s: choose a model, a .vmdl, .fbx, .glb, .gltf, .obj or .dmx", filepath.base(path))
	}
	source, open_error := retarget_open(s, path, allocator, engine_path, images, static_meshes = true)
	if open_error != "" {
		return {}, open_error
	}
	if len(source.meshes) == 0 {
		return {}, fmt.aprintf("%s has no mesh this tool can read", filepath.base(path))
	}
	session.source = source
	notes := make([dynamic]string)
	for n in source.notes {
		append(&notes, n)
	}
	if source.kind == .VMDL {
		data, ok := s.files.read_file(source.path, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", source.path)
		}
		lods, read_error := vmdl.lod_read(string(data))
		if read_error != "" {
			return {}, read_error
		}
		session.lods = lods
		if session.bodies, read_error = model_bodies(s, source.roots, string(data)); read_error != "" {
			return {}, read_error
		}
		session.node_scale = source.model_scale > 0 ? source.model_scale : 1
		session.inches = 1
		session.unit_meters = domain.INCH_METERS
		session.source.meshes, session.source.mesh_origins = first_level_meshes(source, lods)
		if len(session.source.meshes) == 0 {
			return {}, fmt.aprintf("%s draws no mesh at its first level of detail", filepath.base(path))
		}
	} else {
		unit := source.skeleton.unit_meters
		if unit <= 0 {
			extent := domain.model_extent(source.skeleton, source.meshes)
			unit = domain.body_unit(source.skeleton, max(extent.x, extent.y, extent.z), s.unit)
		}
		session.node_scale = 1
		session.unit_meters = unit
		session.inches = domain.inch_scale(unit)
	}
	lo, hi := [3]f32{math.F32_MAX, math.F32_MAX, math.F32_MAX}, [3]f32{-math.F32_MAX, -math.F32_MAX, -math.F32_MAX}
	for m in session.source.meshes {
		// Skinned: a vertex blends bones. Parts each on one bone (a
		// prop's node hierarchy) are rigid.
		for w in m.weights {
			if w[1] > 0 {
				session.skinned = true
				break
			}
		}
		session.triangles += len(m.indices) / 3
		session.vertices += len(m.positions)
		for p in m.positions {
			lo = {min(lo.x, p.x), min(lo.y, p.y), min(lo.z, p.z)}
			hi = {max(hi.x, p.x), max(hi.y, p.y), max(hi.z, p.z)}
		}
	}
	d := hi - lo
	session.size = math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
	session.engine = engine_meshes(session.source)
	session.surfaces = install_surfaces(s, engine_path)
	session.notes = notes[:]
	session.open_seconds = time.duration_seconds(time.tick_since(start))
	return session, ""
}

// A VMDL's meshes its first level draws: its RenderMeshList's files that no
// later level alone lists, and a prefab's; not its break pieces, nor its own
// lower levels (they are replaced).
@(private)
first_level_meshes :: proc(source: Retarget_Source, lods: vmdl.Lod_Model) -> (meshes: []domain.Mesh, origins: []Mesh_Origin) {
	same :: proc(f: vmdl.Lod_Render_File, r: vmdl.Render_Mesh) -> bool {
		return f.filename == r.filename && f.name == r.name
	}
	if len(source.mesh_origins) != len(source.meshes) {
		// A base model's meshes, taken whole.
		return source.meshes, source.mesh_origins
	}
	lowest := f32(math.F32_MAX)
	for g in lods.groups {
		lowest = min(lowest, g.threshold)
	}
	kept := make([dynamic]domain.Mesh)
	kept_origins := make([dynamic]Mesh_Origin)
	for origin, i in source.mesh_origins {
		own := -1
		for f, k in lods.files {
			if same(f, origin.render) {
				own = k
			}
		}
		if own < 0 {
			piece := false
			for f in lods.pieces {
				piece ||= same(f, origin.render)
			}
			if piece {
				continue
			}
		} else if name := lods.files[own].name; name != "" {
			first, later := false, false
			for g in lods.groups {
				if slice.contains(g.meshes, name) {
					if g.threshold == lowest {
						first = true
					} else {
						later = true
					}
				}
			}
			if later && !first {
				continue
			}
		}
		append(&kept, source.meshes[i])
		append(&kept_origins, origin)
	}
	return kept[:], kept_origins[:]
}

// The meshes in s&box's axes: a Y-up file's (x, y, z) are (z, x, y) once
// compiled; a VMDL's mesh turned and moved as its RenderMeshFile says.
@(private)
engine_meshes :: proc(source: Retarget_Source) -> []domain.Mesh {
	out := make([]domain.Mesh, len(source.meshes))
	for m, i in source.meshes {
		out[i] = lod_engine_mesh(source, i, m, normals = false)
	}
	return out
}

// One of the source's meshes (or a level of it) in s&box's axes, as
// engine_meshes turns them; normals turned too unless normals is false.
lod_engine_mesh :: proc(source: Retarget_Source, index: int, m: domain.Mesh, normals := true, allocator := context.allocator) -> domain.Mesh {
	out := m
	y_up := source.skeleton.up_axis == .Y
	turn := quaternion128(1)
	move: [3]f32
	if index < len(source.mesh_origins) {
		r := source.mesh_origins[index].render
		if r.rotation != {} {
			turn = domain.qangle_rotation(r.rotation)
		}
		move = r.translation * (source.model_scale > 0 ? source.model_scale : 1)
	}
	if !y_up && turn == 1 && move == {} {
		return out
	}
	out.positions = make([][3]f32, len(m.positions), allocator)
	for p, k in m.positions {
		q := y_up ? [3]f32{p.z, p.x, p.y} : p
		out.positions[k] = model.rotate(turn, q) + move
	}
	if normals && len(m.normals) > 0 {
		out.normals = make([][3]f32, len(m.normals), allocator)
		for n, k in m.normals {
			q := y_up ? [3]f32{n.z, n.x, n.y} : n
			out.normals[k] = model.rotate(turn, q)
		}
	}
	return out
}

// The surfaces the install defines (core and addons), by name.
@(private)
install_surfaces :: proc(s: Services, engine_path: string) -> []string {
	if engine_path == "" {
		return nil
	}
	names := make([dynamic]string)
	folders := [?]string{"core/surfaces", "addons/base/Assets/surface", "addons/citizen/Assets/surface", "addons/sandbox/Assets/surface"}
	for f in folders {
		add_surfaces(s, join({engine_path, f}, context.temp_allocator), &names)
	}
	return names[:]
}

// Adds the names of the surfaces in a folder that names lacks.
@(private)
add_surfaces :: proc(s: Services, folder: string, names: ^[dynamic]string) {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		for suffix in ([2]string{".surface_c", ".surface"}) {
			if strings.has_suffix(e.name, suffix) {
				stem := e.name[:len(e.name) - len(suffix)]
				if !slice.contains(names[:], stem) {
					append(names, strings.clone(stem, names.allocator))
				}
			}
		}
	}
}

// A level made: its share asked for and what it has, its error and threshold,
// and per source mesh its simplification (vertices into that mesh).
Lod_Result_Level :: struct {
	ratio:     f32,
	triangles: int,
	vertices:  int,
	// The furthest the level is from the model's surface, model units.
	error:     f32,
	threshold: f32,
	// No collapse within the error limit was left before its share.
	limited:   bool,
	levels:    []domain.Lod_Level,
	// The level's meshes, model units (the preview's).
	meshes:    []domain.Mesh,
}

Lod_Result :: struct {
	levels:            []Lod_Result_Level,
	shapes:            []domain.Collision_Shape,
	// How far off the collision was and is, in the model's units.
	measures:          domain.Collision_Measures,
	// Names of the model's own shapes that stay, and how many do.
	keep:              []string,
	kept:              int,
	lod_seconds:       f64,
	collision_seconds: f64,
	notes:             []string,
}

// Makes the levels and the collision, the collision on a thread of its own
// beside the levels.
lod_build :: proc(session: Lod_Session, options: Lod_Options, allocator := context.allocator) -> (result: Lod_Result) {
	context.allocator = allocator
	notes := make([dynamic]string)
	choices := options.levels
	if len(choices) == 0 {
		defaults := LOD_DEFAULT_LEVELS
		choices = slice.clone(defaults[:], context.temp_allocator)
	}
	pixel := options.pixel_error > 0 ? options.pixel_error : LOD_PIXEL_ERROR
	Collision_Work :: struct {
		meshes:    []domain.Mesh,
		materials: []domain.Material,
		options:   domain.Collision_Options,
		measures:  ^domain.Collision_Measures,
		heap:      virtual.Arena,
		shapes:    []domain.Collision_Shape,
		seconds:   f64,
	}
	work := Collision_Work {
		meshes    = session.engine,
		materials = session.source.materials,
		options   = options.collision,
	}
	measures: domain.Collision_Measures
	follow := options.collision.mode == .Follow
	if options.measure || follow {
		own := make([dynamic]domain.Collision_Solid, context.temp_allocator)
		stays := make([dynamic]domain.Collision_Solid, context.temp_allocator)
		for shape in session.collision.shapes {
			append(&own, shape.solid)
			kept := follow && collision_kept(session, shape, options.keep)
			result.kept += kept ? 1 : 0
			if shape.stays || kept {
				append(&stays, shape.solid)
			}
		}
		measures.own, measures.stays = own[:], stays[:]
		work.measures = &measures
		work.options.within = lod_within(session, options.within)
		if result.kept > 0 {
			result.keep = slice.clone(options.keep)
		}
	}
	collider: ^thread.Thread
	if (options.collision.mode != .None || work.measures != nil) && virtual.arena_init_growing(&work.heap) == nil {
		collider = thread.create_and_start_with_poly_data(&work, proc(w: ^Collision_Work) {
			start := time.tick_now()
			w.shapes = domain.collision_build(w.meshes, w.materials, w.options, virtual.arena_allocator(&w.heap), w.measures)
			w.seconds = time.duration_seconds(time.tick_since(start))
			free_all(context.temp_allocator)
		})
	}
	start := time.tick_now()
	if !options.no_lods {
		ratios := make([]f32, len(choices), context.temp_allocator)
		for c, i in choices {
			ratios[i] = clamp(c.ratio, 0.001, 1)
		}
		max_error := options.max_error > 0 ? options.max_error * session.size : 0
		levels := make([]Lod_Result_Level, len(choices))
		for &l, i in levels {
			l.ratio = ratios[i]
			l.levels = make([]domain.Lod_Level, len(session.source.meshes))
			l.meshes = make([]domain.Mesh, len(session.source.meshes))
		}
		for m, mi in session.source.meshes {
			made := domain.lod_simplify(m, {ratios = ratios, max_error = max_error})
			for level, li in made {
				l := &levels[li]
				l.levels[mi] = level
				l.meshes[mi] = domain.lod_level_mesh(m, level)
				l.triangles += len(level.indices) / 3
				l.vertices += len(l.meshes[mi].positions)
				l.error = max(l.error, level.error)
				l.limited ||= level.limited
			}
		}
		// Thresholds: ModelDoc switches a level in once one pixel covers
		// threshold/50 inches, so a level whose surface is e inches off
		// switches at 50·e/pixel to stay within that many pixels.
		previous: f32 = 0
		for &l, i in levels {
			l.threshold = choices[i].threshold
			if l.threshold <= 0 {
				l.threshold = max(50 * l.error * session.inches / pixel, previous * 1.25, 0.5)
				l.threshold = f32(math.round(f64(l.threshold) * 10) / 10)
			}
			previous = l.threshold
		}
		// A level that keeps nearly all of the one before costs a draw and
		// saves nothing: it is left out.
		kept := make([dynamic]Lod_Result_Level)
		before := session.triangles
		for l, i in levels {
			if f32(l.triangles) > LOD_LEAST_SAVING * f32(before) {
				append(&notes, fmt.aprintf("LOD%d is left out: within the error limit (%g%% of the model's size) it keeps %d of %d triangles", i + 1, options.max_error * 100, l.triangles, before))
				continue
			}
			if l.limited {
				append(&notes, fmt.aprintf("LOD%d stopped at %d triangles (%.0f%%): going further would move the surface more than the error limit", len(kept) + 1, l.triangles, 100 * f32(l.triangles) / f32(max(session.triangles, 1))))
			}
			append(&kept, l)
			before = l.triangles
		}
		result.levels = kept[:]
	}
	result.lod_seconds = time.duration_seconds(time.tick_since(start))
	if collider != nil {
		thread.join(collider)
		thread.destroy(collider)
		result.shapes = make([]domain.Collision_Shape, len(work.shapes))
		for shape, i in work.shapes {
			s := shape
			s.points = slice.clone(shape.points)
			s.triangles = slice.clone(shape.triangles)
			s.surface = strings.clone(shape.surface)
			result.shapes[i] = s
		}
		if follow {
			inherit_collision(session, result.shapes, options.keep, options.collision.surface != "")
		}
		for &s in result.shapes {
			if session.surfaces != nil && !slice.contains(session.surfaces, s.surface) {
				append(&notes, fmt.aprintf("the install has no %s surface: a shape guessed as %s is written as default", s.surface, s.surface))
				s.surface = "default"
			}
		}
		virtual.arena_destroy(&work.heap)
		measures.own, measures.stays = nil, nil
		result.measures = measures
		if measures.bound {
			append(&notes, fmt.aprintf("%d hulls are too few to follow the mesh this closely: allow more of them, or a wider tolerance", options.collision.max_hulls))
		}
		for u in session.collision.unread {
			if work.measures != nil {
				append(&notes, fmt.aprintf("not measured: %s", u))
			}
		}
		result.collision_seconds = work.seconds
	}
	result.notes = notes[:]
	return
}

Lod_Write_Request :: struct {
	// A new .vmdl to write; "" writes into the model's own VMDL.
	to:        string,
	dry_run:   bool,
	no_backup: bool,
	// The user chose the collision for this very model, knowing what it
	// breaks (lod_collision_problem).
	replace_bodies: bool,
}

Lod_Write_Result :: struct {
	model_file: string,
	files:      []Output_File,
	notes:      []string,
	// The levels and collision shapes that went in.
	levels, shapes:   int,
	// The model's own levels, collision shapes and joints that were replaced.
	replaced_levels:  int,
	replaced_shapes:  int,
	replaced_joints:  int,
	written:    bool,
	seconds:    f64,
}

// The levels of one RenderMeshFile: its node, and the session's meshes it holds.
@(private = "file")
Lod_Node :: struct {
	file:    vmdl.Lod_Render_File,
	// Its index in the model's own files, -1 when a prefab brings it.
	own:     int,
	meshes:  [dynamic]int,
	source:  string,
}

// Writes the levels and the collision.
lod_write :: proc(s: Services, session: Lod_Session, result: Lod_Result, request: Lod_Write_Request, engine_path: string, allocator := context.allocator) -> (written: Lod_Write_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	if len(result.levels) == 0 && !writes_collision(result) {
		return {}, "nothing to write: no levels and no collision"
	}
	previous: f32
	for level, i in result.levels {
		if !(level.threshold > previous) || math.is_inf(level.threshold) {
			return {}, fmt.aprintf("LOD%d: switch thresholds must be finite and increase from zero", i + 1)
		}
		previous = level.threshold
	}
	if session.source.kind != .VMDL {
		written, error = lod_write_new(s, session, result, request, engine_path)
	} else {
		written, error = lod_write_vmdl(s, session, result, request, engine_path)
	}
	written.levels, written.shapes = len(result.levels), len(result.shapes)
	written.seconds = time.duration_seconds(time.tick_since(start))
	return
}

// Whether a result changes the model's shape list: what is kept may be all that
// is needed, and the rest still goes.
@(private = "file")
writes_collision :: proc(result: Lod_Result) -> bool {
	return len(result.shapes) > 0 || result.kept > 0
}

// A mesh file: a new model of it (retarget export's), then its levels and
// collision spliced in.
@(private = "file")
lod_write_new :: proc(s: Services, session: Lod_Session, result: Lod_Result, request: Lod_Write_Request, engine_path: string) -> (written: Lod_Write_Result, error: string) {
	source := session.source
	if request.to == "" {
		return {}, fmt.aprintf("%s is no s&box model: name the .vmdl to make of it", filepath.base(source.path))
	}
	// The base export checks its own files but knows nothing about our
	// extra DMXs. Check them before it can create even the base model.
	out := s.files.absolute_path(request.to, context.allocator)
	stem := strings.to_lower(filepath.stem(out))
	folder := join({filepath.dir(out), stem})
	level_files := make([]string, len(result.levels), context.temp_allocator)
	for &file, i in level_files {
		file = join({folder, fmt.tprintf("%s_lod%d.dmx", stem, i + 1)})
		if s.files.kind(file) != .Missing {
			return {}, fmt.aprintf("%s exists; a new model never overwrites a file: choose a new name", file)
		}
	}
	export, export_error := retarget_export(s, source.path, request.to, {dry_run = request.dry_run, static_meshes = true}, engine_path)
	if export_error != "" {
		return {}, export_error
	}
	files := make([dynamic]Output_File)
	notes := make([dynamic]string)
	for f in export.files {
		append(&files, f)
	}
	for n in export.notes {
		if !slice.contains(session.notes, n) {
			append(&notes, n)
		}
	}
	layout := output_layout(out)
	prefix := sbox_path({layout.prefix, stem})
	materials := plan_materials(s, source, folder, prefix, keep_colors = true, names_only = true)
	skeleton := source.skeleton
	if domain.skeleton_scaled(skeleton) {
		skeleton = domain.rigid_skeleton(skeleton)
	}
	add := make([dynamic]vmdl.Lod_New_File)
	for l, i in result.levels {
		name := fmt.aprintf("%s_lod%d", stem, i + 1)
		file := level_files[i]
		append(&files, Output_File{path = file, kind = .Mesh, note = fmt.aprintf("LOD%d, %d triangles", i + 1, l.triangles)})
		append(&add, vmdl.Lod_New_File{name = vmdl.compiled_node_name(name), filename = sbox_path({prefix, strings.concatenate({name, ".dmx"}, context.temp_allocator)}), from = {scale = 1}})
	}
	written = {model_file = out, files = files[:], notes = notes[:]}
	if request.dry_run {
		return
	}
	for l, i in result.levels {
		data := dmx.write_model(skeleton, l.meshes, materials.names, filepath.stem(level_files[i]), allocator = context.temp_allocator, unassigned = materials.unassigned)
		if !write_bytes(s, level_files[i], data) {
			return written, fmt.aprintf("cannot write %s", level_files[i])
		}
	}
	text, ok := s.files.read_file(out, context.temp_allocator)
	if !ok {
		return written, fmt.aprintf("cannot read %s", out)
	}
	lods, read_error := vmdl.lod_read(string(text))
	if read_error != "" {
		return written, read_error
	}
	lod0 := make([dynamic]string, context.temp_allocator)
	for f in lods.files {
		append(&lod0, f.name)
	}
	spliced, splice_error := splice_levels(s, string(text), lods, {}, nil, add[:], lod0[:], result, session)
	if splice_error != "" {
		return written, splice_error
	}
	if !write_bytes(s, out, transmute([]byte)spliced) {
		return written, fmt.aprintf("cannot write %s", out)
	}
	written.written = true
	return
}

// The levels and shapes spliced into text: names for unnamed files, the
// model's own levels dropped, the new files added, the groups and the shape
// list replaced.
@(private = "file")
splice_levels :: proc(s: Services, text: string, lods: vmdl.Lod_Model, names: map[int]string, remove: []int, add: []vmdl.Lod_New_File, lod0: []string, result: Lod_Result, session: Lod_Session, physics_lists := vmdl.Physics_Lists{.Shapes}) -> (out: string, error: string) {
	out = text
	if len(result.levels) > 0 {
		groups := make([dynamic]vmdl.Lod_Group, context.temp_allocator)
		append(&groups, vmdl.Lod_Group{name = "LOD0", threshold = 0, meshes = lod0})
		per_level := len(result.levels) > 0 ? len(add) / len(result.levels) : 0
		for l, i in result.levels {
			meshes := make([dynamic]string, context.temp_allocator)
			for f in add[i * per_level:(i + 1) * per_level] {
				append(&meshes, f.name)
			}
			append(&groups, vmdl.Lod_Group{name = fmt.tprintf("LOD%d", i + 1), threshold = l.threshold, meshes = meshes[:]})
		}
		out, error = vmdl.splice_lods(out, lods, {names = names, remove = remove, add = add, groups = groups[:]})
		if error != "" {
			return
		}
	}
	if writes_collision(result) {
		stem := strings.to_lower(filepath.stem(session.source.path), context.temp_allocator)
		physics := collision_nodes(session, result.shapes, stem)
		content := Content{s, session.source.roots}
		out, error = vmdl.splice_shapes(out, physics, result.keep, {load_prefab, &content})
		if error == "" && physics_lists - {.Shapes} != {} {
			out, error = vmdl.splice_physics(out, physics, physics_lists - {.Shapes})
		}
	}
	return
}

// A VMDL: the levels written as DMX files in a folder beside it (each
// RenderMeshFile's meshes in their file's own space, so its import settings
// hold), then spliced into it or into a new model pulling it in.
@(private = "file")
lod_write_vmdl :: proc(s: Services, session: Lod_Session, result: Lod_Result, request: Lod_Write_Request, engine_path: string) -> (written: Lod_Write_Result, error: string) {
	source := session.source
	data, ok := s.files.read_file(source.path, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", source.path)
	}
	text := string(data)
	path := s.files.absolute_path(source.path, context.allocator)
	files := make([dynamic]Output_File)
	notes := make([dynamic]string)
	into := request.to == ""
	out := into ? path : s.files.absolute_path(request.to, context.allocator)
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
		return {}, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
	}
	if reason := protected(s, out, engine_path); reason != "" {
		return {}, reason
	}
	if !into && s.files.kind(out) != .Missing {
		return {}, fmt.aprintf("%s exists; a new model never overwrites a file: choose a new name, or write into it", out)
	}
	lods, read_error := vmdl.lod_read(text, context.temp_allocator)
	if read_error != "" {
		return {}, read_error
	}
	// The model as it is now: another tool may have written a ragdoll into it
	// since it was opened.
	now := session
	if now.bodies, read_error = model_bodies(s, source.roots, text, context.temp_allocator); read_error != "" {
		return {}, read_error
	}
	physics_lists := vmdl.Physics_Lists{.Shapes}
	if writes_collision(result) {
		problem := lod_collision_problem(now)
		if problem != "" && !request.replace_bodies {
			return {}, problem
		}
		if into && problem != "" {
			// The joints and masses of bodies that are gone go with them.
			own, own_error := vmdl.own_physics_lists(text)
			if own_error != "" {
				return {}, own_error
			}
			physics_lists += own & {.Joints, .Markups}
		}
		// What stays without those lists: a list can hold a prefab too, which
		// goes with it.
		left := now.bodies
		own_left := 0
		if into && now.bodies.shapes + now.bodies.joints > 0 {
			content := Content{s, source.roots}
			rest, rest_error := vmdl.splice_shapes(text, {}, result.keep, {load_prefab, &content}, context.temp_allocator)
			if rest_error == "" && physics_lists - {.Shapes} != {} {
				rest, rest_error = vmdl.splice_physics(rest, {}, physics_lists - {.Shapes}, context.temp_allocator)
			}
			if rest_error != "" {
				return {}, rest_error
			}
			if left, read_error = model_bodies(s, source.roots, rest, context.temp_allocator); read_error != "" {
				return {}, read_error
			}
			own, own_error := vmdl.own_shapes(rest, {load_prefab, &content}, context.temp_allocator)
			if own_error != "" {
				return {}, own_error
			}
			own_left = vmdl.physics_shape_count(own)
			written.replaced_shapes = now.bodies.shapes - left.shapes
			written.replaced_joints = now.bodies.joints - left.joints
		}
		if left.shapes > own_left {
			append(&notes, "the model's prefabs bring collision of their own: ModelDoc then lists both; remove the prefab's list in ModelDoc if it is not wanted")
		}
	}
	if len(result.levels) > 0 && len(source.mesh_origins) == 0 {
		return {}, "no render mesh files to list in the levels of detail"
	}

	// The RenderMeshFiles the levels are made of, in the order the meshes come.
	nodes := make([dynamic]Lod_Node, context.temp_allocator)
	for origin, i in source.mesh_origins {
		if len(result.levels) == 0 {
			break
		}
		at := -1
		for n, k in nodes {
			if n.file.filename == origin.render.filename && n.file.name == origin.render.name {
				at = k
			}
		}
		if at < 0 {
			own := -1
			for f, k in lods.files {
				if f.filename == origin.render.filename && f.name == origin.render.name {
					own = k
				}
			}
			node := Lod_Node {
				own    = own,
				source = origin.file,
				meshes = make([dynamic]int, context.temp_allocator),
			}
			if own >= 0 {
				node.file = lods.files[own]
			} else {
				node.file = {name = origin.render.name, filename = origin.render.filename, scale = origin.render.scale, rotation = origin.render.rotation, translation = origin.render.translation}
			}
			append(&nodes, node)
			at = len(nodes) - 1
		}
		append(&nodes[at].meshes, i)
	}

	// Unnamed files of the model's own get names; files of a prefab must
	// have one.
	names := make(map[int]string, 4, context.temp_allocator)
	taken := make([dynamic]string, context.temp_allocator)
	for f in lods.files {
		if f.name != "" {
			append(&taken, f.name)
		}
	}
	lod0 := make([dynamic]string, context.temp_allocator)
	for &n in nodes {
		if n.file.name == "" {
			if n.own < 0 {
				return {}, fmt.aprintf("%s comes from a prefab and has no name to list in a level: name it in its model, or write into that model", n.file.filename)
			}
			if !into {
				return {}, fmt.aprintf("%s has no name for a level to list: write into the model (it is named there), or name it in ModelDoc", n.file.filename)
			}
			name, _ := domain.unique_name(strings.to_lower(domain.sanitize_clip_name(filepath.stem(n.file.filename), context.temp_allocator)), taken[:])
			append(&taken, name)
			names[n.own] = name
			n.file.name = name
		}
		append(&lod0, n.file.name)
	}

	// The model's own levels past the first are replaced.
	remove := make([dynamic]int, context.temp_allocator)
	if len(result.levels) > 0 {
		lowest := f32(math.F32_MAX)
		for g in lods.groups {
			lowest = min(lowest, g.threshold)
		}
		for f, k in lods.files {
			in_first, in_later := false, false
			for g in lods.groups {
				if !slice.contains(g.meshes, f.name) || f.name == "" {
					continue
				}
				if g.threshold == lowest {
					in_first = true
				} else {
					in_later = true
				}
			}
			if in_later && !in_first {
				append(&remove, k)
			}
		}
		if lods.has_group_list {
			written.replaced_levels = max(0, len(lods.groups) - 1)
			if !into {
				return {}, fmt.aprintf("%s has levels of its own, which a model pulling it in would list twice: write into it instead (it is backed up first)", filepath.base(path))
			}
		}
	}
	if writes_collision(result) && lods.has_shape_list && !into {
		return {}, fmt.aprintf("%s has its own PhysicsShapeList, which a model pulling it in would list twice: write into it instead (it is backed up first)", filepath.base(path))
	}

	// Each level's files: one DMX per RenderMeshFile, in a folder beside the model.
	out_layout := output_layout(out)
	model_stem := strings.to_lower(filepath.stem(out))
	folder := join({filepath.dir(out), strings.concatenate({model_stem, "_lods"}, context.temp_allocator)})
	prefix := sbox_path({out_layout.prefix, strings.concatenate({model_stem, "_lods"}, context.temp_allocator)})
	Planned :: struct {
		node, level: int,
		path:        string,
		name:        string,
	}
	planned := make([dynamic]Planned, context.temp_allocator)
	add := make([dynamic]vmdl.Lod_New_File)
	used_files := make(map[string]bool, len(nodes) * len(result.levels), context.temp_allocator)
	used_names := make(map[string]bool, len(nodes) * (1 + len(result.levels)), context.temp_allocator)
	for name in lod0 {
		used_names[strings.to_lower(name, context.temp_allocator)] = true
	}
	// The files of levels an earlier run made for this model take the new ones.
	earlier: []Lod_Earlier
	if into && len(remove) > 0 {
		earlier = lod_earlier_files(s, source.roots, path, text, lods, remove[:], out_layout.root)
	}
	for l, i in result.levels {
		for n, k in nodes {
			// "roadcone01_LOD0" makes "roadcone01_lod1", not "roadcone01_LOD0_lod1".
			base := n.file.name
			if len(base) > 5 && strings.equal_fold(base[len(base) - 5:], "_lod0") {
				base = base[:len(base) - 5]
			}
			stem := strings.to_lower(domain.sanitize_clip_name(base, context.temp_allocator))
			name := fmt.aprintf("%s_lod%d", base, i + 1)
			for suffix := 2; used_names[strings.to_lower(name, context.temp_allocator)]; suffix += 1 {
				name = fmt.aprintf("%s_lod%d_%d", base, i + 1, suffix)
			}
			used_names[strings.to_lower(name, context.temp_allocator)] = true
			// Nothing else's file is replaced, and no two levels share one.
			level := fmt.tprintf("%s_lod%d", stem, i + 1)
			file, asset := "", ""
			for &old in earlier {
				if old.own && !old.taken && lod_level_stem(filepath.stem(old.path), level) {
					file, asset, old.taken = old.path, old.asset, true
					break
				}
			}
			if file == "" {
				file = join({folder, fmt.tprintf("%s.dmx", level)})
				for suffix := 2; used_files[file] || s.files.kind(file) != .Missing; suffix += 1 {
					file = join({folder, fmt.tprintf("%s_%d.dmx", level, suffix)})
				}
				asset = sbox_path({prefix, filepath.base(file)})
			}
			used_files[file] = true
			append(&planned, Planned{k, i, file, name})
			append(&add, vmdl.Lod_New_File{name = name, filename = asset, from = n.file})
			triangles := 0
			for m in n.meshes {
				triangles += len(l.levels[m].indices) / 3
			}
			append(&files, Output_File{path = file, kind = .Mesh, note = fmt.aprintf("LOD%d of %s, %d triangles", i + 1, n.file.name, triangles)})
		}
	}
	left := make([dynamic]string, context.temp_allocator)
	for old in earlier {
		if !old.taken {
			append(&left, filepath.base(old.path))
		}
	}
	if len(left) > 0 {
		append(&notes, fmt.aprintf("the model no longer uses %s, which an earlier run may have made: they stay where they are", strings.join(left[:], ", ", context.temp_allocator)))
	}
	backup := ""
	if into {
		if !request.no_backup {
			backup = backup_path(s, path, backup_stamp())
			append(&files, Output_File{path = backup, kind = .Backup, note = filepath.base(path)})
		}
		append(&files, Output_File{path = path, kind = .Model, note = "levels of detail and collision"})
	} else {
		include := asset_path_of(s, source.path)
		if include == "" {
			return {}, fmt.aprintf("%s is not in a project's Assets folder, so another model cannot pull it in", source.path)
		}
		if out_layout.root != output_layout(path).root {
			return {}, fmt.aprintf("%s and %s are in different projects: write the new model in the model's own project", filepath.base(out), filepath.base(path))
		}
		append(&files, Output_File{path = out, kind = .Model, note = fmt.aprintf("pulls in %s", include)})
	}
	written.model_file = out
	written.files = files[:]
	written.notes = notes[:]
	variant := ""
	if into {
		spliced, splice_error := splice_levels(s, text, lods, names, remove[:], add[:], lod0[:], result, session, physics_lists)
		if splice_error != "" {
			return written, splice_error
		}
		variant = spliced
	} else {
		settings, settings_error := vmdl.root_settings(text)
		if settings_error != "" {
			return written, settings_error
		}
		groups := make([dynamic]vmdl.Lod_Group, context.temp_allocator)
		if len(result.levels) > 0 {
			append(&groups, vmdl.Lod_Group{name = "LOD0", meshes = lod0[:]})
			for l, i in result.levels {
				meshes := make([dynamic]string, context.temp_allocator)
				for f in add[i * len(nodes):(i + 1) * len(nodes)] {
					append(&meshes, f.name)
				}
				append(&groups, vmdl.Lod_Group{name = fmt.tprintf("LOD%d", i + 1), threshold = l.threshold, meshes = meshes[:]})
			}
		}
		physics: vmdl.Physics
		lists: vmdl.Physics_Lists
		if len(result.shapes) > 0 {
			physics = collision_nodes(session, result.shapes, strings.to_lower(filepath.stem(source.path), context.temp_allocator))
			lists = {.Shapes}
		}
		variant = vmdl.write_lod_model(asset_path_of(s, source.path), settings, add[:], groups[:], physics, lists)
	}
	if request.dry_run {
		return
	}
	if backup != "" && !s.files.copy_file(path, backup) {
		return written, fmt.aprintf("cannot back %s up to %s; the model is unchanged", path, backup)
	}

	// The levels in each file's own space: the source vertices each kept,
	// read again from the file (the session's meshes are in model space).
	scenes := make(map[string]model.Scene, 4, context.temp_allocator)
	for p in planned {
		n := nodes[p.node]
		scene, cached := scenes[n.source]
		if !cached {
			scene_error: string
			scene, scene_error = read_mesh_file(s, n.source)
			if scene_error != "" {
				return written, scene_error
			}
			scenes[n.source] = scene
		}
		meshes := make([dynamic]domain.Mesh, context.temp_allocator)
		for m in n.meshes {
			index := source.mesh_origins[m].mesh
			if index < 0 || index >= len(scene.meshes) || len(scene.meshes[index].positions) != len(source.meshes[m].positions) {
				return written, fmt.aprintf("%s changed since it was opened: reopen the model to rebuild the levels", n.source)
			}
			append(&meshes, domain.lod_level_mesh(scene.meshes[index], result.levels[p.level].levels[m], context.temp_allocator))
		}
		names := make([]string, len(scene.materials), context.temp_allocator)
		for mat, k in scene.materials {
			names[k] = mat.name
		}
		bytes := dmx.write_model(scene.skeleton, meshes[:], names, filepath.stem(p.path), allocator = context.temp_allocator)
		if !write_bytes(s, p.path, bytes) {
			return written, fmt.aprintf("cannot write %s", p.path)
		}
	}
	if !write_bytes(s, out, transmute([]byte)variant) {
		if backup != "" {
			return written, fmt.aprintf("cannot write %s; its backup is %s", out, backup)
		}
		return written, fmt.aprintf("cannot write %s", out)
	}
	written.written = true
	return
}

// A level's file the model lists now, and what it calls it. own is one this tool
// made and nothing but the model uses.
@(private = "file")
Lod_Earlier :: struct {
	path:  string,
	asset: string,
	own:   bool,
	taken: bool,
}

// Whether a file's stem is that of a level, or of it with a number behind.
@(private = "file")
lod_level_stem :: proc(stem, level: string) -> bool {
	if !strings.has_prefix(stem, level) {
		return false
	}
	behind := stem[len(level):]
	if behind == "" {
		return true
	}
	_, number := strconv.parse_uint(behind[1:], 10)
	return behind[0] == '_' && number
}

// The files of the levels that make way.
@(private = "file")
lod_earlier_files :: proc(s: Services, roots: []string, path, text: string, lods: vmdl.Lod_Model, remove: []int, root: string) -> []Lod_Earlier {
	files := make([dynamic]Lod_Earlier)
	assets := make([dynamic]string, context.temp_allocator)
	for k in remove {
		asset := lods.files[k].filename
		file := resolve(s, roots, asset)
		if file == "" {
			continue
		}
		data, _ := s.files.read_file(file, context.temp_allocator)
		slashed, _ := strings.replace_all(asset, "\\", "/", context.temp_allocator)
		append(&assets, strings.to_lower(slashed, context.temp_allocator))
		append(&files, Lod_Earlier{path = file, asset = asset, own = domain.path_inside(file, root) && strings.count(text, asset) == 1 && dmx.is_own_model(data, filepath.stem(file))})
	}
	any_own := false
	for old in files {
		any_own ||= old.own
	}
	if !any_own {
		return files[:]
	}
	// Whatever else in the project names one of them.
	others := make([dynamic]string, context.temp_allocator)
	list_folder(s, root, true, &others)
	for other in others {
		switch strings.to_lower(filepath.ext(other), context.temp_allocator) {
		case ".vmdl", ".vmdl_prefab", ".anim", ".skel":
		case:
			continue
		}
		if domain.same_path(other, path) {
			continue
		}
		data, read := s.files.read_file(other, context.temp_allocator)
		said := strings.to_lower(string(data), context.temp_allocator)
		for &old, i in files {
			old.own &&= read && !strings.contains(said, assets[i])
		}
	}
	return files[:]
}

// A mesh file a VMDL renders, read in its own space.
@(private)
read_mesh_file :: proc(s: Services, file: string) -> (scene: model.Scene, error: string) {
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", file)
	}
	switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
	case ".dmx":
		return dmx.read(data, context.temp_allocator)
	case ".obj":
		return open_obj(s, file, data, guess_up = false)
	case ".glb", ".gltf":
		folder := Folder_Loader{s, filepath.dir(file)}
		return gltf.read(data, {load_relative, &folder}, context.temp_allocator, allow_static = true)
	}
	return fbx.read(data, context.temp_allocator, allow_static = true)
}
