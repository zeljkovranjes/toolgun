package usecases

import "base:runtime"
import "core:fmt"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../domain"
import mat "../domain/material"
import "../formats/dmx"
import "../formats/fbx"
import "../formats/gltf"
import "../formats/model"
import "../formats/obj"
import "../formats/texture"
import "../formats/unity"
import "../formats/unreal"
import "../formats/vmdl"

// ---- scanning --------------------------------------------------------------------------------------

// A model file whose materials were read, with the name each material has in
// it (what ModelDoc remaps from).
Material_Model :: struct {
	path:      string,
	// Into Material_Session.materials, and the material's name in the file.
	materials: []int,
	names:     []string,
	// Per material its model.Material.id; nil where the names tell.
	ids:       []int,
	// Per material, other names ModelDoc gives it: an FBX material with a
	// colour texture is named after that texture's path, .vmat for its
	// extension (C:/Users/aser/.../SCARL_..._AlbedoTransp.vmat), so its
	// remap needs that name too.
	aliases:   [][]string,
}

// What a scan found: every material in one shape, the models they came
// from, and the images embedded in models (by their "embedded:" key).
Material_Session :: struct {
	roots:     []string,
	materials: [dynamic]mat.Material,
	models:    [dynamic]Material_Model,
	embedded:  map[string][]byte,
	images:    []string,
	notes:     [dynamic]string,
	counts:    [mat.Source_Format]int,
	seconds:   f64,
}

// Folders a scan never enters: version control, Unity's caches, build output.
@(private = "file")
SKIPPED_FOLDERS := [?]string{".git", ".svn", "Library", "Temp", "obj", "bin", "node_modules", "Logs", ".vs", ".idea", "__MACOSX"}

@(private = "file")
Scan :: struct {
	s:          Services,
	session:    ^Material_Session,
	files:      [dynamic]string,
	// Images by lower-case base name and by lower-case stem.
	by_name:    map[string][dynamic]string,
	by_stem:    map[string][dynamic]string,
	used:       map[string]bool,
	// Unity: assets by guid, texture import settings, shader names.
	guids:      map[string]string,
	texture_meta: map[string]unity.Texture_Meta,
	shaders:    map[string]string,
	// Unity: whether each project (by its root) renders in gamma space.
	gamma:      map[string]bool,
	// Walking the folders around a single file: only images and .meta files
	// are taken, as places to find its textures, not as sources. A file
	// under a folder given as a source is a source all the same.
	nearby:     bool,
	around:     map[string]bool,
	given:      map[string]bool,
	// Only what the files themselves name or hold.
	linked_only: bool,
}

@(private = "file")
walk :: proc(sc: ^Scan, path: string, depth: int) {
	if depth > 24 || len(sc.files) > 200_000 {
		return
	}
	entries, ok := sc.s.files.list_directory(path, context.temp_allocator)
	if !ok {
		return
	}
	for e in entries {
		full := join({path, e.name})
		switch e.kind {
		case .Directory:
			if e.link || slice.contains(SKIPPED_FOLDERS[:], e.name) || strings.has_prefix(e.name, ".") {
				continue
			}
			walk(sc, full, depth + 1)
		case .File:
			if sc.nearby {
				if !mat.is_image_file(full) && extension(full) != ".meta" {
					continue
				}
				if !sc.given[full] {
					sc.around[full] = true
				}
			} else {
				sc.given[full] = true
				delete_key(&sc.around, full)
			}
			append(&sc.files, full)
		case .Missing, .Other:
		}
	}
}

@(private = "file")
extension :: proc(path: string) -> string {
	return strings.to_lower(filepath.ext(path), context.temp_allocator)
}

