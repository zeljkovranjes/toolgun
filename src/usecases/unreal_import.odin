package usecases

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain"
import "../domain/importer"
import mat "../domain/material"
import ue "../domain/unrealimport"
import "../formats/dmx"
import "../formats/model"
import "../formats/texture"
import "../formats/unreal"
import "../formats/vmdl"

// Importing from an Unreal source into an s&box project: the chosen
// meshes (with their materials, levels of detail and collision), materials
// and textures, written under Assets/unreal/<source>/ mirroring the
// source's package folders. The helper writes the assets and what they use
// into the cache; materials are built (an editor material's graph baked
// into textures) and converted by the Material converter's batch; then the
// models are written in parallel, their slots remapped to the converted
// materials.

Unreal_Import_Request :: struct {
	// An s&box project (its folder or .sbproj) or a folder in its Assets.
	to:      string,
	// Package paths to import; empty imports every importable one.
	assets:  []string,
	options: mat.Options,
	threads: int,
	dry_run: bool,
}

Unreal_Import_Result :: struct {
	folder:       string,
	asset_folder: string,
	files:        [dynamic]string,
	models:       int,
	materials:    int,
	textures:     int,
	animations:   int,
	scenes:       int,
	lod_groups:   int,
	colliders:    int,
	notes:        [dynamic]string,
	errors:       [dynamic]string,
	report:       string,
	timings:      [dynamic]Unity_Timing,
	seconds:      f64,
}

@(private)
Unreal_Model_Job :: struct {
	// The mesh's package path, and the vmdl's asset path without extension.
	path:  string,
	asset: string,
	// Animation sequences it plays (package paths).
	anims: [dynamic]string,
	written: bool,
	error: string,
}

@(private)
Unreal_Import :: struct {
	s:              Services,
	src:            ^Unreal_Source,
	request:        Unreal_Import_Request,
	result:         ^Unreal_Import_Result,
	folder:         string,
	asset_folder:   string,
	// The helper's output folder.
	out:            string,
	lock:           sync.Mutex,
	// What the helper wrote, by package path.
	written:        map[string]unreal.Report_Line,
	// Materials by package path ("tex:<path>" for a lone texture), and the
	// converted .vmat of each.
	material_keys:  [dynamic]string,
	material_of:    map[string]int,
	material_asset: []string,
	// Materials that draw nothing (translucent, clear everywhere), by index.
	material_clear: []bool,
	jobs:           [dynamic]Unreal_Model_Job,
	// Levels to write as scenes (package paths), and the materials their
	// landscapes use, converted as terrain materials.
	levels:         [dynamic]string,
	terrain:        map[string]bool,
	// Materials a mesh's slot uses: a decal material among them (a mesh
	// decal, drawn on the mesh's own faces) is written as a .vmat.
	on_mesh:        map[string]bool,
	// A step for each asset read, material built and model written.
	progress:       ^Progress,
	allocator:      runtime.Allocator,
}

// The destination folder: <Assets>/unreal/<source>, or the folder given when
// it is inside a project's Assets.
unreal_destination :: proc(s: Services, src: ^Unreal_Source, to: string, allocator := context.allocator) -> (folder, asset_folder: string, error: string) {
	folder, asset_folder, _, error = importer_destination(s, to, "unreal", unreal_slug(src.name, context.temp_allocator), allocator)
	return
}

