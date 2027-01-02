package usecases

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../domain"
import "../domain/importer"
import mat "../domain/material"
import ui "../domain/unityimport"
import "../formats/fbx"
import uf "../formats/unity"

// Importing from a Unity source into an s&box project: the chosen models
// (with their materials, LODs, collision and clips), prefabs and scenes,
// and materials, written under Assets/unity/<source>/ mirroring the
// source's folders. Three passes: prefabs and scenes are resolved and
// written, recording the models and materials they need; the materials are
// converted (the Material converter's batch, textures decoded in
// parallel); then the models are written in parallel, their materials
// remapped to the converted ones.

// The most chosen clips times chosen prefabs put onto each other (each pair
// is a retarget, and every clip on every humanoid of a big game runs out of
// memory).
UNITY_CLIP_PAIRS_MAX :: 256

Unity_Import_Request :: struct {
	// An s&box project (its folder or .sbproj) or a folder in its Assets.
	to:      string,
	// Asset ids (guids) to import; empty imports every importable one.
	assets:  []string,
	options: mat.Options,
	// Saves each humanoid avatar as a Retargeter preset (unity_<model>).
	presets: bool,
	threads: int,
	dry_run: bool,
}

Unity_Unsupported :: struct {
	asset:     string,
	object:    string,
	component: string,
}

Unity_Import_Result :: struct {
	// Where it wrote: the folder, and its asset path in the project.
	folder:       string,
	asset_folder: string,
	files:        [dynamic]string,
	models:       int,
	prefabs:      int,
	scenes:       int,
	materials:    int,
	textures:     int,
	animations:   int,
	lod_groups:   int,
	colliders:    int,
	lights:       int,
	terrains:     int,
	presets:      [dynamic]string,
	unsupported:  [dynamic]Unity_Unsupported,
	notes:        [dynamic]string,
	errors:       [dynamic]string,
	report:       string,
	timings:      [dynamic]Unity_Timing,
	seconds:      f64,
}

// A model file read as Unity imports it.
@(private)
Unity_Fbx :: struct {
	guid:      string,
	path:      string,
	name:      string,
	meta:      uf.Meta,
	data:      []byte,
	h:         fbx.Hierarchy,
	prefab:    ui.Model_Prefab,
	// Per mesh, per part: the material Unity gives it.
	materials: [][]uf.Ref,
	error:     string,
}

@(private)
Unity_Import :: struct {
	s:            Services,
	src:          ^Unity_Source,
	request:      Unity_Import_Request,
	result:       ^Unity_Import_Result,
	folder:       string,
	asset_folder: string,
	assets_root:  string,
	lock:         sync.Mutex,
	yaml:         map[string]^uf.Yaml_File,
	fbx:          map[string]^Unity_Fbx,
	// Materials by key: a .mat's guid, or "fbx:<guid>:<name>" for a model's own.
	material_keys: [dynamic]string,
	material_of:   map[string]int,
	material_asset: []string,
	jobs:         [dynamic]Model_Job,
	// Humanoid clips to retarget onto the models written.
	links:        [dynamic]Humanoid_Link,
	job_of:       map[string]int,
	job_assets:   map[string]bool,
	// The asset being converted, for the report.
	current:      string,
	// The clip files (.anim) chosen by id: their humanoid clips also go onto
	// every chosen prefab with a human avatar, as Unity plays any humanoid
	// clip on any humanoid. A whole source (--all) leaves them to the
	// Animators that play them: every clip on every humanoid prefab of a
	// game is clips times prefabs (one emote mod's went past 8 GB).
	chosen_clips: [dynamic]string,
	// Terrains by their TerrainData (guid and file id): the s&box terrain,
	// its storage, and its layers' materials, written once the materials are.
	terrains:     [dynamic]Unity_Terrain_Job,
	terrain_of:   map[string]int,
	// Terrain layers to convert, by material key ("layer:<guid>:<index>").
	terrain_layers: map[string]uf.Terrain_Layer,
}

// The destination folder for a source: <Assets>/unity/<source>, or the
// folder given when it is inside a project's Assets.
unity_destination :: proc(s: Services, src: ^Unity_Source, to: string, allocator := context.allocator) -> (folder, asset_folder, assets: string, error: string) {
	return importer_destination(s, to, "unity", ui.safe_name(src.name, context.temp_allocator), allocator)
}

