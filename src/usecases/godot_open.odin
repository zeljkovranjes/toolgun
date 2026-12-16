package usecases

import "base:runtime"
import "core:encoding/endian"
import "core:encoding/hex"
import "core:fmt"
import "core:mem"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import gi "../domain/godotimport"
import "../domain/importer"
import gd "../formats/godot"

// The Godot importer's sources: a project (project.godot, its scenes and
// resources, and the files Godot imported into .godot/imported or .import
// when it has been opened in Godot), and an exported game: a .pck, or an
// executable with its pack inside, unpacked once into toolgun's cache and
// then read as a project. res:// paths are read through the .import and
// .remap files the way Godot's resource loader reads them.

Godot_Source_Kind :: enum u8 {
	Project,
	Pack,
}

GODOT_SOURCE_NAMES := [Godot_Source_Kind]string {
	.Project = "Godot project",
	.Pack    = "Godot game (exported pack)",
}

Godot_Open_Options :: struct {
	// The export's encryption key, 64 hex digits, for encrypted packs.
	key: string,
}

// An imported asset as its .import file says: what imported it, and the
// file Godot reads in its place.
Godot_Import_Entry :: struct {
	importer: string,
	type:     string,
	// The imported file's res:// path ("" when Godot keeps none).
	path:     string,
	params:   []gd.Prop,
}

Godot_Source :: struct {
	kind:      Godot_Source_Kind,
	path:      string,
	// The folder res:// is.
	root:      string,
	name:      string,
	// The Godot version that made it: 3 or 4.
	major:     int,
	version:   string,
	main_scene: string,
	physical_light: bool,
	imports:   map[string]Godot_Import_Entry,
	remaps:    map[string]string,
	// Documents read, by res:// path (nil for one that can't be).
	docs:      map[string]^gi.File,
	// Model files read as scenes: their file, and whether they move.
	model_scenes: map[string]Godot_Model_Scene,
	// Model files read with toolgun's readers (never imported by Godot).
	source_models: map[string]^Godot_Source_Model,
	source_lock: sync.Mutex,
	lock:      sync.Mutex,
	catalog:   importer.Catalog,
	seconds:   f64,
	timings:   [dynamic]Godot_Timing,
	notes:     [dynamic]string,
	// What the source's tables and documents come from; safe to share
	// between the import's threads.
	allocator: runtime.Allocator,
	arena:     ^virtual.Arena,
	guard:     ^mem.Mutex_Allocator,
}

Godot_Timing :: struct {
	stage:   string,
	seconds: f64,
}

Godot_Model_Scene :: struct {
	file:  ^gi.File,
	whole: bool,
}

godot_cache_folder :: proc(s: Services, allocator := context.allocator) -> string {
	return join({s.env.config_directory(context.temp_allocator), "cache", "godot"}, allocator)
}

