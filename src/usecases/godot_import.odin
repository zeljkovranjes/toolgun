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
import gi "../domain/godotimport"
import "../domain/importer"
import mat "../domain/material"
import gd "../formats/godot"
import "../formats/gltf"
import "../formats/texture"

// Importing from a Godot source into an s&box project: the chosen scenes
// (as .scene) and other packed scenes (as .prefab), models, meshes and
// materials, written under Assets/godot/<source>/ mirroring the source's
// folders. Three passes: scenes are instanced and converted, registering
// the models and materials they need (a moving model is put together
// then); the materials are converted (the Material converter's batch,
// textures decoded in parallel); then the models are written in parallel.

Godot_Import_Request :: struct {
	// An s&box project (its folder or .sbproj) or a folder in its Assets.
	to:      string,
	// Asset ids (res:// paths) to import; empty imports every importable one.
	assets:  []string,
	options: mat.Options,
	// Saves each humanoid skeleton as a Retargeter preset (godot_<model>).
	presets: bool,
	threads: int,
	dry_run: bool,
}

Godot_Unsupported :: struct {
	asset:     string,
	object:    string,
	component: string,
}

Godot_Import_Result :: struct {
	folder:       string,
	asset_folder: string,
	files:        [dynamic]string,
	models:       int,
	prefabs:      int,
	scenes:       int,
	materials:    int,
	textures:     int,
	animations:   int,
	colliders:    int,
	lights:       int,
	presets:      [dynamic]string,
	unsupported:  [dynamic]Godot_Unsupported,
	notes:        [dynamic]string,
	errors:       [dynamic]string,
	report:       string,
	timings:      [dynamic]Godot_Timing,
	seconds:      f64,
}

// A material to convert: a Godot material resource, a model file's own
// (glTF) material, or a lone texture.
@(private)
Godot_Material_Kind :: enum u8 {
	Resource,
	Source,
	Texture,
}

@(private)
Godot_Material :: struct {
	kind:  Godot_Material_Kind,
	res:   gi.Res,
	// Source: the model file and its material's index; Texture: the image.
	path:  string,
	index: int,
	name:  string,
}

@(private)
Godot_Import :: struct {
	s:              Services,
	src:            ^Godot_Source,
	request:        Godot_Import_Request,
	result:         ^Godot_Import_Result,
	folder:         string,
	asset_folder:   string,
	lock:           sync.Mutex,
	loader_data:    Godot_Loader_Data,
	loader:         gi.Loader,
	material_keys:  [dynamic]string,
	material_list:  [dynamic]Godot_Material,
	material_of:    map[string]int,
	material_asset: []string,
	jobs:           [dynamic]Godot_Job,
	job_of:         map[string]int,
	current:        string,
	// The res:// path of the scene being converted.
	current_id:     string,
	// The model paths jobs took, so two keys never share one.
	job_assets:     map[string]bool,
	session:        ^Material_Session,
}

// The destination folder: <Assets>/godot/<source>, or the folder given
// when it is inside a project's Assets.
godot_destination :: proc(s: Services, src: ^Godot_Source, to: string, allocator := context.allocator) -> (folder, asset_folder: string, error: string) {
	folder, asset_folder, _, error = importer_destination(s, to, "godot", gi.safe_name(src.name, context.temp_allocator), allocator)
	return
}