// Project files must exist; a new subfolder inside Assets need not.
@(private)
importer_destination :: proc(s: Services, to, engine, source: string, allocator: runtime.Allocator) -> (folder, asset_folder, assets: string, error: string) {
	context.allocator = allocator
	if to == "" {
		return "", "", "", "Choose where to import: an s&box project, or a folder in its Assets"
	}
	target := s.files.absolute_path(to, context.allocator)
	kind := s.files.kind(target)
	project_file := strings.has_suffix(target, ".sbproj")
	if project_file && kind != .File {
		return "", "", "", fmt.aprintf("%s is not an existing s&box project file", to)
	}
	if project_file || kind == .Directory && len(project_files(s, target)) == 1 {
		project := project_file ? filepath.dir(target) : target
		assets = join({project, "Assets"})
		asset_folder = strings.concatenate({engine, "/", source})
		folder = join({assets, engine, source})
		return
	}
	if kind != .Directory && kind != .Missing {
		return "", "", "", fmt.aprintf("%s is not a folder or an s&box project", to)
	}
	assets = rig_export_assets_root(s, target, context.allocator)
	if assets == "" {
		return "", "", "", fmt.aprintf("%s is not inside an s&box project (no .sbproj in it or a folder above it)", to)
	}
	rel, err := filepath.rel(assets, target, context.temp_allocator)
	if err != nil || strings.has_prefix(rel, "..") {
		return "", "", "", fmt.aprintf("%s is not inside the project's Assets folder (%s)", to, assets)
	}
	asset_folder = rel == "." ? "" : strings.clone(unity_slashes(rel))
	folder = target
	return
}

unity_import :: proc(s: Services, src: ^Unity_Source, request: Unity_Import_Request, progress: ^Progress = nil, allocator := context.allocator) -> (result: Unity_Import_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	result.files = make([dynamic]string)
	result.presets = make([dynamic]string)
	result.unsupported = make([dynamic]Unity_Unsupported)
	result.notes = make([dynamic]string)
	result.errors = make([dynamic]string)
	result.timings = make([dynamic]Unity_Timing)
	folder, asset_folder, _, dest_error := unity_destination(s, src, request.to)
	if dest_error != "" {
		return result, dest_error
	}
	result.folder, result.asset_folder = folder, asset_folder
	im := Unity_Import {
		s            = s,
		src          = src,
		request      = request,
		result       = &result,
		folder       = folder,
		asset_folder = asset_folder,
		assets_root  = unity_assets_root(s, src),
		yaml         = make(map[string]^uf.Yaml_File, 64),
		fbx          = make(map[string]^Unity_Fbx, 64),
		material_keys = make([dynamic]string),
		material_of  = make(map[string]int, 64),
		jobs         = make([dynamic]Model_Job),
		job_of       = make(map[string]int, 64),
		job_assets   = make(map[string]bool, 64),
		terrains     = make([dynamic]Unity_Terrain_Job),
		terrain_of   = make(map[string]int, 4),
		terrain_layers = make(map[string]uf.Terrain_Layer, 8),
	}
	// The assets asked for, prefabs and scenes first (they ask for models).
	chosen := make([dynamic]int, context.temp_allocator)
	for a, i in src.catalog.assets {
		if a.kind not_in importer.IMPORTABLE_KINDS {
			continue
		}
		if len(request.assets) > 0 && !slice.contains(request.assets, a.id) {
			continue
		}
		append(&chosen, i)
	}
	if len(chosen) == 0 {
		return result, "Nothing to import: no model, prefab, scene, material, texture or animation was chosen"
	}
	prefabs := 0
	for i in chosen {
		a := src.catalog.assets[i]
		if len(request.assets) > 0 && a.kind == .Animation && strings.has_suffix(strings.to_lower(a.path, context.temp_allocator), ".anim") {
			append(&im.chosen_clips, a.id)
		}
		if a.kind == .Prefab {
			prefabs += 1
		}
	}
	// Past UNITY_CLIP_PAIRS_MAX clips times prefabs, the chosen clips too
	// are left to the Animators that play them, as with a whole source.
	if pairs := len(im.chosen_clips) * prefabs; pairs > UNITY_CLIP_PAIRS_MAX {
		append(&result.notes, fmt.aprintf("%d clips on %d prefabs would be %d clip retargets (more than %d): each clip goes only on the prefabs whose Animator plays it; choose fewer clips or prefabs to put every clip on every humanoid", len(im.chosen_clips), prefabs, pairs, UNITY_CLIP_PAIRS_MAX))
		clear(&im.chosen_clips)
	}
	order :: proc(k: importer.Asset_Kind) -> int {
		#partial switch k {
		case .Scene:
			return 0
		case .Prefab:
			return 1
		case .Model:
			return 2
		}
		return 3
	}
	context.user_ptr = &src.catalog
	slice.stable_sort_by(chosen[:], proc(a, b: int) -> bool {
		c := (^importer.Catalog)(context.user_ptr)
		return order(c.assets[a].kind) < order(c.assets[b].kind)
	})

	stage := time.tick_now()
	for i in chosen {
		if progress_cancelled(progress) {
			return result, "Cancelled"
		}
		a := src.catalog.assets[i]
		im.current = a.path
		switch a.kind {
		case .Scene, .Prefab:
			import_tree(&im, a)
		case .Model:
			if a.format == "Mesh" {
				request_yaml_mesh(&im, a.id, nil, .None)
			} else if a.format == "FBX" {
				request_fbx_model(&im, a.id)
			} else {
				append(&result.notes, fmt.aprintf("%s: %s models are not read; export it as FBX", a.path, a.format))
			}
		case .Material:
			material_index(&im, a.id)
		case .Texture:
			texture_material(&im, a)
		case .Animation:
			if !slice.contains(im.chosen_clips[:], a.id) {
				append(&result.notes, fmt.aprintf("%s: clips come in with the model that plays them (its prefab's Animator, or the FBX they are in)", a.path))
			}
		case .Audio, .Other:
		}
		progress_step(progress)
	}
	append(&result.timings, Unity_Timing{"prefabs and scenes", time.duration_seconds(time.tick_since(stage))})

	stage = time.tick_now()
	convert_materials(&im, progress)
	append(&result.timings, Unity_Timing{"materials", time.duration_seconds(time.tick_since(stage))})
	stage = time.tick_now()
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}
	write_terrains(&im)
	append(&result.timings, Unity_Timing{"terrains", time.duration_seconds(time.tick_since(stage))})
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}

	stage = time.tick_now()
	write_model_jobs(&im, progress)
	append(&result.timings, Unity_Timing{"models", time.duration_seconds(time.tick_since(stage))})
	stage = time.tick_now()
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}
	retarget_links(&im)
	append(&result.timings, Unity_Timing{"humanoid clips", time.duration_seconds(time.tick_since(stage))})

	if len(result.files) == 0 && len(result.errors) == 0 {
		append(&result.errors, "No Unity assets could be converted. Import animation clips with their prefab, and use FBX for model files.")
	}
	write_report(&im)
	result.seconds = time.duration_seconds(time.tick_since(start))
	return result, ""
}