// Reads every material under paths (files or folders): glTF/GLB, FBX, OBJ
// with its MTL, Unity .mat (with the pack's .meta guids), Unreal JSON and
// UModel .mat, and the images no material names, grouped into texture sets
// by their suffixes.
// linked_only leaves out guesses: the images no material names.
material_scan :: proc(s: Services, paths: []string, allocator := context.allocator, linked_only := false) -> (session: Material_Session, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	session.materials = make([dynamic]mat.Material)
	session.models = make([dynamic]Material_Model)
	session.embedded = make(map[string][]byte)
	session.notes = make([dynamic]string)
	roots := make([dynamic]string)
	sc := Scan {
		s       = s,
		session = &session,
		files   = make([dynamic]string),
		by_name = make(map[string][dynamic]string),
		by_stem = make(map[string][dynamic]string),
		used    = make(map[string]bool),
		guids   = make(map[string]string),
		texture_meta = make(map[string]unity.Texture_Meta),
		shaders = make(map[string]string),
		gamma   = make(map[string]bool),
		around  = make(map[string]bool),
		given   = make(map[string]bool),
		linked_only = linked_only,
	}
	for p in paths {
		absolute := s.files.absolute_path(p, context.allocator)
		switch s.files.kind(absolute) {
		case .Missing:
			return session, fmt.aprintf("%s does not exist", p)
		case .Directory:
			append(&roots, absolute)
			walk(&sc, absolute, 0)
		case .File, .Other:
			append(&roots, filepath.dir(absolute))
			sc.given[absolute] = true
			delete_key(&sc.around, absolute)
			append(&sc.files, absolute)
			// A model's textures may sit in the folders around it.
			if mat.is_image_file(absolute) == false {
				folder := filepath.dir(absolute)
				sc.nearby = true
				walk(&sc, folder, 22)
				for sub in ([]string{"textures", "Textures", "texture", "materials", "Materials", "maps", "images"}) {
					candidate := join({folder, sub})
					if s.files.kind(candidate) == .Directory {
						walk(&sc, candidate, 0)
					}
					candidate = join({filepath.dir(folder), sub})
					if s.files.kind(candidate) == .Directory {
						walk(&sc, candidate, 0)
					}
				}
				sc.nearby = false
			}
		}
	}
	session.roots = roots[:]
	images := make([dynamic]string)
	seen := make(map[string]bool, len(sc.files), context.temp_allocator)
	unique := 0
	for f in sc.files {
		if f in seen {
			continue
		}
		seen[f] = true
		// The model pass must see the same unique inputs as the image
		// pass, including when a file and its parent were both given.
		sc.files[unique] = f
		unique += 1
		ext := extension(f)
		switch {
		case mat.is_image_extension(ext):
			append(&images, f)
			name := strings.to_lower(filepath.base(f))
			if name not_in sc.by_name {
				sc.by_name[name] = make([dynamic]string)
			}
			append(&sc.by_name[name], f)
			stem := strings.to_lower(mat.image_stem(f))
			if stem not_in sc.by_stem {
				sc.by_stem[stem] = make([dynamic]string)
			}
			append(&sc.by_stem[stem], f)
		case ext == ".meta":
			data, ok := s.files.read_file(f, context.temp_allocator)
			if !ok {
				continue
			}
			asset := f[:len(f) - len(".meta")]
			meta := unity.read_texture_meta(string(data))
			if meta.guid != "" {
				sc.guids[strings.clone(meta.guid)] = asset
				if mat.is_image_file(asset) {
					meta.guid = strings.clone(meta.guid)
					sc.texture_meta[asset] = meta
				}
			}
		}
	}
	resize(&sc.files, unique)
	session.images = images[:]
	// Unity shaders by guid, for the materials' origin.
	for guid, asset in sc.guids {
		if extension(asset) == ".shader" {
			if data, ok := s.files.read_file(asset, context.temp_allocator); ok {
				sc.shaders[guid] = strings.clone(unity.shader_name(string(data)))
			}
		} else if extension(asset) == ".shadergraph" {
			sc.shaders[guid] = strings.clone(strings.concatenate({"Shader Graphs/", mat.image_stem(asset)}, context.temp_allocator))
		}
	}
	for f in sc.files {
		ext := extension(f)
		switch ext {
		case ".mat":
			scan_mat(&sc, f)
		case ".json":
			scan_json(&sc, f)
		case ".gltf", ".glb", ".vrm":
			scan_gltf(&sc, f)
		case ".fbx":
			scan_fbx(&sc, f)
		case ".obj":
			scan_obj(&sc, f)
		}
	}
	if linked_only {
		session.seconds = time.duration_seconds(time.tick_since(start))
		return session, ""
	}
	// Images no material names: texture sets of their own, when the scan
	// found no other materials, or when they make a set of several maps.
	free_images := make([dynamic]string, context.temp_allocator)
	for img in images {
		if !sc.used[img] {
			append(&free_images, img)
		}
	}
	any_materials := len(session.materials) > 0
	sets := mat.group_texture_sets(free_images[:], proc(path: string) -> string {return filepath.dir(path)}, context.temp_allocator)
	// Materials from models whose links all failed take a texture set (the
	// Weapon Importer's texture-set matching), in three rounds: the set their
	// own name matches best; then, among the sets around the model, the one
	// the dead links' folders and names and the model's file name match
	// (Material.001 linked to C:\...\remington-870\... in remington.fbx
	// takes remington), the strongest claims first; then the one set left
	// around the model.
	taken_sets := make([]bool, len(sets), context.temp_allocator)
	unlinked :: proc(m: mat.Material) -> bool {
		return m.missing_textures > 0 && !mat.has(m.color) && !mat.has(m.normal)
	}
	take :: proc(m: ^mat.Material, set: mat.Texture_Set) {
		for f in set.files {
			mat.assign(m, f.role, f.path, f.convention)
		}
		// The constants beside dead links are the exporter's unused socket
		// values, not the look (Blender wrote the SCAR-H's 0.44 grey tint,
		// mirror roughness and a faint glow over the whole gun): the set's
		// maps stand alone, and a roughness that was a texture is unknown.
		if mat.has(m.color) {
			m.color_factor = {1, 1, 1, m.color_factor.a}
		}
		if mat.has(m.metalness) {
			m.metalness_factor = 1
		}
		if mat.has(m.roughness) {
			m.roughness_factor = 1
		} else {
			for link in m.missing_links {
				lower := strings.to_lower(link, context.temp_allocator)
				if strings.contains(lower, "rough") || strings.contains(lower, "smooth") || strings.contains(lower, "gloss") {
					m.roughness_factor = 0.5
				}
			}
		}
		if !mat.has(m.emissive) {
			m.emissive_strength = 0
		}
		append(&m.notes, fmt.aprintf("its texture links lead nowhere: took the texture set %s", set.name))
	}
	// Sets in the model's folder, beside it or under the folder holding it
	// (pack/models/x.fbx and pack/textures/x_col.png).
	around :: proc(m: mat.Material, set: mat.Texture_Set) -> bool {
		home := filepath.dir(filepath.dir(m.source))
		return set.folder == filepath.dir(m.source) || strings.has_prefix(set.folder, home) && len(set.folder) > len(home) && (set.folder[len(home)] == '/' || set.folder[len(home)] == '\\')
	}
	for &m in session.materials {
		if !unlinked(m) {
			continue
		}
		best, best_score := -1, 0
		for set, i in sets {
			score := name_overlap(m.name, set.name)
			if score > best_score || score == best_score && score > 0 && around(m, set) && !around(m, sets[best]) {
				best, best_score = i, score
			}
		}
		if best >= 0 {
			take(&m, sets[best])
			taken_sets[best] = true
		}
	}
	Claim :: struct {
		material, set, score: int,
	}
	claims := make([dynamic]Claim, context.temp_allocator)
	for m, k in session.materials {
		if !unlinked(m) {
			continue
		}
		links := strings.join(m.missing_links[:], " ", context.temp_allocator)
		links, _ = strings.replace_all(links, "\\", " ", context.temp_allocator)
		links, _ = strings.replace_all(links, "/", " ", context.temp_allocator)
		model := filepath.stem(m.source)
		for set, i in sets {
			if taken_sets[i] || !around(m, set) {
				continue
			}
			if score := 2 * name_overlap(links, set.name) + name_overlap(model, set.name); score > 0 {
				append(&claims, Claim{k, i, score})
			}
		}
	}
	slice.sort_by(claims[:], proc(a, b: Claim) -> bool {return a.score > b.score})
	for c in claims {
		m := &session.materials[c.material]
		if taken_sets[c.set] || !unlinked(m^) {
			continue
		}
		take(m, sets[c.set])
		taken_sets[c.set] = true
	}
	for &m in session.materials {
		if !unlinked(m) {
			continue
		}
		only := -1
		for set, i in sets {
			if taken_sets[i] || !around(m, set) {
				continue
			}
			if only >= 0 {
				only = -2
				break
			}
			only = i
		}
		if only >= 0 {
			take(&m, sets[only])
			taken_sets[only] = true
		}
	}
	for set, i in sets {
		if taken_sets[i] {
			continue
		}
		if any_materials && len(set.files) < 2 || sc.around[set.files[0].path] {
			continue
		}
		// The sets live in scratch memory; the session keeps its own copies.
		m := mat.from_set(set, strings.clone(set.folder))
		m.name = strings.clone(set.name)
		append(&session.materials, m)
		session.counts[.Loose] += 1
	}
	session.seconds = time.duration_seconds(time.tick_since(start))
	return session, ""
}

