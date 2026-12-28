package usecases

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:time"

import "../domain/importer"
import ui "../domain/unityimport"
import uf "../formats/unity"

// The Unity importer's sources: a .unitypackage (unpacked once into
// toolgun's cache), a project folder (Assets with .meta guids), and a built
// game's _Data folder or asset bundles, which AssetRipper exports as a
// project first (its parsers cover every Unity version, texture format and
// stripped type tree; measured faster than UnityPy on the same games).
// Every source is then read the same way, as a project.

Unity_Source_Kind :: enum u8 {
	Package,
	Project,
	Game,
}

UNITY_SOURCE_NAMES := [Unity_Source_Kind]string {
	.Package = "Unity package",
	.Project = "Unity project",
	.Game    = "Unity game data (exported with AssetRipper)",
}

Unity_Source :: struct {
	kind:     Unity_Source_Kind,
	// What was opened, and the project root its files are read from (the
	// folder holding Assets).
	path:     string,
	root:     string,
	name:     string,
	version:  uf.Version,
	pipeline: ui.Pipeline,
	// The project renders in gamma space: ProjectSettings' m_ActiveColorSpace
	// 0, or, without it (a package, a bare folder), the built-in pipeline,
	// whose default it is.
	gamma:    bool,
	// Asset path by guid, and each asset's .meta read when first needed.
	guids:    map[string]string,
	metas:    map[string]uf.Meta,
	lock:     sync.Mutex,
	catalog:  importer.Catalog,
	seconds:  f64,
	// What opening took apart: unpacking, exporting, listing.
	timings:  [dynamic]Unity_Timing,
	// What the source's tables come from (shared by the import's threads).
	allocator: runtime.Allocator,
}

Unity_Timing :: struct {
	stage:   string,
	seconds: f64,
}

// Where toolgun keeps unpacked packages and exported games.
unity_cache_folder :: proc(s: Services, allocator := context.allocator) -> string {
	return join({s.env.config_directory(context.temp_allocator), "cache", "unity"}, allocator)
}

// What a path is: a package (or its first split part), a project or a
// folder in one, or a game's data (a _Data folder, a folder of bundles, a
// bundle file).
unity_source_kind :: proc(s: Services, path: string) -> (kind: Unity_Source_Kind, root: string, ok: bool) {
	lower := strings.to_lower(path, context.temp_allocator)
	if s.files.kind(path) == .File {
		if strings.has_suffix(lower, ".unitypackage") || strings.contains(lower, ".unitypackage.") {
			return .Package, "", true
		}
		head, _, read := s.files.read_from(path, 0, 16, context.temp_allocator)
		if read && (strings.has_prefix(string(head), "UnityFS") || strings.has_prefix(string(head), "UnityWeb") || strings.has_prefix(string(head), "UnityRaw")) {
			return .Game, "", true
		}
		if read && len(head) >= 2 && head[0] == 0x1f && head[1] == 0x8b {
			return .Package, "", true
		}
		// An Android build: AssetRipper reads the APK as it is.
		if read && strings.has_suffix(lower, ".apk") && strings.has_prefix(string(head), "PK") {
			return .Game, "", true
		}
		return {}, "", false
	}
	if s.files.kind(path) != .Directory {
		return {}, "", false
	}
	// An unpacked APK, or its assets folder: the data is in assets/bin/Data.
	for data in ([2][]string{{path, "assets", "bin", "Data"}, {path, "bin", "Data"}}) {
		if s.files.kind(join(data, context.temp_allocator)) == .Directory {
			return .Game, "", true
		}
	}
	// A project, its Assets folder, or a folder inside Assets.
	at := path
	for _ in 0 ..< 32 {
		if filepath.base(at) == "Assets" {
			return .Project, filepath.dir(at), true
		}
		if at == path && s.files.kind(join({at, "Assets"}, context.temp_allocator)) == .Directory {
			return .Project, at, true
		}
		parent := filepath.dir(at)
		if parent == at || parent == "" || parent == "." {
			break
		}
		at = parent
	}
	// A loose Assets-like folder: files with .meta beside them.
	entries, _ := s.files.list_directory(path, context.temp_allocator)
	for e in entries {
		name := strings.to_lower(e.name, context.temp_allocator)
		if strings.has_suffix(name, "_data") && e.kind == .Directory || name == "globalgamemanagers" || strings.has_suffix(name, ".unity3d") || strings.has_suffix(name, ".assets") || strings.has_suffix(name, ".bundle") || strings.has_suffix(name, ".ab") {
			return .Game, "", true
		}
	}
	for e in entries {
		if strings.has_suffix(e.name, ".meta") {
			return .Project, path, true
		}
	}
	return {}, "", false
}