unreal_import :: proc(s: Services, src: ^Unreal_Source, request: Unreal_Import_Request, on_line := Line_Handler{}, progress: ^Progress = nil, allocator := context.allocator) -> (result: Unreal_Import_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	result.files = make([dynamic]string)
	result.notes = make([dynamic]string)
	result.errors = make([dynamic]string)
	result.timings = make([dynamic]Unity_Timing)
	folder, asset_folder, dest_error := unreal_destination(s, src, request.to)
	if dest_error != "" {
		return result, dest_error
	}
	result.folder, result.asset_folder = folder, asset_folder
	im := Unreal_Import {
		s             = s,
		src           = src,
		request       = request,
		result        = &result,
		folder        = folder,
		asset_folder  = asset_folder,
		out           = join({src.cache, "export"}),
		written       = make(map[string]unreal.Report_Line, 64),
		material_keys = make([dynamic]string),
		material_of   = make(map[string]int, 64),
		jobs          = make([dynamic]Unreal_Model_Job),
		levels        = make([dynamic]string),
		terrain       = make(map[string]bool),
		on_mesh       = make(map[string]bool),
		progress      = progress,
		allocator     = allocator,
	}
	chosen := make([dynamic]string, context.temp_allocator)
	for a in src.catalog.assets {
		asked := len(request.assets) > 0 && slice.contains(request.assets, a.id)
		if len(request.assets) > 0 && !asked {
			continue
		}
		if a.kind not_in importer.IMPORTABLE_KINDS {
			// Asked for by name: said, not skipped silently.
			if asked {
				append(&result.notes, fmt.aprintf("%s: a %s is not imported", a.id, a.format))
			}
			continue
		}
		append(&chosen, a.id)
	}
	if len(chosen) == 0 {
		return result, "Nothing to import: no mesh, material, texture, animation or level was chosen"
	}

	// The helper writes them and what they use.
	stage := time.tick_now()
	h, helper_error := unreal_helper(s)
	if helper_error != "" {
		return result, helper_error
	}
	if !s.files.make_directory(im.out) {
		return result, fmt.aprintf("cannot make %s", im.out)
	}
	list := join({src.cache, "export.txt"})
	if !s.files.write_file(list, transmute([]byte)strings.join(chosen[:], "\n", context.temp_allocator)) {
		return result, fmt.aprintf("cannot write %s", list)
	}
	command := unreal_command(h, "export", src.path, src.options, im.out, unreal_tool_folder(s))
	append(&command, "--assets", list)
	// The reader's threads each hold a package and what it decodes.
	append(&command, "--threads", fmt.tprint(unreal_threads(&im, UNREAL_READER_BYTES)))
	Lines :: struct {
		im:      ^Unreal_Import,
		forward: Line_Handler,
	}
	lines := Lines{&im, on_line}
	reader := Line_Handler {
		data = &lines,
		procedure = proc(data: rawptr, line: string) {
			l := (^Lines)(data)
			if r, ok := unreal.read_report_line(line, l.im.allocator); ok {
				l.im.written[r.path] = r
				progress_step(l.im.progress)
				return
			}
			if l.forward.procedure != nil {
				l.forward.procedure(l.forward.data, line)
			}
		},
	}
	if run_error := unreal_run(s, command[:], reader, progress); run_error != "" {
		// When every asset failed the helper exits nonzero, but its JSON
		// lines still say which asset failed and why.
		if !progress_cancelled(progress) {
			for path in chosen {
				if r, ok := im.written[path]; ok && r.error != "" {
					return result, fmt.aprintf("%s: %s (%s)", path, r.error, run_error)
				}
			}
		}
		return result, run_error
	}
	append(&result.timings, Unity_Timing{"reading (helper)", time.duration_seconds(time.tick_since(stage))})
	for path in chosen {
		r, ok := im.written[path]
		if !ok {
			append(&result.errors, fmt.aprintf("%s: the reader wrote nothing for it", path))
			continue
		}
		if r.error != "" {
			append(&result.errors, fmt.aprintf("%s: %s", path, r.error))
		}
	}
	for _, r in im.written {
		if !r.asked && r.error != "" {
			append(&result.notes, fmt.aprintf("%s: dependency could not be read: %s", r.path, r.error))
		}
		for w in r.warnings {
			append(&result.notes, fmt.aprintf("%s: %s", r.path, w))
		}
	}

	// What each chosen asset asks for.
	for path in chosen {
		r, ok := im.written[path]
		if !ok || r.error != "" {
			continue
		}
		switch r.class {
		case "StaticMesh", "SkeletalMesh":
			unreal_request_model(&im, path)
		case "Material", "MaterialInstanceConstant":
			unreal_material_index(&im, path)
		case "Texture2D":
			unreal_material_index(&im, strings.concatenate({"tex:", path}, context.temp_allocator))
		case "AnimSequence":
			// It goes onto the skeleton's preview mesh, written with it, else
			// onto a skeletal mesh written in this import on the same
			// skeleton (the first by path).
			mesh := ""
			for u in r.uses {
				if w, has := im.written[u]; has && w.class == "SkeletalMesh" && w.error == "" {
					mesh = u
				}
			}
			if mesh == "" {
				for p, w in im.written {
					if w.class != "SkeletalMesh" || w.error != "" || mesh != "" && p >= mesh {
						continue
					}
					for u in r.uses {
						if slice.contains(w.uses, u) {
							mesh = p
							break
						}
					}
				}
				if mesh != "" {
					append(&result.notes, fmt.aprintf("%s: its skeleton names no preview mesh; it plays on %s, imported with it on the same skeleton", path, mesh))
				}
			}
			if mesh == "" {
				append(&result.errors, fmt.aprintf("%s: no skeletal mesh to play it on (its skeleton names no preview mesh; import a skeletal mesh on its skeleton with it)", path))
				continue
			}
			job := unreal_request_model(&im, mesh)
			append(&job.anims, strings.clone(path, allocator))
		case "World":
			unreal_request_level(&im, path)
		case:
			append(&result.notes, fmt.aprintf("%s: %s is not imported yet", path, r.class))
		}
	}

	stage = time.tick_now()
	unreal_convert_materials(&im)
	append(&result.timings, Unity_Timing{"materials", time.duration_seconds(time.tick_since(stage))})
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}

	stage = time.tick_now()
	unreal_write_models(&im)
	append(&result.timings, Unity_Timing{"models", time.duration_seconds(time.tick_since(stage))})

	stage = time.tick_now()
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}
	unreal_write_levels(&im)
	append(&result.timings, Unity_Timing{"levels", time.duration_seconds(time.tick_since(stage))})

	if progress_cancelled(progress) {
		return result, "Cancelled"
	}
	if len(result.files) == 0 && len(result.errors) == 0 {
		append(&result.errors, "No Unreal assets could be converted")
	}
	unreal_write_report(&im)
	result.seconds = time.duration_seconds(time.tick_since(start))
	return result, ""
}

