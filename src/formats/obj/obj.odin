// Wavefront OBJ with its MTL material libraries, read the way the
// humanoid-rigger library's ObjImporter does: polygons ear-clipped into
// triangles, each group a mesh of the points it uses, units from the
// exporter's comment or guessed from the height, Z-up files turned Y-up.
package obj

import "base:runtime"
import "core:math"
import "core:mem/virtual"
import "core:path/filepath"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../model"

// The files an OBJ names: its material libraries and, without them, the
// images beside it. Paths are absolute.
Files :: struct {
	read:   proc(data: rawptr, path: string) -> (bytes: []byte, ok: bool),
	exists: proc(data: rawptr, path: string) -> bool,
	// The files in a folder, with every subfolder's when recursive; nil when
	// it is not a folder.
	list:   proc(data: rawptr, folder: string, recursive: bool) -> []string,
	data:   rawptr,
}

@(private)
Corner :: struct {
	position, uv, normal: i32,
}

@(private)
Part :: struct {
	name:      string,
	corners:   [dynamic]Corner,
	materials: [dynamic]i32,
}

// Reads an OBJ into a character in canonical space (X left, Y up, Z
// forward, centimetres). guess_up turns a model taller along Z than along Y
// upright (a Z-up scan of a standing figure); false keeps the format's Y up.
read_character :: proc(data: []byte, name, source_path: string, files: Files, allocator := context.allocator, guess_up := true, unit_said: f32 = 0) -> (c: model.Imported_Character, error: string) {
	context.allocator = allocator
	failure: Error
	c, failure = read(data, name, source_path, files, guess_up)
	if message, failed := failure.?; failed {
		return {}, message
	}
	return c, ""
}

// An error message; nil for none (so or_return can pass it up).
@(private)
Error :: union {
	string,
}

