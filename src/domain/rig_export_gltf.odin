// glTF 2.0 and GLB export in metres, keeping the profile's bone names, local
// frames and every skin influence (Export/GltfExporter.cs), and OBJ, the mesh
// and its materials only (ObjExporter.cs).
package domain

import "base:runtime"
import "core:strconv"
import "core:strings"

import "../formats/gltf"
import "../formats/kv3"
import "../formats/model"

// Reads a texture an export embeds (a GLB), by its portable path.
Rig_Texture_Reader :: struct {
	read: proc(data: rawptr, path: string) -> (bytes: []byte, ok: bool),
	data: rawptr,
}

@(private = "file")
Json :: struct {
	b:     strings.Builder,
	first: [dynamic]bool,
}

@(private = "file")
open :: proc(j: ^Json, c: byte) {
	strings.write_byte(&j.b, c)
	append(&j.first, true)
}

@(private = "file")
close :: proc(j: ^Json, c: byte) {
	pop(&j.first)
	strings.write_byte(&j.b, c)
}

@(private = "file")
comma :: proc(j: ^Json) {
	if j.first[len(j.first) - 1] {
		j.first[len(j.first) - 1] = false
	} else {
		strings.write_byte(&j.b, ',')
	}
}

@(private = "file")
key :: proc(j: ^Json, k: string) {
	comma(j)
	quoted(j, k)
	strings.write_byte(&j.b, ':')
}

@(private = "file")
quoted :: proc(j: ^Json, s: string) {
	strings.write_byte(&j.b, '"')
	for r in s {
		switch r {
		case '"':
			strings.write_string(&j.b, `\"`)
		case '\\':
			strings.write_string(&j.b, `\\`)
		case '\n':
			strings.write_string(&j.b, `\n`)
		case '\r':
			strings.write_string(&j.b, `\r`)
		case '\t':
			strings.write_string(&j.b, `\t`)
		case:
			if r < 0x20 {
				strings.write_string(&j.b, `\u00`)
				digits := "0123456789abcdef"
				strings.write_byte(&j.b, digits[r >> 4])
				strings.write_byte(&j.b, digits[r & 15])
			} else {
				strings.write_rune(&j.b, r)
			}
		}
	}
	strings.write_byte(&j.b, '"')
}

@(private = "file")
number :: proc(j: ^Json, v: f32) {
	buffer: [64]byte
	if v == 0 {
		strings.write_byte(&j.b, '0')
		return
	}
	strings.write_string(&j.b, kv3.dotnet_number(buffer[:], f64(v), 32))
}

@(private = "file")
integer :: proc(j: ^Json, v: int) {
	buffer: [24]byte
	strings.write_string(&j.b, strconv.write_int(buffer[:], i64(v), 10))
}

@(private = "file")
key_int :: proc(j: ^Json, k: string, v: int) {
	key(j, k)
	integer(j, v)
}

@(private = "file")
key_num :: proc(j: ^Json, k: string, v: f32) {
	key(j, k)
	number(j, v)
}

@(private = "file")
key_str :: proc(j: ^Json, k, v: string) {
	key(j, k)
	quoted(j, v)
}

@(private = "file")
key_bool :: proc(j: ^Json, k: string, v: bool) {
	key(j, k)
	strings.write_string(&j.b, v ? "true" : "false")
}

@(private = "file")
key_floats :: proc(j: ^Json, k: string, values: []f32) {
	key(j, k)
	open(j, '[')
	for v in values {
		comma(j)
		number(j, v)
	}
	close(j, ']')
}

// OBJ and generated VMATs sample color from slot zero. Only swap when
// the source explicitly selects another color set, never for a mask.
@(private)
color_uv_index :: proc(m: ^Rig_Mesh_Part, materials: []Rig_Source_Material, corner: int) -> int {
	if len(m.uv_sets) > 1 && len(m.triangle_materials) > 0 {
		mat := int(m.triangle_materials[corner / 3])
		if mat >= 0 && mat < len(materials) {
			set := materials[mat].texture_uv[.Color]
			if set > 0 && set < len(m.uv_sets) {
				return set
			}
		}
	}
	return 0
}

@(private)
Render_Corner :: struct {
	vertex: i32,
	normal: [3]f32,
	uv:     [2]f32,
	color:  [4]f32,
	extra:  i32,
	primary: int,
}

// glTF and ModelDoc share one vertex index across all attributes. Intern
// the extra UV tuple by refining its representative corner one set at a
// time. Equal tuples share an index without relying on a hash alone.
@(private)
extra_uv_corners :: proc(m: ^Rig_Mesh_Part) -> []i32 {
	if len(m.uv_sets) <= 1 {
		return nil
	}
	Key :: struct { previous: i32, uv: [2]f32 }
	ids := make([]i32, len(m.triangles), context.temp_allocator)
	seen := make(map[Key]i32, len(m.vertices), context.temp_allocator)
	for set in m.uv_sets[1:] {
		clear(&seen)
		for uv, i in set.values {
			key := Key{ids[i], uv}
			first, found := seen[key]
			if !found {
				first = i32(i)
				seen[key] = first
			}
			ids[i] = first
		}
	}
	return ids
}

