package usecases

import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"

import "../domain"
import "../formats/model"
import "../formats/texture"

// Saving a rig (Engine/Export/AssetOutput.cs, Core/Export/TextureFiles.cs,
// Engine/Materials/MaterialAssets*.cs): every requested format beside a
// per-name _materials folder holding the copied textures, the maps each
// format needs and, for Vmdl, a .vmat per material. Everything is made in
// memory first and written last, so a failure while making leaves no file.
// s&box itself compiles the model when its project next opens: the editor's
// compile-and-correct pass for bind-pose rounding and the native constraint
// samples of the library's editor tool have no counterpart here.

// The Assets folder of the s&box project a folder is in ("" for none): the
// nearest existing folder at or above it, then its project.
rig_export_assets_root :: proc(s: Services, folder: string, allocator := context.allocator) -> string {
	// Walked up in the path's own spelling: the project is found from the
	// resolved path (links followed), and the root is given back under the
	// typed prefix, so a folder reached through a link stays inside it.
	context.allocator = context.temp_allocator
	at, _ := filepath.clean(filepath.is_abs(folder) ? folder : s.files.absolute_path(folder, context.allocator))
	for s.files.kind(at) == .Missing {
		parent := filepath.dir(at)
		if parent == at || parent == "" || parent == "." {
			return ""
		}
		at = parent
	}
	sbproj, _, ok := find_project(s, at, context.temp_allocator)
	if !ok {
		return ""
	}
	project := filepath.dir(sbproj)
	real := s.files.absolute_path(at, context.allocator)
	typed := at
	for real != project {
		parent := filepath.dir(real)
		if parent == real {
			break
		}
		real = parent
		typed = filepath.dir(typed)
	}
	// A link among the levels walked up: the typed ancestor is elsewhere.
	if s.files.absolute_path(typed, context.allocator) != project {
		typed = project
	}
	root, _ := filepath.join({typed, "Assets"}, allocator)
	return root
}

// ExportRequest.Plan plus EnsureAvailable: what an export would write, or why
// it cannot. Cheap enough to call on every keystroke.
rig_export_check :: proc(s: Services, request: domain.Rig_Export_Request, character: ^domain.Rig_Character, allocator := context.allocator) -> (plan: domain.Rig_Export_Plan, error: string) {
	folder := request.directory
	if folder != "" && !filepath.is_abs(folder) {
		folder = s.files.absolute_path(folder, context.temp_allocator)
	}
	assets := folder == "" ? "" : rig_export_assets_root(s, folder, context.temp_allocator)
	absolute := request
	absolute.directory = folder
	plan, error = domain.rig_export_plan(absolute, assets, needs_material_directory(character, request.formats), allocator)
	if error != "" {
		return
	}
	error, plan.problem = plan_available(s, plan)
	return
}

@(private = "file")
needs_material_directory :: proc(character: ^domain.Rig_Character, formats: domain.Rig_Export_Formats) -> bool {
	if len(character.materials) > 0 {
		return true
	}
	if .Vmdl in formats {
		for mesh in character.meshes {
			if len(mesh.uv_sets) > 1 {
				return true
			}
		}
	}
	return false
}

// ExportPlan.EnsureAvailable: the destination is a folder and no file the
// export writes exists already (nor its compiled _c).
@(private = "file")
plan_available :: proc(s: Services, plan: domain.Rig_Export_Plan) -> (error: string, problem: domain.Rig_Export_Problem) {
	kind := s.files.kind(plan.directory)
	if kind == .File || kind == .Other {
		return "The destination is a file. Choose a folder.", .Directory
	}
	paths := make([dynamic]string, 0, len(plan.files) + 1, context.temp_allocator)
	append(&paths, ..plan.files)
	if plan.material_directory != "" {
		append(&paths, plan.material_directory)
	}
	for p in paths {
		if s.files.kind(p) != .Missing || s.files.kind(strings.concatenate({p, "_c"}, context.temp_allocator)) != .Missing {
			return fmt.aprintf("'%s' already exists. Choose another filename or folder.", filepath.base(p)), .File_Name
		}
	}
	return "", .None
}

// ExportRequest.Default: the character's name made safe, in a folder of the
// project's Assets, numbered until nothing it writes exists.
@(private)
rig_export_default :: proc(s: Services, character: ^domain.Rig_Character, assets_root, folder: string, allocator := context.allocator) -> domain.Rig_Export_Request {
	name := domain.rig_export_default_name(character.name, allocator)
	if s.files.kind(folder) == .File {
		return {name, folder, domain.RIG_EXPORT_DEFAULT_FORMATS}
	}
	for i := 0;; i += 1 {
		candidate := name
		if i > 0 {
			candidate = fmt.aprintf("%s_%d", name, i, allocator = allocator)
		}
		request := domain.Rig_Export_Request{candidate, folder, domain.RIG_EXPORT_DEFAULT_FORMATS}
		plan, error := domain.rig_export_plan(request, assets_root, needs_material_directory(character, request.formats), context.temp_allocator)
		if error != "" {
			if name == "character" {
				return request
			}
			name = "character"
			i = -1
			continue
		}
		if problem, _ := plan_available(s, plan); problem == "" {
			return request
		}
	}
}

// Files made in memory, written together at the end.
@(private = "file")
Staged :: struct {
	paths: [dynamic]string,
	data:  map[string][]byte,
}

@(private = "file")
stage :: proc(st: ^Staged, path: string, data: []byte) {
	if !(path in st.data) {
		append(&st.paths, path)
	}
	st.data[path] = data
}

@(private = "file")
read_staged :: proc(s: Services, st: ^Staged, path: string) -> (data: []byte, ok: bool) {
	if d, found := st.data[path]; found {
		return d, true
	}
	return s.files.read_file(path, context.temp_allocator)
}