@(private)
read :: proc(data: []byte, name, source_path: string, files: Files, guess_up := true, unit_said: f32 = 0) -> (c: model.Imported_Character, error: Error) {
	// The file's points and corners are only needed until the meshes are
	// built: a heap of their own, freed at once. Each line's words go in the
	// temp allocator, freed line by line, so a dense scan reads in about
	// the memory its meshes take.
	arena: virtual.Arena
	scratch := context.allocator
	if virtual.arena_init_growing(&arena) == nil {
		scratch = virtual.arena_allocator(&arena)
	}
	defer virtual.arena_destroy(&arena)
	positions := make([dynamic][3]f32, 0, 1024, scratch)
	normals := make([dynamic][3]f32, 0, 1024, scratch)
	uvs := make([dynamic][2]f32, 0, 1024, scratch)
	colors := make([dynamic][4]f32, 0, 1024, scratch)
	has_colors := false
	parts := make([dynamic]Part, 0, 8, scratch)
	part := Part{name = name, corners = make([dynamic]Corner, scratch), materials = make([dynamic]i32, scratch)}
	materials := make([dynamic]model.Source_Material)
	warnings := make([dynamic]string)
	material_ids := make(map[string]int, 16, scratch)
	material: i32 = -1
	authored_unit: Maybe(f32)
	material_index :: proc(materials: ^[dynamic]model.Source_Material, ids: ^map[string]int, value: string) -> int {
		if found, ok := ids[value]; ok {
			return found
		}
		index := len(materials)
		ids[value] = index
		m := model.SOURCE_MATERIAL_DEFAULT
		m.name = value
		m.double_sided = true
		append(materials, m)
		return index
	}
	text := string(data)
	text = strings.trim_prefix(text, "\uFEFF")
	lines := text
	for {
		runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
		line, more := next_line(&lines)
		if !more {
			break
		}
		if strings.has_prefix(line, "#") {
			comment := strings.to_lower(line, context.temp_allocator)
			switch {
			case strings.contains(comment, "centimeters as units") || strings.contains(comment, "units: centimeters"):
				authored_unit = 1
			case strings.contains(comment, "millimeters as units") || strings.contains(comment, "units: millimeters"):
				authored_unit = 0.1
			case strings.contains(comment, "meters as units") || strings.contains(comment, "units: meters"):
				authored_unit = 100
			}
			continue
		}
		for strings.has_suffix(strings.trim_right_space(line), "\\") {
			trimmed := strings.trim_right_space(line)
			following, has_next := next_line(&lines)
			if !has_next {
				return {}, "Unterminated OBJ continuation."
			}
			line = strings.concatenate({trimmed[:len(trimmed) - 1], " ", following}, context.temp_allocator)
		}
		if hash := strings.index_byte(line, '#'); hash >= 0 {
			line = line[:hash]
		}
		words := strings.fields(line, context.temp_allocator)
		if len(words) == 0 {
			continue
		}
		switch words[0] {
		case "v":
			if len(words) < 4 {
				return {}, "Incomplete OBJ vertex."
			}
			p := [3]f32{number(words[1]) or_return, number(words[2]) or_return, number(words[3]) or_return}
			if len(words) == 5 {
				w := number(words[4]) or_return
				if w == 0 {
					return {}, "Zero homogeneous OBJ coordinate."
				}
				p /= w
			}
			append(&positions, p)
			color := [4]f32{1, 1, 1, 1}
			if len(words) >= 7 {
				color = {number(words[4]) or_return, number(words[5]) or_return, number(words[6]) or_return, 1}
				if len(words) > 7 {
					color.w = number(words[7]) or_return
				}
				has_colors = true
			}
			append(&colors, color)
		case "vt":
			if len(words) < 2 {
				return {}, "Incomplete OBJ UV."
			}
			uv := [2]f32{number(words[1]) or_return, 0}
			if len(words) > 2 {
				uv.y = number(words[2]) or_return
			}
			append(&uvs, uv)
		case "vn":
			if len(words) != 4 {
				return {}, "Incomplete OBJ normal."
			}
			append(&normals, [3]f32{number(words[1]) or_return, number(words[2]) or_return, number(words[3]) or_return})
		case "o", "g":
			if len(part.corners) > 0 {
				append(&parts, part)
				part = Part{name = name, corners = make([dynamic]Corner, scratch), materials = make([dynamic]i32, scratch)}
			}
			part.name = len(words) > 1 ? strings.join(words[1:], " ") : name
		case "usemtl":
			material = len(words) < 2 || words[1] == "off" ? -1 : i32(material_index(&materials, &material_ids, strings.join(words[1:], " ")))
		case "mtllib":
			joined := strings.trim(strings.join(words[1:], " ", context.temp_allocator), "\"")
			references: [dynamic]string
			if path, ok := dependency_path(source_path, joined); ok && files.exists != nil && files.exists(files.data, path) {
				append(&references, joined)
			} else {
				references = quoted_words(strings.trim_left_space(line)[6:])
			}
			for reference in references {
				path, ok := dependency_path(source_path, reference)
				if !ok {
					return {}, "Model dependencies must use local relative paths."
				}
				bytes: []byte
				found := false
				if files.read != nil {
					bytes, found = files.read(files.data, path)
				}
				if !found {
					append(&warnings, strings.concatenate({"Material library '", reference, "' is missing; available geometry will still import."}))
					continue
				}
				library := read_materials(string(bytes), path) or_return
				for m in library {
					at := material_index(&materials, &material_ids, m.name)
					materials[at] = m
				}
			}
		case "f":
			face := make([]Corner, len(words) - 1, context.temp_allocator)
			for word, k in words[1:] {
				fields := strings.split(word, "/", context.temp_allocator)
				if len(fields) > 3 {
					return {}, "Invalid OBJ face corner."
				}
				corner := Corner{-1, -1, -1}
				corner.position = i32(index(fields[0], len(positions)) or_return)
				if len(fields) > 1 && len(fields[1]) > 0 {
					corner.uv = i32(index(fields[1], len(uvs)) or_return)
				}
				if len(fields) > 2 && len(fields[2]) > 0 {
					corner.normal = i32(index(fields[2], len(normals)) or_return)
				}
				face[k] = corner
			}
			points := make([][3]f32, len(face), context.temp_allocator)
			for corner, k in face {
				points[k] = positions[corner.position]
			}
			triangles, triangulate_error := triangulate(points)
			if triangulate_error != "" {
				return {}, strings.concatenate({triangulate_error, " Face: ", line})
			}
			for k in triangles {
				append(&part.corners, face[k])
			}
			for _ in 0 ..< len(triangles) / 3 {
				append(&part.materials, material)
			}
		case "curv", "surf":
			return {}, "OBJ free-form surfaces must be converted to polygon meshes before importing."
		}
	}
	if len(part.corners) > 0 {
		append(&parts, part)
	}
	if len(parts) == 0 {
		return {}, "OBJ contains no polygon mesh."
	}
	lo := [3]f32{math.INF_F32, math.INF_F32, math.INF_F32}
	hi := -lo
	for p in parts {
		for corner in p.corners {
			lo = {min(lo.x, positions[corner.position].x), min(lo.y, positions[corner.position].y), min(lo.z, positions[corner.position].z)}
			hi = {max(hi.x, positions[corner.position].x), max(hi.y, positions[corner.position].y), max(hi.z, positions[corner.position].z)}
		}
	}
	extent := hi - lo
	z_up := guess_up && extent.z > extent.y * 1.5 && extent.z > extent.x * 0.7
	height := z_up ? extent.z : extent.y
	unit, authored := authored_unit.?
	if !authored {
		unit = unit_said > 0 ? unit_said : height < 10 ? 100 : 1
		if unit_said <= 0 {
			append(&warnings, unit == 100 ? "OBJ has no unit metadata; interpreted as meters. If that is wrong, say --unit cm or in." : "OBJ has no unit metadata; interpreted as centimeters. If that is wrong, say --unit m or in.")
		}
	}
	if z_up {
		append(&warnings, "Detected a Z-up OBJ and converted it to Y-up.")
	}
	direction :: proc(v: [3]f32, z_up: bool) -> [3]f32 {
		return z_up ? [3]f32{v.x, v.z, -v.y} : v
	}
	meshes := make([]model.Corner_Mesh, len(parts))
	mapped_of := make([]i32, len(positions), scratch)
	for item, m in parts {
		slice.fill(mapped_of, -1)
		vertices := make([dynamic][3]f32, 0, len(item.corners) / 2)
		triangles := make([]i32, len(item.corners))
		for corner, i in item.corners {
			mapped := mapped_of[corner.position]
			if mapped < 0 {
				mapped = i32(len(vertices))
				mapped_of[corner.position] = mapped
				append(&vertices, direction(positions[corner.position], z_up) * unit)
			}
			triangles[i] = mapped
		}
		corner_normals := make([][3]f32, len(triangles))
		for t := 0; t < len(triangles); t += 3 {
			a, b, cc := vertices[triangles[t]], vertices[triangles[t + 1]], vertices[triangles[t + 2]]
			face_normal := cross(b - a, cc - a)
			for k in 0 ..< 3 {
				n := face_normal
				if normal := item.corners[t + k].normal; normal >= 0 {
					n = direction(normals[normal], z_up)
				}
				length_sq := n.x * n.x + n.y * n.y + n.z * n.z
				corner_normals[t + k] = length_sq > 1e-12 ? n / math.sqrt(length_sq) : {}
			}
		}
		mesh := model.Corner_Mesh {
			name               = item.name,
			vertices           = vertices[:],
			triangles          = triangles,
			kind               = model.classify_mesh(item.name),
			corner_normals     = corner_normals,
			triangle_materials = slice.clone(item.materials[:]),
		}
		any_uv := false
		for corner in item.corners {
			if corner.uv >= 0 {
				any_uv = true
			}
		}
		if any_uv {
			mesh.uv_sets = make([]model.UV_Set, 1)
			mesh.uv_sets[0].values = make([][2]f32, len(item.corners))
			for corner, k in item.corners {
				mesh.uv_sets[0].values[k] = corner.uv >= 0 ? uvs[corner.uv] : {}
			}
		}
		if has_colors {
			mesh.corner_colors = make([][4]f32, len(item.corners))
			for corner, k in item.corners {
				mesh.corner_colors[k] = colors[corner.position]
			}
		}
		meshes[m] = mesh
	}
	if has_colors {
		for &m in materials {
			m.vertex_colors = true
		}
	}
	missing_library := false
	for w in warnings {
		if strings.has_prefix(w, "Material library") {
			missing_library = true
		}
	}
	uncolored := false
	for m in materials {
		_, has_color := m.color_factor.?
		if m.color_texture == "" && !has_color {
			uncolored = true
		}
	}
	if missing_library && uncolored && files.list != nil {
		if diffuse := nearby_color_texture(source_path, files); diffuse != "" {
			for &m in materials {
				_, has_color := m.color_factor.?
				if m.color_texture == "" && !has_color {
					m.color_texture = diffuse
				}
			}
			append(&warnings, "Using the only nearby color texture. Original material assignments are unavailable without the Mtl file.")
		}
	}
	unique := make([dynamic]string, 0, len(warnings))
	outer: for w in warnings {
		for seen in unique {
			if seen == w {
				continue outer
			}
		}
		append(&unique, w)
	}
	return {
			name = name,
			source_path = source_path,
			source_unit_cm = unit,
			source_unit_stated = authored,
			source_up_axis = z_up ? 2 : 1,
			meshes = meshes,
			materials = materials[:],
			import_warnings = unique[:],
		},
		nil
}