// What a path is: a project (its project.godot, or a folder in it), or an
// exported game (a .pck, an executable with one inside, or a folder with a
// .pck); root is the project's folder, or the pack.
godot_source_kind :: proc(s: Services, path: string) -> (kind: Godot_Source_Kind, root: string, ok: bool) {
	if s.files.kind(path) == .File {
		if strings.equal_fold(filepath.base(path), "project.godot") {
			return .Project, filepath.dir(path), true
		}
		head, _, read := s.files.read_from(path, 0, 4, context.temp_allocator)
		if read && len(head) == 4 && endian.unchecked_get_u32le(head) == gd.PCK_MAGIC || strings.equal_fold(filepath.ext(path), ".pck") {
			return .Pack, path, true
		}
		// An executable with its pack inside: Godot leaves the pack's size
		// and magic as its last 12 bytes.
		if size := file_size(s, path); size > 16 {
			tail, _, tail_read := s.files.read_from(path, size - 4, 4, context.temp_allocator)
			if tail_read && len(tail) == 4 && endian.unchecked_get_u32le(tail) == gd.PCK_MAGIC {
				return .Pack, path, true
			}
		}
		// A scene or resource in a project.
		return godot_source_kind(s, filepath.dir(path))
	}
	if s.files.kind(path) != .Directory {
		return {}, "", false
	}
	at := path
	for _ in 0 ..< 32 {
		if s.files.kind(join({at, "project.godot"}, context.temp_allocator)) == .File {
			return .Project, at, true
		}
		parent := filepath.dir(at)
		if parent == at || parent == "" || parent == "." {
			break
		}
		at = parent
	}
	// An exported game's folder: its .pck, else an executable with one.
	entries, _ := s.files.list_directory(path, context.temp_allocator)
	for e in entries {
		if e.kind == .File && strings.equal_fold(filepath.ext(e.name), ".pck") {
			return .Pack, join({path, e.name}), true
		}
	}
	for e in entries {
		if e.kind != .File {
			continue
		}
		full := join({path, e.name}, context.temp_allocator)
		if size := file_size(s, full); size > 1 << 20 {
			tail, _, tail_read := s.files.read_from(full, size - 4, 4, context.temp_allocator)
			if tail_read && len(tail) == 4 && endian.unchecked_get_u32le(tail) == gd.PCK_MAGIC {
				return .Pack, strings.clone(full), true
			}
		}
	}
	return {}, "", false
}

@(private = "file")
file_size :: proc(s: Services, path: string) -> i64 {
	if e, ok := s.files.stat(path, context.temp_allocator); ok {
		return e.size
	}
	return 0
}

// Opens a source and lists what it holds.
godot_open :: proc(s: Services, path: string, options: Godot_Open_Options = {}, progress: ^Progress = nil, allocator := context.allocator) -> (src: Godot_Source, error: string) {
	start := time.tick_now()
	src.arena = new(virtual.Arena, allocator)
	if virtual.arena_init_growing(src.arena) != nil {
		return src, "out of memory"
	}
	src.guard = new(mem.Mutex_Allocator, allocator)
	mem.mutex_allocator_init(src.guard, virtual.arena_allocator(src.arena))
	src.allocator = mem.mutex_allocator(src.guard)
	context.allocator = src.allocator
	src.path = s.files.absolute_path(path, context.allocator)
	src.imports = make(map[string]Godot_Import_Entry, 1024)
	src.remaps = make(map[string]string, 256)
	src.docs = make(map[string]^gi.File, 256)
	src.model_scenes = make(map[string]Godot_Model_Scene, 64)
	src.source_models = make(map[string]^Godot_Source_Model, 16)
	src.timings = make([dynamic]Godot_Timing)
	src.notes = make([dynamic]string)
	if s.files.kind(src.path) == .Missing {
		return src, fmt.aprintf("%s does not exist", path)
	}
	kind, root, ok := godot_source_kind(s, src.path)
	if !ok {
		return src, fmt.aprintf("%s is not a Godot project or game: no project.godot, .pck or executable with a pack there", path)
	}
	src.kind = kind
	stage := time.tick_now()
	switch kind {
	case .Project:
		src.root = root
		src.name = filepath.base(root)
	case .Pack:
		src.name = filepath.stem(root)
		src.root, src.major, src.version, error = unpack_pck(s, root, options, progress)
		append(&src.timings, Godot_Timing{"unpack", time.duration_seconds(time.tick_since(stage))})
		if error != "" {
			return
		}
	}
	read_godot_settings(s, &src)
	stage = time.tick_now()
	list_godot_assets(s, &src, progress)
	if progress_cancelled(progress) {
		return src, "Cancelled"
	}
	append(&src.timings, Godot_Timing{"list", time.duration_seconds(time.tick_since(stage))})
	src.seconds = time.duration_seconds(time.tick_since(start))
	return src, ""
}

// Frees what a source holds.
godot_close :: proc(src: ^Godot_Source) {
	if src.arena != nil {
		virtual.arena_destroy(src.arena)
	}
	src^ = {}
}

// ---- packs ---------------------------------------------------------------------------------

@(private = "file")
Pack_Reader :: struct {
	s:    Services,
	path: string,
}