@(private = "file")
join2 :: proc(a, b: string) -> string {
	out, _ := filepath.join({a, b}, context.temp_allocator)
	return out
}

@(private)
slashes :: proc(path: string) -> string {
	if !strings.contains_rune(path, '\\') {
		return path
	}
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
}

@(private = "file")
relative_to :: proc(root, path: string) -> string {
	r, err := filepath.rel(root, path, context.temp_allocator)
	return err == nil ? slashes(r) : slashes(path)
}

// files are the primary files written (one per format). Missing texture
// references are borrowed from the character, not removed from the session.
rig_export :: proc(s: Services, character: ^domain.Rig_Character, rig: ^domain.Rig_Generated, request: domain.Rig_Export_Request, progress: ^Progress = nil, allocator := context.allocator, allow_deformation_errors := false, meshopt := false, match_height := false, z_up := false, missing_textures: ^[dynamic]string = nil, engine_path := "") -> (files: []string, error: string) {
	character := character
	if rig != nil && rig.adjusted != nil {
		character = rig.adjusted
	}
	if message := domain.rig_export_validate(character, rig, request.formats); message != "" {
		return nil, message
	}
	if !domain.rig_report_passed(rig.report) && !allow_deformation_errors {
		if len(rig.report.stress_tests) == 0 && !rig.report.authored {
			return nil, "The rig was not stress-tested. Use --allow-deformation-errors to export anyway. The mesh may deform incorrectly in motion."
		}
		return nil, "The rig failed quality checks. Use --allow-deformation-errors to export anyway. The mesh may deform incorrectly in motion."
	}
	// The library also ran a reference rig through s&box's own constraint
	// evaluator before saving (NativeReferenceRig: the stress poses sampled in
	// the editor, then ConstraintWeightRepair). Without the editor there are no
	// native samples, so reference rigs are saved on the standard poses and the
	// joint probes alone; domain.rig_constraint_weight_repair_improve stays ready
	// for samples should a host ever supply them.
	if .Vmdl in request.formats {
		if message := domain.rig_vmdl_bone_names_validate(rig.bones); message != "" {
			return nil, message
		}
	}
	plan, plan_error := rig_export_check(s, request, character)
	if plan_error != "" {
		return nil, plan_error
	}
	folder := plan.directory
	assets := rig_export_assets_root(s, folder, context.temp_allocator)
	st := Staged {
		data = make(map[string][]byte, 64, context.temp_allocator),
	}
	step :: proc(p: ^Progress) -> bool {
		if p == nil {
			return true
		}
		p.count += 1
		return !p.cancelled
	}
	source_materials := character.materials
	vmats := make(map[int]string, len(character.materials), context.temp_allocator)
	if plan.material_directory != "" {
		copied, copy_error := copy_textures(s, &st, character, plan.material_directory, missing_textures, engine_path)
		if copy_error != "" {
			return nil, copy_error
		}
		prepared, prepare_error := prepare_formats(s, &st, copied, plan.material_directory, plan.formats)
		if prepare_error != "" {
			return nil, prepare_error
		}
		source_materials = prepared
		if .Vmdl in plan.formats {
			needs_sidecars := false
			// A broken link isn't a request to copy unrelated images beside the model.
			for m, i in source_materials {
				needs_sidecars ||= m.color_texture == "" && m.color_factor == nil && character.materials[i].color_texture == ""
			}
			if needs_sidecars && character.source_path != "" {
				copy_sidecars(s, &st, filepath.dir(character.source_path), plan.material_directory)
			}
			secondary := make(map[int]bool, context.temp_allocator)
			for mesh in character.meshes {
				if len(mesh.uv_sets) < 2 {
					continue
				}
				if len(mesh.triangle_materials) == 0 {
					secondary[-1] = true
				}
				for slot in mesh.triangle_materials {
					secondary[int(slot)] = true
				}
			}
			generate_vmats(s, &st, source_materials, plan.material_directory, assets, &vmats, copied, secondary)
			if secondary[-1] {
				path := join2(plan.material_directory, "default_uv2.vmat")
				vmats[-1] = strings.to_lower(relative_to(assets, path), context.temp_allocator)
				stage(&st, path, transmute([]byte)domain.rig_vmat_text(domain.RIG_SOURCE_MATERIAL_DEFAULT, {secondary_uv = true}, context.temp_allocator))
			}
		}
	}
	if !step(progress) {
		return nil, "Cancelled."
	}
	portable := linked_materials(source_materials, plan.material_directory == "" ? "" : filepath.base(plan.material_directory))
	export_mesh, export_rig := character, rig
	optimized: domain.Rig_Character
	skin: domain.Rig_Generated
	if meshopt {
		optimized, skin = domain.rig_meshopt(character, rig)
		export_mesh, export_rig = &optimized, &skin
	}
	if match_height {
		optimized, skin, error = domain.rig_match_height(export_mesh, export_rig, owns_vertices = meshopt)
		if error != "" {
			return nil, error
		}
		if message := domain.rig_export_validate_frames(&skin); message != "" {
			return nil, message
		}
		export_mesh, export_rig = &optimized, &skin
	}
	// Keep Source alternatives as separate meshes in portable exports.
	// Other hidden objects are only exported to the switchable VMDL.
	shown_mesh, shown_rig := export_mesh, export_rig
	shown: domain.Rig_Character
	shown_skin: domain.Rig_Generated
	if len(export_mesh.variants.groups) == 0 && domain.rig_has_hidden(export_mesh) {
		shown, shown_skin = domain.rig_without_hidden(export_mesh, export_rig, context.temp_allocator)
		shown_mesh, shown_rig = &shown, &shown_skin
	}
	// glTF is Y up by its standard, and a VMDL is right as it is.
	turned_mesh, turned_rig := shown_mesh, shown_rig
	turned: domain.Rig_Character
	turned_skin: domain.Rig_Generated
	if z_up && plan.formats & {.Fbx, .Obj} != {} {
		turned, turned_skin = domain.rig_z_up(shown_mesh, shown_rig)
		turned_mesh, turned_rig = &turned, shown_rig != nil ? &turned_skin : nil
	}
	if .Fbx in plan.formats {
		data, fbx_error := domain.rig_export_fbx(turned_mesh, turned_rig, portable, context.temp_allocator, z_up)
		if fbx_error != "" {
			return nil, fbx_error
		}
		stage(&st, domain.rig_export_path_for(plan, ".fbx", context.temp_allocator), data)
		if !step(progress) {
			return nil, "Cancelled."
		}
	}
	Reader :: struct {
		s:      Services,
		st:     ^Staged,
		folder: string,
	}
	reader := Reader{s, &st, folder}
	textures := domain.Rig_Texture_Reader {
		read = proc(data: rawptr, path: string) -> ([]byte, bool) {
			r := (^Reader)(data)
			return read_staged(r.s, r.st, join2(r.folder, path))
		},
		data = &reader,
	}
	if .Gltf in plan.formats {
		document, buffer, gltf_error := domain.rig_export_gltf(shown_mesh, shown_rig, strings.concatenate({plan.file_name, ".bin"}, context.temp_allocator), portable, false, textures, context.temp_allocator)
		if gltf_error != "" {
			return nil, gltf_error
		}
		stage(&st, domain.rig_export_path_for(plan, ".bin", context.temp_allocator), buffer)
		stage(&st, domain.rig_export_path_for(plan, ".gltf", context.temp_allocator), document)
		if !step(progress) {
			return nil, "Cancelled."
		}
	}
	if .Glb in plan.formats {
		document, _, glb_error := domain.rig_export_gltf(shown_mesh, shown_rig, "", portable, true, textures, context.temp_allocator)
		if glb_error != "" {
			return nil, glb_error
		}
		stage(&st, domain.rig_export_path_for(plan, ".glb", context.temp_allocator), document)
		if !step(progress) {
			return nil, "Cancelled."
		}
	}
	if .Obj in plan.formats {
		mesh, mtl, obj_error := domain.rig_export_obj(turned_mesh, strings.concatenate({plan.file_name, ".mtl"}, context.temp_allocator), portable, context.temp_allocator, z_up)
		if obj_error != "" {
			return nil, obj_error
		}
		stage(&st, domain.rig_export_path_for(plan, ".mtl", context.temp_allocator), transmute([]byte)mtl)
		stage(&st, domain.rig_export_path_for(plan, ".obj", context.temp_allocator), transmute([]byte)mesh)
		if !step(progress) {
			return nil, "Cancelled."
		}
	}
	if .Vmdl in plan.formats {
		dmx_path := domain.rig_export_path_for(plan, ".dmx", context.temp_allocator)
		dmx, doc, doc_error := domain.rig_export_vmdl(relative_to(assets, dmx_path), export_mesh, export_rig, vmats, context.temp_allocator)
		if doc_error != "" {
			return nil, doc_error
		}
		stage(&st, dmx_path, dmx)
		stage(&st, domain.rig_export_path_for(plan, ".vmdl", context.temp_allocator), transmute([]byte)doc)
		if !step(progress) {
			return nil, "Cancelled."
		}
	}
	for path in st.paths {
		if !s.files.make_directory(filepath.dir(path)) || !s.files.write_file(path, st.data[path]) {
			return nil, fmt.aprintf("Could not write %s.", path)
		}
	}
	return domain.rig_export_primary_files(plan, allocator), ""
}