// The next line (\n, \r\n or \r), false at the end.
@(private)
next_line :: proc(text: ^string) -> (line: string, ok: bool) {
	if len(text^) == 0 {
		return "", false
	}
	s := text^
	for i in 0 ..< len(s) {
		if s[i] == '\n' {
			text^ = s[i + 1:]
			return s[:i], true
		}
		if s[i] == '\r' {
			text^ = i + 1 < len(s) && s[i + 1] == '\n' ? s[i + 2:] : s[i + 1:]
			return s[:i], true
		}
	}
	text^ = ""
	return s, true
}

@(private)
number :: proc(text: string) -> (value: f32, error: Error) {
	v, ok := strconv.parse_f32(text)
	if !ok || v - v != 0 {
		return 0, "OBJ contains an invalid number."
	}
	return v, nil
}

@(private)
index :: proc(text: string, count: int) -> (value: int, error: Error) {
	i, ok := strconv.parse_int(text, 10)
	if !ok || i == 0 {
		return 0, "Invalid OBJ face index."
	}
	i = i < 0 ? count + i : i - 1
	if i < 0 || i >= count {
		return 0, "OBJ face references a missing vertex, normal or UV."
	}
	return i, nil
}

@(private)
cross :: proc(a, b: [3]f32) -> [3]f32 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

