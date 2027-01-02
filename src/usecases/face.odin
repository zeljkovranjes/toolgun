package usecases

// Face shapes: copies a head's expressions, visemes and blend shapes onto
// another head by deformation transfer, and writes the target as an s&box
// model whose morphs SkinnedModelRenderer drives and whose viseme frames
// s&box lipsync plays.

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strconv"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/dmx"
import "../formats/kv3"
import "../formats/model"
import "../formats/vmdl"

// A head read for face shapes: its model, the shapes it offers and, for an
// s&box model, its own viseme frames.
Face_File :: struct {
	path:        string,
	source:      Retarget_Source,
	shapes:      []domain.Face_Source_Shape,
	frames:      []domain.Face_Viseme,
	up:          domain.Up_Axis,
	unit_meters: f32,
	vertices:    int,
	triangles:   int,
	seconds:     f64,
}

// Words for s&box's own heads, read from the install.
FACE_STOCK_HEADS := [?][2]string{{"citizen", "models/citizen/citizen.vmdl"}, {"human", "models/citizen_human/human.vmdl"}}

// Reads a head: FBX, glTF/GLB, VRM, DMX or OBJ, or an s&box model (.vmdl,
// or "citizen" or "human" for the install's), its first level of detail.
face_open :: proc(s: Services, path: string, engine_path: string, images := true, allocator := context.allocator) -> (head: Face_File, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	file: string
	if file, error = face_stock_file(s, path, engine_path); error != "" {
		return
	}
	switch strings.to_lower(filepath.ext(file), context.temp_allocator) {
	case ".vmdl", ".fbx", ".glb", ".gltf", ".vrm", ".obj", ".dmx":
	case:
		return {}, fmt.aprintf("%s: choose a head, a .fbx, .glb, .gltf, .vrm, .dmx, .obj or .vmdl", filepath.base(file))
	}
	source, open_error := retarget_open(s, file, allocator, engine_path, images, static_meshes = true)
	if open_error != "" {
		return {}, open_error
	}
	if len(source.meshes) == 0 {
		return {}, fmt.aprintf("%s has no mesh", filepath.base(file))
	}
	head.path = file
	if source.kind == .VMDL {
		data, ok := s.files.read_file(file, context.temp_allocator)
		if !ok {
			return {}, fmt.aprintf("cannot read %s", file)
		}
		if lods, lod_error := vmdl.lod_read(string(data)); lod_error == "" {
			source.meshes, source.mesh_origins = first_level_meshes(source, lods)
		}
		head.frames = morph_frames(s, source.roots, string(data))
	}
	head.source = source
	head.up = source.skeleton.up_axis
	head.unit_meters = source.skeleton.unit_meters
	if head.unit_meters <= 0 {
		extent := domain.model_extent(source.skeleton, source.meshes)
		head.unit_meters = domain.body_unit(source.skeleton, max(extent.x, extent.y, extent.z), s.unit)
	}
	head.shapes = domain.face_source_shapes(source.meshes, source.expressions)
	for m in source.meshes {
		head.vertices += len(m.positions)
		head.triangles += len(m.indices) / 3
	}
	head.seconds = time.duration_seconds(time.tick_since(start))
	return head, ""
}

// The file of a word for one of s&box's own heads; any other path as it is.
@(private = "file")
face_stock_file :: proc(s: Services, path, engine_path: string) -> (file: string, error: string) {
	for stock in FACE_STOCK_HEADS {
		if !strings.equal_fold(path, stock[0]) {
			continue
		}
		if engine_path == "" {
			return "", fmt.aprintf("%s is read from the s&box install, and none was found", path)
		}
		roots := content_roots(s, join({engine_path, "addons", "citizen", "Assets", "models"}, context.temp_allocator), engine_path)
		if file = resolve(s, roots, stock[1]); file == "" {
			return "", fmt.aprintf("the install has no %s", stock[1])
		}
		return file, ""
	}
	return path, ""
}