godot_import :: proc(s: Services, src: ^Godot_Source, request: Godot_Import_Request, progress: ^Progress = nil, allocator := context.allocator) -> (result: Godot_Import_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	result.files = make([dynamic]string)
	result.presets = make([dynamic]string)
	result.unsupported = make([dynamic]Godot_Unsupported)
	result.notes = make([dynamic]string)
	result.errors = make([dynamic]string)
	result.timings = make([dynamic]Godot_Timing)
	folder, asset_folder, dest_error := godot_destination(s, src, request.to)
	if dest_error != "" {
		return result, dest_error
	}
	result.folder, result.asset_folder = folder, asset_folder
	im := new(Godot_Import)
	im^ = {
		s             = s,
		src           = src,
		request       = request,
		result        = &result,
		folder        = folder,
		asset_folder  = asset_folder,
		material_keys = make([dynamic]string),
		material_list = make([dynamic]Godot_Material),
		material_of   = make(map[string]int, 64),
		jobs          = make([dynamic]Godot_Job),
		job_of        = make(map[string]int, 64),
		job_assets    = make(map[string]bool, 64),
	}
	im.loader_data = {s, src}
	im.loader = godot_loader(&im.loader_data)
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
		return result, "Nothing to import: no scene, model, material or texture was chosen"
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
		im.current, im.current_id = a.path, a.id
		#partial switch a.kind {
		case .Scene, .Prefab:
			import_godot_tree(im, a)
		case .Model:
			if gi.is_model_path(a.id) {
				request_whole_model(im, a.id)
			} else if f := godot_file(s, src, a.id); f != nil {
				request_mesh_model(im, {f, -1}, nil)
			} else {
				append(&result.errors, fmt.aprintf("%s cannot be read", a.path))
			}
		case .Material:
			if f := godot_file(s, src, a.id); f != nil {
				godot_material_index(im, {f, -1})
			} else {
				append(&result.errors, fmt.aprintf("%s cannot be read", a.path))
			}
		case .Texture:
			material_entry(im, strings.concatenate({"tex:", a.id}), {kind = .Texture, path = a.id, name = a.name})
		case .Animation:
			append(&result.notes, fmt.aprintf("%s: clips come in with the model that plays them", a.path))
		}
		progress_step(progress)
	}
	append(&result.timings, Godot_Timing{"scenes", time.duration_seconds(time.tick_since(stage))})

	stage = time.tick_now()
	convert_godot_materials(im, progress)
	append(&result.timings, Godot_Timing{"materials", time.duration_seconds(time.tick_since(stage))})
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}

	stage = time.tick_now()
	write_godot_jobs(im, progress)
	append(&result.timings, Godot_Timing{"models", time.duration_seconds(time.tick_since(stage))})
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}
	sync.mutex_lock(&src.lock)
	append(&result.notes, ..src.notes[:])
	sync.mutex_unlock(&src.lock)
	if len(result.files) == 0 && len(result.errors) == 0 {
		append(&result.errors, "No Godot assets could be converted. Choose a 3D scene, model, material or texture; clips need the model that plays them.")
	}
	write_godot_report(im)
	result.seconds = time.duration_seconds(time.tick_since(start))
	return result, ""
}

// The asset path a res:// path mirrors to, without its extension.
@(private)
godot_mirror :: proc(im: ^Godot_Import, res: string) -> string {
	rel := strings.trim_prefix(res, "res://")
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
		strings.write_string(&b, gi.safe_name(stem, context.temp_allocator))
	}
	return strings.to_string(b)
}

// An asset path as a file under the project.
@(private)
godot_asset_file :: proc(im: ^Godot_Import, asset: string) -> string {
	rel := asset
	if im.asset_folder != "" && strings.has_prefix(rel, im.asset_folder) {
		rel = strings.trim_prefix(rel[len(im.asset_folder):], "/")
	}
	return join({im.folder, rel})
}