// The file the helper wrote for an asset: its package path's file with ext.
@(private)
unreal_export_file :: proc(im: ^Unreal_Import, path: string, ext: string, allocator := context.temp_allocator) -> string {
	return strings.concatenate({im.out, "/", strings.trim_prefix(path, "/"), ext}, allocator)
}

// The asset path a package mirrors to, without extension:
// <asset folder>/<package folders>/<name>, /Game/ left out.
@(private)
unreal_mirror :: proc(im: ^Unreal_Import, path: string, allocator := context.temp_allocator) -> string {
	rel := strings.trim_prefix(path, "/")
	if strings.has_prefix(rel, "Game/") {
		rel = rel[len("Game/"):]
	}
	b := strings.builder_make(allocator)
	if im.asset_folder != "" {
		strings.write_string(&b, im.asset_folder)
	}
	parts := strings.split(rel, "/", context.temp_allocator)
	for p in parts {
		if strings.builder_len(b) > 0 {
			strings.write_byte(&b, '/')
		}
		strings.write_string(&b, unreal_slug(p, context.temp_allocator))
	}
	return strings.to_string(b)
}

// An asset path (relative to Assets) as a file under the project.
@(private)
unreal_asset_file :: proc(im: ^Unreal_Import, asset: string) -> string {
	rel := asset
	if im.asset_folder != "" && strings.has_prefix(rel, im.asset_folder) {
		rel = strings.trim_prefix(rel[len(im.asset_folder):], "/")
	}
	return join({im.folder, rel}, context.temp_allocator)
}

@(private)
unreal_write_out :: proc(im: ^Unreal_Import, path: string, data: []byte) -> bool {
	if !im.request.dry_run && !write_bytes(im.s, path, data) {
		sync.mutex_lock(&im.lock)
		append(&im.result.errors, fmt.aprintf("cannot write %s", path, allocator = im.allocator))
		sync.mutex_unlock(&im.lock)
		return false
	}
	sync.mutex_lock(&im.lock)
	append(&im.result.files, strings.clone(path, im.allocator))
	sync.mutex_unlock(&im.lock)
	return true
}

@(private)
unreal_note :: proc(im: ^Unreal_Import, format: string, args: ..any) {
	sync.mutex_lock(&im.lock)
	append(&im.result.notes, fmt.aprintf(format, ..args, allocator = im.allocator))
	sync.mutex_unlock(&im.lock)
}

@(private)
unreal_error :: proc(im: ^Unreal_Import, format: string, args: ..any) {
	sync.mutex_lock(&im.lock)
	append(&im.result.errors, fmt.aprintf(format, ..args, allocator = im.allocator))
	sync.mutex_unlock(&im.lock)
}

@(private)
unreal_request_model :: proc(im: ^Unreal_Import, path: string) -> ^Unreal_Model_Job {
	for &j in im.jobs {
		if j.path == path {
			return &j
		}
	}
	append(&im.jobs, Unreal_Model_Job{path = strings.clone(path, im.allocator), asset = unreal_mirror(im, path, im.allocator), anims = make([dynamic]string, im.allocator)})
	job := &im.jobs[len(im.jobs) - 1]
	// Its slots' materials.
	data, ok := im.s.files.read_file(unreal_export_file(im, path, ".mesh.json"), context.temp_allocator)
	if !ok {
		return job
	}
	m, error := unreal.read_mesh(data, nil, context.temp_allocator)
	if error != "" {
		return job
	}
	for slot in m.materials {
		if slot.material != "" {
			unreal_material_index(im, slot.material)
			im.on_mesh[strings.clone(slot.material, im.allocator)] = true
		}
	}
	return job
}

// A level's meshes, override and decal materials and landscape materials,
// asked for before the materials are converted.
@(private)
unreal_request_level :: proc(im: ^Unreal_Import, path: string) {
	append(&im.levels, strings.clone(path, im.allocator))
	data, ok := im.s.files.read_file(unreal_export_file(im, path, ".map.json"), context.temp_allocator)
	if !ok {
		return
	}
	m, error := unreal.read_map(data, nil, context.temp_allocator)
	if error != "" {
		return
	}
	for c in m.components {
		if c.mesh != "" {
			if w, has := im.written[c.mesh]; has && w.error == "" {
				unreal_request_model(im, c.mesh)
			}
		}
		for p in c.materials {
			if p != "" {
				unreal_material_index(im, p)
				im.on_mesh[strings.clone(p, im.allocator)] = true
			}
		}
		if c.material != "" {
			unreal_material_index(im, c.material)
		}
	}
	for l in m.landscapes {
		if l.material != "" {
			im.terrain[strings.clone(l.material, im.allocator)] = true
			unreal_material_index(im, l.material)
		}
	}
}

@(private)
unreal_material_index :: proc(im: ^Unreal_Import, key: string) -> int {
	if i, ok := im.material_of[key]; ok {
		return i
	}
	k := strings.clone(key, im.allocator)
	i := len(im.material_keys)
	append(&im.material_keys, k)
	im.material_of[k] = i
	return i
}