// The words of a line, a "quoted name" one word.
@(private)
quoted_words :: proc(text: string) -> [dynamic]string {
	out := make([dynamic]string, context.temp_allocator)
	i := 0
	for i < len(text) {
		for i < len(text) && strings.is_space(rune(text[i])) {
			i += 1
		}
		if i >= len(text) {
			break
		}
		start := i
		if text[i] == '"' {
			end := strings.index_byte(text[i + 1:], '"')
			if end >= 0 {
				append(&out, text[i + 1:][:end])
				i += end + 2
				continue
			}
		}
		for i < len(text) && !strings.is_space(rune(text[i])) {
			i += 1
		}
		append(&out, strings.trim(text[start:i], "\""))
	}
	return out
}

// ModelImporter.DependencyPath: a relative path against the model's folder.
@(private)
dependency_path :: proc(model_path, reference: string) -> (path: string, ok: bool) {
	relative, _ := strings.replace_all(reference, "\\", "/", context.temp_allocator)
	if model_path == "" || filepath.is_abs(relative) || strings.contains_rune(relative, ':') {
		return "", false
	}
	joined, _ := filepath.join({filepath.dir(model_path), relative})
	return joined, true
}

// ObjMaterials.Read: the materials of an MTL file, double-sided, textures
// resolved against its folder.
@(private)
read_materials :: proc(text: string, path: string) -> (materials: [dynamic]model.Source_Material, error: Error) {
	materials = make([dynamic]model.Source_Material)
	current: ^model.Source_Material
	lines := text
	for {
		line, more := next_line(&lines)
		if !more {
			break
		}
		if hash := strings.index_byte(line, '#'); hash >= 0 {
			line = line[:hash]
		}
		words := strings.fields(line, context.temp_allocator)
		if len(words) == 0 {
			continue
		}
		if words[0] == "newmtl" {
			m := model.SOURCE_MATERIAL_DEFAULT
			m.name = strings.join(words[1:], " ")
			m.double_sided = true
			append(&materials, m)
			current = &materials[len(materials) - 1]
			continue
		}
		if current == nil {
			continue
		}
		texture :: proc(words: []string, path: string) -> (file: string, error: Error) {
			i := 1
			for i < len(words) && strings.has_prefix(words[i], "-") {
				option := words[i]
				i += 1
				count := option == "-s" || option == "-o" || option == "-t" ? 3 : option == "-mm" ? 2 : 1
				for _ in 0 ..< count {
					if i >= len(words) {
						break
					}
					if option == "-s" || option == "-o" || option == "-t" {
						if _, ok := strconv.parse_f32(words[i]); !ok {
							break
						}
					}
					i += 1
				}
			}
			if i >= len(words) {
				return "", "MTL texture has no filename."
			}
			resolved, ok := dependency_path(path, strings.trim(strings.join(words[i:], " ", context.temp_allocator), "\""))
			if !ok {
				return "", "Model dependencies must use local relative paths."
			}
			return resolved, nil
		}
		switch words[0] {
		case "Kd":
			if len(words) >= 4 {
				current.color_factor = [3]f32{number(words[1]) or_return, number(words[2]) or_return, number(words[3]) or_return}
			}
		case "Ke":
			if len(words) >= 4 {
				current.emissive_factor = {number(words[1]) or_return, number(words[2]) or_return, number(words[3]) or_return}
				current.authored_emission = true
			}
		case "d", "Tr":
			if len(words) >= 2 {
				alpha := number(words[len(words) - 1]) or_return
				current.opacity_factor = clamp(words[0] == "Tr" ? 1 - alpha : alpha, 0, 1)
				current.translucent = current.opacity_factor < 0.999
			}
		case "map_Kd":
			current.color_texture = texture(words, path) or_return
		case "map_Bump", "map_bump", "bump", "norm":
			current.normal_texture = texture(words, path) or_return
		case "map_Pr":
			current.roughness_texture = texture(words, path) or_return
		case "map_Pm":
			current.metalness_texture = texture(words, path) or_return
		case "map_Ke":
			current.emissive_texture = texture(words, path) or_return
		case "map_d":
			current.opacity_texture = texture(words, path) or_return
			current.translucent = true
		}
	}
	return materials, nil
}

