package usecases

import "base:runtime"
import "core:hash"
import "core:mem/virtual"
import "core:strings"

import "../domain"
import ac "../domain/assetcheck"
import "../formats/model"
import "../jsondoc"

// The open project's models for the lists of every tool, read by Asset
// check's own walk and kept in its cache. Only the files that say something of
// a model are read: models, their prefabs and compiled files, prefabs, scenes,
// clothing and materials.

Project_Models :: struct {
	rows:      []domain.Project_Model_Row,
	// Of every file seen, by name, size and time.
	signature: u64,
	// Nothing changed since the signature asked with: there are no rows.
	same:      bool,
	// Files read this time.
	read:      int,
}

// Takes the names once they are known, before what each model has is read.
Project_Models_Early :: struct {
	procedure: proc(data: rawptr, rows: []domain.Project_Model_Row),
	data:      rawptr,
}

// A project's models. last is the signature of the rows already there.
project_models :: proc(s: Services, project, engine: string, last: u64 = 0, early: Project_Models_Early = {}, progress: ^Progress = nil, allocator := context.allocator) -> (result: Project_Models, error: string) {
	arena := new(virtual.Arena, runtime.heap_allocator())
	if virtual.arena_init_growing(arena) != nil {
		free(arena, runtime.heap_allocator())
		return {}, "out of memory"
	}
	report := Asset_Check_Report{arena = arena}
	defer asset_check_free(&report)
	context.allocator = virtual.arena_allocator(arena)

	// Half of the threads: nobody waits for it, and tools work meanwhile.
	threads := s.system.threads != nil ? max(1, s.system.threads() / 2) : 2
	request := Asset_Check_Request{path = project, engine = engine, threads = threads}
	scan, _, walk_error := asset_index_walk(s, request, &report, code = false)
	if walk_error != "" {
		return {}, strings.clone(walk_error, allocator)
	}
	listing := Listing{s = s, scan = &scan, index = report.index, allocator = allocator}
	list_compiled_only(&listing)
	result.signature = scan_signature(&scan, listing.loose[:], engine)
	if result.signature == last {
		result.same = true
		return
	}
	if early.procedure != nil {
		early.procedure(early.data, listing_rows(&listing))
	}
	if !asset_index_facts(s, &scan, request, &report, says_of_models, progress) {
		return {}, strings.clone("Cancelled", allocator)
	}
	loose := make([dynamic]^Scanned_File)
	for &l in listing.loose {
		append(&loose, &l.file)
	}
	if !asset_index_read(s, &scan, loose[:], threads, &report, nil, progress) || !list_prefabs(&listing, &report, threads, progress) {
		return {}, strings.clone("Cancelled", allocator)
	}
	listing.known = true
	result.rows = listing_rows(&listing)
	result.read = report.read
	// A file that could not be opened is tried again the next time, though
	// nothing changed.
	unread := false
	for f in scan.files {
		unread ||= f.unread
	}
	for l in listing.loose {
		unread ||= l.file.unread
	}
	for _, f in listing.outside {
		unread ||= f.unread
	}
	if unread {
		result.signature = 0
	}
	if report.read > 0 {
		for l in listing.loose {
			append(&scan.files, l.file)
		}
		for _, f in listing.outside {
			append(&scan.files, f^)
		}
		cache_save(s, &scan)
	}
	return
}

@(private = "file")
Loose_Model :: struct {
	file:  Scanned_File,
	path:  string,
	cloud: bool,
}

@(private = "file")
Listing :: struct {
	s:         Services,
	scan:      ^Scan_State,
	index:     ^ac.Index,
	// The rows' own memory.
	allocator: runtime.Allocator,
	// Compiled models without their source: the project's and downloaded ones.
	loose:     [dynamic]Loose_Model,
	// Prefabs of models from outside the project, by their lower-case path.
	outside:   map[string]^Scanned_File,
	// What each model has is read.
	known:     bool,
}

@(private = "file")
says_of_models :: proc(f: ^Scanned_File) -> bool {
	switch f.ext {
	case "vmdl":
		return true
	case "vmdl_prefab", "prefab", "scene", "clothing", "vmat":
		return f.role == .Text
	}
	return false
}