// Unpacks a pack into the cache, unless it already is; gives the folder.
// Each file is read into a scratch arena, emptied after it: the caller's
// temporary allocator holds what it still needs (the CLI's arguments).
@(private = "file")
unpack_pck :: proc(s: Services, path: string, options: Godot_Open_Options, progress: ^Progress) -> (root: string, major: int, version: string, error: string) {
	size := file_size(s, path)
	modified, _ := s.files.modified(path)
	stamp := fmt.aprintf("%s %d %d", path, size, modified)
	h: u64 = 0xcbf29ce484222325
	for c in transmute([]byte)stamp {
		h = (h ~ u64(c)) * 0x100000001b3
	}
	key: []byte
	if options.key != "" {
		decoded, decode_error := hex.decode(transmute([]byte)strings.trim_space(options.key))
		if decode_error != nil || len(decoded) != 32 {
			return "", 0, "", "the key must be 64 hex digits (Godot's script encryption key)"
		}
		key = decoded
	}
	key_name := gi.safe_name(filepath.base(path), context.temp_allocator)
	root = join({godot_cache_folder(s, context.temp_allocator), "packs", fmt.tprintf("%s_%08x", key_name, u32(h))})
	marker := join({root, ".toolgun-unpacked"})
	if text, ok := s.files.read_file(marker, context.temp_allocator); ok {
		lines := strings.split(string(text), "\n", context.temp_allocator)
		if len(lines) >= 3 && lines[0] == stamp {
			return root, gd.parse_int(lines[1]), strings.clone(lines[2]), ""
		}
	}
	reader := Pack_Reader{s, path}
	at := gd.Read_At {
		data = &reader,
		procedure = proc(data: rawptr, offset: i64, size: int) -> ([]byte, bool) {
			r := (^Pack_Reader)(data)
			b, _, ok := r.s.files.read_from(r.path, offset, size, context.temp_allocator)
			return b, ok
		},
	}
	pck, read_error := gd.read_pck(at, size, key)
	if read_error != "" {
		return "", 0, "", fmt.aprintf("%s: %s", path, read_error)
	}
	s.files.remove_tree(root)
	written := 0
	scratch: virtual.Arena
	if virtual.arena_init_growing(&scratch) != nil {
		return "", 0, "", "out of memory"
	}
	defer virtual.arena_destroy(&scratch)
	temp := context.temp_allocator
	context.temp_allocator = virtual.arena_allocator(&scratch)
	for e in pck.entries {
		if progress_cancelled(progress) {
			return "", 0, "", "Cancelled"
		}
		if e.path == "" || strings.contains(e.path, "..") {
			continue
		}
		data, file_error := gd.pck_file(at, e, key, context.temp_allocator)
		if file_error != "" {
			return "", 0, "", fmt.aprintf("%s: %s: %s", path, e.path, file_error)
		}
		if !write_bytes(s, join({root, e.path}, context.temp_allocator), data) {
			return "", 0, "", fmt.aprintf("cannot write into %s", root)
		}
		written += 1
		virtual.arena_free_all(&scratch)
		progress_step(progress)
	}
	context.temp_allocator = temp
	if written == 0 {
		return "", 0, "", fmt.aprintf("%s holds no files", path)
	}
	version = fmt.aprintf("%d.%d.%d", pck.major, pck.minor, pck.patch)
	write_bytes(s, marker, transmute([]byte)fmt.tprintf("%s\n%d\n%s", stamp, pck.major, version))
	return root, pck.major, version, ""
}

// ---- project settings ----------------------------------------------------------------------