// The one colour image beside the model (or in a textures folder there or
// one up), "" when there is none or more than one (TextureNames.SingleColor).
@(private)
nearby_color_texture :: proc(source_path: string, files: Files) -> string {
	directory := filepath.dir(source_path)
	parent := filepath.dir(directory)
	textures, _ := filepath.join({directory, "textures"})
	parent_textures, _ := filepath.join({parent, "textures"})
	folders := [3]string{directory, textures, parent_textures}
	seen := make([dynamic]string, 0, 16, context.temp_allocator)
	plausible := make([dynamic]string, 0, 2, context.temp_allocator)
	outer: for folder, f in folders {
		for previous in folders[:f] {
			if strings.equal_fold(previous, folder) {
				continue outer
			}
		}
		for file in files.list(files.data, folder, folder != directory) {
			extension := strings.to_lower(filepath.ext(file), context.temp_allocator)
			switch extension {
			case ".png", ".jpg", ".jpeg", ".tga", ".dds", ".webp":
			case:
				continue
			}
			duplicate := false
			for s in seen {
				if strings.equal_fold(s, file) {
					duplicate = true
				}
			}
			if duplicate {
				continue
			}
			append(&seen, file)
			if !is_auxiliary_map(filepath.stem(file)) {
				append(&plausible, file)
				if len(plausible) == 2 {
					return ""
				}
			}
		}
	}
	return len(plausible) == 1 ? plausible[0] : ""
}