// A model's materials as s&box materials, as the Rigger saves them: each
// texture its materials link (or the file embeds) copied into
// directory/textures, the maps prepared for Source 2 and a .vmat per material
// in directory. vmats maps each material's index to its .vmat, relative to
// assets and lower case. Nothing is written: outputs holds every file.
Material_Outputs :: struct {
	outputs: []Arm_Output,
	vmats:   map[int]string,
	// Linked textures that were nowhere to be found (matched by name instead).
	missing: []string,
}

export_materials :: proc(s: Services, character: ^domain.Rig_Character, directory, assets: string, allocator := context.allocator) -> (result: Material_Outputs, error: string) {
	st := Staged {
		data = make(map[string][]byte, 64, context.temp_allocator),
	}
	missing := make([dynamic]string, allocator)
	copied, copy_error := copy_textures(s, &st, character, directory, &missing)
	if copy_error != "" {
		return {}, copy_error
	}
	prepared, prepare_error := prepare_formats(s, &st, copied, directory, {.Vmdl})
	if prepare_error != "" {
		return {}, prepare_error
	}
	// Materials without a found colour map are matched by name against the
	// images beside the file (and in a textures folder), so those come too.
	needs_sidecars := len(missing) > 0
	for m in prepared {
		needs_sidecars ||= m.color_texture == ""
	}
	if needs_sidecars && character.source_path != "" {
		copy_sidecars(s, &st, filepath.dir(character.source_path), directory)
	}
	vmats := make(map[int]string, len(prepared), allocator)
	generate_vmats(s, &st, prepared, directory, assets, &vmats)
	outputs := make([]Arm_Output, len(st.paths), allocator)
	for p, i in st.paths {
		outputs[i] = {strings.clone(p, allocator), st.data[p]}
	}
	for k, v in vmats {
		vmats[k] = strings.clone(v, allocator)
	}
	for &reference in missing {
		reference = fmt.aprintf("Cannot find texture '%s' beside the imported model.", reference, allocator = allocator)
	}
	return {outputs, vmats, missing[:]}, ""
}

// ---- textures (TextureFiles.Copy) ------------------------------------------------------------