// Opens a source and lists what it holds. ripper_log gets AssetRipper's
// lines while a game exports.
unity_open :: proc(s: Services, path: string, progress: ^Progress = nil, ripper_log: Line_Handler = {}, allocator := context.allocator) -> (src: Unity_Source, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	src.path = s.files.absolute_path(path, context.allocator)
	src.guids = make(map[string]string, 1024)
	src.metas = make(map[string]uf.Meta, 1024)
	src.timings = make([dynamic]Unity_Timing)
	src.allocator = allocator
	if s.files.kind(src.path) == .Missing {
		return src, fmt.aprintf("%s does not exist", path)
	}
	kind, root, ok := unity_source_kind(s, src.path)
	if !ok {
		return src, fmt.aprintf("%s is not a Unity package, project or game: no .unitypackage, Assets folder, .meta files, _Data folder or asset bundle there", path)
	}
	src.kind = kind
	src.name = filepath.stem(src.path)
	if strings.contains(strings.to_lower(src.name, context.temp_allocator), ".unitypackage") {
		src.name = src.name[:strings.index(strings.to_lower(src.name, context.temp_allocator), ".unitypackage")]
	}
	stage := time.tick_now()
	switch kind {
	case .Package:
		root, error = unpack_package(s, src.path)
		append(&src.timings, Unity_Timing{"unpack", time.duration_seconds(time.tick_since(stage))})
	case .Game:
		root, error = export_game(s, src.path, progress, ripper_log)
		append(&src.timings, Unity_Timing{"export (AssetRipper)", time.duration_seconds(time.tick_since(stage))})
		if strings.has_suffix(strings.to_lower(src.name, context.temp_allocator), "_data") {
			src.name = src.name[:len(src.name) - 5]
		}
	case .Project:
		if filepath.base(src.path) != "Assets" && src.path != root {
			src.name = filepath.base(src.path)
		} else {
			src.name = filepath.base(root)
		}
	}
	if error != "" {
		return
	}
	src.root = root
	if text, read := s.files.read_file(join({root, "ProjectSettings", "ProjectVersion.txt"}, context.temp_allocator), context.temp_allocator); read {
		src.version = uf.parse_version(string(text))
	}
	src.pipeline = .Builtin
	if text, read := s.files.read_file(join({root, "Packages", "manifest.json"}, context.temp_allocator), context.temp_allocator); read {
		switch {
		case strings.contains(string(text), "render-pipelines.high-definition"):
			src.pipeline = .High_Definition
		case strings.contains(string(text), "render-pipelines.universal"), strings.contains(string(text), "render-pipelines.lightweight"):
			src.pipeline = .Universal
		}
	}
	src.gamma = src.pipeline == .Builtin
	if text, read := s.files.read_file(join({root, "ProjectSettings", "ProjectSettings.asset"}, context.temp_allocator), context.temp_allocator); read {
		if linear, found := uf.read_color_space(string(text)); found {
			src.gamma = !linear
		}
	}
	stage = time.tick_now()
	// A folder inside Assets lists only what is under it.
	scope := unity_assets_root(s, &src)
	if kind == .Project && src.path != root {
		scope = src.path
	}
	list_assets(s, &src, scope, progress)
	if progress_cancelled(progress) {
		return src, "Cancelled"
	}
	append(&src.timings, Unity_Timing{"list", time.duration_seconds(time.tick_since(stage))})
	src.seconds = time.duration_seconds(time.tick_since(start))
	return src, ""
}