// How many distinctive words two names share.
@(private = "file")
name_overlap :: proc(a, b: string) -> int {
	generic :: proc(t: string) -> bool {
		switch t {
		case "material", "mat", "default", "mtl", "obj", "mesh", "model", "lod", "lod0", "tex", "texture", "t", "m", "mi", "base", "color", "map", "low", "high", "lp", "hp":
			return true
		}
		return len(t) < 2 || strings.trim_left(t, "0123456789") == ""
	}
	score := 0
	tb := mat.tokens_of(b)
	for t in mat.tokens_of(a) {
		if generic(t) {
			continue
		}
		for u in tb {
			if u == t || len(t) > 3 && strings.has_prefix(u, t) || len(u) > 3 && strings.has_prefix(t, u) {
				score += 1
				break
			}
		}
	}
	return score
}

// Finds a texture a material names: as written beside the file that names
// it, else by its file name anywhere in the scanned folders (the nearest),
// else by its stem with another extension (a .psd named, a .png shipped).
@(private = "file")
find_image :: proc(sc: ^Scan, from_folder, reference: string) -> string {
	ref := strings.trim_space(reference)
	if ref == "" {
		return ""
	}
	ref, _ = strings.replace_all(ref, "\\", "/", context.temp_allocator)
	if filepath.is_abs(ref) && sc.s.files.kind(ref) == .File {
		return ref
	}
	if !filepath.is_abs(ref) && !strings.contains(ref, ":") {
		joined := join({from_folder, ref})
		if sc.s.files.kind(joined) == .File {
			sc.used[joined] = true
			return joined
		}
	}
	nearest :: proc(candidates: []string, folder: string) -> string {
		best, best_score := "", -1
		for c in candidates {
			score := 0
			for i in 0 ..< min(len(c), len(folder)) {
				if c[i] != folder[i] {
					break
				}
				score += 1
			}
			if score > best_score {
				best, best_score = c, score
			}
		}
		return best
	}
	base := strings.to_lower(base_name(ref), context.temp_allocator)
	if list, ok := sc.by_name[base]; ok && len(list) > 0 {
		found := nearest(list[:], from_folder)
		sc.used[found] = true
		return found
	}
	stem := strings.to_lower(mat.image_stem(base), context.temp_allocator)
	if list, ok := sc.by_stem[stem]; ok && len(list) > 0 {
		found := nearest(list[:], from_folder)
		sc.used[found] = true
		return found
	}
	return ""
}

@(private = "file")
missing_note :: proc(m: ^mat.Material, reference: string) {
	append(&m.notes, fmt.aprintf("texture %s is not in the scanned folders", reference))
	append(&m.missing_links, strings.clone(reference))
	m.missing_textures += 1
}

@(private = "file")
scan_mat :: proc(sc: ^Scan, path: string) {
	data, ok := sc.s.files.read_file(path, context.allocator)
	if !ok {
		return
	}
	text := string(data)
	if strings.has_prefix(text, "%YAML") || strings.contains(text[:min(len(text), 512)], "Material:") {
		u, error := unity.read_material(text)
		if error != "" {
			append(&sc.session.notes, fmt.aprintf("%s: %s", path, error))
			return
		}
		shader := sc.shaders[u.shader_guid]
		if shader == "" {
			shader = unity.builtin_shader_name(u.shader_guid, u.shader_file_id)
		}
		Resolve :: struct {
			sc:   ^Scan,
			from: string,
		}
		r := Resolve{sc, filepath.dir(path)}
		m := mat.from_unity(u, shader, path, proc(data: rawptr, guid: string) -> mat.Unity_Texture {
			r := (^Resolve)(data)
			asset, found := r.sc.guids[guid]
			if !found {
				return {}
			}
			if r.sc.s.files.kind(asset) != .File || !mat.is_image_file(asset) {
				return {}
			}
			r.sc.used[asset] = true
			meta := r.sc.texture_meta[asset]
			return {path = asset, normal = meta.normal_map, flip = meta.flip_green, srgb = meta.srgb}
		}, &r, unity_gamma(sc, path))
		if m.name == "" {
			m.name = mat.image_stem(path)
		}
		for t in u.textures {
			if t.guid != "" && t.guid not_in sc.guids {
				append(&m.notes, fmt.aprintf("%s's texture (guid %s) is not in the pack", t.name, t.guid))
			}
		}
		append(&sc.session.materials, m)
		sc.session.counts[.Unity] += 1
		return
	}
	u, is_umodel := unreal.read_umodel(text, mat.image_stem(path))
	if is_umodel {
		add_unreal(sc, u, path)
	}
}

// Whether the Unity project holding path renders in gamma space: its
// ProjectSettings' m_ActiveColorSpace (read once per project), else the
// built-in pipeline's default, gamma.
@(private = "file")
unity_gamma :: proc(sc: ^Scan, path: string) -> bool {
	at := strings.last_index(path, "/Assets/")
	if at < 0 {
		at = strings.last_index(path, "\\Assets\\")
	}
	if at < 0 {
		return true
	}
	root := path[:at]
	if gamma, seen := sc.gamma[root]; seen {
		return gamma
	}
	gamma := true
	if text, read := sc.s.files.read_file(join({root, "ProjectSettings", "ProjectSettings.asset"}, context.temp_allocator), context.temp_allocator); read {
		if linear, found := unity.read_color_space(string(text)); found {
			gamma = !linear
		}
	}
	sc.gamma[strings.clone(root)] = gamma
	return gamma
}

@(private = "file")
add_unreal :: proc(sc: ^Scan, u: unreal.Material, path: string) {
	Resolve :: struct {
		sc:   ^Scan,
		from: string,
	}
	r := Resolve{sc, filepath.dir(path)}
	m := mat.from_unreal(u, path, proc(data: rawptr, t: unreal.Texture_Parameter) -> string {
		r := (^Resolve)(data)
		// Exports keep the game's folders (Game/Props/T_X.png): by name.
		for ext in ([]string{".png", ".tga", ".jpg", ".jpeg", ".bmp", ".psd", ".dds"}) {
			if found := find_image(r.sc, r.from, strings.concatenate({t.texture, ext}, context.temp_allocator)); found != "" {
				return found
			}
		}
		return ""
	}, &r)
	for t in u.textures {
		found := false
		for f in ([]^mat.Map{&m.color, &m.normal, &m.roughness, &m.metalness, &m.occlusion, &m.emissive, &m.opacity, &m.height, &m.specular}) {
			found ||= strings.contains(strings.to_lower(f.file, context.temp_allocator), strings.to_lower(t.texture, context.temp_allocator))
		}
		if !found && t.name != "" {
			missing_note(&m, t.texture)
		}
	}
	append(&sc.session.materials, m)
	sc.session.counts[.Unreal] += 1
}