@(private = "file")
list_compiled_only :: proc(l: ^Listing) {
	add :: proc(l: ^Listing, path, file: string, size, modified: i64, cloud: bool) {
		append(&l.loose, Loose_Model{file = {file = file, size = size, modified = modified, facts = new(ac.File_Facts), ext = "vmdl", role = .Compiled}, path = path, cloud = cloud})
	}
	for key in l.index.compiled_only {
		if ac.extension_of(key) == "vmdl" {
			c := l.scan.compiled[key]
			add(l, c.path, c.file, c.size, c.modified, false)
		}
	}
	walk :: proc(l: ^Listing, folder, prefix: string) {
		entries, ok := l.s.files.list_directory(folder, context.temp_allocator)
		if !ok {
			return
		}
		for e in entries {
			file := strings.concatenate({folder, "/", e.name})
			path := prefix == "" ? strings.clone(e.name) : strings.concatenate({prefix, "/", e.name})
			switch {
			case e.link || strings.has_prefix(e.name, "."):
			case e.kind == .Directory:
				walk(l, file, path)
			case e.kind == .File && strings.has_suffix(e.name, ".vmdl_c"):
				entry, _ := l.s.files.stat(file, context.temp_allocator)
				add(l, path[:len(path) - 2], file, entry.size, entry.modified, true)
			}
		}
	}
	for root in l.index.roots {
		if root.kind == .Cloud && root.name == "cloud" {
			walk(l, root.folder, "")
			append(&l.scan.walked, root.folder)
		}
	}
}

@(private = "file")
scan_signature :: proc(scan: ^Scan_State, loose: []Loose_Model, engine: string) -> u64 {
	mix :: proc(h: u64, f: Scanned_File) -> u64 {
		numbers := transmute([16]byte)[2]i64{f.size, f.modified}
		return hash.fnv64a(numbers[:], hash.fnv64a(transmute([]byte)f.file, h))
	}
	h := hash.fnv64a(transmute([]byte)engine)
	for f in scan.files {
		h = mix(h, f)
	}
	for l in loose {
		h = mix(h, l.file)
	}
	return h
}

// Reads the model prefabs that come from outside the project: a character
// often has its ragdoll and hitboxes from the install's. Those can name more.
@(private = "file")
list_prefabs :: proc(l: ^Listing, report: ^Asset_Check_Report, threads: int, progress: ^Progress) -> bool {
	l.outside = make(map[string]^Scanned_File)
	fresh := make([dynamic]^Scanned_File)
	take :: proc(l: ^Listing, facts: ^ac.File_Facts, fresh: ^[dynamic]^Scanned_File) {
		for prefab in facts.source.prefabs {
			path, key := ac.normalize_reference(prefab)
			if key in l.outside || model_source_of(l, key) != nil {
				continue
			}
			for root in l.index.roots {
				if root.kind == .Project || root.kind == .Library {
					continue
				}
				file := strings.concatenate({root.folder, "/", path})
				entry, there := l.s.files.stat(file, context.temp_allocator)
				if !there || entry.kind != .File {
					continue
				}
				f := new(Scanned_File)
				f^ = {file = file, size = entry.size, modified = entry.modified, facts = new(ac.File_Facts), ext = strings.clone(ac.extension_of(file)), format = .Kv3, role = .Text}
				l.outside[strings.clone(key)] = f
				append(fresh, f)
				break
			}
		}
	}
	for asset in l.index.assets {
		if asset.type == .Model || asset.ext == "vmdl_prefab" {
			take(l, asset.facts, &fresh)
		}
	}
	for len(fresh) > 0 {
		reading := fresh
		if !asset_index_read(l.s, l.scan, reading[:], threads, report, nil, progress) {
			return false
		}
		fresh = make([dynamic]^Scanned_File)
		for f in reading {
			take(l, f.facts, &fresh)
		}
	}
	return true
}

@(private = "file")
model_source_of :: proc(l: ^Listing, key: string) -> ^ac.File_Facts {
	if i, here := l.index.by_key[key]; here {
		return l.index.assets[i].facts
	}
	if f, there := l.outside[key]; there {
		return f.facts
	}
	return nil
}

// ---- the rows -------------------------------------------------------------------------------

// What the files that name models say of them, by their lower-case path.
@(private = "file")
Mentions :: struct {
	uses, bare:                map[string]int,
	pieces, clothing, weapons: map[string]bool,
	// Any file a model is made of.
	meshes:                    map[string]bool,
	// Materials by the shader they use, without its extension.
	shaders:                   map[string]int,
}