@(private)
render_corner :: proc(m: ^Rig_Mesh_Part, i: int, extra: []i32) -> Render_Corner {
	return {
		vertex = m.triangles[i],
		normal = len(m.corner_normals) > 0 ? m.corner_normals[i] : 0,
		uv     = len(m.uv_sets) > 0 ? m.uv_sets[0].values[i] : 0,
		color  = len(m.corner_colors) > 0 ? m.corner_colors[i] : 1,
		extra  = extra != nil ? extra[i] : 0,
	}
}

@(private = "file")
Accessor :: struct {
	view, component, count: int,
	type:                   string,
	minimum, maximum:       []f32,
}

@(private = "file")
View :: struct {
	offset, length, target: int,
}

@(private = "file")
Writer :: struct {
	data:      [dynamic]byte,
	views:     [dynamic]View,
	accessors: [dynamic]Accessor,
	error:     string,
}

@(private = "file")
view :: proc(w: ^Writer, bytes: []byte, target := 0) -> int {
	for len(w.data) % 4 != 0 {
		append(&w.data, 0)
	}
	start := len(w.data)
	append(&w.data, ..bytes)
	append(&w.views, View{start, len(bytes), target})
	return len(w.views) - 1
}

@(private = "file")
floats :: proc(w: ^Writer, values: []f32, components: int, type: string, position := false, target := 34962) -> int {
	for v in values {
		if !rig_finite_f(v) {
			w.error = "Non-finite glTF export value."
		}
	}
	a := Accessor {
		view      = view(w, transmute([]byte)runtime.Raw_Slice{raw_data(values), len(values) * 4}, type == "MAT4" ? 0 : target),
		component = 5126,
		count     = len(values) / components,
		type      = type,
	}
	if position {
		a.minimum = make([]f32, components)
		a.maximum = make([]f32, components)
		for c in 0 ..< components {
			a.minimum[c] = max(f32)
			a.maximum[c] = -max(f32)
			for v := c; v < len(values); v += components {
				a.minimum[c] = min(a.minimum[c], values[v])
				a.maximum[c] = max(a.maximum[c], values[v])
			}
		}
	}
	append(&w.accessors, a)
	return len(w.accessors) - 1
}

@(private = "file")
integers :: proc(w: ^Writer, values: []int, components: int, short: bool) -> int {
	bytes := make([]byte, len(values) * (short ? 2 : 4))
	for v, i in values {
		if short {
			if v < 0 || v > 65535 {
				w.error = "A glTF index does not fit."
			}
			bytes[i * 2], bytes[i * 2 + 1] = byte(v), byte(v >> 8)
		} else {
			bytes[i * 4], bytes[i * 4 + 1], bytes[i * 4 + 2], bytes[i * 4 + 3] = byte(v), byte(v >> 8), byte(v >> 16), byte(v >> 24)
		}
	}
	v := view(w, bytes, components == 1 ? 34963 : 34962)
	append(&w.accessors, Accessor{view = v, component = short ? 5123 : 5125, count = len(values) / components, type = components == 1 ? "SCALAR" : "VEC4"})
	return len(w.accessors) - 1
}