@(private)
godot_write :: proc(im: ^Godot_Import, path: string, data: []byte) -> bool {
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
godot_note :: proc(im: ^Godot_Import, format: string, args: ..any) {
	sync.mutex_lock(&im.lock)
	append(&im.result.notes, fmt.aprintf(format, ..args, allocator = im.src.allocator))
	sync.mutex_unlock(&im.lock)
}

// ---- scenes ----------------------------------------------------------------------------------

@(private)
import_godot_tree :: proc(im: ^Godot_Import, a: importer.Asset) {
	file := godot_file(im.s, im.src, a.id)
	if file == nil {
		append(&im.result.errors, fmt.aprintf("%s cannot be read", a.path))
		return
	}
	tree, root := gi.instance_scene(im.loader, file, im.src.allocator)
	for n in tree.notes {
		append(&im.result.notes, n)
	}
	if root < 0 {
		append(&im.result.errors, fmt.aprintf("%s holds no node", a.path))
		return
	}
	models := gi.Models {
		data       = im,
		model_file = proc(data: rawptr, path: string) -> (string, bool, string) {
			im := (^Godot_Import)(data)
			return request_whole_model(im, path)
		},
		mesh = proc(data: rawptr, mesh: gi.Res, materials: []gi.Material_Ref) -> string {
			im := (^Godot_Import)(data)
			return request_mesh_model(im, mesh, materials)
		},
		shape = proc(data: rawptr, shape: gi.Res) -> string {
			im := (^Godot_Import)(data)
			return request_shape_model(im, shape)
		},
		grid = proc(data: rawptr, t: ^gi.Tree, node: int) -> string {
			im := (^Godot_Import)(data)
			return request_grid_model(im, t, node)
		},
		rig = proc(data: rawptr, t: ^gi.Tree, node: int) -> (string, string) {
			im := (^Godot_Import)(data)
			return request_rig_model(im, t, node)
		},
	}
	scene := a.kind == .Scene
	converted := gi.convert(im.loader, &tree, root, models, {scene = scene, physical_light = im.src.physical_light}, im.src.allocator)
	for u in converted.unsupported {
		append(&im.result.unsupported, Godot_Unsupported{a.path, u.object, u.component})
	}
	for n in converted.notes {
		append(&im.result.notes, fmt.aprintf("%s: %s", a.path, n))
	}
	im.result.lights += converted.lights
	im.result.colliders += converted.colliders
	base := godot_mirror(im, a.id)
	seed := strings.concatenate({im.src.name, ":", a.id}, context.temp_allocator)
	t := &converted.tree
	if len(t.roots) == 0 {
		append(&im.result.notes, fmt.aprintf("%s holds no 3D node (a 2D or UI scene), left out", a.path))
		return
	}
	if scene {
		text := importer.write_scene(t, seed, a.name, context.temp_allocator)
		if godot_write(im, godot_asset_file(im, strings.concatenate({base, ".scene"}, context.temp_allocator)), transmute([]byte)text) {
			im.result.scenes += 1
		}
		return
	}
	root_object := t.roots[0]
	// A prefab sits at its own origin.
	t.objects[root_object].position = {}
	t.objects[root_object].rotation = 1
	text := importer.write_prefab(t, root_object, seed, context.temp_allocator)
	if godot_write(im, godot_asset_file(im, strings.concatenate({base, ".prefab"}, context.temp_allocator)), transmute([]byte)text) {
		im.result.prefabs += 1
	}
}

// ---- materials -------------------------------------------------------------------------------

@(private)
material_entry :: proc(im: ^Godot_Import, key: string, m: Godot_Material) -> int {
	sync.mutex_lock(&im.lock)
	defer sync.mutex_unlock(&im.lock)
	if i, ok := im.material_of[key]; ok {
		return i
	}
	i := len(im.material_keys)
	k := strings.clone(key, im.src.allocator)
	append(&im.material_keys, k)
	append(&im.material_list, m)
	im.material_of[k] = i
	return i
}

// A Godot material resource, registered for conversion.
@(private)
godot_material_index :: proc(im: ^Godot_Import, r: gi.Res) -> int {
	res := gi.res_resource(r)
	name := gd.text_of(res.props, "resource_name")
	if name == "" {
		name = r.index < 0 ? filepath.stem(r.file.path) : fmt.tprintf("%s_%s", filepath.stem(r.file.path), res.id)
	}
	return material_entry(im, strings.concatenate({"res:", gi.res_key(r, context.temp_allocator)}, context.temp_allocator), {kind = .Resource, res = r, name = strings.clone(name, im.src.allocator)})
}

// The file the Material converter reads for a texture value: the image
// file Godot imported (when the project has it), else what Godot imported
// it as (a .ctex or .stex), else an image built into a resource.
@(private)
godot_texture_file :: proc(im: ^Godot_Import, file: ^gi.File, v: gd.Value) -> string {
	#partial switch v.kind {
	case .Ext, .Resource_Path:
		res := gi.ext_path(file, v)
		if res == "" {
			return ""
		}
		disk := godot_disk_path(im.src, res, context.temp_allocator)
		if im.s.files.kind(disk) == .File && texture_readable(disk) {
			return strings.clone(disk)
		}
		imported := godot_disk_path(im.src, godot_read_path(im.src, res), context.temp_allocator)
		// A texture resource wraps an image; it isn't an image itself.
		switch strings.to_lower(filepath.ext(imported), context.temp_allocator) {
		case ".tres", ".res":
			if f := godot_file(im.s, im.src, res); f != nil {
				return texture_resource_file(im, gi.Res{f, -1})
			}
		case:
			if im.s.files.kind(imported) == .File {
				return strings.clone(imported)
			}
		}
	case .Sub:
		if i := gd.find_sub(&file.doc, v.s); i >= 0 {
			return texture_resource_file(im, gi.Res{file, i})
		}
	}
	return ""
}

@(private)
texture_readable :: proc(path: string) -> bool {
	switch strings.to_lower(filepath.ext(path), context.temp_allocator) {
	case ".png", ".jpg", ".jpeg", ".tga", ".bmp", ".webp", ".psd", ".tif", ".tiff", ".dds":
		return true
	}
	return false
}

