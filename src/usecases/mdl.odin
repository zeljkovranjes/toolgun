package usecases

import "core:fmt"
import "core:path/filepath"
import "core:strings"

import "../domain"
import "../formats/mdl"
import "../formats/model"

@(private)
MDL_COMPANIONS :: "Open the player .mdl with its matching .vvd and .dx90.vtx in the same folder. Extract the whole addon first."

// A standalone MDL is still useful for mapping. A partial set, however,
// should not appear to be a successfully loaded, empty character.
@(private)
mdl_scene :: proc(s: Services, path: string, data: []byte, images: bool) -> (scene: model.Scene, materials: []model.Source_Material, embedded: []model.Embedded_Texture, notes: []string, error: string) {
	if scene, error = mdl.read(data); error != "" {return}
	folder, stem := filepath.dir(path), filepath.stem(path)
	vvd := resolve_case(s, folder, strings.concatenate({stem, ".vvd"}, context.temp_allocator))
	vtx := ""
	for suffix in ([?]string{".dx90.vtx", ".vtx", ".dx80.vtx"}) {
		vtx = resolve_case(s, folder, strings.concatenate({stem, suffix}, context.temp_allocator))
		if vtx != "" {break}
	}
	if vvd == "" && vtx == "" {return}
	if vvd == "" || vtx == "" {return {}, nil, nil, nil, MDL_COMPANIONS}
	files: [2][]byte
	remaining := domain.RIG_MAXIMUM_IMPORT_BYTES - len(data)
	for file, i in ([2]string{vvd, vtx}) {
		if remaining <= 0 {return {}, nil, nil, nil, "The Source model exceeds the 512 MB import limit."}
		bytes, size, ok := s.files.read_from(file, 0, remaining, context.temp_allocator)
		if size > i64(remaining) {return {}, nil, nil, nil, "The Source model exceeds the 512 MB import limit."}
		if !ok || len(bytes) != int(size) {return {}, nil, nil, nil, fmt.aprintf("Cannot read %s", file)}
		files[i] = bytes
		remaining -= len(bytes)
	}
	folders: []string
	if folders, error = mdl.read_meshes(data, files[0], files[1], &scene); error != "" {
		// Read a compatible view in memory, never replace the original VTX.
		if !strings.has_prefix(error, "VTX:") && !strings.contains(error, "strip groups") {return}
		compat, issue := mdl.gmod_vtx(files[1])
		if issue != "" {error = issue; return}
		if len(compat) == 0 {return}
		if folders, error = mdl.read_meshes(data, files[0], compat, &scene); error != "" {return}
	}
	if images {
		materials, embedded, notes = mdl_materials(s, path, folders, &scene)
	}
	return
}

// Source is Z-up in inches. Many player ports bind facing -Y instead
// of +X. Keep a wide T pose across X even when the rig is stripped:
// the feet of a stylized character need not point forward at all.
@(private)
mdl_character :: proc(s: Services, path: string, data: []byte, strip: bool, rotations: ^[]quaternion128 = nil) -> (c: model.Imported_Character, error: string) {
	scene: model.Scene
	scene, c.materials, c.embedded_textures, c.import_warnings, error = mdl_scene(s, path, data, true)
	if error != "" {return}
	if len(scene.meshes) == 0 {return {}, MDL_COMPANIONS}
	c.name, c.source_path = filepath.stem(path), path
	c.source_up_axis, c.source_unit_cm = 2, 2.54
	c.meshes = make([]model.Corner_Mesh, len(scene.meshes))
	c.variants, error = mdl.read_variants(data, len(scene.meshes), len(scene.materials))
	if error != "" {return}
	for group in c.variants.groups {
		for mesh, choice in group.choices {
			if mesh >= 0 {c.meshes[mesh].hidden = choice != 0}
		}
	}
	lo, hi := scene.meshes[0].positions[0].xy, scene.meshes[0].positions[0].xy
	for mesh in scene.meshes {
		for v in mesh.positions {
			lo.x, hi.x = min(lo.x, v.x), max(hi.x, v.x)
			lo.y, hi.y = min(lo.y, v.y), max(hi.y, v.y)
		}
	}
	wide := hi.x - lo.x > (hi.y - lo.y) * 1.25
	orient :: #force_inline proc(v: [3]f32, wide: bool) -> [3]f32 {
		if wide {return {v.x, v.z, -v.y}}
		return v.yzx
	}
	if !strip {
		world := make([]model.Transform, len(scene.skeleton.bones), context.temp_allocator)
		model.rest_world(scene.skeleton, world)
		if rotations != nil {
			// Rotate the entire bind frame with the same basis as orient().
			basis: quaternion128 = wide ? quaternion(x = -0.70710678, y = 0, z = 0, w = 0.70710678) : quaternion(x = -0.5, y = -0.5, z = -0.5, w = 0.5)
			rotations^ = make([]quaternion128, len(world))
			for transform, i in world {rotations^[i] = basis * transform.rotation}
		}
		c.existing_bones = make([]model.Source_Bone, len(world))
		for bone, i in scene.skeleton.bones {
			c.existing_bones[i] = {bone.name, bone.parent, orient(world[i].translation, wide) * c.source_unit_cm}
		}
		c.existing_skin = make([][]model.Source_Influence, len(scene.meshes))
		c.has_existing_skin = true
	}
	for mesh, i in scene.meshes {
		part := &c.meshes[i]
		part.name, part.kind = mesh.name, model.classify_mesh(mesh.name)
		part.vertices = mesh.positions
		for &v in part.vertices {v = orient(v, wide) * c.source_unit_cm}
		if !strip {
			rows := make([]model.Source_Influence, len(mesh.positions))
			for &row, v in rows {row = {mesh.joints[v], mesh.weights[v]}}
			c.existing_skin[i] = rows
		}
		part.triangles = transmute([]i32)mesh.indices
		part.corner_normals = make([][3]f32, len(mesh.indices))
		part.uv_sets = make([]model.UV_Set, 1)
		uvs := make([][2]f32, len(mesh.indices))
		part.uv_sets[0] = {"UVMap", uvs}
		for v, j in mesh.indices {
			part.corner_normals[j] = orient(mesh.normals[v], wide)
			uvs[j] = {mesh.uvs[v].x, 1 - mesh.uvs[v].y}
		}
		part.triangle_materials = make([]i32, len(mesh.indices)/3)
		for run in mesh.parts {
			for &slot in part.triangle_materials[run.first/3:][:run.count/3] {slot = i32(run.material)}
		}
	}
	return
}