// Every clip as an animation. What stays at rest throughout has no channel,
// and what never changes has one key. One channel at least has a key for every
// frame: a clip lasts as long as its keys.
@(private = "file")
gltf_animations :: proc(w: ^Writer, j: ^Json, rig: ^Rig_Generated, clips: []model.Clip, character: ^Rig_Character, node_of: []int) {
	if len(clips) == 0 {
		return
	}
	Channel :: struct {
		node, input, output: int,
		path:                string,
		// The one value of a channel that never changes, not written yet.
		held:                []f32,
		type:                string,
	}
	key(j, "animations")
	open(j, '[')
	for clip in clips {
		times := make([]f32, max(clip.frames, 1))
		for &t, f in times {
			t = f32(f64(f) / f64(clip.fps))
		}
		every, once := -1, -1
		channels := make([dynamic]Channel)
		write :: proc(w: ^Writer, c: ^Channel, times: []f32, input: ^int, values: []f32) {
			if input^ < 0 {
				input^ = floats(w, times, 1, "SCALAR", true, 0)
			}
			width := c.type == "SCALAR" ? 1 : c.type == "VEC3" ? 3 : 4
			c.input, c.output = input^, floats(w, values, width, c.type, false, 0)
		}
		put :: proc(w: ^Writer, channels: ^[dynamic]Channel, times: []f32, every: ^int, values: []f32, width: int, type: string, node: int, path: string) {
			c := Channel{node = node, path = path, type = type, held = values[:width]}
			for v, i in values {
				if v != values[i % width] {
					c.held = nil
					write(w, &c, times, every, values)
					break
				}
			}
			append(channels, c)
		}
		n := clip.bone_count
		for _, b in rig.bones {
			rest_at, rest_turn := rig_bone_local(rig, b)
			moved, turned, scaled := false, false, false
			for f in 0 ..< clip.frames {
				at := f * n + b
				moved ||= rig_length_sq(clip.translations[at] - rest_at) > 1e-10
				turned ||= min(rig_q_length_sq(clip.rotations[at] - rest_turn), rig_q_length_sq(clip.rotations[at] + rest_turn)) > 1e-12
				scaled ||= rig_length_sq(clip.scales[at] - 1) > 1e-10
			}
			if moved {
				values := make([]f32, clip.frames * 3)
				for f in 0 ..< clip.frames {
					v := clip.translations[f * n + b] / 100
					values[f * 3], values[f * 3 + 1], values[f * 3 + 2] = v.x, v.y, v.z
				}
				put(w, &channels, times, &every, values, 3, "VEC3", b, "translation")
			}
			if turned {
				values := make([]f32, clip.frames * 4)
				for f in 0 ..< clip.frames {
					q := clip.rotations[f * n + b]
					values[f * 4], values[f * 4 + 1], values[f * 4 + 2], values[f * 4 + 3] = q.x, q.y, q.z, q.w
				}
				put(w, &channels, times, &every, values, 4, "VEC4", b, "rotation")
			}
			if scaled {
				values := make([]f32, clip.frames * 3)
				for f in 0 ..< clip.frames {
					v := clip.scales[f * n + b]
					values[f * 3], values[f * 3 + 1], values[f * 3 + 2] = v.x, v.y, v.z
				}
				put(w, &channels, times, &every, values, 3, "VEC3", b, "scale")
			}
		}
		for mesh, part in character.meshes {
			count := len(mesh.morphs)
			values: []f32
			for track in clip.morphs {
				if track.mesh != part {
					continue
				}
				if values == nil {
					values = make([]f32, clip.frames * count)
				}
				for v, f in track.weights {
					values[f * count + track.morph] = v
				}
			}
			if values != nil {
				put(w, &channels, times, &every, values, count, "SCALAR", node_of[part], "weights")
			}
		}
		if len(channels) == 0 {
			at, _ := rig_bone_local(rig, 0)
			held := make([]f32, 3)
			held[0], held[1], held[2] = at.x / 100, at.y / 100, at.z / 100
			append(&channels, Channel{node = 0, path = "translation", type = "VEC3", held = held})
		}
		for &c in channels {
			if c.held == nil {
				continue
			}
			if every >= 0 {
				write(w, &c, times[:1], &once, c.held)
				continue
			}
			values := make([]f32, len(times) * len(c.held))
			for &v, i in values {
				v = c.held[i % len(c.held)]
			}
			write(w, &c, times, &every, values)
		}
		comma(j)
		open(j, '{')
		key_str(j, "name", clip.name)
		key(j, "samplers")
		open(j, '[')
		for c in channels {
			comma(j)
			open(j, '{')
			key_int(j, "input", c.input)
			key_int(j, "output", c.output)
			close(j, '}')
		}
		close(j, ']')
		key(j, "channels")
		open(j, '[')
		for c, i in channels {
			comma(j)
			open(j, '{')
			key_int(j, "sampler", i)
			key(j, "target")
			open(j, '{')
			key_int(j, "node", c.node)
			key_str(j, "path", c.path)
			close(j, '}')
			close(j, '}')
		}
		close(j, ']')
		close(j, '}')
	}
	close(j, ']')
}

// GltfExporter.Write: the .gltf document and its .bin buffer (named
// buffer_name), or with binary a GLB in document and no buffer.
rig_export_gltf :: proc(character: ^Rig_Character, rig: ^Rig_Generated, buffer_name: string, materials: []Rig_Source_Material, binary: bool, textures: Rig_Texture_Reader, allocator := context.allocator) -> (document, buffer: []byte, error: string) {
	if len(rig.bones) == 0 {
		return nil, nil, "glTF export requires between 1 and 65535 bones."
	}
	if message := rig_character_validate(character); message != "" {
		return nil, nil, message
	}
	return gltf_write(character, rig, nil, buffer_name, materials, binary, textures, allocator)
}

// A converted file: its meshes, bones and clips, any of which it may lack.
converted_gltf :: proc(c: ^Converted, buffer_name: string, materials: []Rig_Source_Material, binary: bool, textures: Rig_Texture_Reader, allocator := context.allocator) -> (document, buffer: []byte, error: string) {
	if len(c.character.meshes) > 0 {
		if message := rig_character_validate(&c.character); message != "" {
			return nil, nil, message
		}
	}
	return gltf_write(&c.character, &c.rig, c.clips, buffer_name, materials, binary, textures, allocator)
}