// Loose folders with .meta files are already the asset root.
@(private)
unity_assets_root :: proc(s: Services, src: ^Unity_Source) -> string {
	assets := join({src.root, "Assets"})
	if src.kind == .Project && s.files.kind(assets) != .Directory {
		return src.root
	}
	return assets
}

// ---- packages ------------------------------------------------------------------------------

// Fingerprint every split part, not just .001: replacing a later part
// must invalidate the unpacked project too.
@(private = "file")
package_parts :: proc(s: Services, path: string) -> (parts: []string, stamp: string) {
	ext := filepath.ext(path)
	split := len(ext) == 4 && ext[1] >= '0' && ext[1] <= '9'
	list := make([dynamic]string, context.temp_allocator)
	b := strings.builder_make(context.temp_allocator)
	for n := 1; n < 1000; n += 1 {
		part := path
		if split {
			part = fmt.tprintf("%s.%03d", path[:len(path) - 4], n)
		}
		entry, ok := s.files.stat(part, context.temp_allocator)
		if !ok {
			break
		}
		modified, _ := s.files.modified(part)
		fmt.sbprintfln(&b, "%s %d %d", part, entry.size, modified)
		append(&list, part)
		if !split {
			break
		}
	}
	return list[:], strings.to_string(b)
}

// Unpacks a package into the cache as a project (Assets/... with .meta
// files, previews in .previews/<guid>.png) unless it already is.
@(private = "file")
unpack_package :: proc(s: Services, path: string) -> (root: string, error: string) {
	parts, stamp := package_parts(s, path)
	if len(parts) == 0 {
		return "", fmt.aprintf("cannot read %s or its first part", path)
	}
	key := ui.safe_name(filepath.base(path), context.temp_allocator)
	root = join({unity_cache_folder(s, context.temp_allocator), "packages", fmt.tprintf("%s_%08x", key, u32(hash_text(stamp)))})
	marker := join({root, ".toolgun-unpacked"}, context.temp_allocator)
	if text, ok := s.files.read_file(marker, context.temp_allocator); ok && string(text) == stamp {
		return root, ""
	}
	// The entries borrow the inflated archive. Free both together, on
	// failure as well as success, without retaining them in the browser.
	archive: virtual.Arena
	if virtual.arena_init_growing(&archive) != nil {
		return "", "out of memory"
	}
	defer virtual.arena_destroy(&archive)
	compressed := make([dynamic]byte, runtime.heap_allocator())
	defer delete(compressed)
	data: []byte
	for part in parts {
		bytes, read := s.files.read_file(part, runtime.heap_allocator())
		if !read {
			return "", fmt.aprintf("cannot read %s", part)
		}
		if len(parts) == 1 {
			data = bytes
		} else {
			append(&compressed, ..bytes)
			delete(bytes, runtime.heap_allocator())
			data = compressed[:]
		}
	}
	entries, read_error := uf.read_package(data, virtual.arena_allocator(&archive))
	if len(parts) == 1 {
		delete(data, runtime.heap_allocator())
	}
	if read_error != "" {
		return "", fmt.aprintf("%s: %s", path, read_error)
	}
	s.files.remove_tree(root)
	written := 0
	for e in entries {
		if e.path == "" || strings.contains(e.path, "..") {
			continue
		}
		target := join({root, e.path}, context.temp_allocator)
		if e.asset != nil {
			if !write_bytes(s, target, e.asset) {
				return "", fmt.aprintf("cannot write %s", target)
			}
			written += 1
		} else {
			s.files.make_directory(target)
		}
		if e.meta != nil && !write_bytes(s, strings.concatenate({target, ".meta"}, context.temp_allocator), e.meta) {
			return "", fmt.aprintf("cannot write %s.meta", target)
		}
		if e.preview != nil && !write_bytes(s, join({root, ".previews", strings.concatenate({e.guid, ".png"}, context.temp_allocator)}, context.temp_allocator), e.preview) {
			return "", fmt.aprintf("cannot write the preview of %s", e.path)
		}
	}
	if written == 0 {
		return "", fmt.aprintf("%s holds no assets", path)
	}
	write_bytes(s, marker, transmute([]byte)stamp)
	return root, ""
}