@(private)
unity_slashes :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
}

// The asset path a source file mirrors to, without its extension:
// <asset folder>/<folders under Assets>/<stem>.
@(private)
mirror_path :: proc(im: ^Unity_Import, file: string) -> string {
	rel, err := filepath.rel(im.assets_root, file, context.temp_allocator)
	if err != nil || strings.has_prefix(rel, "..") {
		rel = filepath.base(file)
	}
	rel = unity_slashes(rel)
	parts := strings.split(rel, "/", context.temp_allocator)
	b := strings.builder_make()
	if im.asset_folder != "" {
		strings.write_string(&b, im.asset_folder)
	}
	for p, i in parts {
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '/')
		}
		stem := i == len(parts) - 1 ? strings.trim_suffix(p, filepath.ext(p)) : p
		strings.write_string(&b, ui.safe_name(stem, context.temp_allocator))
	}
	return strings.to_string(b)
}

// An asset path (relative to Assets) as a file under the project.
@(private)
asset_file :: proc(im: ^Unity_Import, asset: string) -> string {
	rel := asset
	if im.asset_folder != "" && strings.has_prefix(rel, im.asset_folder) {
		rel = strings.trim_prefix(rel[len(im.asset_folder):], "/")
	}
	return join({im.folder, rel})
}

@(private)
write_out :: proc(im: ^Unity_Import, path: string, data: []byte) -> bool {
	if !im.request.dry_run && !write_bytes(im.s, path, data) {
		sync.mutex_lock(&im.lock)
		append(&im.result.errors, fmt.aprintf("cannot write %s", path, allocator = im.src.allocator))
		sync.mutex_unlock(&im.lock)
		return false
	}
	sync.mutex_lock(&im.lock)
	append(&im.result.files, strings.clone(path, im.src.allocator))
	sync.mutex_unlock(&im.lock)
	return true
}