@(private = "file")
gltf_write :: proc(character: ^Rig_Character, rig: ^Rig_Generated, clips: []model.Clip, buffer_name: string, materials: []Rig_Source_Material, binary: bool, textures: Rig_Texture_Reader, allocator: runtime.Allocator) -> (document, buffer: []byte, error: string) {
	if len(rig.bones) > 65535 {
		return nil, nil, "glTF holds at most 65535 bones."
	}
	arena: runtime.Arena
	defer runtime.arena_destroy(&arena)
	result_allocator := allocator
	context.allocator = runtime.arena_allocator(&arena)
	context.temp_allocator = context.allocator

	w: Writer
	w.data = make([dynamic]byte, 0, 1 << 16)
	n := len(rig.bones)
	// The skin's joints: every bone but what only holds them.
	joint_of := make([]int, n)
	held := make([dynamic]int, 0, n)
	inverse := make([dynamic]f32, 0, n * 16)
	for b, i in rig.bones {
		if b.parent >= i || b.parent < -1 {
			return nil, nil, "Invalid export bone hierarchy."
		}
		m := rig_matrix_rigid_inverse(rig_matrix_from(b.rotation, b.position / 100))
		joint_of[i] = len(held)
		if !b.holder {
			append(&held, i)
			append(&inverse, ..m[:])
		}
	}
	// Named as a skin's joints even with no mesh to move: programs tell a
	// skeleton from other nodes by it.
	skinned := len(held) > 0
	inverse_accessor := skinned ? floats(&w, inverse[:], 16, "MAT4") : -1

	Target :: struct {
		position, normal: int,
	}
	Primitive :: struct {
		attributes: [dynamic]struct {
			name:     string,
			accessor: int,
		},
		indices:    int,
		material:   int,
		targets:    []Target,
	}
	Mesh :: struct {
		name:       string,
		primitives: [dynamic]Primitive,
	}
	meshes := make([dynamic]Mesh)
	mesh_parts := make([dynamic]int)
	for &part, part_index in character.meshes {
		extra := extra_uv_corners(&part)
		triangle_count := len(part.triangles) / 3
		groups := make([dynamic]i32, 0, 4)
		for t in 0 ..< triangle_count {
			k: i32 = len(part.triangle_materials) > 0 ? part.triangle_materials[t] : -1
			found := false
			for g in groups {
				found ||= g == k
			}
			if !found {
				append(&groups, k)
			}
		}
		mesh := Mesh {
			name = part.name,
		}
		for group in groups {
			corners := make([dynamic]Render_Corner)
			lookup := make(map[Render_Corner]int)
			indices := make([dynamic]int)
			for t in 0 ..< triangle_count {
				k: i32 = len(part.triangle_materials) > 0 ? part.triangle_materials[t] : -1
				if k != group {
					continue
				}
				for c in 0 ..< 3 {
					at := t * 3 + c
					key := render_corner(&part, at, extra)
					index, found := lookup[key]
					if !found {
						index = len(corners)
						lookup[key] = index
						append(&corners, key)
					}
					append(&indices, index)
				}
			}
			p := Primitive {
				material = int(group),
			}
			positions := make([]f32, len(corners) * 3)
			for c, i in corners {
				v := part.vertices[c.vertex] / 100
				positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2] = v.x, v.y, v.z
			}
			append(&p.attributes, {"POSITION", floats(&w, positions, 3, "VEC3", true)})
			// A seam or material split duplicates the control point in the
			// primitive. Gather each target in exactly the same corner order,
			// reusing the buffer already copied into the POSITION view.
			p.targets = make([]Target, len(part.morphs))
			for morph, k in part.morphs {
				for c, i in corners {
					delta := morph.deltas[c.vertex] / 100
					positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2] = delta.x, delta.y, delta.z
				}
				p.targets[k] = {position = floats(&w, positions, 3, "VEC3", true), normal = -1}
				if len(part.corner_normals) > 0 && len(morph.normal_deltas) > 0 {
					for c, i in corners {
						delta := morph.normal_deltas[c.vertex]
						positions[i * 3], positions[i * 3 + 1], positions[i * 3 + 2] = delta.x, delta.y, delta.z
					}
					p.targets[k].normal = floats(&w, positions, 3, "VEC3")
				}
			}
			if len(part.corner_normals) > 0 {
				values := make([]f32, len(corners) * 3)
				for c, i in corners {
					values[i * 3], values[i * 3 + 1], values[i * 3 + 2] = c.normal.x, c.normal.y, c.normal.z
				}
				append(&p.attributes, {"NORMAL", floats(&w, values, 3, "VEC3")})
			}
			buffer: [24]byte
			for set, j in part.uv_sets {
				values := positions[:len(corners) * 2]
				for c, i in corners {
					uv := j == 0 ? c.uv : set.values[c.extra]
					values[i * 2], values[i * 2 + 1] = uv.x, 1 - uv.y
				}
				name := strings.concatenate({"TEXCOORD_", itoa(buffer[:], j)})
				append(&p.attributes, {name, floats(&w, values, 2, "VEC2")})
			}
			if len(part.corner_colors) > 0 {
				values := make([]f32, len(corners) * 4)
				for c, i in corners {
					values[i * 4], values[i * 4 + 1], values[i * 4 + 2], values[i * 4 + 3] = c.color.x, c.color.y, c.color.z, c.color.w
				}
				append(&p.attributes, {"COLOR_0", floats(&w, values, 4, "VEC4")})
			}
			most := 0
			for c in corners {
				if len(rig.weights) > 0 && len(rig.weights[part_index]) > 0 {
					most = max(most, len(rig.weights[part_index][c.vertex]))
				}
			}
			sets := (most + 3) / 4
			for set in 0 ..< sets {
				joints := make([]int, len(corners) * 4)
				weights := make([]f32, len(corners) * 4)
				for c, v in corners {
					row := rig.weights[part_index][c.vertex]
					for k in 0 ..< 4 {
						index := set * 4 + k
						if index >= len(row) {
							continue
						}
						joints[v * 4 + k] = joint_of[row[index].bone]
						weights[v * 4 + k] = row[index].weight
					}
				}
				number := itoa(buffer[:], set)
				append(&p.attributes, {strings.concatenate({"JOINTS_", number}), integers(&w, joints, 4, true)})
				append(&p.attributes, {strings.concatenate({"WEIGHTS_", number}), floats(&w, weights, 4, "VEC4")})
			}
			p.indices = integers(&w, indices[:], 1, false)
			append(&mesh.primitives, p)
		}
		if len(mesh.primitives) == 0 {
			continue
		}
		append(&meshes, mesh)
		append(&mesh_parts, part_index)
	}

	// Images: embedded in a GLB, linked from a .gltf.
	Image :: struct {
		view: int,
		mime: string,
		uri:  string,
	}
	images := make([dynamic]Image)
	image_ids := make(map[string]int)
	texture_index :: proc(w: ^Writer, images: ^[dynamic]Image, ids: ^map[string]int, path: string, binary: bool, textures: Rig_Texture_Reader, character: ^Rig_Character) -> int {
		lower := strings.to_lower(path)
		if id, ok := ids[lower]; ok {
			return id
		}
		id := len(images)
		ids[lower] = id
		if binary {
			bytes: []byte
			found := false
			if textures.read != nil {
				bytes, found = textures.read(textures.data, path)
			}
			if !found {
				for e in character.embedded_textures {
					if strings.equal_fold(e.name, path) {
						bytes, found = e.data, true
					}
				}
			}
			if !found {
				w.error = strings.concatenate({"Cannot read texture '", path, "'."})
				append(images, Image{})
				return id
			}
			mime := ""
			if len(bytes) >= 8 && bytes[0] == 137 && bytes[1] == 80 {
				mime = "image/png"
			} else if len(bytes) >= 3 && bytes[0] == 255 && bytes[1] == 216 {
				mime = "image/jpeg"
			} else {
				w.error = "Convert glTF textures to PNG or JPEG before export."
			}
			append(images, Image{view = view(w, bytes), mime = mime})
		} else {
			append(images, Image{uri = uri_path(path)})
		}
		return id
	}

	j := Json {
		b = strings.builder_make(),
	}
	texture_info :: proc(j: ^Json, k: string, index, uv: int, parameter := "", value: f32 = 1) {
		key(j, k)
		open(j, '{')
		key_int(j, "index", index)
		if uv != 0 {
			key_int(j, "texCoord", uv)
		}
		if parameter != "" && value != 1 {
			key_num(j, parameter, value)
		}
		close(j, '}')
	}
	open(&j, '{')
	key(&j, "asset")
	open(&j, '{')
	key_str(&j, "version", "2.0")
	key_str(&j, "generator", "s&box Humanoid Rigger")
	close(&j, '}')
	key_int(&j, "scene", 0)
	key(&j, "scenes")
	open(&j, '[')
	comma(&j)
	open(&j, '{')
	key(&j, "nodes")
	open(&j, '[')
	for b, i in rig.bones {
		if b.parent < 0 {
			comma(&j)
			integer(&j, i)
		}
	}
	for k in 0 ..< len(meshes) {
		comma(&j)
		integer(&j, n + k)
	}
	close(&j, ']')
	close(&j, '}')
	close(&j, ']')
	key(&j, "nodes")
	open(&j, '[')
	for b, i in rig.bones {
		comma(&j)
		open(&j, '{')
		key_str(&j, "name", b.name)
		translation, rotation := rig_bone_local(rig, i)
		translation /= 100
		// The library decomposes the local matrix: its quaternion comes from
		// the rotation rows (CreateFromRotationMatrix), which fixes the sign.
		rotation = rig_q_normalize_raw(rig_q_from_rows(rig_rotate(rotation, {1, 0, 0}), rig_rotate(rotation, {0, 1, 0}), rig_rotate(rotation, {0, 0, 1})))
		key_floats(&j, "translation", {translation.x, translation.y, translation.z})
		key_floats(&j, "rotation", {rotation.x, rotation.y, rotation.z, rotation.w})
		children := false
		for c, k in rig.bones {
			if c.parent == i {
				if !children {
					key(&j, "children")
					open(&j, '[')
					children = true
				}
				comma(&j)
				integer(&j, k)
			}
		}
		if children {
			close(&j, ']')
		}
		close(&j, '}')
	}
	for m, k in meshes {
		comma(&j)
		open(&j, '{')
		key_str(&j, "name", m.name)
		key_int(&j, "mesh", k)
		if skinned && len(rig.weights[mesh_parts[k]]) > 0 {
			key_int(&j, "skin", 0)
		}
		close(&j, '}')
	}
	close(&j, ']')
	if len(meshes) > 0 {
		key(&j, "meshes")
		open(&j, '[')
	}
	for m, k in meshes {
		comma(&j)
		open(&j, '{')
		key_str(&j, "name", m.name)
		// Defaults are already in the imported base pose. Omit weights
		// (zero in glTF) so readers don't apply them a second time.
		if morphs := character.meshes[mesh_parts[k]].morphs; len(morphs) > 0 {
			key(&j, "extras")
			open(&j, '{')
			key(&j, "targetNames")
			open(&j, '[')
			for morph in morphs {
				comma(&j)
				quoted(&j, morph.name)
			}
			close(&j, ']')
			close(&j, '}')
		}
		key(&j, "primitives")
		open(&j, '[')
		for p in m.primitives {
			comma(&j)
			open(&j, '{')
			key(&j, "attributes")
			open(&j, '{')
			for a in p.attributes {
				key_int(&j, a.name, a.accessor)
			}
			close(&j, '}')
			if len(p.targets) > 0 {
				key(&j, "targets")
				open(&j, '[')
				for target in p.targets {
					comma(&j)
					open(&j, '{')
					key_int(&j, "POSITION", target.position)
					if target.normal >= 0 {
						key_int(&j, "NORMAL", target.normal)
					}
					close(&j, '}')
				}
				close(&j, ']')
			}
			key_int(&j, "indices", p.indices)
			key_int(&j, "mode", 4)
			if p.material >= 0 {
				key_int(&j, "material", p.material)
			}
			close(&j, '}')
		}
		close(&j, ']')
		close(&j, '}')
	}
	if len(meshes) > 0 {
		close(&j, ']')
	}
	if skinned {
		key(&j, "skins")
		open(&j, '[')
		comma(&j)
		open(&j, '{')
		key(&j, "joints")
		open(&j, '[')
		for i in held {
			comma(&j)
			integer(&j, i)
		}
		close(&j, ']')
		key_int(&j, "inverseBindMatrices", inverse_accessor)
		close(&j, '}')
		close(&j, ']')
	}
	node_of := make([]int, len(character.meshes))
	for part, k in mesh_parts {
		node_of[part] = n + k
	}
	gltf_animations(&w, &j, rig, clips, character, node_of)

	// Materials are written after the buffers are known, as the library
	// builds them before its document: their images may add buffer views.
	material_json := strings.builder_make()
	unlit, spec_gloss, emissive_strength := false, false, false
	if len(materials) > 0 {
		m_json := Json {
			b = material_json,
		}
		open(&m_json, '[')
		for m in materials {
			comma(&m_json)
			open(&m_json, '{')
			key_str(&m_json, "name", m.name != "" ? m.name : "material")
			color := m.color_factor.? or_else {1, 1, 1}
			key(&m_json, "pbrMetallicRoughness")
			open(&m_json, '{')
			key_floats(&m_json, "baseColorFactor", {color.x, color.y, color.z, m.opacity_factor})
			key_num(&m_json, "metallicFactor", m.authored_pbr ? m.metallic_factor : m.metallic_roughness_texture == "" ? 0 : 1)
			key_num(&m_json, "roughnessFactor", m.authored_pbr ? m.roughness_factor : 1)
			if m.color_texture != "" {
				texture_info(&m_json, "baseColorTexture", texture_index(&w, &images, &image_ids, m.color_texture, binary, textures, character), m.texture_uv[.Color])
			}
			if m.metallic_roughness_texture != "" {
				texture_info(&m_json, "metallicRoughnessTexture", texture_index(&w, &images, &image_ids, m.metallic_roughness_texture, binary, textures, character), m.texture_uv[.Roughness])
			}
			close(&m_json, '}')
			key_bool(&m_json, "doubleSided", m.double_sided)
			key_str(&m_json, "alphaMode", m.translucent ? "BLEND" : m.alpha_test ? "MASK" : "OPAQUE")
			if m.alpha_test {
				key_num(&m_json, "alphaCutoff", m.alpha_cutoff)
			}
			emission: [3]f32 = m.authored_pbr || m.authored_emission || m.emissive_texture != "" ? m.emissive_factor : 0
			peak := max(1, max(emission.x, max(emission.y, emission.z)))
			strength := m.emissive_strength * peak
			sg, has_sg := m.specular_glossiness.?
			if m.unlit || strength != 1 || has_sg {
				key(&m_json, "extensions")
				open(&m_json, '{')
				if m.unlit {
					unlit = true
					key(&m_json, "KHR_materials_unlit")
					strings.write_string(&m_json.b, "{}")
				}
				if strength != 1 {
					emissive_strength = true
					key(&m_json, "KHR_materials_emissive_strength")
					open(&m_json, '{')
					key_num(&m_json, "emissiveStrength", strength)
					close(&m_json, '}')
				}
				if has_sg {
					spec_gloss = true
					key(&m_json, "KHR_materials_pbrSpecularGlossiness")
					open(&m_json, '{')
					key_floats(&m_json, "diffuseFactor", sg.diffuse_factor[:])
					key_floats(&m_json, "specularFactor", sg.specular_factor[:])
					key_num(&m_json, "glossinessFactor", sg.glossiness_factor)
					if sg.diffuse_texture != "" {
						texture_info(&m_json, "diffuseTexture", texture_index(&w, &images, &image_ids, sg.diffuse_texture, binary, textures, character), m.texture_uv[.Color])
					}
					if sg.specular_glossiness_texture != "" {
						texture_info(&m_json, "specularGlossinessTexture", texture_index(&w, &images, &image_ids, sg.specular_glossiness_texture, binary, textures, character), m.texture_uv[.Roughness])
					}
					close(&m_json, '}')
				}
				close(&m_json, '}')
			}
			if m.normal_texture != "" {
				texture_info(&m_json, "normalTexture", texture_index(&w, &images, &image_ids, m.normal_texture, binary, textures, character), m.texture_uv[.Normal], "scale", m.normal_scale)
			}
			if m.occlusion_texture != "" {
				texture_info(&m_json, "occlusionTexture", texture_index(&w, &images, &image_ids, m.occlusion_texture, binary, textures, character), m.texture_uv[.Occlusion], "strength", m.occlusion_strength)
			}
			if m.emissive_texture != "" {
				texture_info(&m_json, "emissiveTexture", texture_index(&w, &images, &image_ids, m.emissive_texture, binary, textures, character), m.texture_uv[.Emission])
			}
			key_floats(&m_json, "emissiveFactor", {emission.x / peak, emission.y / peak, emission.z / peak})
			close(&m_json, '}')
		}
		close(&m_json, ']')
		material_json = m_json.b
	}
	if w.error != "" {
		return nil, nil, w.error
	}

	key(&j, "accessors")
	open(&j, '[')
	for a in w.accessors {
		comma(&j)
		open(&j, '{')
		key_int(&j, "bufferView", a.view)
		key_int(&j, "componentType", a.component)
		key_int(&j, "count", a.count)
		key_str(&j, "type", a.type)
		if a.minimum != nil {
			key_floats(&j, "min", a.minimum)
			key_floats(&j, "max", a.maximum)
		}
		close(&j, '}')
	}
	close(&j, ']')
	key(&j, "bufferViews")
	open(&j, '[')
	for v in w.views {
		comma(&j)
		open(&j, '{')
		key_int(&j, "buffer", 0)
		key_int(&j, "byteOffset", v.offset)
		key_int(&j, "byteLength", v.length)
		if v.target != 0 {
			key_int(&j, "target", v.target)
		}
		close(&j, '}')
	}
	close(&j, ']')
	key(&j, "buffers")
	open(&j, '[')
	comma(&j)
	open(&j, '{')
	key_int(&j, "byteLength", len(w.data))
	if !binary {
		key_str(&j, "uri", uri_path(buffer_name))
	}
	close(&j, '}')
	close(&j, ']')
	if len(materials) > 0 {
		key(&j, "materials")
		strings.write_string(&j.b, strings.to_string(material_json))
	}
	if len(images) > 0 {
		key(&j, "images")
		open(&j, '[')
		for image in images {
			comma(&j)
			open(&j, '{')
			if binary {
				key_int(&j, "bufferView", image.view)
				key_str(&j, "mimeType", image.mime)
			} else {
				key_str(&j, "uri", image.uri)
			}
			close(&j, '}')
		}
		close(&j, ']')
		key(&j, "textures")
		open(&j, '[')
		for i in 0 ..< len(images) {
			comma(&j)
			open(&j, '{')
			key_int(&j, "source", i)
			close(&j, '}')
		}
		close(&j, ']')
	}
	if unlit || spec_gloss || emissive_strength {
		key(&j, "extensionsUsed")
		open(&j, '[')
		if unlit {
			comma(&j)
			quoted(&j, "KHR_materials_unlit")
		}
		if spec_gloss {
			comma(&j)
			quoted(&j, "KHR_materials_pbrSpecularGlossiness")
		}
		if emissive_strength {
			comma(&j)
			quoted(&j, "KHR_materials_emissive_strength")
		}
		close(&j, ']')
	}
	close(&j, '}')
	json := transmute([]byte)strings.to_string(j.b)
	if binary {
		return gltf.write_glb(json, w.data[:], result_allocator), nil, ""
	}
	document = make([]byte, len(json), result_allocator)
	copy(document, json)
	buffer = make([]byte, len(w.data), result_allocator)
	copy(buffer, w.data[:])
	return document, buffer, ""
}