@(private = "file")
read_godot_settings :: proc(s: Services, src: ^Godot_Source) {
	if text, ok := s.files.read_file(join({src.root, "project.godot"}, context.temp_allocator), context.allocator); ok {
		sections, _ := gd.read_config(string(text))
		version := gd.int_of(gd.section_props(sections, ""), "config_version", 0)
		if src.major == 0 {
			src.major = version >= 5 ? 4 : 3
		}
		app := gd.section_props(sections, "application")
		if name := gd.text_of(app, "config/name"); name != "" {
			src.name = name
		}
		src.main_scene = gd.text_of(app, "run/main_scene")
		if features, has := gd.get(app, "config/features"); has && len(features.strs) > 0 {
			src.version = features.strs[0]
		}
		src.physical_light = gd.bool_of(gd.section_props(sections, "rendering"), "lights_and_shadows/use_physical_light_units", false)
		return
	}
	// An export's settings are project.binary: "ECFG", a count, then each
	// key with its value in Godot's variant encoding.
	data, ok := s.files.read_file(join({src.root, "project.binary"}, context.temp_allocator), context.temp_allocator)
	if !ok || len(data) < 8 || string(data[:4]) != "ECFG" {
		if src.major == 0 {
			src.major = 4
		}
		return
	}
	count := int(endian.unchecked_get_u32le(data[4:]))
	at := 8
	for _ in 0 ..< count {
		if at + 4 > len(data) {
			break
		}
		n := int(endian.unchecked_get_u32le(data[at:]))
		at += 4
		if at + n + 4 > len(data) {
			break
		}
		key := string(data[at:][:n])
		at += n
		size := int(endian.unchecked_get_u32le(data[at:]))
		at += 4
		if at + size > len(data) || size < 4 {
			break
		}
		value := data[at:][:size]
		at += size
		type := endian.unchecked_get_u32le(value) & 0xff
		switch key {
		case "application/config/name", "application/run/main_scene":
			if type == 4 && len(value) >= 8 {
				length := int(endian.unchecked_get_u32le(value[4:]))
				if 8 + length <= len(value) {
					text := strings.clone(string(value[8:][:length]))
					if key == "application/config/name" {
						src.name = text
					} else {
						src.main_scene = text
					}
				}
			}
		case "rendering/lights_and_shadows/use_physical_light_units":
			if type == 1 && len(value) >= 8 {
				src.physical_light = endian.unchecked_get_u32le(value[4:]) != 0
			}
		}
	}
}

// ---- the catalog --------------------------------------------------------------------------

@(private = "file")
SKIPPED_GODOT_FOLDERS := [?]string{".git", ".godot", ".import", ".svn", ".vs", ".idea", "__MACOSX", "android", ".mono"}

// A res:// path's file on disk.
godot_disk_path :: proc(src: ^Godot_Source, res: string, allocator := context.allocator) -> string {
	rel := strings.trim_prefix(res, "res://")
	return join({src.root, rel}, allocator)
}

// The file Godot reads for a res:// path: a remapped one, else an
// imported one, else the path itself.
godot_read_path :: proc(src: ^Godot_Source, res: string) -> string {
	if r, ok := src.remaps[res]; ok {
		return r
	}
	if imp, ok := src.imports[res]; ok && imp.path != "" {
		return imp.path
	}
	return res
}

