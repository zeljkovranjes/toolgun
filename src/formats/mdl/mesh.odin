package mdl

import "base:intrinsics"
import "core:math"
import "core:strings"

import "../model"

// Complete read's skeleton with the highest-detail geometry. The MDL names
// models and material runs, the VVD supplies their bind vertices, and the
// VTX maps hardware draw calls back to those vertices. Keep Source inches,
// Z up and top-down UVs. Return the $cdmaterials search paths as written.
read_meshes :: proc(data, vvd, vtx: []byte, scene: ^model.Scene) -> (folders: []string, error: string) {
	if len(data) < 240 || string(data[:4]) != "IDST" || int(i32_at(data, BONE_COUNT_AT)) != len(scene.skeleton.bones) {
		return nil, "MDL: missing mesh header or skeleton"
	}
	if len(vvd) < 64 || string(vvd[:4]) != "IDSV" || i32_at(vvd, 4) != 4 {
		return nil, "VVD: expected Source vertex data version 4"
	}
	if len(vtx) < 36 || i32_at(vtx, 0) != 7 || i32_at(vtx, 12) != 3 {
		return nil, "VTX: expected Source optimized model version 7"
	}
	if i32_at(data, 8) != i32_at(vvd, 8) || i32_at(data, 8) != i32_at(vtx, 16) {
		return nil, "MDL: the VVD or VTX checksum belongs to another model"
	}
	lods := int(i32_at(vvd, 12))
	if lods < 1 || lods > 8 || lods != int(i32_at(vtx, 20)) {
		return nil, "MDL: invalid or mismatched VVD and VTX detail levels"
	}
	bodies, nb := table(data, 0, 232, 16)
	x_bodies, nx := table(vtx, 0, 28, 8)
	if nb <= 0 || nb > 4096 || nx != nb {
		return nil, "MDL: invalid or mismatched body parts"
	}
	materials, paths, skin, problem := read_materials(data)
	if problem != "" {
		return nil, problem
	}
	vertices, vertex_error := read_vertices(vvd, len(scene.skeleton.bones), lods)
	if vertex_error != "" {
		return nil, vertex_error
	}

	// Bound aggregate work too: corrupt relative offsets can alias tables.
	budget := Budget{models = 4096, meshes = 65536, vertices = len(vertices.positions), indices = min(len(vtx) / 2, 12_000_000)}
	meshes := make([dynamic]model.Mesh, 0, nb)
	for b in 0 ..< nb {
		models, count := table(data, bodies + 16*b, 4, 148, 8)
		x_models, x_count := table(vtx, x_bodies + 8*b, 0, 8)
		if count < 0 || count > budget.models || count != x_count {
			return nil, "MDL: invalid or mismatched body models"
		}
		budget.models -= count
		for i in 0 ..< count {
			at := models + 148*i
			lod, levels := table(vtx, x_models + 8*i, 0, 12)
			if i32_at(data, at + 80) == 0 && i32_at(data, at + 72) == 0 {
				continue // A blank bodygroup choice.
			}
			if levels != lods {
				return nil, "VTX: invalid model detail levels"
			}
			mesh, mesh_error := read_model(data, vtx, at, lod, &vertices, skin, len(materials), &budget)
			if mesh_error != "" {
				return nil, mesh_error
			}
			append(&meshes, mesh)
		}
	}
	if len(meshes) == 0 {
		return nil, "MDL: no drawable models"
	}
	scene.meshes = meshes[:]
	scene.materials = materials
	return paths, ""
}

@(private)
Budget :: struct {
	models, meshes, vertices, indices: int,
}

// A count and a record-relative byte offset, normally adjacent. Return a
// negative count for a broken table, distinct from a valid empty one.
@(private)
table :: proc(data: []byte, record, field, stride: int, gap := 4) -> (at, count: int) {
	count = int(i32_at(data, record + field))
	offset := int(i32_at(data, record + field + gap))
	at = record + offset
	if count < 0 || offset < 0 || (count > 0 && offset == 0) || at + count*stride > len(data) {
		return 0, -1
	}
	return
}

@(private)
u16_at :: #force_inline proc(data: []byte, at: int) -> int {
	return int(intrinsics.unaligned_load((^u16le)(&data[at])))
}

@(private)
path_at :: proc(data: []byte, at: int) -> (string, bool) {
	if at <= 0 || at >= len(data) {
		return "", false
	}
	n := strings.index_byte(string(data[at:min(at + 4096, len(data))]), 0)
	if n < 0 {
		return "", false
	}
	return strings.clone(string(data[at:at+n])), true
}