@(private)
note :: proc(im: ^Unity_Import, format: string, args: ..any) {
	sync.mutex_lock(&im.lock)
	append(&im.result.notes, fmt.aprintf(format, ..args, allocator = im.src.allocator))
	sync.mutex_unlock(&im.lock)
}

// ---- reading source files -----------------------------------------------------------------

@(private)
yaml_of :: proc(im: ^Unity_Import, guid: string) -> ^uf.Yaml_File {
	if f, ok := im.yaml[guid]; ok {
		return f
	}
	path, known := im.src.guids[guid]
	if !known {
		im.yaml[guid] = nil
		return nil
	}
	data, read := im.s.files.read_file(path, im.src.allocator)
	if !read {
		im.yaml[guid] = nil
		return nil
	}
	f := new(uf.Yaml_File, im.src.allocator)
	error: string
	// Binary assets (a TerrainData, a project without Force Text) are read
	// by their type trees into the same documents.
	if uf.is_serialized_file(data) {
		f^, error = uf.read_serialized(data, im.src.allocator)
	} else {
		f^, error = uf.read_yaml(string(data), im.src.allocator)
	}
	if error != "" {
		note(im, "%s: %s", path, error)
		im.yaml[guid] = nil
		return nil
	}
	im.yaml[guid] = f
	return f
}

// A model file as Unity imports it, read once; nil when it cannot be.
@(private)
fbx_of :: proc(im: ^Unity_Import, guid: string) -> ^Unity_Fbx {
	if m, ok := im.fbx[guid]; ok {
		return m.error == "" ? m : nil
	}
	m := new(Unity_Fbx, im.src.allocator)
	im.fbx[guid] = m
	m.guid = guid
	path, known := im.src.guids[guid]
	if !known {
		m.error = "not in the source"
		return nil
	}
	m.path = path
	m.name = filepath.stem(path)
	if !strings.equal_fold(filepath.ext(path), ".fbx") {
		m.error = "not an FBX"
		return nil
	}
	m.meta = unity_meta(im.s, im.src, path)
	data, read := im.s.files.read_file(path, im.src.allocator)
	if !read {
		m.error = "cannot be read"
		note(im, "cannot read %s", path)
		return nil
	}
	m.data = data
	h, error := fbx.read_hierarchy(data, im.src.allocator)
	if error != "" {
		m.error = error
		note(im, "%s: %s", path, error)
		return nil
	}
	m.h = h
	m.materials = model_materials(im, m)
	m.prefab = ui.model_prefab(h, m.meta.model, guid, m.name, m.materials, im.src.allocator)
	return m
}

// The materials Unity gives a model's mesh parts: the meta's remaps, then
// a project .mat found by its naming and search rules, else the model's
// own material.
@(private)
model_materials :: proc(im: ^Unity_Import, m: ^Unity_Fbx) -> [][]uf.Ref {
	meta := m.meta.model
	out := make([][]uf.Ref, len(m.h.scene.meshes), im.src.allocator)
	found := make(map[string]uf.Ref, 8, context.temp_allocator)
	for names, mesh in m.h.part_materials {
		out[mesh] = make([]uf.Ref, len(names), im.src.allocator)
		for name, k in names {
			if r, ok := found[name]; ok {
				out[mesh][k] = r
				continue
			}
			r := find_model_material(im, m, meta, name, mesh, k)
			found[name] = r
			out[mesh][k] = r
		}
	}
	return out
}