@(private = "file")
list_godot_assets :: proc(s: Services, src: ^Godot_Source, progress: ^Progress) {
	c := &src.catalog
	c.source = src.path
	c.root = src.root
	c.kind = GODOT_SOURCE_NAMES[src.kind]
	c.assets = make([dynamic]importer.Asset, 0, 1024)
	c.notes = make([dynamic]string)
	files := make([dynamic]string, context.temp_allocator)
	walk :: proc(s: Services, at, rel: string, depth: int, files: ^[dynamic]string) {
		entries, ok := s.files.list_directory(at, context.temp_allocator)
		if !ok || depth > 40 {
			return
		}
		for e in entries {
			if e.name == ".gdignore" {
				return
			}
		}
		for e in entries {
			r := rel == "" ? e.name : strings.concatenate({rel, "/", e.name}, context.temp_allocator)
			if e.kind == .Directory {
				if !slice.contains(SKIPPED_GODOT_FOLDERS[:], e.name) {
					walk(s, join({at, e.name}, context.temp_allocator), r, depth + 1, files)
				}
				continue
			}
			// Dotfiles (.gdignore, .gitignore) are never assets.
			if !strings.has_prefix(e.name, ".") {
				append(files, r)
			}
		}
	}
	walk(s, src.root, "", 0, &files)
	// .import and .remap first: they say what stands for what.
	for f in files {
		if progress_cancelled(progress) {
			return
		}
		switch {
		case strings.has_suffix(f, ".import"):
			text, ok := s.files.read_file(join({src.root, f}, context.temp_allocator), context.allocator)
			if !ok {
				continue
			}
			sections, _ := gd.read_config(string(text))
			remap := gd.section_props(sections, "remap")
			imp := Godot_Import_Entry {
				importer = gd.text_of(remap, "importer"),
				type     = gd.canonical_type(gd.text_of(remap, "type")),
				params   = gd.section_props(sections, "params"),
			}
			// A texture imported for several GPUs names one path each:
			// S3TC and BPTC first (the decoders cover all).
			for key in ([]string{"path", "path.s3tc", "path.bptc", "path.etc2", "path.astc", "path.etc"}) {
				if p := gd.text_of(remap, key); p != "" && s.files.kind(godot_disk_path(src, p, context.temp_allocator)) == .File {
					imp.path = p
					break
				}
			}
			src.imports[strings.concatenate({"res://", f[:len(f) - 7]})] = imp
		case strings.has_suffix(f, ".remap"):
			text, ok := s.files.read_file(join({src.root, f}, context.temp_allocator), context.temp_allocator)
			if !ok {
				continue
			}
			sections, _ := gd.read_config(string(text))
			if p := gd.text_of(gd.section_props(sections, "remap"), "path"); p != "" {
				src.remaps[strings.concatenate({"res://", f[:len(f) - 6]})] = strings.clone(p)
			}
		}
	}
	listed := make(map[string]bool, len(files), context.temp_allocator)
	add :: proc(s: Services, src: ^Godot_Source, rel: string, listed: ^map[string]bool) {
		if listed[rel] {
			return
		}
		listed[rel] = true
		res := strings.concatenate({"res://", rel})
		kind, format := godot_asset_kind(s, src, res)
		if format == "" {
			return
		}
		read := godot_read_path(src, res)
		file := godot_disk_path(src, read)
		size := file_size(s, file)
		folder := filepath.dir(rel)
		a := importer.Asset {
			id        = res,
			name      = strings.clone(filepath.stem(rel)),
			path      = strings.clone(rel),
			folder    = folder == "." ? "" : strings.clone(folder),
			kind      = kind,
			format    = format,
			size      = size,
			triangles = -1,
			file      = file,
		}
		append(&src.catalog.assets, a)
	}
	for f in files {
		if progress_cancelled(progress) {
			return
		}
		switch {
		case strings.has_suffix(f, ".import"):
			add(s, src, f[:len(f) - 7], &listed)
		case strings.has_suffix(f, ".remap"):
			add(s, src, f[:len(f) - 6], &listed)
		case strings.has_suffix(f, ".uid"), f == "project.godot", f == "project.binary", strings.has_prefix(f, ".toolgun"), f == "export_presets.cfg":
		case:
			add(s, src, f, &listed)
		}
		progress_step(progress)
	}
	importer.catalog_finish(c)
}