@(private)
read_materials :: proc(data: []byte) -> (materials: []model.Material, folders: []string, skin: []byte, error: string) {
	textures, nt := table(data, 0, 204, 64)
	paths, np := table(data, 0, 212, 4)
	if nt <= 0 || nt > 4096 || np < 0 || np > 1024 {
		return nil, nil, nil, "MDL: invalid texture or search path table"
	}
	// A mesh's material is a slot in a skin family. Use the first skin.
	refs, families, first := int(i32_at(data, 220)), int(i32_at(data, 224)), int(i32_at(data, 228))
	if refs != 0 || families != 0 {
		if refs <= 0 || refs > nt || families <= 0 || first <= 0 || first + 2*refs*families > len(data) {
			return nil, nil, nil, "MDL: invalid skin table"
		}
		skin = data[first:first + 2*refs]
	}
	materials = make([]model.Material, nt)
	for &m, i in materials {
		at := textures + 64*i
		name, ok := path_at(data, at + int(i32_at(data, at)))
		if !ok || name == "" {
			return nil, nil, nil, "MDL: invalid material name"
		}
		m = {name = name, base_color = {1, 1, 1, 1}, texture = -1}
	}
	folders = make([]string, np)
	for &folder, i in folders {
		path, ok := path_at(data, int(i32_at(data, paths + 4*i)))
		if !ok {
			return nil, nil, nil, "MDL: invalid material search path"
		}
		folder = path
	}
	return
}

@(private)
VVD_Vertex :: struct {
	weights: [3]f32,
	joints:  [3]u8,
	count:   u8,
	position, normal: [3]f32,
	uv:      [2]f32,
}

// The file groups vertices by LOD. At LOD 0 every fixup contributes, in
// table order, to one contiguous stream shared by all the studio models.
@(private)
read_vertices :: proc(vvd: []byte, bones, lods: int) -> (out: model.Mesh, error: string) {
	n := int(i32_at(vvd, 16))
	start := int(i32_at(vvd, 56))
	fixups, runs := table(vvd, 0, 48, 12)
	if n <= 0 || n > 2_000_000 || start < 64 || start + n*size_of(VVD_Vertex) > len(vvd) || runs < 0 || runs > n {
		return {}, "VVD: invalid vertex or fixup table"
	}
	out.positions = make([][3]f32, n)
	out.normals = make([][3]f32, n)
	out.uvs = make([][2]f32, n)
	out.joints = make([][4]u16, n)
	out.weights = make([][4]f32, n)
	seen: []bool
	if runs > 0 {
		seen = make([]bool, n, context.temp_allocator)
	}
	dst := 0
	for run in 0 ..< max(1, runs) {
		first, count := 0, n
		if runs > 0 {
			at := fixups + 12*run
			level := int(i32_at(vvd, at))
			first, count = int(i32_at(vvd, at + 4)), int(i32_at(vvd, at + 8))
			if level < 0 || level >= lods || first < 0 || count <= 0 || first + count > n || dst + count > n {
				return {}, "VVD: invalid vertex fixup"
			}
		}
		for src in first ..< first + count {
			if runs > 0 {
				if seen[src] {
					return {}, "VVD: overlapping vertex fixups"
				}
				seen[src] = true
			}
			v := intrinsics.unaligned_load((^VVD_Vertex)(&vvd[start + src*size_of(VVD_Vertex)]))
			check := v.position.x + v.position.y + v.position.z + v.normal.x + v.normal.y + v.normal.z + v.uv.x + v.uv.y
			if math.is_nan(check) || math.is_inf(check) || v.count < 1 || v.count > 3 {
				return {}, "VVD: invalid vertex"
			}
			sum: f32
			for j in 0 ..< int(v.count) {
				if int(v.joints[j]) >= bones || v.weights[j] < 0 {
					return {}, "VVD: invalid bone index or weight"
				}
				out.joints[dst][j] = u16(v.joints[j])
				out.weights[dst][j] = v.weights[j]
				sum += v.weights[j]
			}
			if !(sum > 0) || math.is_inf(sum) {
				return {}, "VVD: invalid bone weights"
			}
			if sum != 1 {
				out.weights[dst] /= sum
			}
			out.positions[dst], out.normals[dst], out.uvs[dst] = v.position, v.normal, v.uv
			dst += 1
		}
	}
	if dst != n {
		return {}, "VVD: incomplete vertex fixups"
	}
	return
}