@(private = "file")
scan_json :: proc(sc: ^Scan, path: string) {
	data, ok := sc.s.files.read_file(path, context.allocator)
	if !ok {
		return
	}
	head := string(data[:min(len(data), 4096)])
	if !strings.contains(head, "Material") {
		return
	}
	list, error := unreal.read_json(data)
	if error != "" {
		return
	}
	for u in list {
		add_unreal(sc, u, path)
	}
}

// Keeps an image a model holds, under a key of its own: images of one file can
// share a name.
@(private = "file")
embed :: proc(session: ^Material_Session, path, name: string, data: []byte) -> string {
	key := fmt.aprintf("embedded:%s#%s", path, name)
	for n := 2;; n += 1 {
		kept, taken := session.embedded[key]
		if !taken || slice.equal(kept, data) {
			session.embedded[key] = data
			return key
		}
		key = fmt.aprintf("embedded:%s#%d_%s", path, n, name)
	}
}

@(private = "file")
add_model :: proc(sc: ^Scan, path: string, first: int, names: []string, aliases: [][]string = nil, ids: []int = nil) {
	indices := make([]int, len(names))
	for i in 0 ..< len(names) {
		indices[i] = first + i
	}
	append(&sc.session.models, Material_Model{path = path, materials = indices, names = names, aliases = aliases, ids = ids})
}

@(private = "file")
scan_gltf :: proc(sc: ^Scan, path: string) {
	data, ok := sc.s.files.read_file(path, context.allocator)
	if !ok {
		return
	}
	Loader_Data :: struct {
		s:      Services,
		folder: string,
	}
	ld := Loader_Data{sc.s, filepath.dir(path)}
	loader := gltf.Loader {
		data = &ld,
		procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
			ld := (^Loader_Data)(data)
			return ld.s.files.read_file(join({ld.folder, uri}, context.temp_allocator), context.allocator)
		},
	}
	file, error := gltf.read_materials(data, loader)
	if error != "" {
		append(&sc.session.notes, fmt.aprintf("%s: %s", path, error))
		return
	}
	Resolve :: struct {
		sc:     ^Scan,
		path:   string,
		file:   ^gltf.Material_File,
		notes:  [dynamic]string,
	}
	r := Resolve{sc, path, &file, make([dynamic]string, context.temp_allocator)}
	first := len(sc.session.materials)
	names, ids := make([]string, len(file.materials)), make([]int, len(file.materials))
	for info, i in file.materials {
		m := mat.from_gltf(info, path, proc(data: rawptr, t: gltf.Texture_Info) -> string {
			r := (^Resolve)(data)
			if t.embedded >= 0 {
				return embed(r.sc.session, r.path, r.file.images[t.embedded].name, r.file.images[t.embedded].data)
			}
			found := find_image(r.sc, filepath.dir(r.path), t.uri)
			if found == "" {
				append(&r.notes, t.uri)
			}
			return found
		}, &r)
		for n in r.notes {
			missing_note(&m, n)
		}
		clear(&r.notes)
		names[i], ids[i] = info.name, i + 1
		append(&sc.session.materials, m)
		sc.session.counts[.Gltf] += 1
	}
	add_model(sc, path, first, names, ids = ids)
}

@(private = "file")
scan_fbx :: proc(sc: ^Scan, path: string) {
	data, ok := sc.s.files.read_file(path, context.allocator)
	if !ok {
		return
	}
	doc, error := fbx.read_materials(data)
	if error != "" {
		append(&sc.session.notes, fmt.aprintf("%s: %s", path, error))
		return
	}
	Resolve :: struct {
		sc:    ^Scan,
		path:  string,
		notes: [dynamic]string,
	}
	r := Resolve{sc, path, make([dynamic]string, context.temp_allocator)}
	first := len(sc.session.materials)
	names := make([dynamic]string)
	aliases := make([dynamic][]string)
	ids := make([dynamic]int)
	for entry in doc.materials {
		if !entry.used && len(doc.materials) > 1 {
			continue
		}
		m := mat.from_fbx(entry, doc.creator, path, proc(data: rawptr, t: fbx.Material_Texture) -> string {
			r := (^Resolve)(data)
			// The Material converter takes the file on disk, which it can copy;
			// a new model the image its file holds, never one that only has
			// the same name.
			if !r.sc.linked_only || len(t.content) == 0 {
				folder := filepath.dir(r.path)
				for ref in ([]string{t.relative, t.absolute}) {
					if found := find_image(r.sc, folder, ref); found != "" {
						return found
					}
				}
			}
			if len(t.content) > 0 {
				return embed(r.sc.session, r.path, base_name(t.relative != "" ? t.relative : t.absolute), t.content)
			}
			append(&r.notes, t.relative != "" ? t.relative : t.absolute)
			return ""
		}, &r)
		for n in r.notes {
			missing_note(&m, n)
		}
		clear(&r.notes)
		append(&names, entry.name)
		append(&ids, entry.id)
		own := make([dynamic]string)
		for t in entry.textures {
			if role := mat.role_from_property(t.property); role != .Color && role != .Color_Alpha {
				continue
			}
			for ref in ([]string{t.relative, t.absolute}) {
				if ref == "" {
					continue
				}
				slashed, _ := strings.replace_all(ref, "\\", "/", context.temp_allocator)
				append(&own, strings.concatenate({strings.trim_suffix(slashed, filepath.ext(slashed)), ".vmat"}))
			}
		}
		append(&aliases, own[:])
		append(&sc.session.materials, m)
		sc.session.counts[.Fbx] += 1
	}
	add_model(sc, path, first, names[:], aliases[:], ids[:])
}