// A texture whose name says normal, bump, roughness, gloss, metal or
// occlusion (TextureNames.Tokens).
@(private)
is_auxiliary_map :: proc(name: string) -> bool {
	start := 0
	commit :: proc(token: string) -> bool {
		lower := strings.to_lower(token, context.temp_allocator)
		switch lower {
		case "n", "nrm", "normal", "bump", "rough", "roughness", "gloss", "metal", "metallic", "metalness", "ao", "occlusion":
			return true
		}
		return false
	}
	for i := 0; i <= len(name); i += 1 {
		boundary := i == len(name)
		if !boundary {
			c := name[i]
			alnum := c >= '0' && c <= '9' || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c >= 0x80
			if !alnum {
				boundary = true
			} else if c >= 'A' && c <= 'Z' && i > start && name[i - 1] >= 'a' && name[i - 1] <= 'z' {
				if commit(name[start:i]) {
					return true
				}
				start = i
				continue
			}
		}
		if boundary {
			if i > start && commit(name[start:i]) {
				return true
			}
			start = i + 1
		}
	}
	return false
}

// PolygonTriangles.Triangulate: ear clipping in the polygon's dominant plane,
// keeping concave faces; corner indices into points, in the temp allocator.
@(private)
triangulate :: proc(points: [][3]f32) -> (result: []int, error: string) {
	n := len(points)
	if n < 3 || n > 4096 {
		return nil, "Invalid or excessively large OBJ polygon."
	}
	if n == 3 {
		return slice.clone([]int{0, 1, 2}, context.temp_allocator), ""
	}
	nx, ny, nz: f64
	for i in 1 ..< n - 1 {
		a := points[i] - points[0]
		b := points[i + 1] - points[0]
		nx += f64(a.y) * f64(b.z) - f64(a.z) * f64(b.y)
		ny += f64(a.z) * f64(b.x) - f64(a.x) * f64(b.z)
		nz += f64(a.x) * f64(b.y) - f64(a.y) * f64(b.x)
	}
	nx, ny, nz = abs(nx), abs(ny), abs(nz)
	axis := nx > ny ? (nx > nz ? 0 : 2) : (ny > nz ? 1 : 2)
	projected := make([][2]f32, n, context.temp_allocator)
	for p, i in points {
		projected[i] = axis == 0 ? [2]f32{p.y, p.z} : axis == 1 ? [2]f32{p.x, p.z} : [2]f32{p.x, p.y}
	}
	cross2 :: proc(a, b, c: [2]f32) -> f64 {
		return f64(b.x - a.x) * f64(c.y - a.y) - f64(b.y - a.y) * f64(c.x - a.x)
	}
	area: f64
	for i in 1 ..< n - 1 {
		area += cross2(projected[0], projected[i], projected[i + 1])
	}
	sign: f64 = area > 0 ? 1 : area < 0 ? -1 : 0
	if sign == 0 {
		return nil, "OBJ contains a degenerate polygon."
	}
	pending := make([dynamic]int, n, context.temp_allocator)
	for i in 0 ..< n {
		pending[i] = i
	}
	out := make([dynamic]int, 0, (n - 2) * 3, context.temp_allocator)
	for len(pending) > 3 {
		clipped := false
		for i in 0 ..< len(pending) {
			count := len(pending)
			a, b, c := pending[(i + count - 1) % count], pending[i], pending[(i + 1) % count]
			if cross2(projected[a], projected[b], projected[c]) * sign <= 0 {
				continue
			}
			inside := false
			for v in pending {
				if v == a || v == b || v == c || projected[v] == projected[a] || projected[v] == projected[b] || projected[v] == projected[c] {
					continue
				}
				if cross2(projected[a], projected[b], projected[v]) * sign >= 0 && cross2(projected[b], projected[c], projected[v]) * sign >= 0 && cross2(projected[c], projected[a], projected[v]) * sign >= 0 {
					inside = true
					break
				}
			}
			if inside {
				continue
			}
			append(&out, a, b, c)
			ordered_remove(&pending, i)
			clipped = true
			break
		}
		if !clipped {
			return nil, "OBJ polygon is self-intersecting or cannot be triangulated. Triangulate it before export."
		}
	}
	append(&out, ..pending[:])
	return out[:], ""
}

