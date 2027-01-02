// How far a model's collision is off what it draws: its own shapes, its
// prefabs' and its base model's are put where they are in the model, those
// ModelDoc makes of mesh files read from the files, and measured against the
// drawn mesh (domain/collision_air.odin). One model or every model of a folder
// or project. Fitting new collision is the LOD tool's (lod.odin), mode Follow.
package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/model"
import "../formats/vmdl"

// A shape a model collides with, in the model's space as s&box has it.
Collision_Own :: struct {
	solid:   domain.Collision_Solid,
	name:    string,
	surface: string,
	tags:    string,
	bone:    string,
	// A prefab or the base model brings it: new collision does not take its place.
	stays:   bool,
	// Which prefab inside the model's own shape list it is in, 0 for none: that
	// stays or goes whole.
	prefab:  int,
}

Model_Collision :: struct {
	shapes: []Collision_Own,
	// Shapes that could not be read, and why.
	unread: []string,
}

// Reads what an opened model collides with into the session.
lod_read_collision :: proc(s: Services, session: ^Lod_Session, allocator := context.allocator) -> (error: string) {
	context.allocator = allocator
	session.collision = {}
	if session.source.kind != .VMDL {
		return ""
	}
	data, ok := s.files.read_file(session.source.path, context.temp_allocator)
	if !ok {
		return fmt.aprintf("cannot read %s", session.source.path)
	}
	content := Content{s, session.source.roots}
	r := Shape_Reading {
		s       = s,
		session = session,
		shapes  = make([dynamic]Collision_Own),
		unread  = make([dynamic]string),
	}
	own, own_error := vmdl.own_shapes(string(data), {load_prefab, &content})
	if own_error != "" {
		return own_error
	}
	place_shapes(&r, own, session.node_scale, false)
	next: string
	next, error = vmdl.splice_physics(string(data), {}, {.Shapes}, context.temp_allocator)
	if error != "" {
		return
	}
	// A base model can have one too; a circle stops here.
	for _ in 0 ..< 8 {
		doc, read_error := vmdl.read(next, {load_prefab, &content})
		if read_error != "" {
			return read_error
		}
		place_shapes(&r, doc.physics, doc.scale > 0 ? doc.scale : 1, true)
		base, found := load_prefab(&content, doc.base_model)
		if !found {
			break
		}
		next = base
	}
	// What was read lies in the models' texts, which are scratch.
	for &own in r.shapes {
		own.name, own.surface = strings.clone(own.name), strings.clone(own.surface)
		own.tags, own.bone = strings.clone(own.tags), strings.clone(own.bone)
	}
	session.collision = {r.shapes[:], r.unread[:]}
	return ""
}

@(private = "file")
Shape_Reading :: struct {
	s:       Services,
	session: ^Lod_Session,
	shapes:  [dynamic]Collision_Own,
	unread:  [dynamic]string,
}

// Where a bone's shapes are: its rest pose, turned as a Y-up file is when it
// compiles. found is false for a bone the model has not.
@(private)
shape_frame :: proc(session: Lod_Session, bone: string) -> (frame: model.Transform, found: bool) {
	frame = model.TRANSFORM_IDENTITY
	if bone == "" {
		return frame, true
	}
	skeleton := session.source.skeleton
	for b, i in skeleton.bones {
		if vmdl.bone_name(b.name, context.temp_allocator) != vmdl.bone_name(bone, context.temp_allocator) {
			continue
		}
		world := make([]model.Transform, len(skeleton.bones), context.temp_allocator)
		model.rest_world(skeleton, world)
		frame = world[i]
		frame.scale = 1
		if skeleton.up_axis == .Y {
			turn := linalg.quaternion_from_matrix3_f32(matrix[3, 3]f32{
				0, 0, 1,
				1, 0, 0,
				0, 1, 0,
			})
			frame.translation = {frame.translation.z, frame.translation.x, frame.translation.y}
			frame.rotation = turn * frame.rotation
		}
		return frame, true
	}
	return frame, false
}