// An asset's kind and format by its extension and, for resources, the
// class its header names. format "" leaves it out.
godot_asset_kind :: proc(s: Services, src: ^Godot_Source, res: string) -> (kind: importer.Asset_Kind, format: string) {
	ext := strings.to_lower(filepath.ext(res), context.temp_allocator)
	switch ext {
	case ".glb", ".gltf", ".fbx":
		return .Model, strings.to_upper(ext[1:])
	case ".blend", ".dae", ".obj":
		// toolgun reads these only as Godot imported them (a project that
		// turns Blender import off keeps its .blend files as plain files).
		imp, has := src.imports[res]
		if has && imp.path != "" && s.files.kind(godot_disk_path(src, imp.path, context.temp_allocator)) == .File {
			return .Model, strings.to_upper(ext[1:])
		}
		return .Other, strings.to_upper(ext[1:])
	case ".tscn", ".scn":
		return godot_scene_kind(s, src, res), strings.to_upper(ext[1:])
	case ".mesh":
		return .Model, "Mesh"
	case ".anim":
		return .Animation, "Animation"
	case ".hdr", ".exr":
		// High dynamic range: skies and light data, not a material's colour.
		return .Other, strings.to_upper(ext[1:])
	case ".png", ".jpg", ".jpeg", ".webp", ".tga", ".bmp", ".svg", ".dds", ".ktx", ".ktx2", ".ctex", ".stex":
		// Imported as a texture array, a 3D texture or a cubemap: no
		// material takes it.
		if imp, has := src.imports[res]; has && (strings.contains(imp.type, "Array") || strings.contains(imp.type, "3D") || strings.contains(imp.type, "Cubemap") || strings.contains(imp.type, "Layered")) {
			return .Other, imp.type
		}
		return .Texture, strings.to_upper(ext[1:])
	case ".wav", ".ogg", ".mp3", ".oggstr", ".sample":
		return .Audio, strings.to_upper(ext[1:])
	case ".tres", ".res":
		type := godot_resource_type(s, src, res)
		switch type {
		case "ArrayMesh", "Mesh", "BoxMesh", "SphereMesh", "CylinderMesh", "CapsuleMesh", "PlaneMesh", "QuadMesh", "PrismMesh", "TorusMesh":
			return .Model, type
		case "StandardMaterial3D", "ORMMaterial3D", "ShaderMaterial", "Material":
			return .Material, type
		case "Animation", "AnimationLibrary":
			return .Animation, type
		case "ImageTexture", "CompressedTexture2D", "Texture2D", "ImageTexture3D":
			return .Texture, type
		case "PackedScene":
			return godot_scene_kind(s, src, res), "SCN"
		case "":
			return .Other, strings.to_upper(ext[1:])
		}
		return .Other, type
	case ".gd", ".cs", ".gdc", ".gde", ".gdshader", ".shader", ".gdshaderinc":
		return .Other, strings.to_upper(ext[1:])
	case ".ttf", ".otf", ".woff", ".woff2", ".fnt", ".font", ".translation", ".csv", ".json", ".txt", ".md", ".cfg", ".gdextension", ".so", ".dll", ".dylib":
		return .Other, strings.to_upper(ext[1:])
	case "":
		return .Other, ""
	}
	return .Other, strings.to_upper(ext[1:])
}

// A resource's class from its file's head.
godot_resource_type :: proc(s: Services, src: ^Godot_Source, res: string) -> string {
	file := godot_disk_path(src, godot_read_path(src, res), context.temp_allocator)
	head, _, ok := s.files.read_from(file, 0, 512, context.temp_allocator)
	if !ok {
		return ""
	}
	if gd.is_binary(head) {
		if string(head[:4]) == "RSCC" {
			// Compressed: the class needs the whole file.
			data, read := s.files.read_file(file, context.temp_allocator)
			if read {
				doc, error := gd.read_binary(data, context.temp_allocator)
				if error == "" {
					return strings.clone(doc.type, src.allocator)
				}
			}
			return ""
		}
		return strings.clone(gd.binary_type(head), src.allocator)
	}
	return strings.clone(gd.text_type(string(head)), src.allocator)
}