// Reads the head that gets the shapes. They are written with its mesh, so of
// an s&box model its mesh file is read, when it is made of one.
face_open_target :: proc(s: Services, path: string, engine_path: string, images := true, allocator := context.allocator) -> (head: Face_File, error: string) {
	context.allocator = allocator
	file: string
	if file, error = face_stock_file(s, path, engine_path); error != "" {
		return
	}
	if !strings.equal_fold(filepath.ext(file), ".vmdl") {
		return face_open(s, file, engine_path, images)
	}
	name := filepath.base(file)
	data, ok := s.files.read_file(file, context.temp_allocator)
	if !ok {
		return {}, fmt.aprintf("cannot read %s", file)
	}
	roots := content_roots(s, s.files.absolute_path(file, context.temp_allocator), engine_path)
	content := Content{s, roots}
	doc, read_error := vmdl.read(string(data), {load_prefab, &content}, context.temp_allocator)
	if read_error != "" {
		return {}, read_error
	}
	lods, lod_error := vmdl.lod_read(string(data), context.temp_allocator)
	if lod_error != "" {
		return {}, lod_error
	}
	renders := make([dynamic]vmdl.Render_Mesh, context.temp_allocator)
	names := make([dynamic]string, context.temp_allocator)
	each: for render in doc.meshes {
		for piece in lods.pieces {
			if piece.filename == render.filename && piece.name == render.name {
				continue each
			}
		}
		append(&renders, render)
		for known in names {
			if strings.equal_fold(known, render.filename) {
				continue each
			}
		}
		append(&names, render.filename)
	}
	switch len(names) {
	case 0:
		return {}, fmt.aprintf("%s names no mesh file of its own: open the head's mesh file (.fbx, .dmx, .glb) instead", name)
	case 1:
	case:
		return {}, fmt.aprintf("%s is made of %d mesh files: open the one with the face instead (%s)", name, len(names), strings.join(names[:], ", ", context.temp_allocator))
	}
	mesh_file := resolve(s, roots, names[0])
	if mesh_file == "" {
		return {}, fmt.aprintf("%s is made of %s, which was not found", name, names[0])
	}
	if head, error = face_open(s, mesh_file, engine_path, images); error != "" {
		return
	}
	// The model's materials, not the mesh file's.
	source := &head.source
	materials := make([]model.Material, len(source.materials))
	reports := make([]Material_Report, len(source.materials))
	textures := make([dynamic]model.Texture_Source)
	for m, i in source.materials {
		materials[i], reports[i] = vmdl_material(s, roots, doc, filepath.dir(renders[0].filename), m, source.textures, &textures)
	}
	source.materials, source.textures, source.material_reports = materials, textures[:], reports
	if images {
		notes := make([dynamic]string)
		append(&notes, ..source.notes)
		source.images, source.material_reports = load_textures(s, source.textures, materials, reports, {filepath.dir(mesh_file)}, &notes, roots)
		source.notes = notes[:]
	}
	// As large as the model makes it, whatever unit the file states.
	if scale := doc.scale * renders[0].scale; scale > 0 {
		head.unit_meters = domain.INCH_METERS * scale
	}
	if len(head.source.expressions) > 0 {
		// They name the file's meshes by number.
		return
	}
	// Only the meshes the model takes from the file: levels of detail often
	// lie in the same one.
	kept := make([dynamic]domain.Mesh)
	for mesh in head.source.meshes {
		for render in renders {
			if keeps(render, mesh.name) {
				append(&kept, mesh)
				break
			}
		}
	}
	if len(kept) > 0 && len(kept) < len(head.source.meshes) {
		head.source.meshes = kept[:]
		head.shapes = domain.face_source_shapes(head.source.meshes, nil)
		head.vertices, head.triangles = 0, 0
		for m in head.source.meshes {
			head.vertices += len(m.positions)
			head.triangles += len(m.indices) / 3
		}
	}
	return
}