// Puts a document's shapes where they are in the model; scale is its
// ScaleAndMirror's.
@(private = "file")
place_shapes :: proc(r: ^Shape_Reading, physics: vmdl.Physics, scale: f32, stays: bool) {
	wide :: proc(p: [3]f32) -> [3]f64 {
		return {f64(p.x), f64(p.y), f64(p.z)}
	}
	for shape in physics.shapes {
		frame, _ := shape_frame(r.session^, shape.bone)
		at :: proc(frame: model.Transform, p: [3]f32, scale: f32) -> [3]f32 {
			return model.transform_point(frame, p * scale)
		}
		points := make([dynamic][3]f64, context.temp_allocator)
		switch shape.class {
		case .Hull:
			for p in shape.points {
				append(&points, wide(at(frame, p, scale)))
			}
		case .Box:
			turn := domain.qangle_rotation(shape.angles)
			for i in 0 ..< 8 {
				h := shape.dimensions / 2
				corner := [3]f32{i & 1 == 0 ? -h.x : h.x, i & 2 == 0 ? -h.y : h.y, i & 4 == 0 ? -h.z : h.z}
				append(&points, wide(at(frame, shape.origin + model.rotate(turn, corner), scale)))
			}
		case .Sphere:
			p := at(frame, shape.point0, scale)
			domain.collision_round_points(p, p, shape.radius * scale, true, &points)
		case .Capsule, .Cylinder:
			domain.collision_round_points(at(frame, shape.point0, scale), at(frame, shape.point1, scale), shape.radius * scale, shape.class == .Capsule, &points)
		}
		own := Collision_Own {
			solid   = domain.collision_solid(points[:]),
			name    = shape.name,
			surface = shape.surface,
			tags    = shape.tags,
			bone    = shape.bone,
			stays   = stays,
			prefab  = shape.prefab,
		}
		if len(own.solid.planes) == 0 {
			append(&r.unread, fmt.aprintf("%s has no volume", shape.name != "" ? shape.name : "a shape"))
			continue
		}
		append(&r.shapes, own)
	}
	for mesh in physics.meshes {
		place_mesh(r, mesh, scale, stays)
	}
}