@(private = "file")
IMAGE_EXTENSIONS := [?]string{".png", ".jpg", ".jpeg", ".tga", ".dds", ".webp"}

// Every file under folder, recursively when deep, as full paths, sorted.
@(private)
list_files :: proc(s: Services, folder: string, deep: bool, out: ^[dynamic]string) {
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return
	}
	slice.sort_by(entries, proc(a, b: Entry) -> bool {return a.name < b.name})
	for entry in entries {
		#partial switch entry.kind {
		case .File:
			append(out, join2(folder, entry.name))
		case .Directory:
			if deep && !entry.link {
				list_files(s, join2(folder, entry.name), true, out)
			}
		}
	}
}

// TextureFiles.Copy: each texture a material links copied (or, embedded,
// written) into destination/textures as "<n>_<name>", short enough for the
// native compiler's path limit. Leave absent maps unbound in the copy only.
// Ambiguous matches and failures reading a found file are still errors.
@(private = "file")
copy_textures :: proc(s: Services, st: ^Staged, character: ^domain.Rig_Character, destination: string, missing: ^[dynamic]string, engine_path := "") -> (materials: []domain.Rig_Source_Material, error: string) {
	references := make(map[string]string, 16, context.temp_allocator)
	search := rig_texture_search(character, engine_path)
	resolve :: proc(s: Services, st: ^Staged, character: ^domain.Rig_Character, destination: string, search: ^Texture_Search, references: ^map[string]string, missing: ^[dynamic]string, reference: string) -> (relative: string, error: string) {
		if strings.trim_space(reference) == "" {
			return "", ""
		}
		decoded := slashes(unescape(reference))
		key := strings.to_lower(decoded, context.temp_allocator)
		if prior, ok := references[key]; ok {
			return prior, ""
		}
		data, name, problem := rig_texture(s, character, search, decoded)
		if problem != "" {
			return "", problem
		}
		if name == "" {
			references[key] = ""
			if missing != nil {
				append(missing, reference)
			}
			return "", ""
		}
		safe := strings.builder_make(context.temp_allocator)
		for r in name {
			ok := (r >= 'a' && r <= 'z') || (r >= 'A' && r <= 'Z') || (r >= '0' && r <= '9') || r == '.' || r == '_' || r == '-' || r >= 0x80
			strings.write_rune(&safe, ok ? r : '_')
		}
		safe_name := strings.to_string(safe)
		if filepath.ext(safe_name) == "" {
			extension := image_extension(data)
			if extension == "" {
				return "", fmt.aprintf("Texture '%s' has no extension and its image format could not be identified.", name)
			}
			safe_name = strings.concatenate({safe_name, extension}, context.temp_allocator)
		}
		// The native compiler keeps to MAX_PATH: leave room for a converted
		// alpha image and its hash suffix; the number keeps short names apart.
		buffer: [24]byte
		prefix := strings.concatenate({fmt.bprint(buffer[:], len(references)), "_"}, context.temp_allocator)
		extension := filepath.ext(safe_name)
		stem := safe_name[:len(safe_name) - len(extension)]
		available := 259 - 40 - len(join2(join2(destination, "textures"), strings.concatenate({prefix, extension}, context.temp_allocator)))
		if available < 1 {
			return "", "The texture destination is too long for s&box. Choose a shorter output folder or filename."
		}
		if len(stem) > available {
			stem = stem[:available]
		}
		relative = strings.concatenate({"textures/", prefix, stem, extension})
		stage(st, join2(destination, relative), data)
		references[key] = relative
		return relative, ""
	}
	materials = make([]domain.Rig_Source_Material, len(character.materials), context.temp_allocator)
	for m, i in character.materials {
		materials[i] = m
		p := &materials[i]
		for field in ([]^string{&p.color_texture, &p.normal_texture, &p.roughness_texture, &p.metallic_roughness_texture, &p.metalness_texture, &p.occlusion_texture, &p.emissive_texture, &p.opacity_texture}) {
			field^, error = resolve(s, st, character, destination, &search, &references, missing, field^)
			if error != "" {
				return
			}
		}
		if sg, ok := &p.specular_glossiness.?; ok {
			for field in ([]^string{&sg.diffuse_texture, &sg.specular_glossiness_texture}) {
				field^, error = resolve(s, st, character, destination, &search, &references, missing, field^)
				if error != "" {
					return
				}
			}
		}
	}
	return materials, ""
}

@(private = "file")
image_extension :: proc(header: []byte) -> string {
	if len(header) >= 8 && string(header[:8]) == "\x89PNG\r\n\x1a\n" {
		return ".png"
	}
	if len(header) >= 3 && header[0] == 255 && header[1] == 216 && header[2] == 255 {
		return ".jpg"
	}
	if len(header) >= 12 && string(header[:4]) == "RIFF" && string(header[8:12]) == "WEBP" {
		return ".webp"
	}
	return ""
}

// ---- format preparation (MaterialAssets.PrepareFormats) --------------------------------------

@(private = "file")
decode_full :: proc(s: Services, st: ^Staged, directory, path: string) -> (img: model.Image, ok: bool) {
	if path == "" {
		return {}, false
	}
	data := read_staged(s, st, join2(directory, path)) or_return
	return texture.decode(data, path, max(int), context.temp_allocator)
}