// The MorphFrames of an s&box model, its prefabs' included: the Citizen's
// visemes (viseme_AA ...) with their morphs and weights.
@(private = "file")
morph_frames :: proc(s: Services, roots: []string, text: string) -> []domain.Face_Viseme {
	out := make([dynamic]domain.Face_Viseme)
	visit :: proc(s: Services, roots: []string, v: kv3.Value, out: ^[dynamic]domain.Face_Viseme, depth: int) {
		#partial switch n in v {
		case kv3.Array:
			for item in n {
				visit(s, roots, item, out, depth)
			}
		case kv3.Object:
			if kv3.get_bool(v, "disabled") {
				return
			}
			class := kv3.get_string(v, "_class")
			switch class {
			case "MorphFrame":
				weights := make([dynamic]domain.Face_Viseme_Weight)
				for w in kv3.get_array(v, "morph_weights") {
					append(&weights, domain.Face_Viseme_Weight{shape = strings.clone(kv3.get_string(w, "morph")), weight = f32(kv3.get_number(w, "weight", 0))})
				}
				append(out, domain.Face_Viseme{name = strings.clone(kv3.get_string(v, "name")), note = strings.clone(kv3.get_string(v, "note")), weights = weights[:]})
			case "Prefab":
				if depth < 8 {
					if file := resolve(s, roots, kv3.get_string(v, "target_file")); file != "" {
						if data, ok := s.files.read_file(file, context.temp_allocator); ok {
							if root, error := kv3.parse(string(data), context.temp_allocator); error == "" {
								visit(s, roots, root, out, depth + 1)
							}
						}
					}
				}
			}
			for m in n {
				visit(s, roots, m.value, out, depth)
			}
		}
	}
	root, error := kv3.parse(text, context.temp_allocator)
	if error != "" {
		return nil
	}
	visit(s, roots, root, &out, 0)
	// Only the visemes s&box's lipsync knows.
	kept := make([dynamic]domain.Face_Viseme)
	for f in out {
		for v in domain.FACE_VISEMES {
			if strings.equal_fold(f.name, v) {
				append(&kept, f)
			}
		}
	}
	return kept[:]
}

Face_Options :: struct {
	source_front, target_front: domain.Face_Front,
	// Markers placed by hand (from a marker file or the window).
	source_markers, target_markers: domain.Face_Markers,
	// Shapes to carry, by name; all when empty.
	only:         []string,
	target_parts: []domain.Face_Part_Override,
	workers:      int,
}

Face_Result :: struct {
	transfer:   domain.Face_Transfer,
	visemes:    []domain.Face_Viseme,
	convention: domain.Face_Convention,
	seconds:    f64,
}

// Fits the source onto the target and carries its shapes over.
face_run :: proc(source, target: ^Face_File, options: Face_Options, allocator := context.allocator) -> (result: Face_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	shapes := source.shapes
	if len(options.only) > 0 {
		picked := make([dynamic]domain.Face_Source_Shape)
		for raw in options.only {
			name := strings.trim_space(raw)
			for sh in picked {
				if strings.equal_fold(sh.name, name) {
					return {}, fmt.aprintf("shape %s was selected more than once", name)
				}
			}
			found := false
			for sh in source.shapes {
				if strings.equal_fold(sh.name, name) {
					append(&picked, sh)
					found = true
				}
			}
			if !found {
				return {}, fmt.aprintf("%s has no shape named %s", filepath.base(source.path), name)
			}
		}
		shapes = picked[:]
	}
	if len(shapes) == 0 {
		return {}, fmt.aprintf("%s has no blend shapes, morphs or expressions to copy", filepath.base(source.path))
	}
	request := domain.Face_Request {
		source_up      = source.up,
		target_up      = target.up,
		source_front   = options.source_front,
		target_front   = options.target_front,
		source_markers = options.source_markers,
		target_markers = options.target_markers,
		target_parts   = options.target_parts,
		workers        = max(options.workers, 1),
	}
	result.transfer, error = domain.face_transfer(source.source.meshes, source.source.materials, shapes, target.source.meshes, target.source.materials, &target.source.skeleton, request)
	if error != "" {
		return
	}
	names := make([]string, len(result.transfer.shapes), context.temp_allocator)
	for sh, i in result.transfer.shapes {
		names[i] = sh.name
	}
	result.visemes, result.convention = domain.face_visemes(names, source.frames)
	result.seconds = time.duration_seconds(time.tick_since(start))
	return
}

Face_Written :: struct {
	vmdl:    string,
	files:   []Output_File,
	written: bool,
	seconds: f64,
}