@(private)
find_model_material :: proc(im: ^Unity_Import, m: ^Unity_Fbx, meta: uf.Model_Meta, name: string, mesh, part: int) -> uf.Ref {
	for r in meta.remaps {
		if r.name == name && r.material.guid != "" {
			return r.material
		}
	}
	own := uf.Ref{ui.model_object_id(meta, uf.CLASS_MATERIAL, name, "Material", name), m.guid, 3}
	if !meta.import_materials {
		return own
	}
	// The name Unity looks for.
	wanted: string
	switch meta.material_name {
	case 0:
		// By the base texture's name.
		texture := ""
		material := m.h.scene.meshes[mesh].parts[part].material
		if material >= 0 && material < len(m.h.scene.materials) {
			t := m.h.scene.materials[material].texture
			if t >= 0 && t < len(m.h.scene.textures) {
				texture = filepath.stem(unity_slashes(m.h.scene.textures[t].path))
			}
		}
		wanted = texture != "" ? texture : name
	case 2:
		wanted = strings.concatenate({m.name, "-", name}, context.temp_allocator)
	case:
		wanted = name
	}
	file := strings.concatenate({wanted, ".mat"}, context.temp_allocator)
	model_folder := filepath.dir(m.path)
	best := ""
	// Local: the model's Materials folder; recursive up: every Materials
	// folder up to Assets; everywhere: any .mat of that name.
	candidate := join({model_folder, "Materials", file}, context.temp_allocator)
	if im.s.files.kind(candidate) == .File {
		best = candidate
	}
	if best == "" && meta.material_search >= 1 {
		for at := filepath.dir(model_folder); strings.has_prefix(at, im.assets_root); at = filepath.dir(at) {
			candidate = join({at, "Materials", file}, context.temp_allocator)
			if im.s.files.kind(candidate) == .File {
				best = candidate
				break
			}
			if at == im.assets_root {
				break
			}
		}
	}
	if best == "" && meta.material_search >= 2 {
		// Everywhere: the nearest of that name.
		shared := -1
		for _, path in im.src.guids {
			if !strings.equal_fold(filepath.base(path), file) {
				continue
			}
			common := 0
			for common < min(len(path), len(m.path)) && path[common] == m.path[common] {
				common += 1
			}
			if common > shared {
				shared, best = common, path
			}
		}
	}
	if best != "" {
		if guid := guid_of_path(im, best); guid != "" {
			return {2100000, guid, 2}
		}
	}
	return own
}

@(private)
guid_of_path :: proc(im: ^Unity_Import, path: string) -> string {
	meta := unity_meta(im.s, im.src, path)
	return meta.guid
}

// ---- materials -------------------------------------------------------------------------------

// A material reference as a key: a .mat's guid, or a model's own material
// ("fbx:<guid>:<name>"); "" for none.
@(private)
material_key :: proc(im: ^Unity_Import, r: uf.Ref) -> string {
	if r.guid == "" || r.file_id == 0 {
		return ""
	}
	path, known := im.src.guids[r.guid]
	if !known {
		return ""
	}
	if strings.equal_fold(filepath.ext(path), ".mat") {
		return r.guid
	}
	if m := fbx_of(im, r.guid); m != nil {
		name, class, found := uf.sub_object_name(m.meta.model, r.file_id)
		if !found || class != uf.CLASS_MATERIAL {
			// Hashed ids: the model's material whose hash matches.
			for names in m.h.part_materials {
				for n in names {
					if ui.hashed_id("Material", n) == r.file_id {
						name, found = n, true
					}
				}
			}
		}
		if found {
			return fmt.aprintf("fbx:%s:%s", r.guid, name, allocator = im.src.allocator)
		}
	}
	return ""
}

// The index of a material by key or guid, registering it.
@(private)
material_index :: proc(im: ^Unity_Import, key: string) -> int {
	if key == "" {
		return -1
	}
	sync.mutex_lock(&im.lock)
	defer sync.mutex_unlock(&im.lock)
	if i, ok := im.material_of[key]; ok {
		return i
	}
	i := len(im.material_keys)
	k := strings.clone(key, im.src.allocator)
	append(&im.material_keys, k)
	im.material_of[k] = i
	return i
}

// A lone texture becomes a material of its own (a texture set).
@(private)
texture_material :: proc(im: ^Unity_Import, a: importer.Asset) {
	material_index(im, fmt.tprintf("tex:%s", a.id))
}

@(private)
convert_materials :: proc(im: ^Unity_Import, progress: ^Progress) {
	n := len(im.material_keys)
	im.material_asset = make([]string, n, im.src.allocator)
	if n == 0 {
		return
	}
	session := Material_Session {
		roots     = {im.assets_root},
		materials = make([dynamic]mat.Material, 0, n),
		models    = make([dynamic]Material_Model),
		embedded  = make(map[string][]byte),
		notes     = make([dynamic]string),
	}
	built := make([]int, n, context.temp_allocator)
	fbx_docs := make(map[string]fbx.Material_Document, 8, context.temp_allocator)
	for key, i in im.material_keys {
		built[i] = -1
		m, ok := build_material(im, key, &session, &fbx_docs)
		if !ok {
			continue
		}
		built[i] = len(session.materials)
		append(&session.materials, m)
	}
	request := Material_Request {
		to      = im.folder,
		options = im.request.options,
		threads = im.request.threads,
		dry_run = im.request.dry_run,
	}
	converted, error := material_convert(im.s, &session, request, progress)
	if error != "" {
		append(&im.result.errors, fmt.aprintf("materials: %s", error))
		return
	}
	for i in 0 ..< n {
		if built[i] >= 0 && built[i] < len(converted.batch.plans) {
			im.material_asset[i] = converted.batch.plans[built[i]].asset
		}
	}
	for f in converted.files {
		append(&im.result.files, f)
		switch strings.to_lower(filepath.ext(f), context.temp_allocator) {
		case ".vmat", ".tmat", ".decal":
			im.result.materials += 1
		case:
			im.result.textures += 1
		}
	}
	for e in converted.errors {
		append(&im.result.errors, e)
	}
	for m in session.materials {
		for nt in m.notes {
			append(&im.result.notes, fmt.aprintf("%s: %s", m.name, nt))
		}
		if m.missing_textures > 0 {
			append(&im.result.notes, fmt.aprintf("%s: %d textures not found (%s)", m.name, m.missing_textures, strings.join(m.missing_links[:], ", ", context.temp_allocator)))
		}
	}
}