@(private = "file")
hash_text :: proc(text: string) -> u64 {
	h: u64 = 0xcbf29ce484222325
	for c in transmute([]byte)text {
		h = (h ~ u64(c)) * 0x100000001b3
	}
	return h
}

// ---- built games ------------------------------------------------------------------------------

@(private = "file")
export_game :: proc(s: Services, path: string, progress: ^Progress, log: Line_Handler) -> (root: string, error: string) {
	if s.ripper.export == nil {
		return "", "reading a built game needs AssetRipper, which this build of toolgun cannot run"
	}
	modified, _ := s.files.modified(path)
	key := ui.safe_name(filepath.base(path), context.temp_allocator)
	out := join({unity_cache_folder(s, context.temp_allocator), "games", fmt.tprintf("%s_%08x", key, u32(hash_text(fmt.tprintf("%s %d", path, modified))))})
	root = join({out, "ExportedProject"})
	marker := join({out, ".toolgun-exported"}, context.temp_allocator)
	if s.files.kind(marker) == .File && s.files.kind(join({root, "Assets"}, context.temp_allocator)) == .Directory {
		return root, ""
	}
	tool := join({unity_cache_folder(s, context.temp_allocator), "assetripper"}, context.temp_allocator)
	s.files.remove_tree(out)
	if error = s.ripper.export(tool, {path}, out, log, progress); error != "" {
		return "", error
	}
	if s.files.kind(join({root, "Assets"}, context.temp_allocator)) != .Directory {
		return "", fmt.aprintf("AssetRipper exported nothing from %s", path)
	}
	write_bytes(s, marker, transmute([]byte)path)
	return root, ""
}

// ---- the catalog ------------------------------------------------------------------------------

@(private = "file")
SKIPPED_UNITY_FOLDERS := [?]string{"Library", "Temp", "Logs", "obj", "Build", "Builds", ".git", ".vs", ".idea", "UserSettings", "Editor Default Resources"}

@(private = "file")
list_assets :: proc(s: Services, src: ^Unity_Source, folder: string, progress: ^Progress) {
	c := &src.catalog
	c.source = src.path
	c.root = src.root
	c.kind = UNITY_SOURCE_NAMES[src.kind]
	c.assets = make([dynamic]importer.Asset, 0, 1024)
	c.notes = make([dynamic]string)
	previews := join({src.root, ".previews"}, context.temp_allocator)
	has_previews := s.files.kind(previews) == .Directory
	// Every guid of the project (references reach outside a listed folder).
	walk_guids :: proc(s: Services, src: ^Unity_Source, at: string, depth: int, progress: ^Progress) {
		if progress_cancelled(progress) {
			return
		}
		entries, ok := s.files.list_directory(at, context.temp_allocator)
		if !ok || depth > 40 {
			return
		}
		for e in entries {
			full := join({at, e.name})
			if e.kind == .Directory {
				if !slice.contains(SKIPPED_UNITY_FOLDERS[:], e.name) && !strings.has_prefix(e.name, ".") {
					walk_guids(s, src, full, depth + 1, progress)
				}
				continue
			}
			if !strings.has_suffix(e.name, ".meta") {
				continue
			}
			head, _, read := s.files.read_from(full, 0, 256, context.temp_allocator)
			if !read {
				continue
			}
			text := string(head)
			if at_guid := strings.index(text, "guid: "); at_guid >= 0 {
				g := text[at_guid + 6:]
				if end := strings.index_any(g, "\r\n "); end >= 0 {
					g = g[:end]
				}
				if len(g) == 32 {
					src.guids[strings.clone(g)] = full[:len(full) - 5]
				}
			}
		}
	}
	assets := unity_assets_root(s, src)
	walk_guids(s, src, assets, 0, progress)
	if assets != src.root && s.files.kind(join({src.root, "Packages"}, context.temp_allocator)) == .Directory {
		walk_guids(s, src, join({src.root, "Packages"}, context.temp_allocator), 0, progress)
	}
	for guid, asset in src.guids {
		if progress_cancelled(progress) {
			return
		}
		if !strings.has_prefix(asset, folder) || len(asset) <= len(folder) || asset[len(folder)] != filepath.SEPARATOR {
			continue
		}
		entry, ok := s.files.stat(asset, context.temp_allocator)
		if !ok || entry.kind != .File {
			continue
		}
		kind, format := unity_asset_kind(s, asset)
		if format == "" {
			continue
		}
		rel, _ := filepath.rel(src.root, asset, context.temp_allocator)
		rel = forward_slashes(rel)
		size := entry.size
		a := importer.Asset {
			id        = guid,
			name      = strings.clone(filepath.stem(asset)),
			path      = strings.clone(rel),
			folder    = strings.clone(filepath.dir(rel) == "." ? "" : forward_slashes(filepath.dir(rel))),
			kind      = kind,
			format    = format,
			size      = size,
			triangles = -1,
			file      = asset,
		}
		if has_previews {
			p := join({previews, strings.concatenate({guid, ".png"}, context.temp_allocator)})
			if s.files.kind(p) == .File {
				a.preview = p
			} else {
				delete(p)
			}
		}
		append(&c.assets, a)
		progress_step(progress)
	}
	importer.catalog_finish(c)
}