// A texture resource's image: CompressedTexture2D's load_path, an
// ImageTexture's built-in Image (RGBA8 or RGB8, saved as PNG).
@(private = "file")
texture_resource_file :: proc(im: ^Godot_Import, r: gi.Res) -> string {
	res := gi.res_resource(r)
	if p := gd.text_of(res.props, "load_path"); p != "" {
		path := gi.resolve_path(r.file, p, context.temp_allocator)
		disk := godot_disk_path(im.src, godot_read_path(im.src, path))
		return im.s.files.kind(disk) == .File ? disk : ""
	}
	key := strings.concatenate({"embedded:", gi.res_key(r, context.temp_allocator), ".png"})
	if key in im.session.embedded {
		return key
	}
	image_value, has := gd.get(res.props, "image")
	if !has {
		return ""
	}
	ir, ok := gi.resolve(im.loader, r.file, image_value)
	if !ok {
		return ""
	}
	data, has_data := gd.get(gi.res_resource(ir).props, "data")
	if !has_data {
		return ""
	}
	width, _ := gd.dict_get(data, "width")
	height, _ := gd.dict_get(data, "height")
	format, _ := gd.dict_get(data, "format")
	pixels, _ := gd.dict_get(data, "data")
	w, h := int(gd.as_int(width)), int(gd.as_int(height))
	channels := 0
	switch gd.as_text(format) {
	case "RGBA8":
		channels = 4
	case "RGB8":
		channels = 3
	}
	if channels == 0 || w <= 0 || h <= 0 || w > len(pixels.bytes) / channels / h {
		return ""
	}
	rgba := make([]u8, w * h * 4, context.temp_allocator)
	for k in 0 ..< w * h {
		for c in 0 ..< 4 {
			rgba[k * 4 + c] = c < channels ? pixels.bytes[k * channels + c] : 255
		}
	}
	if im.session.embedded == nil {
		im.session.embedded = make(map[string][]byte)
	}
	im.session.embedded[key] = texture.encode_png({width = w, height = h, pixels = rgba}, allocator = context.allocator)
	return key
}

@(private)
godot_texture_resolver :: proc(im: ^Godot_Import) -> gi.Texture_Resolver {
	return {
		data = im,
		procedure = proc(data: rawptr, file: ^gi.File, v: gd.Value) -> string {
			return godot_texture_file((^Godot_Import)(data), file, v)
		},
	}
}