@(private = "file")
listing_rows :: proc(l: ^Listing) -> []domain.Project_Model_Row {
	index := l.index
	m: Mentions
	if l.known {
		m = mentions(l)
	}
	rows := make([dynamic]domain.Project_Model_Row, 0, len(index.assets) / 4, l.allocator)
	for asset in index.assets {
		root := index.roots[asset.root]
		row := domain.Project_Model_Row{triangles = -1, library = root.kind == .Library, modified = asset.modified}
		switch {
		case asset.type == .Model:
			row.marks, row.kind, row.bones = {}, .Prop, .Unknown
			if l.known {
				model_row(l, asset, &m, &row)
			}
		case asset.type == .Mesh && l.known:
			// Which are used is known once the models are read.
			if asset.key in m.meshes {
				continue
			}
			row.kind = .Mesh_File
		case asset.ext == "shader" || asset.ext == "shdrgrph":
			row.kind = .Shader
			row.uses = m.shaders[without_extension(asset.key)]
		case strings.has_suffix(asset.key, WEAPON_SETUP) && l.known:
			if !weapon_setup_row(l, asset, &row) {
				continue
			}
			append(&rows, row)
			continue
		case:
			continue
		}
		row_names(l, &row, asset.file, asset.path)
		row.thumb = thumbnail_path(l, asset.path, false)
		append(&rows, row)
	}
	for loose in l.loose {
		facts := loose.file.facts.model
		row := domain.Project_Model_Row{triangles = facts.read ? facts.triangles : -1, compiled_only = true, modified = loose.file.modified}
		if l.known {
			_, key := ac.normalize_reference(loose.path)
			row.uses, row.uses_without_prop = m.uses[key], m.bare[key]
			row.marks = compiled_marks(facts)
			row.bones = loose.file.facts.compiled_error != "" ? .Unknown : facts.bones > 1 ? .Yes : .No
			row.kind = model_kind(key, facts, &m)
		}
		row_names(l, &row, loose.file.file[:len(loose.file.file) - 2], loose.path)
		row.thumb = thumbnail_path(l, loose.path, loose.cloud)
		append(&rows, row)
	}
	return rows[:]
}

@(private = "file")
row_names :: proc(l: ^Listing, row: ^domain.Project_Model_Row, file, path: string) {
	row.path = strings.clone(file, l.allocator)
	row.asset = strings.clone(path, l.allocator)
	base := ac.base_of(row.asset)
	if row.kind != .Mesh_File && row.kind != .Shader {
		// Every one of them is a .vmdl.
		base = without_extension(base)
	}
	row.name, row.folder = base, ac.folder_of(row.asset)
}

@(private = "file")
without_extension :: proc(path: string) -> string {
	dot := strings.last_index_byte(path, '.')
	return dot > strings.last_index_byte(path, '/') ? path[:dot] : path
}

// Where the editor keeps its picture of an asset (its AssetThumbnail).
@(private = "file")
thumbnail_path :: proc(l: ^Listing, path: string, cloud: bool) -> string {
	return strings.concatenate({l.index.project_dir, "/.sbox/thumbnails/", cloud ? ".cloud/" : "", path, ".png"}, l.allocator)
}

@(private = "file")
mentions :: proc(l: ^Listing) -> (m: Mentions) {
	m.uses, m.bare, m.shaders = make(map[string]int), make(map[string]int), make(map[string]int)
	m.pieces, m.clothing, m.weapons, m.meshes = make(map[string]bool), make(map[string]bool), make(map[string]bool), make(map[string]bool)
	key_of :: proc(path: string) -> string {
		_, key := ac.normalize_reference(path, context.allocator)
		return key
	}
	for asset in l.index.assets {
		facts := asset.facts
		#partial switch asset.type {
		case .Model, .Include:
			for ref in facts.refs {
				m.meshes[key_of(ref.text)] = true
			}
			for piece in facts.source.pieces {
				m.pieces[key_of(piece)] = true
			}
		case .Clothing:
			for ref in facts.refs {
				switch ref.key {
				case "Model", "HumanAltModel", "HumanAltFemaleModel":
					m.clothing[key_of(ref.text)] = true
				}
			}
		case .Prefab, .Scene:
			for ref in facts.refs {
				if ac.extension_of(ref.text) != "vmdl" {
					continue
				}
				key := key_of(ref.text)
				m.uses[key] += 1
				if asset.type == .Prefab && facts.scene.weapon && ref.key == "Model" {
					m.weapons[key] = true
				}
			}
			for p in facts.scene.placed {
				key := key_of(p.model)
				m.uses[key] -= p.again
				m.bare[key] += p.bare
			}
		case .Material:
			for ref in facts.refs {
				if strings.equal_fold(ref.key, "shader") {
					m.shaders[without_extension(key_of(ref.text))] += 1
				}
			}
		}
	}
	return
}