// The shapes ModelDoc makes of a mesh: hulls, or its triangles as they are.
// A mesh file is taken to lie in the model as its render mesh does.
@(private = "file")
place_mesh :: proc(r: ^Shape_Reading, mesh: vmdl.Physics_Mesh, scale: f32, stays: bool) {
	session := r.session
	meshes: []domain.Mesh
	switch mesh.class {
	case .Hull_From_Render, .Mesh_From_Render:
		meshes = session.engine
	case .Mesh:
		append(&r.unread, fmt.aprintf("%s is a mesh kept in the model itself", mesh.name != "" ? mesh.name : "a shape"))
		return
	case .Hull_File, .Mesh_File:
		file := resolve(r.s, session.source.roots, mesh.filename)
		if file == "" {
			append(&r.unread, fmt.aprintf("collision file %s was not found", mesh.filename != "" ? mesh.filename : "(none named)"))
			return
		}
		scene, scene_error := read_mesh_file(r.s, file)
		if scene_error != "" {
			append(&r.unread, fmt.aprintf("%s: %s", mesh.filename, scene_error))
			return
		}
		filter := vmdl.Render_Mesh {
			exceptions         = mesh.exceptions,
			exclude_by_default = mesh.exclude_by_default,
		}
		turn := domain.qangle_rotation(mesh.rotation)
		grow := scale * (mesh.scale > 0 ? mesh.scale : 1)
		y_up := scene.skeleton.up_axis == .Y
		taken := make([dynamic]domain.Mesh, context.temp_allocator)
		for m in scene.meshes {
			if !keeps(filter, m.name) {
				continue
			}
			out := m
			out.positions = make([][3]f32, len(m.positions), context.temp_allocator)
			for p, k in m.positions {
				q := p * grow
				out.positions[k] = model.rotate(turn, y_up ? [3]f32{q.z, q.x, q.y} : q) + mesh.translation * scale
			}
			append(&taken, out)
		}
		meshes = taken[:]
	}
	positions := make([dynamic][3]f32, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	// Where each of the meshes begins.
	starts := make([dynamic]int, context.temp_allocator)
	for m in meshes {
		append(&starts, len(indices))
		base := u32(len(positions))
		append(&positions, ..m.positions)
		for i in m.indices {
			append(&indices, base + i)
		}
	}
	append(&starts, len(indices))
	own := Collision_Own {
		name    = mesh.name,
		surface = mesh.surface,
		tags    = mesh.tags,
		bone    = mesh.bone,
		stays   = stays,
		prefab  = mesh.prefab,
	}
	before := len(r.shapes)
	if mesh.class == .Mesh_File || mesh.class == .Mesh_From_Render {
		if len(indices) >= 3 {
			points := make([][3]f64, len(positions))
			for p, i in positions {
				points[i] = {f64(p.x), f64(p.y), f64(p.z)}
			}
			tris := make([][3]u32, len(indices) / 3)
			for &t, i in tris {
				t = {indices[3 * i], indices[3 * i + 1], indices[3 * i + 2]}
			}
			own.solid = domain.collision_mesh(points, tris)
			append(&r.shapes, own)
		}
	} else {
		hull :: proc(r: ^Shape_Reading, own: Collision_Own, positions: [][3]f32, indices: []u32) {
			points := make([][3]f64, len(indices), context.temp_allocator)
			for i, k in indices {
				p := positions[i]
				points[k] = {f64(p.x), f64(p.y), f64(p.z)}
			}
			own := own
			own.solid = domain.collision_solid(points)
			if len(own.solid.planes) > 0 {
				append(&r.shapes, own)
			}
		}
		switch mesh.split {
		case .None:
			hull(r, own, positions[:], indices[:])
		case .Mesh:
			for k in 0 ..< len(starts) - 1 {
				hull(r, own, positions[:], indices[starts[k]:starts[k + 1]])
			}
		case .Element:
			for k in 0 ..< len(starts) - 1 {
				for element in domain.mesh_elements(positions[:], indices[starts[k]:starts[k + 1]], context.temp_allocator) {
					hull(r, own, positions[:], element)
				}
			}
		}
	}
	if len(r.shapes) == before {
		append(&r.unread, fmt.aprintf("%s has no volume", mesh.name != "" ? mesh.name : mesh.filename))
	}
}

// ---- checking ----------------------------------------------------------------------------

Collide_State :: enum u8 {
	Measured,
	// A character's bodies follow its bones loosely on purpose.
	Ragdoll,
	No_Collision,
	Unread,
}

Collide_Row :: struct {
	path:    string,
	state:   Collide_State,
	shapes:  int,
	// Lengths in the model's units, and metres to one of them.
	measure: domain.Collision_Measure,
	within:  f64,
	unit:    f64,
	off:     f64,
	at:      [3]f64,
	over:    bool,
	// Why it could not be read, and shapes that are left out of the measure.
	error:   string,
	unread:  []string,
	seconds: f64,
}

Collide_Report :: struct {
	// Over the limit first, the worst first.
	rows: []Collide_Row,
	over: int,
	// How many of each.
	counts: [Collide_State]int,
}

// Measures a model, or every model in a folder or a project (its .sbproj or its
// folder). within is the limit in metres, 0 for each model's own by its size.
collide_check :: proc(s: Services, path: string, within: f64, engine_path: string, allocator := context.allocator) -> (report: Collide_Report, error: string) {
	context.allocator = allocator
	start := s.files.absolute_path(path, context.allocator)
	files := make([dynamic]string)
	single := false
	switch s.files.kind(start) {
	case .Missing, .Other:
		return {}, fmt.aprintf("%s does not exist", start)
	case .File:
		lower := strings.to_lower(start, context.temp_allocator)
		switch {
		case strings.has_suffix(lower, domain.PROJECT_EXTENSION):
			collide_models(s, filepath.dir(start), &files)
		case strings.has_suffix(lower, ".vmdl"):
			single = true
			append(&files, start)
		case:
			return {}, fmt.aprintf("%s: choose a .vmdl, a folder or a project", filepath.base(start))
		}
	case .Directory:
		collide_models(s, start, &files)
	}
	if len(files) == 0 {
		return {}, fmt.aprintf("no .vmdl in %s", start)
	}
	slice.sort(files[:])
	rows := make([]Collide_Row, len(files))
	for file, i in files {
		// A model's meshes and grid go before the next one's come, and so does
		// its scratch: the caller's own is not this loop's to free.
		heap: virtual.Arena
		if virtual.arena_init_growing(&heap) != nil {
			return {}, "out of memory"
		}
		defer virtual.arena_destroy(&heap)
		began := time.tick_now()
		row := collide_measure(s, file, within, engine_path, virtual.arena_allocator(&heap))
		rows[i] = row
		rows[i].path = file
		rows[i].seconds = time.duration_seconds(time.tick_since(began))
		rows[i].error = strings.clone(row.error)
		rows[i].unread = make([]string, len(row.unread))
		for u, k in row.unread {
			rows[i].unread[k] = strings.clone(u)
		}
	}
	if single && rows[0].state == .Unread {
		return {}, rows[0].error
	}
	slice.stable_sort_by(rows, proc(a, b: Collide_Row) -> bool {
		if a.state != b.state {
			return a.state < b.state
		}
		if a.over != b.over {
			return a.over
		}
		return a.off * a.unit > b.off * b.unit
	})
	for r in rows {
		report.over += r.over ? 1 : 0
		report.counts[r.state] += 1
	}
	report.rows = rows
	return
}

@(private = "file")
collide_models :: proc(s: Services, folder: string, files: ^[dynamic]string) {
	entries, ok := s.files.list_directory(folder, context.allocator)
	if !ok {
		return
	}
	for e in entries {
		switch {
		case strings.has_prefix(e.name, "."):
		case e.kind == .Directory && !e.link:
			collide_models(s, join({folder, e.name}), files)
		case e.kind == .File && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".vmdl"):
			append(files, join({folder, e.name}))
		}
	}
}