@(private)
convert_godot_materials :: proc(im: ^Godot_Import, progress: ^Progress) {
	n := len(im.material_keys)
	im.material_asset = make([]string, n, im.src.allocator)
	if n == 0 {
		return
	}
	session := Material_Session {
		roots     = {im.src.root},
		materials = make([dynamic]mat.Material, 0, n),
		models    = make([dynamic]Material_Model),
		embedded  = make(map[string][]byte),
		notes     = make([dynamic]string),
	}
	im.session = &session
	built := make([]int, n, context.temp_allocator)
	resolver := godot_texture_resolver(im)
	for entry, i in im.material_list {
		built[i] = -1
		m: mat.Material
		switch entry.kind {
		case .Resource:
			m = gi.from_godot(entry.res, entry.name, resolver)
			// The converter mirrors disk paths relative to the project root,
			// not Godot's res:// identifiers.
			m.source = godot_disk_path(im.src, entry.res.file.path)
		case .Source:
			sm := godot_source_model(im.s, im.src, entry.path)
			if sm.error != "" || entry.index < 0 || entry.index >= len(sm.materials.materials) {
				continue
			}
			Resolve :: struct {
				im:    ^Godot_Import,
				model: string,
				file:  ^gltf.Material_File,
			}
			r := Resolve{im, godot_disk_path(im.src, entry.path), &sm.materials}
			m = mat.from_gltf(sm.materials.materials[entry.index], r.model, proc(data: rawptr, t: gltf.Texture_Info) -> string {
				r := (^Resolve)(data)
				if t.embedded >= 0 && t.embedded < len(r.file.images) {
					key := fmt.aprintf("embedded:%s#%s", r.model, r.file.images[t.embedded].name, allocator = r.im.src.allocator)
					r.im.session.embedded[key] = r.file.images[t.embedded].data
					return key
				}
				if t.uri == "" {
					return ""
				}
				return join({filepath.dir(r.model), t.uri}, r.im.src.allocator)
			}, &r)
			if m.name == "" {
				m.name = entry.name
			}
		case .Texture:
			path := godot_texture_file(im, nil, gd.Value{kind = .Resource_Path, s = entry.path})
			if path == "" {
				append(&im.result.errors, fmt.aprintf("%s: no readable texture", entry.path))
				continue
			}
			set := mat.Texture_Set {
				name   = entry.name,
				folder = filepath.dir(path),
			}
			set.files = make([dynamic]mat.Set_File)
			append(&set.files, mat.Set_File{path = path, role = .Color})
			// Its file sits in .godot/imported in a pack: the material goes
			// where the texture's res:// path is.
			m = mat.from_set(set, godot_disk_path(im.src, entry.path, im.src.allocator))
			m.name = entry.name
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

// ---- the report -------------------------------------------------------------------------------

@(private)
write_godot_report :: proc(im: ^Godot_Import) {
	r := im.result
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "Godot import of %s (%s, Godot %d%s%s)", im.src.path, GODOT_SOURCE_NAMES[im.src.kind], im.src.major, im.src.version != "" ? ", " : "", im.src.version)
	fmt.sbprintfln(&b, "into %s", im.folder)
	fmt.sbprintfln(&b, "")
	fmt.sbprintfln(&b, "%d models, %d prefabs, %d scenes, %d materials, %d textures, %d animations", r.models, r.prefabs, r.scenes, r.materials, r.textures, r.animations)
	fmt.sbprintfln(&b, "%d colliders, %d lights", r.colliders, r.lights)
	if len(r.presets) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Retargeter presets saved from humanoid skeletons:")
		for p in r.presets {
			fmt.sbprintfln(&b, "  %s", p)
		}
	}
	if len(r.unsupported) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Nodes and scripts with no s&box counterpart (left out):")
		counts := make(map[string]int, 16, context.temp_allocator)
		for u in r.unsupported {
			counts[unsupported_kind(u.component)] += 1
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
		// A scene instanced many times says the same once.
		said := make(map[string]bool, len(r.notes), context.temp_allocator)
		for n in r.notes {
			if n not_in said {
				said[n] = true
				fmt.sbprintfln(&b, "  %s", n)
			}
		}
	}
	if len(r.errors) > 0 {
		fmt.sbprintfln(&b, "")
		fmt.sbprintfln(&b, "Errors:")
		for e in r.errors {
			fmt.sbprintfln(&b, "  %s", e)
		}
	}
	path := join({im.folder, "godot_import_report.txt"}, im.src.allocator)
	if godot_write(im, path, transmute([]byte)strings.to_string(b)) {
		r.report = path
	}
}

// What a left-out entry counts as: "GDScript", "C# script", a node type.
unsupported_kind :: proc(component: string) -> string {
	switch {
	case strings.has_prefix(component, "GDScript "):
		return "GDScript"
	case strings.has_prefix(component, "C# script "):
		return "C# script"
	}
	if space := strings.index_byte(component, ' '); space > 0 {
		return component[:space]
	}
	return component
}

// ---- running jobs in parallel ---------------------------------------------------------------

// What one model job may hold at once (a tps-demo level's meshes, its DMX
// and collision): tps-demo peaked at 2.1 GB on 16 threads.
GODOT_MODEL_BYTES :: 256 << 20

// The threads a stage runs on: the request's, else the machine's, as many
// as the memory free now holds at GODOT_MODEL_BYTES each; never more than
// its jobs.
@(private)
godot_threads :: proc(im: ^Godot_Import, jobs: int) -> int {
	t := im.request.threads
	if t <= 0 {
		t = im.s.system.threads != nil ? im.s.system.threads() : 4
		available := im.s.system.available_memory != nil ? im.s.system.available_memory() : 0
		t = domain.memory_threads(t, available, GODOT_MODEL_BYTES)
	}
	return clamp(t, 1, max(1, min(16, jobs)))
}

@(private)
godot_parallel :: proc(im: ^Godot_Import, count: int, work: proc(im: ^Godot_Import, index: int), progress: ^Progress) {
	Pool :: struct {
		im:       ^Godot_Import,
		next:     int,
		count:    int,
		work:     proc(im: ^Godot_Import, index: int),
		progress: ^Progress,
	}
	pool := Pool{im, 0, count, work, progress}
	// Each worker's temporary memory is its own arena, emptied after each
	// job: the calling thread's (one worker runs on it) keeps its contents.
	worker :: proc(p: ^Pool) {
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil {
			sync.mutex_lock(&p.im.lock)
			append(&p.im.result.errors, "Out of memory while importing Godot models")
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
	n := godot_threads(im, count)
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