// Writes the target with its new morphs as an s&box model at to (a .vmdl
// that must not exist yet): beside it, in a folder of its name, the DMX (each
// shape a delta state and a flex controller, as the Citizen's head is
// written), the materials and their textures; in it, the morphs' viseme
// frames.
face_write :: proc(s: Services, target: ^Face_File, result: ^Face_Result, to: string, engine_path: string, dry_run := false, allocator := context.allocator) -> (written: Face_Written, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	out := s.files.absolute_path(to, allocator)
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".vmdl") {
		return {}, fmt.aprintf("%s: the model to write must be a .vmdl", filepath.base(out))
	}
	if reason := protected(s, out, engine_path); reason != "" {
		return {}, reason
	}
	if s.files.kind(out) != .Missing {
		return {}, fmt.aprintf("%s exists; face shapes never overwrite a file: choose a new name", out)
	}
	if target.source.kind == .VMDL {
		return {}, fmt.aprintf("%s is an s&box model: give its mesh file (.fbx, .dmx, .glb) as the target", filepath.base(target.path))
	}
	source := target.source
	layout := output_layout(out)
	stem := strings.to_lower(filepath.stem(out))
	folder := join({filepath.dir(out), stem})
	prefix := sbox_path({layout.prefix, stem})
	files := make([dynamic]Output_File)
	// Materials an s&box model has are used again where the new one finds them.
	roots := content_roots(s, out, engine_path)
	kept := make([]string, len(source.materials), context.temp_allocator)
	for r, i in source.material_reports {
		if resolve(s, roots, r.asset) != "" {
			kept[i] = strings.to_lower(r.asset, context.temp_allocator)
		}
	}
	materials := plan_materials(s, source, folder, prefix, overrides = kept)
	for m in materials.files {
		append(&files, m)
	}
	mesh_file := join({folder, strings.concatenate({stem, ".dmx"}, context.temp_allocator)})
	append(&files, Output_File{path = mesh_file, kind = .Mesh, note = fmt.aprintf("%d meshes, %d morphs", len(source.meshes), len(result.transfer.shapes))})
	append(&files, Output_File{path = out, kind = .Model, note = fmt.aprintf("%d viseme frames", len(result.visemes))})
	for f in files {
		if s.files.kind(f.path) != .Missing {
			return {}, fmt.aprintf("%s exists; face shapes never overwrite a file: choose a new model name", f.path)
		}
	}
	written = {vmdl = out, files = files[:]}
	if dry_run {
		written.seconds = time.duration_seconds(time.tick_since(start))
		return
	}
	// The meshes with their morphs. A shape that moves nothing on this
	// target (the source moves only parts it lacks, such as lids over a
	// painted eye) still goes on the first mesh with morphs, so the model
	// has every control the source has.
	meshes := make([]model.Mesh, len(source.meshes), context.temp_allocator)
	holder := -1
	for m, mi in source.meshes {
		meshes[mi] = m
		// Keep the target's unrelated controls and the order its expression
		// bindings index. Only replace a shape on meshes the transfer moves.
		morphs := make([dynamic]model.Morph, 0, len(m.morphs) + len(result.transfer.shapes), context.temp_allocator)
		append(&morphs, ..m.morphs)
		for sh in result.transfer.shapes {
			if mi >= len(sh.deltas) || sh.deltas[mi] == nil {
				continue
			}
			incoming := model.Morph{name = sh.name, deltas = sh.deltas[mi], normal_deltas = sh.normal_deltas[mi]}
			replaced := false
			for &old in morphs {
				if strings.equal_fold(old.name, sh.name) {
					old = incoming
					replaced = true
					break
				}
			}
			if !replaced {
				append(&morphs, incoming)
			}
		}
		meshes[mi].morphs = morphs[:]
		if holder < 0 && len(morphs) > 0 {
			holder = mi
		}
	}
	if holder < 0 && len(meshes) > 0 {
		holder = 0
	}
	if holder >= 0 {
		extra := make([dynamic]model.Morph, context.temp_allocator)
		append(&extra, ..meshes[holder].morphs)
		for sh in result.transfer.shapes {
			moves := false
			for d in sh.deltas {
				moves ||= d != nil
			}
			if !moves {
				for mesh in meshes {
					for m in mesh.morphs {
						moves ||= strings.equal_fold(m.name, sh.name)
					}
				}
				if !moves {
					append(&extra, model.Morph{name = sh.name, deltas = make([][3]f32, len(meshes[holder].positions), context.temp_allocator)})
				}
			}
		}
		meshes[holder].morphs = extra[:]
	}
	skeleton := source.skeleton
	if len(skeleton.bones) == 0 {
		// A head without bones: one root carries it.
		skeleton.bones = make([]model.Bone, 1, context.temp_allocator)
		skeleton.bones[0] = {name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}
		for &m in meshes {
			m.joints, m.weights = nil, nil
		}
	} else if domain.skeleton_scaled(skeleton) {
		skeleton = domain.rigid_skeleton(skeleton, context.temp_allocator)
	}
	if write_error := write_materials(s, source, materials, &written.files); write_error != "" {
		return written, write_error
	}
	frames := make([dynamic]vmdl.Morph_Frame, 0, len(result.visemes), context.temp_allocator)
	for v in result.visemes {
		weights := make([]vmdl.Morph_Weight, len(v.weights), context.temp_allocator)
		for w, k in v.weights {
			weights[k] = {morph = w.shape, weight = w.weight}
		}
		append(&frames, vmdl.Morph_Frame{name = v.name, note = v.note, weights = weights})
	}
	if len(source.expressions) > 0 || len(result.visemes) == 0 {
		pose: for f in domain.model_face_frames(meshes, source.expressions) {
			for v in result.visemes {
				if strings.equal_fold(f.name, v.name) {
					continue pose
				}
			}
			append(&frames, f)
		}
	}
	meshes = domain.face_export_meshes(meshes, frames[:])
	if !write_bytes(s, mesh_file, dmx.write_model(skeleton, meshes, materials.names, stem, allocator = context.temp_allocator, unassigned = materials.unassigned)) {
		return written, fmt.aprintf("cannot write %s", mesh_file)
	}
	root_bone := ""
	for b in skeleton.bones {
		if b.parent < 0 {
			root_bone = b.name
			break
		}
	}
	text := vmdl.write_model({
		mesh_file    = sbox_path({prefix, strings.concatenate({stem, ".dmx"}, context.temp_allocator)}),
		mesh_name    = stem,
		scale        = domain.inch_scale(target.unit_meters),
		remaps       = materials.remaps,
		root_bone    = root_bone,
		morph_frames = frames[:],
	})
	if !write_bytes(s, out, transmute([]byte)text) {
		return written, fmt.aprintf("cannot write %s", out)
	}
	written.written = true
	written.seconds = time.duration_seconds(time.tick_since(start))
	return
}