// Each material's maps as each format needs them: spec-gloss baked to
// metal-rough, packed glTF maps split for Source 2 and MTL (or the grey maps
// packed for glTF), normal strength and occlusion baked, emission given a
// mask, and for glTF opacity folded into the colour and other images as PNG.
@(private = "file")
prepare_formats :: proc(s: Services, st: ^Staged, source: []domain.Rig_Source_Material, directory: string, formats: domain.Rig_Export_Formats) -> (out: []domain.Rig_Source_Material, error: string) {
	portable := .Gltf in formats || .Glb in formats
	converted := make(map[string]string, 8, context.temp_allocator)
	save :: proc(st: ^Staged, directory, relative: string, img: model.Image) -> string {
		stage(st, join2(directory, relative), texture.encode_png(img, allocator = context.temp_allocator))
		return relative
	}
	png :: proc(s: Services, st: ^Staged, converted: ^map[string]string, directory, path: string) -> (string, string) {
		if path == "" {
			return "", ""
		}
		switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
		case ".png", ".jpg", ".jpeg":
			return path, ""
		}
		key := strings.to_lower(path, context.temp_allocator)
		if r, ok := converted[key]; ok {
			return r, ""
		}
		img, ok := decode_full(s, st, directory, path)
		if !ok {
			return "", fmt.aprintf("Cannot decode texture '%s'.", path)
		}
		r := save(st, directory, fmt.aprintf("textures/portable_%d.png", len(converted), allocator = context.temp_allocator), img)
		converted[key] = r
		return r, ""
	}
	decode :: proc(s: Services, st: ^Staged, directory, path: string, error: ^string) -> model.Image {
		img, ok := decode_full(s, st, directory, path)
		if !ok && path != "" && error^ == "" {
			error^ = fmt.aprintf("Cannot decode texture '%s'.", path)
		}
		return img
	}
	out = make([]domain.Rig_Source_Material, len(source), context.temp_allocator)
	for original, index in source {
		m := original
		if sg, ok := m.specular_glossiness.?; ok {
			m.specular_glossiness = nil
			m.authored_pbr = true
			rgb, opacity, metallic, roughness := model.spec_gloss_evaluate(sg, 1, 1)
			m.color_factor, m.opacity_factor, m.metallic_factor, m.roughness_factor = rgb, opacity, metallic, roughness
			if sg.diffuse_texture != "" || sg.specular_glossiness_texture != "" {
				diffuse := decode(s, st, directory, sg.diffuse_texture, &error)
				specular := decode(s, st, directory, sg.specular_glossiness_texture, &error)
				if error != "" {
					return
				}
				color, packed := domain.rig_spec_gloss_bake(sg, diffuse, specular, context.temp_allocator)
				m.color_texture = save(st, directory, fmt.aprintf("textures/pbr_%d_sg_base.png", index, allocator = context.temp_allocator), color)
				m.metallic_roughness_texture = save(st, directory, fmt.aprintf("textures/pbr_%d_sg_metal_rough.png", index, allocator = context.temp_allocator), packed)
				m.color_factor = [3]f32{1, 1, 1}
				m.opacity_factor, m.metallic_factor, m.roughness_factor = 1, 1, 1
			}
		}
		if m.authored_pbr || m.authored_emission {
			peak := max(1, max(m.emissive_factor.x, max(m.emissive_factor.y, m.emissive_factor.z)))
			m.emissive_factor /= peak
			m.emissive_strength *= peak
		}
		map_name :: proc(index: int, suffix: string) -> string {
			return fmt.aprintf("textures/pbr_%d_%s.png", index, suffix, allocator = context.temp_allocator)
		}
		if m.authored_pbr {
			packed := decode(s, st, directory, m.metallic_roughness_texture, &error)
			if error != "" {
				return
			}
			rough, metal := domain.rig_split_metal_rough(packed, m.roughness_factor, m.metallic_factor, context.temp_allocator)
			m.roughness_texture = save(st, directory, map_name(index, "roughness"), rough)
			m.metalness_texture = save(st, directory, map_name(index, "metalness"), metal)
		} else if portable && (m.roughness_texture != "" || m.metalness_texture != "") {
			rough := decode(s, st, directory, m.roughness_texture, &error)
			metal := decode(s, st, directory, m.metalness_texture, &error)
			if error != "" {
				return
			}
			m.metallic_roughness_texture = save(st, directory, map_name(index, "metallic_roughness"), domain.rig_pack_metal_rough(rough, metal, context.temp_allocator))
		}
		if m.normal_texture != "" && m.normal_scale != 1 {
			normal := decode(s, st, directory, m.normal_texture, &error)
			if error != "" {
				return
			}
			m.normal_texture = save(st, directory, map_name(index, "normal"), domain.rig_scale_normal_map(normal, m.normal_scale, context.temp_allocator))
			m.normal_scale = 1
		}
		if m.authored_pbr && m.occlusion_texture != "" {
			occlusion := decode(s, st, directory, m.occlusion_texture, &error)
			if error != "" {
				return
			}
			m.occlusion_texture = save(st, directory, map_name(index, "occlusion"), domain.rig_occlusion_map(occlusion, m.occlusion_strength, context.temp_allocator))
			m.occlusion_strength = 1
		}
		e := m.emissive_factor
		if (m.authored_pbr || m.authored_emission) && m.emissive_texture == "" && e.x * e.x + e.y * e.y + e.z * e.z > 0 && m.emissive_strength > 0 {
			m.emissive_texture = save(st, directory, map_name(index, "emission"), domain.rig_white_pixel(context.temp_allocator))
		}
		if portable {
			if m.opacity_texture != "" {
				color := decode(s, st, directory, m.color_texture, &error)
				opacity := decode(s, st, directory, m.opacity_texture, &error)
				if error != "" {
					return
				}
				packed_alpha := strings.equal_fold(m.opacity_texture, m.color_texture)
				m.color_texture = save(st, directory, map_name(index, "rgba"), domain.rig_color_with_opacity(color, opacity, packed_alpha, context.temp_allocator))
				if packed_alpha {m.opacity_texture = m.color_texture}
			}
			for field in ([]^string{&m.color_texture, &m.normal_texture, &m.metallic_roughness_texture, &m.occlusion_texture, &m.emissive_texture}) {
				if field^, error = png(s, st, &converted, directory, field^); error != "" {
					return
				}
			}
		}
		out[index] = m
	}
	return out, ""
}