@(private = "file")
scan_obj :: proc(sc: ^Scan, path: string) {
	data, ok := sc.s.files.read_file(path, context.temp_allocator)
	if !ok {
		return
	}
	folder := filepath.dir(path)
	first := len(sc.session.materials)
	names := make([dynamic]string)
	text := string(data)
	for line in strings.split_lines_iterator(&text) {
		l := strings.trim_space(line)
		if !strings.has_prefix(l, "mtllib") {
			continue
		}
		reference := strings.trim_space(l[len("mtllib"):])
		mtl_path := join({folder, reference})
		if sc.s.files.kind(mtl_path) != .File {
			mtl_path = find_file_named(sc, folder, reference)
		}
		mtl, read := sc.s.files.read_file(mtl_path, context.allocator)
		if !read {
			append(&sc.session.notes, fmt.aprintf("%s: its material library %s is missing", path, reference))
			continue
		}
		list, exponents := obj.read_mtl(string(mtl))
		for sm, i in list {
			resolved := sm
			mtl_folder := filepath.dir(mtl_path)
			missing := make([dynamic]string, context.temp_allocator)
			for field in ([]^string{&resolved.color_texture, &resolved.normal_texture, &resolved.roughness_texture, &resolved.metalness_texture, &resolved.emissive_texture, &resolved.opacity_texture}) {
				if field^ != "" {
					found := find_image(sc, mtl_folder, field^)
					if found == "" {
						append(&missing, field^)
					}
					field^ = found
				}
			}
			if exponents[i] >= 0 && sm.roughness_texture == "" {
				resolved.roughness_factor = min(1, max(0.05, f32(sqrt_f32(2 / (exponents[i] + 2)))))
			}
			if sm.roughness_factor != 1 {
				resolved.roughness_factor = sm.roughness_factor
			}
			m := mat.from_source_material(resolved, path, .Obj)
			for link in missing {
				missing_note(&m, link)
			}
			append(&names, sm.name)
			append(&sc.session.materials, m)
			sc.session.counts[.Obj] += 1
		}
	}
	add_model(sc, path, first, names[:])
}

@(private = "file")
sqrt_f32 :: proc(x: f32) -> f32 {
	if x <= 0 {
		return 0
	}
	r := x
	for _ in 0 ..< 20 {
		r = 0.5 * (r + x / r)
	}
	return r
}

@(private = "file")
find_file_named :: proc(sc: ^Scan, folder, reference: string) -> string {
	base := strings.to_lower(base_name(reference), context.temp_allocator)
	for f in sc.files {
		if strings.to_lower(filepath.base(f), context.temp_allocator) == base {
			return f
		}
	}
	return join({folder, reference})
}

// ---- converting ------------------------------------------------------------------------------------

Material_Request :: struct {
	// A folder in a project's Assets, or a project (its Assets/materials/<name>).
	to:        string,
	options:   mat.Options,
	overrides: []mat.Override,
	// Also write a .vmdl per model with its materials remapped to the new ones.
	models:    bool,
	// The materials to convert, by index (nil: all).
	only:      []int,
	threads:   int,
	dry_run:   bool,
}

Material_Result :: struct {
	batch:     mat.Batch,
	assets:    string,
	folder:    string,
	files:     [dynamic]string,
	models:    [dynamic]string,
	notes:     [dynamic]string,
	errors:    [dynamic]string,
	copied:    int,
	encoded:   int,
	seconds:   f64,
	// Pixels read and written, for the timing line.
	megapixels: f64,
}

// Where a conversion writes: the folder (absolute) and its asset path, or
// why it cannot.
material_destination :: proc(s: Services, session: ^Material_Session, to: string, allocator := context.allocator) -> (folder, asset_folder, assets: string, error: string) {
	context.allocator = allocator
	if to == "" {
		return "", "", "", "Choose where to write: a folder inside an s&box project's Assets, or the project"
	}
	target := s.files.absolute_path(to, context.allocator)
	kind := s.files.kind(target)
	is_project := strings.equal_fold(filepath.ext(target), ".sbproj")
	if is_project && kind != .File {
		return "", "", "", fmt.aprintf("Cannot find the project file %s", to)
	}
	if !is_project && kind != .Directory && kind != .Missing {
		return "", "", "", fmt.aprintf("%s is not a folder or project", to)
	}
	if reason := protected(s, join({target, "Assets"}, context.temp_allocator), ""); reason != "" {
		return "", "", "", reason
	}
	pack := len(session.roots) > 0 ? filepath.base(session.roots[0]) : "converted"
	if is_project || kind == .Directory && len(project_files(s, target)) == 1 {
		project := is_project ? filepath.dir(target) : target
		assets = join({project, "Assets"})
		asset_folder = mat.asset_join("materials", mat.safe_name(pack, context.temp_allocator))
		folder = join({assets, asset_folder})
		return
	}
	assets = rig_export_assets_root(s, target, context.allocator)
	if assets == "" {
		return "", "", "", fmt.aprintf("%s is not inside an s&box project (no .sbproj in it or a folder above it)", to)
	}
	rel, err := filepath.rel(assets, target, context.temp_allocator)
	if err != nil || strings.has_prefix(rel, "..") {
		return "", "", "", fmt.aprintf("%s is not inside the project's Assets folder (%s)", to, assets)
	}
	asset_folder = rel == "." ? "" : mat.asset_join(forward_slashes(rel), "")
	asset_folder = strings.trim_right(asset_folder, "/")
	folder = target
	return
}

// The folder a material's file goes in: the material's own folder under
// the scanned root, mirrored, so a pack keeps its layout and names stay
// apart; with several sources each root's name comes first.
@(private = "file")
material_subfolder :: proc(session: ^Material_Session, m: mat.Material) -> string {
	// Windows writes either slash.
	source := forward_slashes(m.source)
	for given in session.roots {
		root := forward_slashes(given)
		if !strings.has_prefix(source, root) || len(source) > len(root) && source[len(root)] != '/' {
			continue
		}
		out := make([dynamic]string, 0, 8, context.temp_allocator)
		if len(session.roots) > 1 {
			append(&out, mat.safe_name(filepath.base(root), context.temp_allocator))
		}
		rel, err := filepath.rel(root, filepath.dir(source), context.temp_allocator)
		if err == nil && rel != "." && !strings.has_prefix(rel, "..") {
			for p in strings.split(forward_slashes(rel), "/", context.temp_allocator) {
				append(&out, mat.safe_name(p, context.temp_allocator))
			}
		}
		return strings.join(out[:], "/")
	}
	return ""
}