// A scene is a scene when it is the project's main scene or has what a
// level has (an environment, a camera, a sun, a grid map); else a prefab.
// 2D and UI scenes are listed but not imported.
godot_scene_kind :: proc(s: Services, src: ^Godot_Source, res: string) -> importer.Asset_Kind {
	if res == src.main_scene {
		return .Scene
	}
	file := godot_disk_path(src, godot_read_path(src, res), context.temp_allocator)
	data, _, ok := s.files.read_from(file, 0, 256 << 10, context.temp_allocator)
	if !ok {
		return .Prefab
	}
	text := string(data)
	if !gd.is_binary(data) {
		// The root's type: the first [node] tag's.
		if at := strings.index(text, "\n[node "); at >= 0 {
			line := text[at + 1:]
			if end := strings.index_byte(line, '\n'); end >= 0 {
				line = line[:end]
			}
			if t := strings.index(line, "type=\""); t >= 0 {
				root_type := line[t + 6:]
				if q := strings.index_byte(root_type, '"'); q >= 0 {
					root_type = root_type[:q]
				}
				if root_type == "Control" || root_type == "CanvasLayer" || strings.has_suffix(root_type, "2D") || strings.has_suffix(root_type, "Container") {
					return .Other
				}
			}
		}
	}
	for marker in ([]string{"WorldEnvironment", "DirectionalLight3D", "DirectionalLight\"", "Camera3D", "GridMap"}) {
		if strings.contains(text, marker) {
			return .Scene
		}
	}
	return .Prefab
}

// ---- reading documents -------------------------------------------------------------------

// The document at a res:// path, read once; nil when it can't be.
godot_file :: proc(s: Services, src: ^Godot_Source, res: string) -> ^gi.File {
	sync.mutex_lock(&src.lock)
	defer sync.mutex_unlock(&src.lock)
	return godot_file_locked(s, src, res)
}

@(private = "file")
godot_file_locked :: proc(s: Services, src: ^Godot_Source, res: string) -> ^gi.File {
	if f, ok := src.docs[res]; ok {
		return f
	}
	context.allocator = src.allocator
	key := strings.clone(res)
	src.docs[key] = nil
	read := godot_read_path(src, res)
	data, ok := s.files.read_file(godot_disk_path(src, read, context.temp_allocator), context.allocator)
	if !ok {
		return nil
	}
	doc, error := gd.read(data)
	if error != "" {
		append(&src.notes, fmt.aprintf("%s: %s", res, error))
		return nil
	}
	f := new(gi.File)
	f.path = key
	f.doc = doc
	src.docs[key] = f
	return f
}

// The loader the domain's scene rules read files with.
@(private)
Godot_Loader_Data :: struct {
	s:   Services,
	src: ^Godot_Source,
}

godot_loader :: proc(data: ^Godot_Loader_Data) -> gi.Loader {
	return {
		data = data,
		load = proc(data: rawptr, path: string) -> ^gi.File {
			d := (^Godot_Loader_Data)(data)
			return godot_file(d.s, d.src, path)
		},
		model = proc(data: rawptr, path: string) -> (^gi.File, bool) {
			d := (^Godot_Loader_Data)(data)
			m := godot_model_scene(d.s, d.src, path)
			return m.file, m.whole
		},
	}
}

// A model file as a scene: the scene Godot imported it as, or, in a
// project never opened in Godot, one made from the file itself (glTF);
// whole when it has a skeleton or clips.
godot_model_scene :: proc(s: Services, src: ^Godot_Source, res: string) -> Godot_Model_Scene {
	sync.mutex_lock(&src.lock)
	if m, ok := src.model_scenes[res]; ok {
		sync.mutex_unlock(&src.lock)
		return m
	}
	sync.mutex_unlock(&src.lock)
	m := Godot_Model_Scene {
		whole = true,
	}
	if imp, ok := src.imports[res]; ok && imp.path != "" && s.files.kind(godot_disk_path(src, imp.path, context.temp_allocator)) == .File {
		m.file = godot_file(s, src, res)
		if m.file != nil {
			m.whole = false
			for n in m.file.doc.nodes {
				if n.type == "Skeleton3D" {
					m.whole = true
				}
				if n.type == "AnimationPlayer" {
					for p in n.props {
						if strings.has_prefix(p.name, "libraries") || strings.has_prefix(p.name, "anims/") {
							m.whole = true
						}
					}
				}
			}
		}
	} else {
		m.file, m.whole = godot_source_scene(s, src, res)
	}
	sync.mutex_lock(&src.lock)
	src.model_scenes[strings.clone(res, src.allocator)] = m
	sync.mutex_unlock(&src.lock)
	return m
}