// A marker file: per head (source, target), the way its face looks and its
// markers in its canonical frame (Y up, Z the way the face looks, X the
// character's left) and file units, one per line:
//   source front +z
//   source nose_tip 0.0 162.5 9.8
FACE_MARKERS_HEADER :: "# toolgun face markers: HEAD front AXIS, or HEAD MARKER X Y Z (Y up, Z the way the face looks, X the character's left; file units)"

face_markers_text :: proc(source_front, target_front: domain.Face_Front, source, target: domain.Face_Markers, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, FACE_MARKERS_HEADER)
	strings.write_byte(&b, '\n')
	heads := [2]string{"source", "target"}
	fronts := [2]domain.Face_Front{source_front, target_front}
	markers := [2]domain.Face_Markers{source, target}
	for h in 0 ..< 2 {
		fmt.sbprintf(&b, "%s front %s\n", heads[h], domain.FACE_FRONT_NAMES[fronts[h]])
		for m, l in markers[h] {
			if m.found {
				fmt.sbprintf(&b, "%s %s %.5f %.5f %.5f\n", heads[h], domain.FACE_LANDMARK_NAMES[l], m.position.x, m.position.y, m.position.z)
			}
		}
	}
	return strings.to_string(b)
}

@(private = "file")
face_extra_output :: proc(s: Services, path, engine_path: string) -> string {
	if reason := protected(s, s.files.absolute_path(path, context.temp_allocator), engine_path); reason != "" {
		return reason
	}
	if s.files.kind(path) != .Missing {
		return fmt.aprintf("%s exists; face shapes never overwrite a file: choose a new name", path)
	}
	return ""
}