@(private = "file")
collide_measure :: proc(s: Services, file: string, within: f64, engine_path: string, allocator := context.allocator) -> (row: Collide_Row) {
	context.allocator, context.temp_allocator = allocator, allocator
	session, open_error := lod_open(s, file, engine_path)
	if open_error != "" {
		row.state, row.error = .Unread, open_error
		return
	}
	row.shapes = session.bodies.shapes
	row.unit = f64(session.unit_meters)
	switch {
	case session.bodies.shapes == 0:
		row.state = .No_Collision
		return
	case session.skinned || session.bodies.joints > 0:
		row.state = .Ragdoll
		return
	}
	if read_error := lod_read_collision(s, &session); read_error != "" {
		row.state, row.error = .Unread, read_error
		return
	}
	row.unread = session.collision.unread
	if len(session.collision.shapes) == 0 {
		row.state = .Unread
		row.error = len(row.unread) > 0 ? row.unread[0] : "its collision could not be read"
		return
	}
	row.shapes = len(session.collision.shapes)
	built := lod_build(session, {no_lods = true, within = within, measure = true, collision = {mode = .None}})
	if !built.measures.has_before {
		row.state, row.error = .Unread, "it draws no surface to measure against"
		return
	}
	row.measure, row.within = built.measures.before, built.measures.within
	row.off, row.at = domain.collision_worst(row.measure)
	row.over = domain.collision_over(row.measure, row.within)
	return
}

// ---- fitting -----------------------------------------------------------------------------

// The tolerance for a session in its model's units: metres asked for, or 0 for
// what suits its size.
@(private)
lod_within :: proc(session: Lod_Session, meters: f64) -> f64 {
	unit := f64(session.unit_meters)
	return (meters > 0 ? meters : domain.collision_within(f64(session.size) * unit)) / unit
}

// Whether one of the model's own shapes stays as it is: by its name, or with
// another of its prefab.
@(private)
collision_kept :: proc(session: Lod_Session, own: Collision_Own, keep: []string) -> bool {
	if own.stays || len(keep) == 0 {
		return false
	}
	if own.prefab == 0 {
		return vmdl.shape_kept(own.name, keep)
	}
	for other in session.collision.shapes {
		if other.prefab == own.prefab && vmdl.shape_kept(other.name, keep) {
			return true
		}
	}
	return false
}