// Every compiled model has physics data and levels, empty ones too.
@(private = "file")
compiled_marks :: proc(facts: ac.Model_Facts) -> (marks: bit_set[domain.Model_Mark]) {
	if facts.morphs {marks += {.Morphs}}
	if facts.animations {marks += {.Animations}}
	return
}

@(private = "file")
model_row :: proc(l: ^Listing, asset: ac.Asset, m: ^Mentions, row: ^domain.Project_Model_Row) {
	total: ac.Model_Source
	seen := make([dynamic]^ac.File_Facts, context.temp_allocator)
	source_total(l, asset.facts, &total, &seen)
	if total.shapes > 0 {row.marks += {.Collision}}
	if total.lods > 1 {row.marks += {.Lods}}
	if total.shapes > 0 && total.joints > 0 {row.marks += {.Ragdoll}}
	if total.hitboxes > 0 {row.marks += {.Hitboxes}}
	if total.loose_bones > 0 {row.marks += {.Sway}}
	if total.jiggle > 0 {row.marks += {.Jiggle}}
	if total.breaks {row.marks += {.Breakable}}
	if total.morphs > 0 {row.marks += {.Morphs}}
	if total.animations > 0 {row.marks += {.Animations}}
	row.uses, row.uses_without_prop = m.uses[asset.key], m.bare[asset.key]
	if total.mesh != "" {
		_, key := ac.normalize_reference(total.mesh)
		if i, here := l.index.by_key[key]; here {
			row.mesh = strings.clone(l.index.assets[i].file, l.allocator)
		}
	}
	if asset.compiled == nil || asset.compiled.compiled_error != "" {
		row.marks += {.Not_Compiled}
		row.kind = model_kind(asset.key, {}, m)
		if row.kind == .Prop {
			// Its bones are not known, only what was put on them.
			switch {
			case total.hitboxes > 0 && total.joints > 0 || person_prefab(total.prefabs):
				row.kind, row.bones = arms_name(asset.key) ? .Arms : .Character, .Yes
			case total.joints > 0 || total.hitboxes > 0 || total.loose_bones > 0:
				row.kind, row.bones = .Other_Rig, .Yes
			}
		}
		return
	}
	facts := asset.compiled.model
	if facts.morphs {row.marks += {.Morphs}}
	row.triangles = facts.read ? facts.triangles : -1
	row.bones = facts.bones > 1 ? .Yes : .No
	row.kind = model_kind(asset.key, facts, m)
}

// A model's own nodes and those of the prefabs it pulls in, each once.
@(private = "file")
source_total :: proc(l: ^Listing, facts: ^ac.File_Facts, total: ^ac.Model_Source, seen: ^[dynamic]^ac.File_Facts) {
	for f in seen {
		if f == facts {
			return
		}
	}
	append(seen, facts)
	source := facts.source
	total.shapes += source.shapes
	total.joints += source.joints
	total.hitboxes += source.hitboxes
	total.lods += source.lods
	total.loose_bones += source.loose_bones
	total.jiggle += source.jiggle
	total.morphs += source.morphs
	total.animations += source.animations
	total.breaks ||= source.breaks
	if total.mesh == "" {
		total.mesh = source.mesh
	}
	if len(source.prefabs) == 0 {
		return
	}
	names := make([dynamic]string, 0, len(total.prefabs) + len(source.prefabs), context.temp_allocator)
	append(&names, ..total.prefabs)
	append(&names, ..source.prefabs)
	total.prefabs = names[:]
	for prefab in source.prefabs {
		_, key := ac.normalize_reference(prefab)
		if other := model_source_of(l, key); other != nil {
			source_total(l, other, total, seen)
		}
	}
}