// Writes the markers of a transfer to a marker file.
face_markers_write :: proc(s: Services, path: string, transfer: domain.Face_Transfer, dry_run := false, engine_path := "") -> (error: string) {
	if error = face_extra_output(s, path, engine_path); error != "" || dry_run {
		return
	}
	text := face_markers_text(transfer.source.front, transfer.target.front, transfer.source_markers, transfer.target_markers, context.temp_allocator)
	if !write_bytes(s, path, transmute([]byte)text) {
		return fmt.aprintf("cannot write %s", path)
	}
	return ""
}

// Writes the heads as OBJ files to look at, in folder: source.obj and
// target.obj (canonical frames, a group per connected part named after its
// kind and number, each part described in a comment), fitted.obj (the
// source's skin fitted onto the target), markers.txt, and per shape
// shape-NN-NAME.obj with only the target's points as the shape moves them
// (in target.obj's order, for its faces).
face_write_obj :: proc(s: Services, folder: string, result: Face_Result, dry_run := false, engine_path := "") -> (error: string) {
	// Check the entire set before writing even the first OBJ: a target head
	// or a marker file may already live in the chosen folder.
	for file in ([?]string{"source.obj", "target.obj", "fitted.obj", "markers.txt", "rims.txt"}) {
		if e := face_extra_output(s, join({folder, file}, context.temp_allocator), engine_path); e != "" {
			return e
		}
	}
	shape_paths := make([]string, len(result.transfer.shapes), context.temp_allocator)
	for shape, i in result.transfer.shapes {
		stem := domain.sanitize_clip_name(shape.name, context.temp_allocator)
		shape_paths[i] = join({folder, fmt.tprintf("shape-%02d-%s.obj", i, stem)}, context.temp_allocator)
		if e := face_extra_output(s, shape_paths[i], engine_path); e != "" {
			return e
		}
	}
	if dry_run {
		return ""
	}
	head_obj :: proc(head: domain.Face_Head, points: [][3]f32, skin_only: bool) -> string {
		b := strings.builder_make(context.temp_allocator)
		fmt.sbprintf(&b, "# head low %.4f %.4f %.4f high %.4f %.4f %.4f\n", head.low.x, head.low.y, head.low.z, head.high.x, head.high.y, head.high.z)
		in_head := make([]int, len(head.components), context.temp_allocator)
		for inside, i in head.in_head {
			if inside {
				in_head[head.component[i]] += 1
			}
		}
		for c, k in head.components {
			fmt.sbprintf(&b, "# part %d %s points %d in-head %d triangles %d centre %.4f %.4f %.4f size %.4f %.4f %.4f mesh '%s' material '%s'\n", k, domain.FACE_PART_KEYS[c.part], c.points, in_head[k], c.triangles, c.center.x, c.center.y, c.center.z, c.high.x - c.low.x, c.high.y - c.low.y, c.high.z - c.low.z, c.name, c.material)
		}
		index := make([]int, len(head.points), context.temp_allocator)
		count := 0
		for p, i in head.points {
			if skin_only && head.part[i] != .Skin {
				index[i] = -1
				continue
			}
			count += 1
			index[i] = count
			q := points == nil ? p : points[count - 1]
			fmt.sbprintf(&b, "v %.5f %.5f %.5f\n", q.x, q.y, q.z)
		}
		by_component := make([][dynamic]int, len(head.components), context.temp_allocator)
		for t, i in head.triangles {
			if index[t[0]] >= 0 && index[t[1]] >= 0 && index[t[2]] >= 0 {
				append(&by_component[head.component[t[0]]], i)
			}
		}
		for list, k in by_component {
			if len(list) == 0 {
				continue
			}
			fmt.sbprintf(&b, "g %s %d\n", domain.FACE_PART_KEYS[head.components[k].part], k)
			for i in list {
				t := head.triangles[i]
				fmt.sbprintf(&b, "f %d %d %d\n", index[t[0]], index[t[1]], index[t[2]])
			}
		}
		return strings.to_string(b)
	}
	t := result.transfer
	files := [3][2]string {
		{"source.obj", head_obj(t.source, nil, false)},
		{"target.obj", head_obj(t.target, nil, false)},
		{"fitted.obj", head_obj(t.source, t.fitted, true)},
	}
	for f in files {
		if !write_bytes(s, join({folder, f[0]}, context.temp_allocator), transmute([]byte)f[1]) {
			return fmt.aprintf("cannot write %s", join({folder, f[0]}, context.temp_allocator))
		}
	}
	text := face_markers_text(t.source.front, t.target.front, t.source_markers, t.target_markers, context.temp_allocator)
	if !write_bytes(s, join({folder, "markers.txt"}, context.temp_allocator), transmute([]byte)text) {
		return "cannot write markers.txt"
	}
	rims := strings.builder_make(context.temp_allocator)
	for pair in t.rim_pairs {
		p, q := t.target.points[pair[0]], t.source.points[pair[1]]
		fmt.sbprintf(&rims, "%d %.5f %.5f %.5f %d %.5f %.5f %.5f\n", pair[0], p.x, p.y, p.z, pair[1], q.x, q.y, q.z)
	}
	if !write_bytes(s, join({folder, "rims.txt"}, context.temp_allocator), transmute([]byte)strings.to_string(rims)) {
		return "cannot write rims.txt"
	}
	moved := make([][3]f32, len(t.target.points), context.temp_allocator)
	for shape, si in t.shapes {
		copy(moved, t.target.points)
		for deltas, m in shape.deltas {
			for delta, v in deltas {
				if p := t.target.point_of[m][v]; p >= 0 {
					moved[p] = t.target.points[p] + t.target.rotation * delta
				}
			}
		}
		b := strings.builder_make(context.temp_allocator)
		for p in moved {
			fmt.sbprintf(&b, "v %.5f %.5f %.5f\n", p.x, p.y, p.z)
		}
		name := shape_paths[si]
		if !write_bytes(s, name, transmute([]byte)strings.to_string(b)) {
			return fmt.aprintf("cannot write %s", name)
		}
	}
	return ""
}