@(private)
read_model :: proc(data, vtx: []byte, at, lod: int, vertices: ^model.Mesh, skin: []byte, materials: int, budget: ^Budget) -> (mesh: model.Mesh, error: string) {
	parts, count := table(data, at, 72, 116)
	x_parts, x_count := table(vtx, lod, 0, 9)
	n, offset := int(i32_at(data, at + 80)), int(i32_at(data, at + 84))
	first := offset / size_of(VVD_Vertex)
	if count <= 0 || count > budget.meshes || count != x_count || n <= 0 || n > budget.vertices || offset < 0 || offset % size_of(VVD_Vertex) != 0 || first + n > len(vertices.positions) {
		return {}, "MDL: invalid model vertices or mismatched meshes"
	}
	budget.meshes -= count
	budget.vertices -= n
	mesh.positions = vertices.positions[first:first+n]
	mesh.normals = vertices.normals[first:first+n]
	mesh.uvs = vertices.uvs[first:first+n]
	mesh.joints = vertices.joints[first:first+n]
	mesh.weights = vertices.weights[first:first+n]
	name := string(data[at:at+64])
	if end := strings.index_byte(name, 0); end >= 0 {
		name = name[:end]
	}
	mesh.name = strings.clone(name)
	mesh.parts = make([]model.Mesh_Part, count)
	indices := make([dynamic]u32, 0, min(4*n, budget.indices))
	used := 0
	for i in 0 ..< count {
		part := parts + i*116
		material := int(i32_at(data, part))
		if len(skin) > 0 {
			if material < 0 || material >= len(skin)/2 {
				return {}, "MDL: invalid skin slot"
			}
			material = u16_at(skin, material*2)
		}
		size, base := int(i32_at(data, part + 8)), int(i32_at(data, part + 12))
		groups, ng := table(vtx, x_parts + i*9, 0, 25)
		if material < 0 || material >= materials || size < 0 || base < 0 || base + size > n || ng < 0 || ng > 4 {
			return {}, "MDL: invalid mesh material, vertices or strip groups"
		}
		start := len(indices)
		for g in 0 ..< ng {
			if !read_group(vtx, groups + g*25, base, size, &indices, budget) {
				return {}, "VTX: invalid strip group or triangle index"
			}
		}
		if len(indices) > start {
			mesh.parts[used] = {first = start, count = len(indices) - start, material = material}
			used += 1
		}
	}
	if used == 0 {
		return {}, "VTX: model has no triangles"
	}
	mesh.parts = mesh.parts[:used]
	mesh.indices = indices[:]
	return
}

// VTX indices address a strip group's packed 9-byte vertices. Only the
// original mesh vertex ID is needed: the other fields are GPU bone slots,
// not the authored skeleton indices stored in the VVD.
@(private)
read_group :: proc(vtx: []byte, at, base, size: int, indices: ^[dynamic]u32, budget: ^Budget) -> bool {
	verts, nv := table(vtx, at, 0, 9)
	ids, ni := table(vtx, at, 8, 2)
	strips, ns := table(vtx, at, 16, 27)
	if nv <= 0 || nv > 65536 || ni <= 0 || ni > budget.indices || ns <= 0 || ns > ni/3 {
		return false
	}
	budget.indices -= ni
	used := 0
	for s in 0 ..< ns {
		strip := strips + s*27
		n, start := int(i32_at(vtx, strip)), int(i32_at(vtx, strip + 4))
		count, first := int(i32_at(vtx, strip + 8)), int(i32_at(vtx, strip + 12))
		flags := vtx[strip + 18]
		if start != used || n < 3 || start + n > ni || first < 0 || count <= 0 || first + count > nv {
			return false
		}
		if (flags != 1 && flags != 2) || (flags == 1 && n % 3 != 0) {
			return false
		}
		a, b, c: u32
		for k in 0 ..< n {
			id := u16_at(vtx, ids + 2*(start + k))
			if id < first || id >= first + count {
				return false
			}
			original := u16_at(vtx, verts + 9*id + 4)
			if original >= size {
				return false
			}
			a, b, c = b, c, u32(base + original)
			if k < 2 || (flags == 1 && k % 3 != 2) {
				continue
			}
			// Source draws clockwise. Alternate strip parity even across
			// degenerate connector triangles, then emit counter-clockwise.
			if flags == 2 && (a == b || b == c || a == c) {
				continue
			}
			if flags == 2 && k % 2 != 0 {
				append(indices, b, c, a)
			} else {
				append(indices, a, c, b)
			}
		}
		used += n
	}
	return used == ni
}