@(private = "file")
person_prefab :: proc(prefabs: []string) -> bool {
	for p in prefabs {
		lower := strings.to_lower(p, context.temp_allocator)
		if strings.contains(lower, "human") || strings.contains(lower, "citizen") {
			return true
		}
	}
	return false
}

// What a model is: by who names it, then by its bones. key is its lower-case
// path.
@(private = "file")
model_kind :: proc(key: string, facts: ac.Model_Facts, m: ^Mentions) -> domain.Model_Kind {
	switch {
	case key in m.pieces:
		return .Piece
	case key in m.clothing:
		return .Clothing
	case facts.human:
		return .Character
	case facts.arms && arms_name(key):
		// A weapon's prefab has them beside the weapon.
		return .Arms
	case key in m.weapons:
		return .Weapon
	case facts.arms:
		// A weapon for first-person arms has their bones too; its meshes hang
		// on none of the fingers, and it is kept with the weapons.
		return facts.fingers && !strings.contains(key, "weapon") ? .Arms : .Weapon
	case facts.bones > 1:
		return .Other_Rig
	}
	return .Prop
}

@(private = "file")
arms_name :: proc(key: string) -> bool {
	name := without_extension(ac.base_of(key))
	for word in strings.split_multi(name, {"_", "-", " ", "."}, context.temp_allocator) {
		switch {
		case word == "arm" || word == "hand":
			return true
		case word != "firearms" && (strings.has_suffix(word, "arms") || strings.has_suffix(word, "hands")):
			return true
		}
	}
	return false
}

@(private)
model_body :: proc(skeleton: ac.Compiled_Skeleton, presets: []domain.Preset) -> domain.Skeleton_Body {
	bones := make([]model.Bone, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		bones[i] = {name = b.name, parent = b.parent, rest = {b.position, b.rotation, 1}}
	}
	return domain.skeleton_body({bones = bones, up_axis = .Z, unit_meters = domain.INCH_METERS, unit_stated = true}, skeleton.drawn, presets)
}

// ---- weapons imported before ------------------------------------------------------------------

@(private = "file")
WEAPON_SETUP :: ".weapon.json"

// A setup the Weapon Importer keeps beside the model it made, which says what
// file that came from.
@(private = "file")
weapon_setup_row :: proc(l: ^Listing, asset: ac.Asset, row: ^domain.Project_Model_Row) -> bool {
	data, read := l.s.files.read_file(asset.file, context.temp_allocator)
	if !read {
		return false
	}
	value, _, parsed := jsondoc.parse(string(data), context.temp_allocator)
	object, is_object := value.(jsondoc.Object)
	if !parsed || !is_object {
		return false
	}
	found, _ := jsondoc.get(object, "Source")
	source, _ := found.(string)
	if source == "" {
		return false
	}
	row.kind = .Weapon_Setup
	row.path = strings.clone(source, l.allocator)
	row.asset = strings.clone(asset.path, l.allocator)
	row.name = ac.base_of(row.asset)
	row.name = row.name[:len(row.name) - len(WEAPON_SETUP)]
	row.folder = ac.folder_of(row.asset)
	row.missing = l.s.files.kind(source) != .File
	row.thumb = thumbnail_path(l, strings.concatenate({asset.path[:len(asset.path) - len(WEAPON_SETUP)], ".vmdl"}), false)
	return true
}

// ---- pictures ---------------------------------------------------------------------------------

// Larger mesh files are not opened only for their picture.
@(private = "file")
PREVIEW_MOST_BYTES :: 48 << 20

// A row's picture: the editor's own, else the model to draw one of.
project_model_preview :: proc(s: Services, thumb, file, engine: string, size: int, allocator := context.allocator) -> (img: model.Image, kind: Preview_Kind, p: Preview_Model) {
	session: Material_Session
	if s.files.kind(thumb) == .File {
		ok: bool
		if img, ok = material_preview_image(s, &session, thumb, size, allocator); ok {
			return img, .Image, {}
		}
	}
	info, _ := ac.extension_info(ac.extension_of(file))
	entry, there := s.files.stat(file, context.temp_allocator)
	if !there || entry.size > PREVIEW_MOST_BYTES || info.type != .Model && info.type != .Mesh {
		return
	}
	source, error := retarget_open(s, file, allocator, engine, true, static_meshes = true)
	if error != "" || len(source.meshes) == 0 {
		return
	}
	return {}, .Model, preview_of_source(source, allocator)
}