// Reads a marker file into options: its markers become placed by hand, its
// fronts are used where options leave them Auto.
face_markers_read :: proc(s: Services, path: string, options: ^Face_Options) -> (error: string) {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return fmt.aprintf("cannot read %s", path)
	}
	text := string(data)
	number := 0
	for line in strings.split_lines_iterator(&text) {
		number += 1
		trimmed := strings.trim_space(line)
		if trimmed == "" || trimmed[0] == '#' {
			continue
		}
		words := strings.fields(trimmed, context.temp_allocator)
		if len(words) < 3 || (words[0] != "source" && words[0] != "target") {
			return fmt.aprintf("%s:%d: expected 'source' or 'target', a marker and three numbers", filepath.base(path), number)
		}
		target := words[0] == "target"
		if words[1] == "front" {
			front, found := face_front_by_name(words[2])
			if !found || len(words) != 3 {
				return fmt.aprintf("%s:%d: front takes auto, +x, -x, +y, -y, +z or -z", filepath.base(path), number)
			}
			if target && options.target_front == .Auto {
				options.target_front = front
			} else if !target && options.source_front == .Auto {
				options.source_front = front
			}
			continue
		}
		landmark, known := domain.face_landmark_by_name(words[1])
		if !known || len(words) != 5 {
			return fmt.aprintf("%s:%d: unknown marker '%s'", filepath.base(path), number, words[1])
		}
		p: [3]f32
		for k in 0 ..< 3 {
			v, number_ok := strconv.parse_f32(words[2 + k])
			if !number_ok || math.is_nan(v) || math.is_inf(v) {
				return fmt.aprintf("%s:%d: '%s' is not a number", filepath.base(path), number, words[2 + k])
			}
			p[k] = v
		}
		marker := domain.Face_Marker{position = p, found = true, manual = true}
		if target {
			options.target_markers[landmark] = marker
		} else {
			options.source_markers[landmark] = marker
		}
	}
	return ""
}

face_front_by_name :: proc(name: string) -> (front: domain.Face_Front, ok: bool) {
	for n, f in domain.FACE_FRONT_NAMES {
		if n == name {
			return f, true
		}
	}
	return
}