@(private)
build_material :: proc(im: ^Unity_Import, key: string, session: ^Material_Session, fbx_docs: ^map[string]fbx.Material_Document) -> (m: mat.Material, ok: bool) {
	switch {
	case strings.has_prefix(key, "tex:"):
		path, known := im.src.guids[key[4:]]
		if !known {
			return
		}
		meta_text, _ := im.s.files.read_file(strings.concatenate({path, ".meta"}, context.temp_allocator), context.temp_allocator)
		t := uf.read_texture_meta(string(meta_text))
		return mat.from_image(path, path, filepath.stem(path), {normal = t.normal_map, flip = t.flip_green, sprite = t.sprite, data = !t.srgb}), true
	case strings.has_prefix(key, "layer:"):
		return terrain_layer_material(im, key)
	case strings.has_prefix(key, "fbx:"):
		rest := key[4:]
		colon := strings.index_byte(rest, ':')
		if colon < 0 {
			return
		}
		guid, name := rest[:colon], rest[colon + 1:]
		model := fbx_of(im, guid)
		if model == nil {
			return
		}
		doc, have := fbx_docs[guid]
		if !have {
			read, error := fbx.read_materials(model.data)
			if error != "" {
				return
			}
			doc = read
			fbx_docs[guid] = doc
		}
		for entry in doc.materials {
			if entry.name != name {
				continue
			}
			Resolve :: struct {
				im:    ^Unity_Import,
				model: string,
				session: ^Material_Session,
			}
			r := Resolve{im, model.path, session}
			m = mat.from_fbx(entry, doc.creator, model.path, proc(data: rawptr, t: fbx.Material_Texture) -> string {
				r := (^Resolve)(data)
				return model_texture(r.im, r.model, t, r.session)
			}, &r)
			m.name = name
			return m, true
		}
		return
	}
	path, known := im.src.guids[key]
	if !known {
		return
	}
	data, read := im.s.files.read_file(path, context.temp_allocator)
	if !read {
		append(&im.result.errors, fmt.aprintf("%s cannot be read", path))
		return
	}
	u, error := uf.read_material(string(data), im.src.allocator)
	if error != "" {
		append(&im.result.errors, fmt.aprintf("%s: %s", path, error))
		return
	}
	m = unity_resolve_material(im.s, im.src, path, u)
	for t in u.textures {
		if t.guid != "" && t.guid not_in im.src.guids {
			m.missing_textures += 1
			append(&m.missing_links, fmt.aprintf("%s: %s", t.name, t.guid))
		}
	}
	return m, true
}

// Browser and export must agree on custom shaders, colour space and a
// normal texture whose importer flips its green channel.
@(private)
unity_resolve_material :: proc(s: Services, src: ^Unity_Source, path: string, u: uf.Material) -> mat.Material {
	shader := uf.builtin_shader_name(u.shader_guid, u.shader_file_id)
	if shader == "" {
		if shader_path, has := src.guids[u.shader_guid]; has {
			if text, got := s.files.read_file(shader_path, context.temp_allocator); got {
				shader = uf.shader_name(string(text))
			}
			if shader == "" {
				shader = filepath.stem(shader_path)
			}
		}
	}
	Resolve :: struct {
		s:   Services,
		src: ^Unity_Source,
	}
	r := Resolve{s, src}
	m := mat.from_unity(u, shader, path, proc(data: rawptr, guid: string) -> mat.Unity_Texture {
		r := (^Resolve)(data)
		asset, found := r.src.guids[guid]
		if !found || !mat.is_image_file(asset) {
			return {}
		}
		meta_text, _ := r.s.files.read_file(strings.concatenate({asset, ".meta"}, context.temp_allocator), context.temp_allocator)
		t := uf.read_texture_meta(string(meta_text))
		return {path = asset, normal = t.normal_map, flip = t.flip_green, srgb = t.srgb}
	}, &r, src.gamma)
	if m.name == "" {
		m.name = filepath.stem(path)
	}
	return m
}