// ---- materials --------------------------------------------------------------------------------

@(private)
unreal_convert_materials :: proc(im: ^Unreal_Import) {
	n := len(im.material_keys)
	im.material_asset = make([]string, n, im.allocator)
	im.material_clear = make([]bool, n, im.allocator)
	if n == 0 {
		return
	}
	session := Material_Session {
		roots     = {join({im.out, "Game"}, context.temp_allocator)},
		materials = make([dynamic]mat.Material, 0, n),
		models    = make([dynamic]Material_Model),
		embedded  = make(map[string][]byte),
		notes     = make([dynamic]string),
	}
	built := make([]int, n, context.temp_allocator)
	stage := time.tick_now()
	// Built in parallel, each in an arena of its own kept until the
	// converter has written it (the material and its baked images, PNG
	// encoded); what a build reads and decodes goes into a scratch arena
	// dropped as soon as it is done. A bake holds a few full-size layers,
	// so at most UNREAL_BAKES run at once, fewer when memory is short.
	Built :: struct {
		m:        mat.Material,
		ok:       bool,
		embedded: map[string][]byte,
		arena:    virtual.Arena,
		ready:    bool,
	}
	Work :: struct {
		im:     ^Unreal_Import,
		builds: []Built,
	}
	work := Work{im, make([]Built, n, context.temp_allocator)}
	defer for &b in work.builds {
		if b.ready {
			virtual.arena_destroy(&b.arena)
		}
	}
	threads := min(unreal_threads(im, UNREAL_BAKE_BYTES), UNREAL_BAKES)
	domain.parallel_for(n, clamp(min(threads, n) - 1, 0, UNREAL_BAKES - 1), &work, proc(data: rawptr, worker, item: int) {
		w := (^Work)(data)
		if !progress_step(w.im.progress) {
			return
		}
		b := &w.builds[item]
		if virtual.arena_init_growing(&b.arena) != nil {
			return
		}
		b.ready = true
		scratch: virtual.Arena
		if virtual.arena_init_growing(&scratch) != nil {
			return
		}
		defer virtual.arena_destroy(&scratch)
		context.allocator = virtual.arena_allocator(&b.arena)
		context.temp_allocator = virtual.arena_allocator(&scratch)
		b.embedded = make(map[string][]byte)
		key := w.im.material_keys[item]
		b.m, b.ok = unreal_build_material(w.im, key, &b.embedded, w.im.terrain[key])
		if w.im.terrain[key] {
			b.m.hint = .Terrain
		} else if b.m.hint == .Decal && w.im.on_mesh[key] {
			b.m.hint = mat.MATERIAL_DEFAULT.hint
			append(&b.m.notes, "a decal material on a mesh (a mesh decal): written as a translucent material on the mesh's faces")
		}
	})
	if progress_cancelled(im.progress) {
		return
	}
	for &b, i in work.builds {
		built[i] = -1
		if !b.ok {
			path := strings.trim_prefix(im.material_keys[i], "tex:")
			if im.written[path].asked {
				append(&im.result.errors, fmt.aprintf("%s: no readable material or texture was exported", path))
			}
			continue
		}
		for k, v in b.embedded {
			session.embedded[k] = v
		}
		built[i] = len(session.materials)
		m := &b.m
		im.material_clear[i] = m.blend == .Translucent && !mat.has(m.opacity) && m.color_factor.a < 0.5 / 255
		append(&session.materials, b.m)
	}
	append(&im.result.timings, Unity_Timing{"materials: graphs baked", time.duration_seconds(time.tick_since(stage))})
	request := Material_Request {
		to      = im.folder,
		options = im.request.options,
		threads = im.request.threads,
		dry_run = im.request.dry_run,
	}
	converted, error := material_convert(im.s, &session, request, im.progress)
	if error != "" {
		append(&im.result.errors, fmt.aprintf("materials: %s", error))
		return
	}
	for i in 0 ..< n {
		if built[i] >= 0 && built[i] < len(converted.batch.plans) {
			im.material_asset[i] = strings.clone(converted.batch.plans[built[i]].asset, im.allocator)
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
	}
}

// The helper's export folder survives across imports. Read dependencies
// only when this invocation actually exported the corresponding file.
@(private)
unreal_exported :: proc(im: ^Unreal_Import, path, ext: string) -> bool {
	r, ok := im.written[path]
	if !ok || r.error != "" {
		return false
	}
	rel := strings.trim_prefix(path, "/")
	for file in r.files {
		if len(file) == len(rel) + len(ext) && strings.has_prefix(file, rel) && strings.has_suffix(file, ext) {
			return true
		}
	}
	return false
}

// A material's .mat.json read, with its parents up to the base material, in
// context.allocator: what is built from it may keep its strings.
@(private)
unreal_material_chain :: proc(im: ^Unreal_Import, path: string) -> (chain: [dynamic]^unreal.Material_Export) {
	chain = make([dynamic]^unreal.Material_Export)
	at := path
	for _ in 0 ..< 16 {
		if !unreal_exported(im, at, ".mat.json") {
			break
		}
		data, ok := im.s.files.read_file(unreal_export_file(im, at, ".mat.json"), context.allocator)
		if !ok {
			break
		}
		e := new(unreal.Material_Export)
		read, error := unreal.read_material_export(data)
		if error != "" {
			break
		}
		e^ = read
		append(&chain, e)
		if e.material.parent_path == "" || e.material.parent_path == at {
			break
		}
		at = e.material.parent_path
	}
	return
}

// Builds one material in context.allocator (its own arena: builds run in
// parallel); baked images go into embedded. A terrain's graph is baked
// world-aligned (its WorldPosition across one terrain tile).
@(private)
unreal_build_material :: proc(im: ^Unreal_Import, key: string, embedded: ^map[string][]byte, terrain := false) -> (m: mat.Material, ok: bool) {
	if strings.has_prefix(key, "tex:") {
		// The material keeps the path as its source.
		file := strings.clone(unreal_texture_png(im, key[4:]))
		if file == "" {
			return
		}
		set := mat.Texture_Set {
			name   = filepath.stem(file),
			folder = filepath.dir(file),
		}
		set.files = make([dynamic]mat.Set_File)
		append(&set.files, mat.Set_File{path = file, role = .Color})
		m = mat.from_set(set, file)
		m.name = strings.clone(filepath.stem(file))
		return m, true
	}
	chain := unreal_material_chain(im, key)
	if len(chain) == 0 {
		unreal_note(im, "%s: the material was not written (left as s&box's default)", key)
		return
	}
	materials := make([]^unreal.Material, len(chain), context.temp_allocator)
	for e, i in chain {
		materials[i] = &e.material
	}
	base := chain[len(chain) - 1]
	// Blend settings: the instance's overrides, else its parents'.
	merged := unreal_merged_material(chain[:])
	name := strings.clone(chain[0].material.name)
	if base.has_graph {
		Loader :: struct {
			im:        ^Unreal_Import,
			functions: map[string]^unreal.Graph,
		}
		loader := Loader{im = im, functions = make(map[string]^unreal.Graph, 8, context.temp_allocator)}
		arena: virtual.Arena
		if virtual.arena_init_growing(&arena) != nil {
			return
		}
		defer virtual.arena_destroy(&arena)
		// The textures it reads and decodes live as long as the bake.
		keep := context.allocator
		context.allocator = virtual.arena_allocator(&arena)
		baked := ue.bake_material(&base.graph, materials, {
			data = &loader,
			procedure = proc(data: rawptr, path: string) -> (t: ue.Bake_Texture, ok: bool) {
				l := (^Loader)(data)
				png := unreal_texture_png(l.im, path)
				if png == "" {
					return
				}
				bytes, read := l.im.s.files.read_file(png, context.temp_allocator)
				if !read {
					return
				}
				t.image, ok = texture.decode(bytes, png, max(int))
				info := unreal_texture_info(l.im, path)
				t.srgb = info.srgb
				t.normal = info.compression == "TC_Normalmap"
				t.address = {ue.texture_address(info.address[0]), ue.texture_address(info.address[1])}
				return
			},
		}, {
			data = &loader,
			procedure = proc(data: rawptr, path: string) -> ^unreal.Graph {
				l := (^Loader)(data)
				if g, ok := l.functions[path]; ok {
					return g
				}
				if !unreal_exported(l.im, path, ".mat.json") {
					return nil
				}
				bytes, read := l.im.s.files.read_file(unreal_export_file(l.im, path, ".mat.json"), context.temp_allocator)
				if !read {
					l.functions[path] = nil
					return nil
				}
				e, error := unreal.read_material_export(bytes, context.temp_allocator)
				if error != "" || !e.has_graph {
					l.functions[path] = nil
					return nil
				}
				g := new(unreal.Graph, context.temp_allocator)
				g^ = e.graph
				l.functions[path] = g
				return g
			},
		}, virtual.arena_allocator(&arena), terrain)
		context.allocator = keep
		Files :: struct {
			im:        ^Unreal_Import,
			allocator: runtime.Allocator,
		}
		files := Files{im, context.allocator}
		m = ue.material_from_bake(name, unreal_export_file(im, key, ".mat.json", context.allocator), &merged, &baked, unreal_export_file(im, key, "", context.allocator), embedded, proc(data: rawptr, path: string) -> string {
			f := (^Files)(data)
			return strings.clone(unreal_texture_png(f.im, path), f.allocator)
		}, &files)
		return m, true
	}
	// A cooked material (no graph): its parameters' names decide.
	Resolve :: struct {
		im: ^Unreal_Import,
	}
	r := Resolve{im}
	m = mat.from_unreal(merged, unreal_export_file(im, key, ".mat.json", context.allocator), proc(data: rawptr, t: unreal.Texture_Parameter) -> string {
		r := (^Resolve)(data)
		return strings.clone(unreal_texture_png(r.im, t.path))
	}, &r)
	m.name = name
	return m, true
}

// An instance over its parents: parameters child first, blend settings from
// the nearest that sets them.
@(private)
unreal_merged_material :: proc(chain: []^unreal.Material_Export) -> unreal.Material {
	out := chain[0].material
	out.scalars = make(map[string]f32, 16, context.temp_allocator)
	out.vectors = make(map[string][4]f32, 16, context.temp_allocator)
	out.switches = make(map[string]bool, 16, context.temp_allocator)
	textures := make([dynamic]unreal.Texture_Parameter, context.temp_allocator)
	seen := make(map[string]bool, 16, context.temp_allocator)
	for e in chain {
		m := e.material
		for k, v in m.scalars {
			if k not_in out.scalars {
				out.scalars[k] = v
			}
		}
		for k, v in m.vectors {
			if k not_in out.vectors {
				out.vectors[k] = v
			}
		}
		for k, v in m.switches {
			if k not_in out.switches {
				out.switches[k] = v
			}
		}
		for t in m.textures {
			key := t.name != "" ? t.name : t.path
			if !seen[key] {
				seen[key] = true
				append(&textures, t)
			}
		}
		if out.blend_mode == "" {
			out.blend_mode = m.blend_mode
			out.opacity_mask_clip = m.opacity_mask_clip
		}
		if out.domain == "" {
			out.domain = m.domain
		}
		if out.shading == "" {
			out.shading = m.shading
		}
		out.two_sided ||= m.two_sided
	}
	out.textures = textures[:]
	return out
}

// The PNG the helper wrote for a texture, "" when it wrote none.
@(private)
unreal_texture_png :: proc(im: ^Unreal_Import, path: string) -> string {
	if !unreal_exported(im, path, ".png") {
		return ""
	}
	file := unreal_export_file(im, path, ".png")
	if im.s.files.kind(file) != .File {
		return ""
	}
	return file
}

@(private)
unreal_texture_info :: proc(im: ^Unreal_Import, path: string) -> unreal.Texture_Info {
	data, ok := im.s.files.read_file(unreal_export_file(im, path, ".tex.json"), context.temp_allocator)
	if !ok {
		return {srgb = true}
	}
	t, _ := unreal.read_texture_info(data, context.temp_allocator)
	return t
}

// ---- models -----------------------------------------------------------------------------------

@(private)
unreal_write_models :: proc(im: ^Unreal_Import) {
	workers := clamp(min(unreal_threads(im, UNREAL_MODEL_BYTES), len(im.jobs)) - 1, 0, 15)
	domain.parallel_for(len(im.jobs), workers, im, proc(data: rawptr, worker, item: int) {
		im := (^Unreal_Import)(data)
		if !progress_step(im.progress) {
			return
		}
		job := &im.jobs[item]
		unreal_write_model(im, job)
		if job.error != "" {
			sync.mutex_lock(&im.lock)
			append(&im.result.errors, fmt.aprintf("%s: %s", job.path, job.error, allocator = im.allocator))
			sync.mutex_unlock(&im.lock)
		} else if job.written {
			sync.atomic_add(&im.result.models, 1)
		}
		if worker != 0 {
			free_all(context.temp_allocator)
		}
	})
}

// What one item of a stage holds at most: a package the reader decodes, a
// material bake (its baked layers, the textures it reads), a model written
// (its mesh, LODs and collision).
UNREAL_READER_BYTES :: 256 << 20
UNREAL_BAKE_BYTES :: 384 << 20
UNREAL_MODEL_BYTES :: 512 << 20

// Material bakes at once at most: each holds its decoded textures and a few
// full-size layers, its finished images kept until the converter writes them.
UNREAL_BAKES :: 8

// The threads a stage runs on: the request's, else the machine's, as many as
// the memory free now (under a container's or scope's limit too) holds at
// per bytes each.
@(private)
unreal_threads :: proc(im: ^Unreal_Import, per: u64) -> int {
	if im.request.threads > 0 {
		return im.request.threads
	}
	threads := im.s.system.threads != nil ? im.s.system.threads() : 4
	available := im.s.system.available_memory != nil ? im.s.system.available_memory() : 0
	return domain.memory_threads(threads, available, per)
}

// The levels a mesh with one level gets: Unreal's reduction settings when it
// has them, else (a Nanite mesh, or a dense one) the LOD tool's defaults.
UNREAL_LOD_MIN_TRIANGLES :: 2000

@(private)
unreal_write_model :: proc(im: ^Unreal_Import, job: ^Unreal_Model_Job) {
	data, ok := im.s.files.read_file(unreal_export_file(im, job.path, ".mesh.json"), context.temp_allocator)
	if !ok {
		job.error = "the reader wrote no mesh"
		return
	}
	bin, bin_ok := im.s.files.read_file(unreal_export_file(im, job.path, ".mesh.bin"), context.temp_allocator)
	if !bin_ok {
		job.error = "the reader wrote no mesh data"
		return
	}
	m, error := unreal.read_mesh(data, bin, context.temp_allocator)
	if error != "" {
		job.error = strings.clone(error, im.allocator)
		return
	}
	if len(m.lods) == 0 || len(m.lods[0].positions) == 0 {
		job.error = "it has no geometry"
		return
	}
	levels := ue.convert_mesh(&m, context.temp_allocator)

	// Slots to face set names, remapped to the converted materials.
	names := make([]string, len(m.materials), context.temp_allocator)
	remaps := make([dynamic]vmdl.Material_Remap, context.temp_allocator)
	for slot, i in m.materials {
		asset := "materials/default.vmat"
		if index, has := im.material_of[slot.material]; has && im.material_asset[index] != "" {
			asset = im.material_asset[index]
		}
		names[i] = fmt.tprintf("mat%d_%s", i, unreal_slug(slot.slot != "" ? slot.slot : filepath.stem(asset), context.temp_allocator))
		append(&remaps, vmdl.Material_Remap{from = strings.concatenate({names[i], ".vmat"}, context.temp_allocator), to = asset})
	}
	if len(names) == 0 {
		names = {"default"}
	}
	for &level in levels.levels {
		for &p in level.parts {
			p.material = clamp(p.material, 0, len(names) - 1)
		}
	}

	// Levels: Unreal's own, else made here.
	meshes := levels.levels
	thresholds := make([]f32, len(meshes), context.temp_allocator)
	for i in 1 ..< len(meshes) {
		thresholds[i] = max(ue.screen_threshold(levels.screen_size[i], levels.radius), i > 1 ? thresholds[i - 1] * 1.25 : 0.5)
	}
	if len(meshes) == 1 {
		meshes, thresholds = unreal_make_levels(&m, meshes[0], levels.radius)
	}

	out := vmdl.Imported_Model {
		remaps    = remaps[:],
		root_bone = levels.skinned ? levels.skeleton.bones[0].name : "",
	}
	files := make([dynamic]vmdl.Imported_Mesh, context.temp_allocator)
	groups := make([dynamic]vmdl.Lod_Group, context.temp_allocator)
	first_file := ""
	for mesh, l in meshes {
		suffix := len(meshes) > 1 ? fmt.tprintf("_lod%d", l) : ""
		file := strings.concatenate({job.asset, suffix, ".dmx"}, context.temp_allocator)
		bytes := dmx.write_model(levels.skeleton, {mesh}, names, filepath.stem(file), allocator = context.temp_allocator, forward_parity = 1)
		if !unreal_write_out(im, unreal_asset_file(im, file), bytes) {
			return
		}
		if l == 0 {
			first_file = file
		}
		mesh_name := len(meshes) > 1 ? fmt.tprintf("lod%d", l) : "mesh"
		append(&files, vmdl.Imported_Mesh{name = mesh_name, filename = file})
		group := make([]string, 1, context.temp_allocator)
		group[0] = mesh_name
		append(&groups, vmdl.Lod_Group{name = fmt.tprintf("LOD%d", l), threshold = thresholds[l], meshes = group})
	}
	out.meshes = files[:]
	if len(groups) > 1 {
		out.lods = groups[:]
		sync.atomic_add(&im.result.lod_groups, 1)
	}

	// Collision: the mesh's simple collision, else its convex hull; a
	// skeletal mesh's physics asset as a ragdoll.
	if !levels.skinned {
		shapes := ue.convert_collision(m.collision, context.temp_allocator)
		if len(shapes) == 0 {
			points := make([dynamic][3]f64, context.temp_allocator)
			for p in meshes[0].positions {
				append(&points, [3]f64{f64(p.x), f64(p.y), f64(p.z)})
			}
			hull := domain.convex_hull(points[:], 255, context.temp_allocator)
			if len(hull.points) >= 4 {
				hp := make([][3]f32, len(hull.points), context.temp_allocator)
				for p, k in hull.points {
					hp[k] = {f32(p.x), f32(p.y), f32(p.z)}
				}
				list := make([]domain.Collision_Shape, 1, context.temp_allocator)
				list[0] = {kind = .Hull, points = hp, triangles = hull.triangles, material = -1}
				shapes = list
			}
		}
		if len(shapes) > 0 {
			out.physics = domain.collision_modeldoc(shapes, 1, filepath.stem(job.asset), context.temp_allocator)
			sync.atomic_add(&im.result.colliders, len(shapes))
		}
	} else if m.physics_asset != "" {
		physics, skipped := ue.convert_physics(m.physics, m.bones, context.temp_allocator)
		if len(physics.shapes) == 0 {
			unreal_note(im, "%s: its physics asset (%s) has no bodies the reader could read; the model has no collision", job.path, m.physics_asset)
		} else {
			out.physics = physics
			sync.atomic_add(&im.result.colliders, len(physics.shapes))
		}
		if skipped > 0 {
			unreal_note(im, "%s: %d bodies or constraints of %s name bones the mesh lacks and are left out", job.path, skipped, m.physics_asset)
		}
	}
	_ = first_file

	// Its animations, each a DMX on the model's skeleton.
	entries := make([dynamic]vmdl.Anim_Entry, context.temp_allocator)
	for path in job.anims {
		if !levels.skinned {
			unreal_error(im, "%s: %s is not a skeletal mesh; the animation is left out", path, job.path)
			continue
		}
		json_data, read := im.s.files.read_file(unreal_export_file(im, path, ".anim.json"), context.temp_allocator)
		anim_bin, read_bin := im.s.files.read_file(unreal_export_file(im, path, ".anim.bin"), context.temp_allocator)
		if !read || !read_bin {
			unreal_error(im, "%s: the reader wrote no animation", path)
			continue
		}
		a, anim_error := unreal.read_anim(json_data, anim_bin, context.temp_allocator)
		if anim_error != "" {
			unreal_error(im, "%s: %s", path, anim_error)
			continue
		}
		clip, matched := ue.convert_anim(&a, levels.skeleton, context.temp_allocator)
		if matched == 0 {
			unreal_error(im, "%s: none of the animation's bones match %s", path, job.path)
			continue
		}
		if matched * 2 < len(levels.skeleton.bones) {
			unreal_note(im, "%s: only %d of the model's %d bones are in the animation", path, matched, len(levels.skeleton.bones))
		}
		if a.additive {
			unreal_note(im, "%s: an additive animation, written as a full pose", path)
		}
		file := strings.concatenate({unreal_mirror(im, path), ".dmx"}, context.temp_allocator)
		bytes := dmx.write_animation(levels.skeleton, clip, filepath.stem(file), options = {forward_parity = 1}, allocator = context.temp_allocator)
		if !unreal_write_out(im, unreal_asset_file(im, file), bytes) {
			continue
		}
		append(&entries, vmdl.Anim_Entry{name = unreal_slug(a.name, context.temp_allocator), source = file, looping = true})
		sync.atomic_add(&im.result.animations, 1)
	}
	out.animations = entries[:]
	text := vmdl.write_imported_model(out, context.temp_allocator)
	job.written = unreal_write_out(im, unreal_asset_file(im, strings.concatenate({job.asset, ".vmdl"}, context.temp_allocator)), transmute([]byte)text)
}

// Levels for a mesh Unreal keeps as one: its reduction settings' shares, or
// the LOD tool's defaults for a Nanite or dense mesh; each threshold where
// the level's error stays within a pixel (as the LOD tool picks them).
@(private)
unreal_make_levels :: proc(m: ^unreal.Mesh_File, lod0: model.Mesh, radius: f32) -> (meshes: []model.Mesh, thresholds: []f32) {
	ratios := make([dynamic]f32, context.temp_allocator)
	for r in m.reductions {
		if r.lod > 0 && r.percent < 100 {
			append(&ratios, clamp(r.percent / 100, 0.01, 1))
		}
	}
	triangles := len(lod0.indices) / 3
	if len(ratios) == 0 && (m.nanite || triangles >= UNREAL_LOD_MIN_TRIANGLES) {
		defaults := LOD_DEFAULT_LEVELS
		for d in defaults {
			append(&ratios, d.ratio)
		}
	}
	list := make([dynamic]model.Mesh, context.temp_allocator)
	t := make([dynamic]f32, context.temp_allocator)
	append(&list, lod0)
	append(&t, 0)
	if len(ratios) == 0 || triangles < 64 {
		return list[:], t[:]
	}
	// The levels outlive lod_simplify's own temp guard only in an allocator of
	// their own, dropped once each is gathered into a mesh.
	arena: virtual.Arena
	if virtual.arena_init_growing(&arena) != nil {
		return list[:], t[:]
	}
	defer virtual.arena_destroy(&arena)
	made := domain.lod_simplify(lod0, {ratios = ratios[:], max_error = LOD_MAX_ERROR * radius * 2}, virtual.arena_allocator(&arena))
	before := triangles
	previous: f32 = 0
	for level in made {
		count := len(level.indices) / 3
		if f32(count) > LOD_LEAST_SAVING * f32(before) || count == 0 {
			continue
		}
		threshold := max(50 * level.error / LOD_PIXEL_ERROR, previous * 1.25, 0.5)
		threshold = f32(math.round(f64(threshold) * 10) / 10)
		append(&list, domain.lod_level_mesh(lod0, level, context.temp_allocator))
		append(&t, threshold)
		previous = threshold
		before = count
	}
	return list[:], t[:]
}

// ---- the report -------------------------------------------------------------------------------

@(private)
unreal_write_report :: proc(im: ^Unreal_Import) {
	r := im.result
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintfln(&b, "Unreal import of %s (%s)", im.src.path, im.src.catalog.kind)
	fmt.sbprintfln(&b, "into %s", im.folder)
	fmt.sbprintfln(&b, "")
	fmt.sbprintfln(&b, "%d models, %d materials, %d textures, %d animations, %d scenes", r.models, r.materials, r.textures, r.animations, r.scenes)
	fmt.sbprintfln(&b, "%d LOD groups, %d collision shapes", r.lod_groups, r.colliders)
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
	path := join({im.folder, "unreal_import_report.txt"}, im.allocator)
	if unreal_write_out(im, path, transmute([]byte)strings.to_string(b)) {
		r.report = path
	}
}