// A relative path as a URI: each segment percent-encoded as .NET's
// Uri.EscapeDataString does.
@(private = "file")
uri_path :: proc(path: string) -> string {
	b := strings.builder_make()
	for i in 0 ..< len(path) {
		c := path[i]
		switch {
		case c == '\\' || c == '/':
			strings.write_byte(&b, '/')
		case (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '-' || c == '_' || c == '.' || c == '~':
			strings.write_byte(&b, c)
		case:
			strings.write_byte(&b, '%')
			digits := "0123456789ABCDEF"
			strings.write_byte(&b, digits[c >> 4])
			strings.write_byte(&b, digits[c & 15])
		}
	}
	return strings.to_string(b)
}

// ---- OBJ --------------------------------------------------------------------------------

// ObjExporter.Write: the mesh in centimetres, Y up, with an MTL of its
// materials; no armature or weights.
rig_export_obj :: proc(character: ^Rig_Character, material_file: string, materials: []Rig_Source_Material, allocator := context.allocator, z_up := false) -> (mesh, mtl: string, error: string) {
	if message := rig_character_validate(character); message != "" {
		return "", "", message
	}
	f :: proc(b: ^strings.Builder, v: f32) {
		buffer: [64]byte
		strings.write_string(b, kv3.dotnet_number(buffer[:], f64(v), 32))
	}
	safe :: proc(name: string, allocator := context.temp_allocator) -> string {
		b := strings.builder_make(allocator)
		for r in name {
			strings.write_rune(&b, is_letter_or_digit(r) || r == '_' || r == '-' ? r : '_')
		}
		return strings.to_string(b)
	}
	names := make([]string, len(materials), context.temp_allocator)
	for m, i in materials {
		buffer: [24]byte
		names[i] = strings.concatenate({"material_", itoa(buffer[:], i), "_", safe(m.name != "" ? m.name : "unnamed")}, context.temp_allocator)
	}
	b := strings.builder_make(allocator)
	strings.write_string(&b, "# Units: centimeters\n# ")
	strings.write_string(&b, z_up ? "Z-up" : "Y-up")
	strings.write_string(&b, "; mesh only (OBJ does not store an armature or skin weights).\n")
	if len(materials) > 0 {
		strings.write_string(&b, "mtllib ")
		strings.write_string(&b, material_file)
		strings.write_byte(&b, '\n')
	}
	point_offset, uv_offset, normal_offset := 1, 1, 1
	for &part in character.meshes {
		strings.write_string(&b, "o ")
		strings.write_string(&b, safe(part.name))
		strings.write_byte(&b, '\n')
		positions := part.vertices
		triangles := part.triangles
		colors: [][4]f32
		if len(part.corner_colors) > 0 {
			// A vertex per (control point, colour).
			Key :: struct {
				vertex: i32,
				color:  [4]f32,
			}
			keys := make(map[Key]i32, len(part.triangles), context.temp_allocator)
			points := make([dynamic][3]f32, 0, len(part.vertices), context.temp_allocator)
			found_colors := make([dynamic][4]f32, 0, len(part.vertices), context.temp_allocator)
			remapped := make([]i32, len(part.triangles), context.temp_allocator)
			for i in 0 ..< len(part.triangles) {
				k := Key{part.triangles[i], part.corner_colors[i]}
				index, ok := keys[k]
				if !ok {
					index = i32(len(points))
					keys[k] = index
					append(&points, part.vertices[k.vertex])
					append(&found_colors, k.color)
				}
				remapped[i] = index
			}
			positions, triangles, colors = points[:], remapped, found_colors[:]
		}
		for p, i in positions {
			strings.write_string(&b, "v ")
			f(&b, p.x)
			strings.write_byte(&b, ' ')
			f(&b, p.y)
			strings.write_byte(&b, ' ')
			f(&b, p.z)
			if colors != nil {
				for k in 0 ..< 4 {
					strings.write_byte(&b, ' ')
					f(&b, colors[i][k])
				}
			}
			strings.write_byte(&b, '\n')
		}
		// OBJ has a single texture index per corner.
		uv_count := len(part.uv_sets) > 0 ? len(part.triangles) : 0
		for i in 0 ..< uv_count {
			uv := part.uv_sets[color_uv_index(&part, materials, i)].values[i]
			strings.write_string(&b, "vt ")
			f(&b, uv.x)
			strings.write_byte(&b, ' ')
			f(&b, uv.y)
			strings.write_byte(&b, '\n')
		}
		for n in part.corner_normals {
			strings.write_string(&b, "vn ")
			f(&b, n.x)
			strings.write_byte(&b, ' ')
			f(&b, n.y)
			strings.write_byte(&b, ' ')
			f(&b, n.z)
			strings.write_byte(&b, '\n')
		}
		previous := -2
		buffer: [24]byte
		for t := 0; t + 2 < len(part.triangles); t += 3 {
			material := len(part.triangle_materials) > 0 ? int(part.triangle_materials[t / 3]) : -1
			if material != previous {
				if material >= 0 || len(materials) > 0 {
					strings.write_string(&b, "usemtl ")
					strings.write_string(&b, material >= 0 ? names[material] : "off")
					strings.write_byte(&b, '\n')
				}
				previous = material
			}
			strings.write_byte(&b, 'f')
			for c in 0 ..< 3 {
				strings.write_byte(&b, ' ')
				strings.write_string(&b, itoa(buffer[:], int(triangles[t + c]) + point_offset))
				if uv_count > 0 || len(part.corner_normals) > 0 {
					strings.write_byte(&b, '/')
					if uv_count > 0 {
						strings.write_string(&b, itoa(buffer[:], uv_offset + t + c))
					}
				}
				if len(part.corner_normals) > 0 {
					strings.write_byte(&b, '/')
					strings.write_string(&b, itoa(buffer[:], normal_offset + t + c))
				}
			}
			strings.write_byte(&b, '\n')
		}
		point_offset += len(positions)
		uv_offset += uv_count
		normal_offset += len(part.corner_normals)
	}
	m := strings.builder_make(allocator)
	for material, i in materials {
		color := material.color_factor.? or_else {1, 1, 1}
		strings.write_string(&m, "newmtl ")
		strings.write_string(&m, names[i])
		strings.write_string(&m, "\nKd ")
		f(&m, color.x)
		strings.write_byte(&m, ' ')
		f(&m, color.y)
		strings.write_byte(&m, ' ')
		f(&m, color.z)
		strings.write_string(&m, "\nd ")
		f(&m, material.opacity_factor)
		strings.write_string(&m, "\nillum 2\n")
		if material.authored_pbr || material.authored_emission {
			e := material.emissive_factor * material.emissive_strength
			strings.write_string(&m, "Ke ")
			f(&m, e.x)
			strings.write_byte(&m, ' ')
			f(&m, e.y)
			strings.write_byte(&m, ' ')
			f(&m, e.z)
			strings.write_byte(&m, '\n')
		}
		maps := [6]struct {
			key, path: string,
		}{{"map_Kd", material.color_texture}, {"norm", material.normal_texture}, {"map_Pr", material.roughness_texture}, {"map_Pm", material.metalness_texture}, {"map_Ke", material.emissive_texture}, {"map_d", material.opacity_texture}}
		for entry in maps {
			if entry.path == "" {
				continue
			}
			path, _ := strings.replace_all(entry.path, "\\", "/", context.temp_allocator)
			strings.write_string(&m, entry.key)
			strings.write_byte(&m, ' ')
			strings.write_string(&m, path)
			strings.write_byte(&m, '\n')
		}
		strings.write_byte(&m, '\n')
	}
	return strings.to_string(b), strings.to_string(m), ""
}