// What the model collides with now against what it draws, within the limit
// (metres, 0 for what suits its size); known is false when it has no collision,
// or some that cannot be read. Needs lod_read_collision.
lod_collision_now :: proc(session: Lod_Session, within: f64) -> (measures: domain.Collision_Measures, over, known: bool) {
	if len(session.collision.shapes) == 0 || len(session.collision.unread) > 0 {
		return
	}
	measures = lod_build(session, {no_lods = true, within = within, measure = true, collision = {mode = .None}}).measures
	return measures, domain.collision_over(measures.before, measures.within), measures.has_before
}

// Whether a fit has nothing to do: the collision is within the limit, and neither
// a new model, a surface or a number of hulls nor the fit itself (force) is asked
// for.
lod_collision_stays :: proc(session: Lod_Session, options: Lod_Options, to: string, force: bool) -> (now: domain.Collision_Measures, stays: bool) {
	if force || to != "" || options.collision.surface != "" || options.collision.max_hulls != domain.collision_defaults(.Follow).max_hulls {
		return
	}
	over, known: bool
	now, over, known = lod_collision_now(session, options.within)
	return now, known && !over
}

// What a user wants kept that no shape of the model's own is called; "" when
// every word names one.
lod_keep_problem :: proc(session: Lod_Session, keep: []string) -> string {
	for word in keep {
		found := false
		names := make([dynamic]string, context.temp_allocator)
		for own in session.collision.shapes {
			if !own.stays && own.name != "" {
				found ||= vmdl.shape_kept(own.name, {word})
				if !slice.contains(names[:], own.name) {
					append(&names, own.name)
				}
			}
		}
		if !found {
			return fmt.aprintf("no collision shape of %s has %s in its name (%s)", filepath.base(session.source.path), word, len(names) > 0 ? strings.join(names[:], ", ", context.temp_allocator) : "its shapes have no names")
		}
	}
	return ""
}

// Gives new shapes what the ones they take the place of had: the surface and
// tags of the one each lies in or nearest to, unless the surface was chosen,
// and the bone when all were on one.
@(private)
inherit_collision :: proc(session: Lod_Session, shapes: []domain.Collision_Shape, keep: []string, surface_chosen: bool) {
	old := make([dynamic]Collision_Own, context.temp_allocator)
	for own in session.collision.shapes {
		if !own.stays && !collision_kept(session, own, keep) {
			append(&old, own)
		}
	}
	if len(old) == 0 {
		return
	}
	bone := old[0].bone
	for own in old {
		if own.bone != bone {
			bone = ""
		}
	}
	for &shape in shapes {
		if shape.kind != .Hull {
			continue
		}
		middle: [3]f64
		for p in shape.points {
			middle += {f64(p.x), f64(p.y), f64(p.z)}
		}
		middle /= f64(max(len(shape.points), 1))
		nearest, least, volume := 0, math.F64_MAX, math.F64_MAX
		for &own, i in old {
			away := domain.collision_distance(&own.solid, middle)
			if away < least || away == least && own.solid.volume < volume {
				nearest, least, volume = i, away, own.solid.volume
			}
		}
		if !surface_chosen && old[nearest].surface != "" {
			shape.surface = old[nearest].surface
		}
		shape.tags = old[nearest].tags
		shape.bone = bone
	}
}

// Shapes as ModelDoc nodes, each on its bone.
@(private)
collision_nodes :: proc(session: Lod_Session, shapes: []domain.Collision_Shape, name: string) -> vmdl.Physics {
	physics := domain.collision_modeldoc(shapes, session.node_scale, name, context.temp_allocator)
	for shape, i in shapes {
		if shape.bone == "" {
			continue
		}
		frame, found := shape_frame(session, shape.bone)
		if !found {
			continue
		}
		node := &physics.shapes[i]
		node.bone = shape.bone
		back := linalg.quaternion_inverse(frame.rotation)
		for &p in node.points {
			p = model.rotate(back, p - frame.translation / session.node_scale)
		}
	}
	return physics
}