// Plans a conversion without writing: the batch says every file.
material_plan :: proc(s: Services, session: ^Material_Session, request: Material_Request, allocator := context.allocator) -> (batch: mat.Batch, folder, asset_folder, assets: string, error: string) {
	context.allocator = allocator
	folder, asset_folder, assets, error = material_destination(s, session, request.to)
	if error != "" {
		return
	}
	batch = mat.batch_make()
	Info :: struct {
		s:    Services,
		data: map[string][2]int,
	}
	info := Info{s, make(map[string][2]int, 64, context.temp_allocator)}
	size_of :: proc(data: rawptr, file: string) -> (int, int) {
		i := (^Info)(data)
		if v, ok := i.data[file]; ok {
			return v[0], v[1]
		}
		head, _, ok := i.s.files.read_from(file, 0, 65536, context.temp_allocator)
		w, h: int
		if ok {
			w, h, _ = texture.image_size(head)
		}
		i.data[file] = {w, h}
		return w, h
	}
	for m, i in session.materials {
		if request.only != nil && !slice.contains(request.only, i) {
			continue
		}
		o: mat.Override
		for ov in request.overrides {
			if strings.equal_fold(ov.name, m.name) {
				if ov.target != nil {
					o.target = ov.target
				}
				if ov.normal != nil {
					o.normal = ov.normal
				}
				if ov.size != nil {
					o.size = ov.size
				}
				if ov.blend != nil {
					o.blend = ov.blend
				}
			}
		}
		sub := material_subfolder(session, m)
		sub_folder := sub == "" ? folder : join({folder, sub})
		sub_asset := sub == "" ? asset_folder : mat.asset_join(asset_folder, sub)
		mat.add_material(&batch, m, request.options, o, sub_folder, sub_asset, size_of, &info)
	}
	// One worker must not rewrite an input that another is still reading.
	// This also protects the original texture on an in-place conversion.
	inputs := make(map[string]bool, len(batch.jobs), context.temp_allocator)
	for j in batch.jobs {
		for input in j.inputs {
			if input != "" && !strings.has_prefix(input, "embedded:") {
				inputs[strings.to_lower(forward_slashes(input), context.temp_allocator)] = true
			}
		}
	}
	for j in batch.jobs {
		if inputs[strings.to_lower(forward_slashes(j.file), context.temp_allocator)] {
			error = fmt.aprintf("%s is a source texture: choose a separate output folder", j.file)
			return
		}
	}
	return
}

// The decoded images jobs share, each freed when its last job is done.
@(private = "file")
Decoded :: struct {
	lock:  sync.Mutex,
	done:  bool,
	ok:    bool,
	image: model.Image,
	refs:  int,
}

@(private = "file")
Run :: struct {
	s:        Services,
	session:  ^Material_Session,
	batch:    ^mat.Batch,
	order:    []int,
	next:     int,
	lock:     sync.Mutex,
	cache:    map[string]^Decoded,
	errors:   [dynamic]string,
	progress: ^Progress,
	format:   mat.Image_Format,
	dry_run:  bool,
}

@(private = "file")
decoded :: proc(r: ^Run, file: string) -> (model.Image, bool) {
	if file == "" {
		return {}, true
	}
	sync.mutex_lock(&r.lock)
	d := r.cache[file]
	sync.mutex_unlock(&r.lock)
	if d == nil {
		return {}, false
	}
	sync.mutex_lock(&d.lock)
	defer sync.mutex_unlock(&d.lock)
	if !d.done {
		d.done = true
		bytes: []byte
		ok: bool
		owned := !strings.has_prefix(file, "embedded:")
		if owned {
			bytes, ok = r.s.files.read_file(file, runtime.heap_allocator())
		} else {
			bytes, ok = r.session.embedded[file]
		}
		if ok {
			d.image, d.ok = texture.decode(bytes, file, max(int), runtime.heap_allocator())
			if !d.ok {
				d.image, d.ok = decode_extra(bytes, file, runtime.heap_allocator())
			}
			if owned {
				delete(bytes, runtime.heap_allocator())
			}
		}
	}
	return d.image, d.ok
}

@(private = "file")
release :: proc(r: ^Run, file: string) {
	if file == "" {
		return
	}
	sync.mutex_lock(&r.lock)
	defer sync.mutex_unlock(&r.lock)
	d := r.cache[file]
	if d == nil {
		return
	}
	d.refs -= 1
	if d.refs <= 0 && d.image.pixels != nil {
		delete(d.image.pixels, runtime.heap_allocator())
		d.image.pixels = nil
	}
}

@(private = "file")
run_job :: proc(r: ^Run, index: int) {
	j := &r.batch.jobs[index]
	start := time.tick_now()
	defer j.result.seconds = time.duration_seconds(time.tick_since(start))
	if j.copy {
		data, ok := r.s.files.read_file(j.inputs[0], runtime.heap_allocator())
		if !ok {
			j.result.error = fmt.aprintf("cannot read %s", j.inputs[0], allocator = runtime.heap_allocator())
			j.result.unreadable = true
		} else {
			if !r.dry_run && !write_bytes(r.s, j.file, data) {
				j.result.error = fmt.aprintf("cannot write %s", j.file, allocator = runtime.heap_allocator())
			}
			j.result.width, j.result.height, _ = texture.image_size(data)
			j.result.copied = true
			delete(data, runtime.heap_allocator())
		}
		release(r, j.inputs[0])
		j.result.done = true
		return
	}
	inputs: [3]model.Image
	for k in 0 ..< 3 {
		if j.inputs[k] == "" {
			continue
		}
		img, ok := decoded(r, j.inputs[k])
		if !ok && j.result.error == "" {
			j.result.error = fmt.aprintf("cannot decode %s", j.inputs[k], allocator = runtime.heap_allocator())
			j.result.unreadable = true
		}
		inputs[k] = img
	}
	if j.result.error == "" {
		out := mat.make_texture(j, inputs, runtime.heap_allocator())
		if !r.dry_run {
			data: []byte
			grey := mat.is_grey_slot(j.slot)
			opaque := !mat.has_alpha(out)
			switch r.format {
			case .Png:
				data = texture.encode_png(out, grey, context.temp_allocator, rgb = opaque && !grey)
			case .Tga:
				data = grey ? texture.encode_grey_tga(out, context.temp_allocator) : opaque ? texture.encode_rgb_tga(out, context.temp_allocator) : texture.encode_tga(out, context.temp_allocator)
			}
			if !write_bytes(r.s, j.file, data) {
				j.result.error = fmt.aprintf("cannot write %s", j.file, allocator = runtime.heap_allocator())
			}
		}
		delete(out.pixels, runtime.heap_allocator())
	}
	for k in 0 ..< 3 {
		release(r, j.inputs[k])
	}
	j.result.done = true
	free_all(context.temp_allocator)
}

// PSD, TIFF and DDS, which the texture reader leaves out.
@(private = "file")
decode_extra :: proc(data: []byte, name: string, allocator: runtime.Allocator) -> (model.Image, bool) {
	return texture.decode_more(data, name, allocator)
}