// MaterialAssets.CopySidecarTextures: loose images beside the source model
// and the first textures folder beside it or its parent, best effort.
@(private = "file")
copy_sidecars :: proc(s: Services, st: ^Staged, source_folder, destination: string) {
	EXTENSIONS :: [?]string{".png", ".jpg", ".jpeg", ".tga", ".dds", ".webp", ".vmat", ".vtex"}
	loose := make([dynamic]string, context.temp_allocator)
	list_files(s, source_folder, false, &loose)
	for f in loose {
		extension := strings.to_lower(filepath.ext(f), context.temp_allocator)
		for e in EXTENSIONS {
			if extension == e {
				if data, ok := s.files.read_file(f, context.temp_allocator); ok {
					stage(st, join2(destination, filepath.base(f)), data)
				}
			}
		}
	}
	for candidate in ([2]string{join2(source_folder, "textures"), join2(filepath.dir(source_folder), "textures")}) {
		if s.files.kind(candidate) != .Directory {
			continue
		}
		found := make([dynamic]string, context.temp_allocator)
		list_files(s, candidate, true, &found)
		for f in found {
			if data, ok := s.files.read_file(f, context.temp_allocator); ok {
				stage(st, join2(join2(destination, "textures"), relative_to(candidate, f)), data)
			}
		}
		break
	}
}

// ---- .vmat files (MaterialAssets.GenerateVmats) ------------------------------------------------

@(private = "file")
Vmat_Context :: struct {
	s:         Services,
	st:        ^Staged,
	directory: string,
	assets:    string,
}