// A model's texture as Unity finds it: the path the file names, else a file
// of that name beside the model, in a Textures folder there or up to Assets.
@(private)
model_texture :: proc(im: ^Unity_Import, model: string, t: fbx.Material_Texture, session: ^Material_Session) -> string {
	folder := filepath.dir(model)
	for ref in ([]string{t.relative, t.absolute}) {
		if ref == "" {
			continue
		}
		slashed := unity_slashes(ref)
		candidate := join({folder, slashed}, context.temp_allocator)
		if im.s.files.kind(candidate) == .File {
			return strings.clone(candidate, im.src.allocator)
		}
		base := filepath.base(slashed)
		for at := folder; strings.has_prefix(at, im.assets_root); at = filepath.dir(at) {
			for sub in ([]string{"", "Textures", "textures"}) {
				candidate = join({at, sub, base}, context.temp_allocator)
				if im.s.files.kind(candidate) == .File {
					return strings.clone(candidate, im.src.allocator)
				}
			}
			if at == im.assets_root {
				break
			}
		}
	}
	if t.content != nil {
		key := fmt.aprintf("embedded:%s#%s", model, filepath.base(unity_slashes(t.relative != "" ? t.relative : t.absolute)), allocator = im.src.allocator)
		session.embedded[key] = t.content
		return key
	}
	return ""
}

// ---- prefabs and scenes -----------------------------------------------------------------------

@(private)
import_tree :: proc(im: ^Unity_Import, a: importer.Asset) {
	file := yaml_of(im, a.id)
	if file == nil {
		append(&im.result.errors, fmt.aprintf("%s cannot be read", a.path))
		return
	}
	loader := ui.Loader {
		data = im,
		procedure = proc(data: rawptr, guid: string) -> ^uf.Yaml_File {
			im := (^Unity_Import)(data)
			path, known := im.src.guids[guid]
			if !known {
				return nil
			}
			if strings.equal_fold(filepath.ext(path), ".fbx") {
				m := fbx_of(im, guid)
				return m != nil ? &m.prefab.file : nil
			}
			return yaml_of(im, guid)
		},
	}
	g, roots := ui.resolve(file, loader, im.src.allocator)
	for n in g.notes {
		append(&im.result.notes, fmt.aprintf("%s: %s", a.path, n))
	}
	models := ui.Models {
		data            = im,
		mesh_model      = tree_mesh_model,
		skinned_model   = tree_skinned_model,
		collision_model = tree_collision_model,
		lod_model       = tree_lod_model,
		terrain         = tree_terrain,
		script_name     = proc(data: rawptr, guid: string) -> string {
			im := (^Unity_Import)(data)
			if path, ok := im.src.guids[guid]; ok {
				return filepath.stem(path)
			}
			return ""
		},
	}
	scene := a.kind == .Scene
	converted := ui.convert(&g, roots, models, {pipeline = im.src.pipeline, scene = scene}, im.src.allocator)
	for u in converted.unsupported {
		append(&im.result.unsupported, Unity_Unsupported{a.path, u.object, u.component})
	}
	im.result.lights += converted.lights
	im.result.colliders += converted.colliders
	im.result.lod_groups += converted.lod_groups
	im.result.terrains += converted.terrains
	base := mirror_path(im, a.file)
	seed := strings.concatenate({im.src.name, ":", a.id}, context.temp_allocator)
	tree := &converted.tree
	if scene {
		scene_environment(im, file, tree, a.path)
		text := importer.write_scene(tree, seed, a.name, context.temp_allocator)
		if write_out(im, asset_file(im, strings.concatenate({base, ".scene"}, context.temp_allocator)), transmute([]byte)text) {
			im.result.scenes += 1
		}
		return
	}
	if len(tree.roots) == 0 {
		append(&im.result.errors, fmt.aprintf("%s holds no GameObject", a.path))
		return
	}
	root := tree.roots[0]
	if len(tree.roots) > 1 {
		// Several roots (an old prefab's leftovers): one root holds them.
		holder := importer.add_object(tree, a.name, -1)
		for r in tree.roots[:len(tree.roots) - 1] {
			tree.objects[r].parent = holder
			append(&tree.objects[holder].children, r)
		}
		root = holder
	}
	// A prefab sits at its own origin.
	tree.objects[root].position = {}
	tree.objects[root].rotation = 1
	text := importer.write_prefab(tree, root, seed, context.temp_allocator)
	if write_out(im, asset_file(im, strings.concatenate({base, ".prefab"}, context.temp_allocator)), transmute([]byte)text) {
		im.result.prefabs += 1
	}
}