// The materials of an MTL file for a material converter: like
// read_materials, but a texture keeps the path the file wrote (absolute,
// Windows-style or relative to the MTL's folder) for the caller to find,
// and Ns (Phong exponent) gives a roughness.
read_mtl :: proc(text: string, allocator := context.allocator) -> (materials: []model.Source_Material, shininess: []f32) {
	context.allocator = allocator
	list := make([dynamic]model.Source_Material)
	exponents := make([dynamic]f32)
	lines := text
	for {
		line, more := next_line(&lines)
		if !more {
			break
		}
		if hash := strings.index_byte(line, '#'); hash >= 0 {
			line = line[:hash]
		}
		words := strings.fields(line, context.temp_allocator)
		if len(words) == 0 {
			continue
		}
		if words[0] == "newmtl" {
			m := model.SOURCE_MATERIAL_DEFAULT
			m.name = strings.join(words[1:], " ")
			m.double_sided = true
			m.metallic_factor = 0
			append(&list, m)
			append(&exponents, -1)
			continue
		}
		if len(list) == 0 {
			continue
		}
		current := &list[len(list) - 1]
		texture :: proc(words: []string) -> string {
			i := 1
			for i < len(words) && strings.has_prefix(words[i], "-") {
				option := words[i]
				i += 1
				count := option == "-s" || option == "-o" || option == "-t" ? 3 : 1
				for _ in 0 ..< count {
					if i >= len(words) {
						break
					}
					if option == "-s" || option == "-o" || option == "-t" {
						if _, ok := strconv.parse_f32(words[i]); !ok {
							break
						}
					}
					i += 1
				}
			}
			return i < len(words) ? strings.trim(strings.join(words[i:], " "), "\"") : ""
		}
		value :: proc(s: string) -> f32 {
			v, _ := strconv.parse_f32(s)
			return v
		}
		switch words[0] {
		case "Kd":
			if len(words) >= 4 {
				current.color_factor = [3]f32{value(words[1]), value(words[2]), value(words[3])}
			}
		case "Ke":
			if len(words) >= 4 {
				current.emissive_factor = {value(words[1]), value(words[2]), value(words[3])}
				current.authored_emission = current.emissive_factor != {}
			}
		case "Ns":
			if len(words) >= 2 {
				exponents[len(exponents) - 1] = value(words[1])
			}
		case "Pr":
			if len(words) >= 2 {
				current.roughness_factor = value(words[1])
			}
		case "Pm":
			if len(words) >= 2 {
				current.metallic_factor = value(words[1])
			}
		case "d", "Tr":
			if len(words) >= 2 {
				alpha := value(words[len(words) - 1])
				current.opacity_factor = clamp(words[0] == "Tr" ? 1 - alpha : alpha, 0, 1)
				current.translucent = current.opacity_factor < 0.999
			}
		case "map_Kd":
			current.color_texture = texture(words)
		case "map_Bump", "map_bump", "bump", "norm":
			current.normal_texture = texture(words)
		case "map_Pr":
			current.roughness_texture = texture(words)
		case "map_Pm":
			current.metalness_texture = texture(words)
		case "map_Ke":
			current.emissive_texture = texture(words)
		case "map_d":
			current.opacity_texture = texture(words)
			current.alpha_test = true
		}
	}
	return list[:], exponents[:]
}