// Makes and writes a batch's textures, each on its own thread (a decoded image
// shared by the jobs that read it). A job's result says what became of it; its
// error is the heap's.
@(private)
material_run_jobs :: proc(s: Services, session: ^Material_Session, batch: ^mat.Batch, format: mat.Image_Format, threads: int, dry_run: bool, progress: ^Progress) {
	mat.init_tables()
	r := Run {
		s        = s,
		session  = session,
		batch    = batch,
		cache    = make(map[string]^Decoded, 64),
		progress = progress,
		format   = format,
		dry_run  = dry_run,
	}
	// Jobs reading the same file run near each other.
	order := make([]int, len(batch.jobs))
	for i in 0 ..< len(order) {
		order[i] = i
	}
	jobs := batch.jobs[:]
	context.user_ptr = &jobs
	slice.sort_by(order, proc(a, b: int) -> bool {
		jobs := (^[]mat.Job)(context.user_ptr)^
		return jobs[a].inputs[0] < jobs[b].inputs[0]
	})
	r.order = order
	for &j in batch.jobs {
		for k in 0 ..< 3 {
			f := j.inputs[k]
			if f == "" {
				continue
			}
			d := r.cache[f]
			if d == nil {
				d = new(Decoded, runtime.heap_allocator())
				r.cache[f] = d
			}
			d.refs += 1
		}
	}
	threads := threads
	if threads <= 0 {
		threads = max(1, s.system.threads != nil ? s.system.threads() : 4)
		// Each worker holds a few full-size images (four 4K layers are
		// 256 MB): no more of them than the free memory holds.
		available := s.system.available_memory != nil ? s.system.available_memory() : 0
		threads = domain.memory_threads(threads, available, 256 << 20)
	}
	threads = clamp(threads, 1, min(16, max(1, len(order))))
	worker :: proc(r: ^Run) {
		for {
			if progress_cancelled(r.progress) {
				return
			}
			i := sync.atomic_add(&r.next, 1)
			if i >= len(r.order) {
				return
			}
			run_job(r, r.order[i])
			progress_step(r.progress)
		}
	}
	pool := make([]^thread.Thread, threads, context.temp_allocator)
	for &t in pool {
		t = thread.create_and_start_with_poly_data(&r, worker, runtime.default_context())
	}
	for t in pool {
		thread.join(t)
		thread.destroy(t)
	}
	for _, d in r.cache {
		if d.image.pixels != nil {
			delete(d.image.pixels, runtime.heap_allocator())
		}
		free(d, runtime.heap_allocator())
	}
}

// Converts the planned materials: their textures, then the material files
// and, when asked, a model per source model with its materials remapped.
material_convert :: proc(s: Services, session: ^Material_Session, request: Material_Request, progress: ^Progress = nil, allocator := context.allocator) -> (result: Material_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	result.files = make([dynamic]string)
	result.models = make([dynamic]string)
	result.notes = make([dynamic]string)
	result.errors = make([dynamic]string)
	batch, folder, asset_folder, assets, plan_error := material_plan(s, session, request)
	if plan_error != "" {
		return result, plan_error
	}
	result.batch = batch
	result.assets = assets
	result.folder = folder
	material_run_jobs(s, session, &result.batch, request.options.format, request.threads, request.dry_run, progress)
	for &j in result.batch.jobs {
		if !j.result.done {
			continue
		}
		if j.result.error != "" {
			message := strings.clone(j.result.error)
			delete(j.result.error, runtime.heap_allocator())
			j.result.error = message
			append(&result.errors, message)
			continue
		}
		append(&result.files, j.file)
		if j.result.copied {
			result.copied += 1
		} else {
			result.encoded += 1
		}
		result.megapixels += f64(j.result.width * j.result.height) / 1e6
	}
	if progress_cancelled(progress) {
		return result, "Cancelled"
	}
	// Do not publish a material with missing maps, or a model that needs
	// such a material. Other independent conversions can still finish.
	failed := make([]bool, len(result.batch.plans), context.temp_allocator)
	for p, i in result.batch.plans {
		for index in p.jobs {
			if index >= 0 && result.batch.jobs[index].result.error != "" {
				failed[i] = true
				break
			}
		}
		if failed[i] {
			continue
		}
		if !request.dry_run && !write_bytes(s, p.file, transmute([]byte)mat.material_text(p, context.temp_allocator)) {
			failed[i] = true
			append(&result.errors, fmt.aprintf("cannot write %s", p.file))
			continue
		}
		append(&result.files, p.file)
	}
	if request.models {
		write_models(s, session, request, &result, folder, asset_folder, failed)
	}
	result.seconds = time.duration_seconds(time.tick_since(start))
	return result, ""
}