// ---- the report -------------------------------------------------------------------------------

@(private)
write_report :: proc(im: ^Unity_Import) {
	r := im.result
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "Unity import of %s (%s)", im.src.path, UNITY_SOURCE_NAMES[im.src.kind])
	fmt.sbprintfln(&b, "into %s", im.folder)
	fmt.sbprintfln(&b, "")
	fmt.sbprintfln(&b, "%d models, %d prefabs, %d scenes, %d materials, %d textures, %d animations", r.models, r.prefabs, r.scenes, r.materials, r.textures, r.animations)
	fmt.sbprintfln(&b, "%d LOD groups, %d colliders, %d lights, %d terrains", r.lod_groups, r.colliders, r.lights, r.terrains)
	if len(r.presets) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Retargeter presets saved from humanoid avatars:")
		for p in r.presets {
			fmt.sbprintfln(&b, "  %s", p)
		}
	}
	if len(r.unsupported) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Components with no s&box counterpart (left out):")
		// Counted per component, then where each is.
		counts := make(map[string]int, 16, context.temp_allocator)
		for u in r.unsupported {
			counts[u.component] += 1
		}
		names := make([dynamic]string, context.temp_allocator)
		for name in counts {
			append(&names, name)
		}
		slice.sort(names[:])
		for name in names {
			fmt.sbprintfln(&b, "  %s: %d", name, counts[name])
		}
		fmt.sbprintfln(&b, "")
		for u in r.unsupported {
			fmt.sbprintfln(&b, "  %s  %s  %s", u.asset, u.object, u.component)
		}
	}
	if len(r.notes) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Notes:")
		for n in r.notes {
			fmt.sbprintfln(&b, "  %s", n)
		}
	}
	if len(r.errors) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Errors:")
		for e in r.errors {
			fmt.sbprintfln(&b, "  %s", e)
		}
	}
	path := join({im.folder, "unity_import_report.txt"}, im.src.allocator)
	if write_out(im, path, transmute([]byte)strings.to_string(b)) {
		r.report = path
	}
}

// Threads for the model pass.
@(private)
import_threads :: proc(im: ^Unity_Import, jobs: int) -> int {
	t := im.request.threads
	if t <= 0 {
		t = im.s.system.threads != nil ? im.s.system.threads() : 4
	}
	return clamp(t, 1, max(1, min(16, jobs)))
}

@(private)
run_parallel :: proc(im: ^Unity_Import, count: int, work: proc(im: ^Unity_Import, index: int), progress: ^Progress) {
	Pool :: struct {
		im:       ^Unity_Import,
		next:     int,
		count:    int,
		work:     proc(im: ^Unity_Import, index: int),
		progress: ^Progress,
	}
	pool := Pool{im, 0, count, work, progress}
	worker :: proc(p: ^Pool) {
		// A single worker runs on the caller's thread; don't free its
		// arguments or the caller's other temporary storage between jobs.
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil {
			sync.mutex_lock(&p.im.lock)
			append(&p.im.result.errors, "Out of memory while importing Unity models")
			sync.mutex_unlock(&p.im.lock)
			return
		}
		defer virtual.arena_destroy(&scratch)
		context.temp_allocator = virtual.arena_allocator(&scratch)
		for {
			if progress_cancelled(p.progress) {
				return
			}
			i := sync.atomic_add(&p.next, 1)
			if i >= p.count {
				return
			}
			p.work(p.im, i)
			virtual.arena_free_all(&scratch)
			progress_step(p.progress)
		}
	}
	if count == 0 {
		return
	}
	n := import_threads(im, count)
	if n <= 1 {
		worker(&pool)
		return
	}
	threads := make([]^thread.Thread, n, context.temp_allocator)
	for &t in threads {
		t = thread.create_and_start_with_poly_data(&pool, worker, runtime.default_context())
	}
	for t in threads {
		thread.join(t)
		thread.destroy(t)
	}
}

@(private)
unused_import_keep :: proc() {
	_ = domain.Role.Hips
}