// MaterialAssets.GenerateVmats: a .vmat per material in the materials folder,
// its textures matched by the authored links, then by name; remaps maps each
// material index to its .vmat (relative to Assets, lower case).
@(private = "file")
generate_vmats :: proc(s: Services, st: ^Staged, materials: []domain.Rig_Source_Material, directory, assets: string, remaps: ^map[int]string, rig_sources: []domain.Rig_Source_Material = nil, secondary: map[int]bool = nil) {
	// The images in the folder: on disk (none yet) and staged.
	textures := make([dynamic]string, context.temp_allocator)
	top := make([dynamic]string, context.temp_allocator)
	deep := make([dynamic]string, context.temp_allocator)
	texture_folder := join2(directory, "textures")
	for p in st.paths {
		if filepath.dir(p) == directory {
			append(&top, p)
		} else if strings.has_prefix(p, texture_folder) {
			append(&deep, p)
		}
	}
	slice.sort(top[:])
	slice.sort(deep[:])
	for pattern in IMAGE_EXTENSIONS {
		for list in ([2][]string{top[:], deep[:]}) {
			for p in list {
				name := strings.to_lower(filepath.base(p), context.temp_allocator)
				if strings.has_suffix(name, pattern) && !strings.has_suffix(name, "_hr.png") && !strings.has_suffix(name, "_hr_alpha.png") {
					append(&textures, p)
				}
			}
		}
	}
	ubiquitous := domain.rig_texture_ubiquitous(textures[:])
	ctx := Vmat_Context{s, st, directory, assets}
	brightness :: proc(data: rawptr, path: string) -> f32 {
		c := (^Vmat_Context)(data)
		bytes, ok := read_staged(c.s, c.st, path)
		if !ok {
			return -1
		}
		img, decoded := texture.decode(bytes, path, max(int), context.temp_allocator)
		return decoded ? domain.rig_center_brightness(img) : -1
	}
	to_assets :: proc(c: ^Vmat_Context, path: string) -> string {
		return path == "" ? "" : relative_to(c.assets, path)
	}
	authored :: proc(c: ^Vmat_Context, reference: string, candidates: []string) -> string {
		if reference == "" {
			return ""
		}
		cut := reference
		if i := strings.index_any(cut, "?#"); i >= 0 {
			cut = cut[:i]
		}
		decoded := unescape(cut)
		if !filepath.is_abs(decoded) {
			direct := join2(c.directory, decoded)
			if domain.rig_export_is_inside(direct, c.directory) {
				if _, ok := c.st.data[direct]; ok || c.s.files.kind(direct) == .File {
					return to_assets(c, direct)
				}
			}
		}
		name := filepath.base(slashes(decoded))
		stem := filepath.stem(name)
		for candidate in candidates {
			if strings.equal_fold(filepath.base(candidate), name) {
				return to_assets(c, candidate)
			}
		}
		for candidate in candidates {
			if strings.equal_fold(filepath.stem(filepath.base(candidate)), stem) {
				return to_assets(c, candidate)
			}
		}
		return ""
	}
	for m, index in materials {
		best :: proc(c: ^Vmat_Context, name: string, candidates: []string, suffixes: []string, ubiquitous: map[string]bool, brightness: domain.Rig_Center_Brightness) -> string {
			return to_assets(c, domain.rig_texture_best_match(name, candidates, suffixes, ubiquitous, brightness, c))
		}
		v := domain.Rig_Vmat{secondary_uv = secondary[index]}
		v.color = authored(&ctx, m.color_texture, textures[:])
		if v.color == "" {
			v.color = best(&ctx, m.name, textures[:], domain.RIG_COLOR_SUFFIXES[:], ubiquitous, brightness)
		}
		if rig_sources == nil && v.color == "" {
			v.color = best(&ctx, m.name, textures[:], domain.RIG_STAND_IN_SUFFIXES[:], ubiquitous, brightness)
		}
		if rig_sources != nil && v.color == "" {
			// A loose colour image can also be named exactly after its slot.
			// Never substitute a mask or a neighbouring material's image.
			for path in textures {
				if strings.equal_fold(filepath.stem(filepath.base(path)), m.name) {
					v.color = to_assets(&ctx, path)
					break
				}
			}
		}
		if rig_sources == nil && v.color == "" {
			plain := make([dynamic]string, context.temp_allocator)
			for t in textures {
				if !strings.has_suffix(strings.to_lower(filepath.stem(filepath.base(t)), context.temp_allocator), "_n") {
					append(&plain, t)
				}
			}
			v.color = best(&ctx, m.name, plain[:], {""}, ubiquitous, brightness)
		}
		if rig_sources == nil && v.color == "" {
			v.color = to_assets(&ctx, domain.rig_texture_single_color(textures[:]))
		}
		pick :: proc(c: ^Vmat_Context, reference, name: string, textures: []string, suffixes: []string, ubiquitous: map[string]bool, brightness: domain.Rig_Center_Brightness) -> string {
			if found := authored(c, reference, textures); found != "" {
				return found
			}
			return to_assets(c, domain.rig_texture_best_match(name, textures, suffixes, ubiquitous, brightness, c))
		}
		v.normal = pick(&ctx, m.normal_texture, m.name, textures[:], domain.RIG_NORMAL_SUFFIXES[:], ubiquitous, brightness)
		v.rough = pick(&ctx, m.roughness_texture, m.name, textures[:], domain.RIG_ROUGH_SUFFIXES[:], ubiquitous, brightness)
		v.metal = pick(&ctx, m.metalness_texture, m.name, textures[:], domain.RIG_METAL_SUFFIXES[:], ubiquitous, brightness)
		v.occlusion = pick(&ctx, m.occlusion_texture, m.name, textures[:], domain.RIG_OCCLUSION_SUFFIXES[:], ubiquitous, brightness)
		v.emissive = pick(&ctx, m.emissive_texture, m.name, textures[:], domain.RIG_EMISSIVE_SUFFIXES[:], ubiquitous, brightness)
		v.opacity = pick(&ctx, m.opacity_texture, m.name, textures[:], domain.RIG_OPACITY_SUFFIXES[:], ubiquitous, brightness)
		if m.authored_pbr {
			v.color = authored(&ctx, m.color_texture, textures[:])
			v.normal = authored(&ctx, m.normal_texture, textures[:])
			v.rough = authored(&ctx, m.roughness_texture, textures[:])
			v.metal = authored(&ctx, m.metalness_texture, textures[:])
			v.occlusion = authored(&ctx, m.occlusion_texture, textures[:])
			v.emissive = authored(&ctx, m.emissive_texture, textures[:])
			v.opacity = authored(&ctx, m.opacity_texture, textures[:])
		}
		if rig_sources != nil && v.color == "" && !v.secondary_uv && !(m.translucent && m.opacity_factor < 1) {
			// Inspect the source, not the maps baked from constant factors.
			// An empty destination is bound to white by model_material_slots.
			src := &rig_sources[index]
			if domain.material_blank(src.color_factor.? or_else 1) &&
			   src.normal_texture == "" && src.roughness_texture == "" && src.metalness_texture == "" &&
			   src.metallic_roughness_texture == "" && src.occlusion_texture == "" && src.emissive_texture == "" && src.opacity_texture == "" {
				continue
			}
		}
		vmat_path := join2(directory, strings.to_lower(domain.rig_vmat_name(index, m.name, context.temp_allocator), context.temp_allocator))
		remaps[index] = strings.to_lower(relative_to(assets, vmat_path))
		// An explicit alpha mode wins. FBX and OBJ often have just an
		// RGBA colour map, with no opacity link or hint in the slot name.
		v.alpha_test = m.alpha_test || (!m.authored_pbr && !m.translucent && domain.rig_material_wants_alpha_test(m.name))
		v.translucent = !v.alpha_test && (m.translucent || v.opacity != "")
		if v.color != "" && (v.opacity == "" || strings.equal_fold(v.opacity, v.color)) && (v.alpha_test || v.translucent || !m.authored_pbr) {
			packed_opacity(&ctx, &v, m.opacity_factor)
		}
		for field in ([]^string{&v.color, &v.normal, &v.rough, &v.metal, &v.occlusion, &v.emissive, &v.opacity}) {
			field^ = prepare_texture(&ctx, field^)
		}
		stage(st, vmat_path, transmute([]byte)domain.rig_vmat_text(m, v, context.temp_allocator))
	}
}

// The texture compiler rejects .jpeg and WebP, and takes red for blue in a
// JPEG of few pixels: such an image becomes
// "<file>_hr.png" beside it.
@(private = "file")
prepare_texture :: proc(c: ^Vmat_Context, relative: string) -> string {
	if relative == "" {
		return ""
	}
	extension := strings.to_lower(filepath.ext(relative), context.temp_allocator)
	switch extension {
	case ".jpg", ".jpeg", ".webp":
	case:
		return relative
	}
	source := join2(c.assets, relative)
	bytes, ok := read_staged(c.s, c.st, source)
	if !ok {
		return relative
	}
	if extension == ".jpg" {
		if width, height, sized := texture.image_size(bytes); !sized || min(width, height) >= JPEG_SMALLEST {
			return relative
		}
	}
	img, decoded := texture.decode(bytes, relative, max(int), context.temp_allocator)
	if !decoded {
		return relative
	}
	output := strings.concatenate({source, "_hr.png"}, context.temp_allocator)
	stage(c.st, output, texture.encode_png(img, allocator = context.temp_allocator))
	return relative_to(c.assets, output)
}