// A .vmdl per source model beside a copy of it, its materials remapped from
// the names in the file to the converted materials.
@(private = "file")
write_models :: proc(s: Services, session: ^Material_Session, request: Material_Request, result: ^Material_Result, folder, asset_folder: string, failed: []bool) {
	// The plan of each material, by its index in the session.
	plan_of := make(map[int]int, len(result.batch.plans), context.temp_allocator)
	at := 0
	for _, i in session.materials {
		if request.only != nil && !slice.contains(request.only, i) {
			continue
		}
		plan_of[i] = at
		at += 1
	}
	// Unity gives a model's materials the project's .mat of the same name
	// (Material Naming "By Base Texture/Material Name", search Everywhere),
	// or MODEL-MATERIAL: those win over the model's own, the nearest first.
	unity_plans := make(map[string][dynamic]int, 16, context.temp_allocator)
	for i, p in plan_of {
		m := session.materials[i]
		if m.format == .Unity {
			key := strings.to_lower(m.name, context.temp_allocator)
			list := unity_plans[key]
			append(&list, p)
			unity_plans[key] = list
		}
	}
	unity_plan :: proc(plans: map[string][dynamic]int, result: ^Material_Result, model, name: string) -> (plan: int, found: bool) {
		keys := [2]string{strings.to_lower(name, context.temp_allocator), strings.to_lower(fmt.tprintf("%s-%s", filepath.stem(model), name), context.temp_allocator)}
		for key in keys {
			list, ok := plans[key]
			if !ok {
				continue
			}
			best := -1
			for p in list {
				shared := 0
				source := result.batch.plans[p].material.source
				for shared < min(len(source), len(model)) && source[shared] == model[shared] {
					shared += 1
				}
				if shared > best {
					best, plan, found = shared, p, true
				}
			}
			if found {
				return
			}
		}
		return
	}
	taken := make(map[string]bool, 16, context.temp_allocator)
	for model_entry in session.models {
		// s&box imports FBX, DMX, OBJ and VOX but not glTF: a glTF model goes
		// out as a DMX whose face sets carry ModelDoc-safe material names.
		ext := strings.to_lower(filepath.ext(model_entry.path), context.temp_allocator)
		gltf_source := ext == ".gltf" || ext == ".glb" || ext == ".vrm"
		dmx_names: []string
		if gltf_source {
			dmx_names = make([]string, len(model_entry.names), context.temp_allocator)
			taken_names := make([dynamic]string, context.temp_allocator)
			for n, k in model_entry.names {
				dmx_names[k], _ = domain.unique_name(strings.to_lower(domain.sanitize_clip_name(n != "" ? n : "material", context.temp_allocator), context.temp_allocator), taken_names[:], context.temp_allocator)
				append(&taken_names, dmx_names[k])
			}
		}
		remaps := make([dynamic]vmdl.Material_Remap, context.temp_allocator)
		for index, k in model_entry.materials {
			p, ok := plan_of[index]
			if !ok {
				continue
			}
			if u, unity := unity_plan(unity_plans, result, model_entry.path, model_entry.names[k]); unity {
				p = u
			}
			plan := result.batch.plans[p]
			if plan.resolved.target == .Terrain || plan.resolved.target == .Decal {
				continue
			}
			if failed[p] {
				clear(&remaps)
				break
			}
			from := strings.concatenate({strings.to_lower(gltf_source ? dmx_names[k] : model_entry.names[k], context.temp_allocator), ".vmat"}, context.temp_allocator)
			append(&remaps, vmdl.Material_Remap{from = from, to = plan.asset})
			if k < len(model_entry.aliases) {
				for alias in model_entry.aliases[k] {
					append(&remaps, vmdl.Material_Remap{from = alias, to = plan.asset})
				}
			}
		}
		if len(remaps) == 0 {
			continue
		}
		stem := mat.safe_name(filepath.stem(model_entry.path), context.temp_allocator)
		name := stem
		for n := 2; (name in taken); n += 1 {
			name = fmt.tprintf("%s_%d", stem, n)
		}
		taken[name] = true
		models_folder := join({folder, "models"}, context.temp_allocator)
		data, ok := s.files.read_file(model_entry.path, context.temp_allocator)
		if !ok {
			append(&result.errors, fmt.aprintf("cannot read %s", model_entry.path))
			continue
		}
		scale: f32 = 1
		if gltf_source {
			mesh_data, unit, error := gltf_to_dmx(s, model_entry.path, data, dmx_names, name)
			if error != "" {
				append(&result.errors, fmt.aprintf("%s: %s", model_entry.path, error))
				continue
			}
			data, ext, scale = mesh_data, ".dmx", domain.inch_scale(unit)
		}
		mesh_file := join({models_folder, strings.concatenate({name, ext}, context.temp_allocator)}, context.temp_allocator)
		mesh_asset := mat.asset_join(mat.asset_join(asset_folder, "models"), strings.concatenate({name, ext}, context.temp_allocator))
		vmdl_file := join({models_folder, strings.concatenate({name, ".vmdl"}, context.temp_allocator)}, context.temp_allocator)
		if !request.dry_run && !write_bytes(s, mesh_file, data) {
			append(&result.errors, fmt.aprintf("cannot write %s", mesh_file))
			continue
		}
		text := vmdl.write_model({mesh_file = mesh_asset, mesh_name = name, scale = scale, remaps = remaps[:]}, context.temp_allocator)
		if !request.dry_run && !write_bytes(s, vmdl_file, transmute([]byte)text) {
			append(&result.errors, fmt.aprintf("cannot write %s", vmdl_file))
			continue
		}
		append(&result.models, strings.clone(vmdl_file))
		append(&result.files, strings.clone(mesh_file))
		append(&result.files, strings.clone(vmdl_file))
	}
}

@(private = "file")
gltf_to_dmx :: proc(s: Services, path: string, data: []byte, material_names: []string, name: string) -> (out: []byte, unit_meters: f32, error: string) {
	Loader_Data :: struct {
		s:      Services,
		folder: string,
	}
	ld := Loader_Data{s, filepath.dir(path)}
	loader := gltf.Loader {
		data = &ld,
		procedure = proc(data: rawptr, uri: string) -> ([]byte, bool) {
			ld := (^Loader_Data)(data)
			return ld.s.files.read_file(join({ld.folder, uri}, context.temp_allocator), context.temp_allocator)
		},
	}
	scene: model.Scene
	if scene, error = gltf.read(data, loader, context.temp_allocator, allow_static = true); error != "" {
		return
	}
	skeleton := scene.skeleton
	if len(skeleton.bones) == 0 {
		// Every node holds a mesh: one root carries them, unweighted.
		skeleton.bones = make([]model.Bone, 1, context.temp_allocator)
		skeleton.bones[0] = {name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}
		for &m in scene.meshes {
			m.joints, m.weights = nil, nil
		}
	} else if domain.skeleton_scaled(skeleton) {
		skeleton = domain.rigid_skeleton(skeleton, context.temp_allocator)
	}
	return dmx.write_model(skeleton, scene.meshes, material_names, name, allocator = context.temp_allocator), skeleton.unit_meters, ""
}

// A small decoded copy of a texture for a thumbnail or preview.
material_preview_image :: proc(s: Services, session: ^Material_Session, file: string, limit: int, allocator := context.allocator) -> (img: model.Image, ok: bool) {
	if file == "" {
		return {}, false
	}
	bytes: []byte
	if strings.has_prefix(file, "embedded:") {
		bytes, ok = session.embedded[file]
	} else {
		bytes, ok = s.files.read_file(file, context.temp_allocator)
	}
	if !ok {
		return {}, false
	}
	img, ok = texture.decode(bytes, file, limit > 0 ? limit : max(int), allocator)
	if !ok || img.width == 0 || img.height == 0 {
		full: model.Image
		if ok {
			// A strip thinner than the decoder's box-filter step would
			// have a zero-sized side. Fit the full image to at least 1 px.
			full, ok = texture.decode(bytes, file, max(int), context.temp_allocator)
		} else {
			full, ok = texture.decode_more(bytes, file, context.temp_allocator)
		}
		if ok {
			w, h := mat.fitted_size(full.width, full.height, limit)
			mat.init_tables()
			img = mat.resize(full, w, h, .Linear, allocator)
			if raw_data(img.pixels) == raw_data(full.pixels) {
				img.pixels = slice.clone(full.pixels, allocator)
			}
		}
	}
	return
}

@(private = "file")
forward_slashes :: proc(path: string) -> string {
	out, _ := strings.replace_all(path, "\\", "/", context.temp_allocator)
	return out
}