// An asset's kind and format by its extension, and for .asset files by the
// class their YAML holds. format "" leaves it out (folders, .meta).
unity_asset_kind :: proc(s: Services, path: string) -> (kind: importer.Asset_Kind, format: string) {
	ext := strings.to_lower(filepath.ext(path), context.temp_allocator)
	switch ext {
	case ".fbx":
		return .Model, "FBX"
	case ".obj":
		return .Model, "OBJ"
	case ".dae":
		return .Model, "Collada"
	case ".blend":
		return .Model, "Blender"
	case ".prefab":
		return .Prefab, "Prefab"
	case ".unity":
		return .Scene, "Scene"
	case ".mat":
		return .Material, "Material"
	case ".png", ".jpg", ".jpeg", ".tga", ".psd", ".tif", ".tiff", ".bmp", ".dds":
		return .Texture, strings.to_upper(ext[1:])
	case ".exr", ".hdr", ".gif":
		// Baked light, skies and animated images: toolgun decodes none of them.
		return .Other, strings.to_upper(ext[1:])
	case ".anim":
		return .Animation, "Clip"
	case ".controller":
		return .Animation, "Controller"
	case ".wav", ".mp3", ".ogg", ".aif", ".aiff", ".flac":
		return .Audio, strings.to_upper(ext[1:])
	case ".mesh":
		return .Model, "Mesh"
	case ".asset":
		head, _, ok := s.files.read_from(path, 0, 200, context.temp_allocator)
		if ok {
			switch {
			case strings.contains(string(head), "!u!43 "):
				return .Model, "Mesh"
			case strings.contains(string(head), "!u!74 "):
				return .Animation, "Clip"
			case strings.contains(string(head), "!u!90 "):
				return .Other, "Avatar"
			case strings.contains(string(head), "!u!28 "):
				// A texture kept as an asset (a font's atlas), no image file.
				return .Other, "Texture"
			}
		}
		return .Other, "Asset"
	case ".meta", "":
		return .Other, ""
	case ".cs", ".js", ".dll", ".asmdef", ".shader", ".cginc", ".hlsl", ".shadergraph", ".shadersubgraph", ".compute":
		return .Other, strings.to_upper(ext[1:])
	}
	return .Other, strings.to_upper(ext[1:])
}

@(private = "file")
forward_slashes :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
}

// An asset's .meta, read once.
unity_meta :: proc(s: Services, src: ^Unity_Source, asset: string) -> uf.Meta {
	sync.mutex_lock(&src.lock)
	defer sync.mutex_unlock(&src.lock)
	if m, ok := src.metas[asset]; ok {
		return m
	}
	m: uf.Meta
	if text, ok := s.files.read_file(strings.concatenate({asset, ".meta"}, context.temp_allocator), context.temp_allocator); ok {
		m = uf.read_meta(string(text), src.allocator)
	}
	src.metas[strings.clone(asset, src.allocator)] = m
	return m
}