// Standard takes a separate greyscale opacity input. As in Retargeter,
// keep colour and coverage on the same power-of-two grid. Never overwrite
// the original (it may also be used by an opaque material or FBX export).
@(private = "file")
packed_opacity :: proc(c: ^Vmat_Context, v: ^domain.Rig_Vmat, factor: f32) {
	source := join2(c.assets, v.color)
	explicit := v.alpha_test || v.translucent
	cutout := v.alpha_test
	v.opacity, v.alpha_test, v.translucent = "", false, v.translucent && factor < 1
	bytes, ok := read_staged(c.s, c.st, source)
	if !ok {return}
	// Full-resolution pixels and the decoder's scratch must not accumulate
	// across every material. Only staged outputs outlive this image.
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {return}
	defer virtual.arena_destroy(&scratch)
	outputs := context.temp_allocator
	context.temp_allocator = virtual.arena_allocator(&scratch)
	img, decoded := texture.decode(bytes, v.color, max(int), context.temp_allocator)
	if !decoded {return}
	if !explicit {
		mode := texture.alpha_mode(img)
		if mode == .Opaque {return}
		cutout = mode == .Mask
	} else if !texture.has_alpha(img) {
		return
	}
	sized := texture.power_of_two(img, context.temp_allocator)
	mask, has_alpha := domain.rig_alpha_mask(sized, context.temp_allocator)
	if !has_alpha {return}
	resized: []byte
	if sized.width != img.width || sized.height != img.height {
		resized = texture.encode_png(sized, allocator = outputs)
	}
	alpha := texture.encode_png(mask, true, outputs)
	context.temp_allocator = outputs
	stem := join2(filepath.dir(source), filepath.stem(source))
	if len(resized) > 0 {
		color := strings.concatenate({stem, "_hr_color.png"}, outputs)
		stage(c.st, color, resized)
		v.color = relative_to(c.assets, color)
	}
	output := strings.concatenate({stem, "_hr_alpha.png"}, outputs)
	stage(c.st, output, alpha)
	v.opacity = relative_to(c.assets, output)
	v.alpha_test, v.translucent = cutout, !cutout
}

// Portable formats link the textures through the folder they are in, "" for
// the file's own.
@(private = "file")
linked_materials :: proc(materials: []domain.Rig_Source_Material, folder: string) -> []domain.Rig_Source_Material {
	linked := make([]domain.Rig_Source_Material, len(materials), context.temp_allocator)
	copy(linked, materials)
	if folder == "" {
		return linked
	}
	for &p in linked {
		for field in ([]^string{&p.color_texture, &p.normal_texture, &p.roughness_texture, &p.metallic_roughness_texture, &p.metalness_texture, &p.occlusion_texture, &p.emissive_texture, &p.opacity_texture}) {
			if field^ != "" {
				field^ = strings.concatenate({folder, "/", field^}, context.temp_allocator)
			}
		}
		if sg, ok := &p.specular_glossiness.?; ok {
			if sg.diffuse_texture != "" {
				sg.diffuse_texture = strings.concatenate({folder, "/", sg.diffuse_texture}, context.temp_allocator)
			}
			if sg.specular_glossiness_texture != "" {
				sg.specular_glossiness_texture = strings.concatenate({folder, "/", sg.specular_glossiness_texture}, context.temp_allocator)
			}
		}
	}
	return linked
}

// The files a conversion writes at path: the model, and for a .gltf its buffer
// and images, which the other formats hold themselves. missing gets the
// textures that were not found.
@(private)
converted_files :: proc(s: Services, c: ^domain.Converted, path: string, format: domain.Convert_Format, missing: ^[dynamic]string, allocator := context.allocator) -> (outputs: []Arm_Output, error: string) {
	st := Staged {
		data = make(map[string][]byte, 16, context.temp_allocator),
	}
	folder := filepath.dir(path)
	stem := filepath.stem(path)
	directory := join2(folder, strings.concatenate({stem, "_files"}, context.temp_allocator))
	copied, prepared: []domain.Rig_Source_Material
	if copied, error = copy_textures(s, &st, &c.character, directory, missing); error != "" {
		return
	}
	if prepared, error = prepare_formats(s, &st, copied, directory, format == .FBX ? {.Fbx, .Glb} : {.Glb}); error != "" {
		return
	}
	materials := linked_materials(prepared, filepath.base(directory))
	list := make([dynamic]Arm_Output, allocator)
	#partial switch format {
	case .FBX:
		embedded := make([dynamic]model.Embedded_Texture, context.temp_allocator)
		for staged in st.paths {
			append(&embedded, model.Embedded_Texture{relative_to(folder, staged), st.data[staged]})
		}
		c.character.embedded_textures = embedded[:]
		data: []byte
		if data, error = domain.converted_fbx(c, materials, allocator); error != "" {
			return
		}
		append(&list, Arm_Output{strings.clone(path, allocator), data})
	case .GLB, .GLTF:
		Reader :: struct {
			s:      Services,
			st:     ^Staged,
			folder: string,
		}
		reader := Reader{s, &st, folder}
		textures := domain.Rig_Texture_Reader {
			read = proc(data: rawptr, path: string) -> ([]byte, bool) {
				r := (^Reader)(data)
				return read_staged(r.s, r.st, join2(r.folder, path))
			},
			data = &reader,
		}
		buffer_name := strings.concatenate({stem, ".bin"}, context.temp_allocator)
		document, buffer: []byte
		if document, buffer, error = domain.converted_gltf(c, buffer_name, materials, format == .GLB, textures, allocator); error != "" {
			return
		}
		append(&list, Arm_Output{strings.clone(path, allocator), document})
		if format == .GLTF {
			append(&list, Arm_Output{strings.clone(join2(folder, buffer_name), allocator), buffer})
			// Only the images the file links to, not what they were made from.
			for staged in st.paths {
				link := relative_to(folder, staged)
				for m in materials {
					if m.color_texture == link || m.metallic_roughness_texture == link || m.normal_texture == link || m.occlusion_texture == link || m.emissive_texture == link {
						append(&list, Arm_Output{strings.clone(staged, allocator), slice.clone(st.data[staged], allocator)})
						break
					}
				}
			}
		}
	}
	return list[:], ""
}
