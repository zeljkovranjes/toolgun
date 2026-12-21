package gltf

import "core:encoding/json"
import "core:math"
import "core:path/filepath"

import "../model"

// Bind geometry and sampled positions are both in character space (cm).
// Morph streams borrow the GLB's bytes. Keep data alive while sampling.
Actionmesh_Surface :: struct {
	character: model.Imported_Character,
	frames:    int,
	fps:       f32,
	vertices:  int,
	parts:     []Surface_Part,
	clip:      model.Clip,
	bones:     []model.Bone,
	palette:   []Surface_Joint,
	world:     []matrix[4, 4]f32,
}

@(private)
Surface_Part :: struct {
	// One or two groups of four influences per vertex, in vertex order.
	weights: []model.Source_Influence,
	groups:  int,
	// Or one view into the GLB per key, never a second frame-by-vertex array.
	deltas:  []Accessor,
	linear:  matrix[3, 3]f32,
}

@(private)
Surface_Joint :: struct {
	bone:          int,
	inverse, pose: matrix[4, 4]f32,
}

read_actionmesh_surface :: proc(data: []byte, path: string) -> (surface: Actionmesh_Surface, error: string) {
	d: Document
	if error = load_document(&d, data, {}); error != "" {return}
	if len(d.animations) != 1 {
		return {}, "Expected a single ActionMeshV2 deformation clip."
	}
	// Expanding sparse targets would materialize the whole video.
	for a in d.accessors {
		if object_of(a, "sparse") != nil {
			return {}, "Expected dense ActionMeshV2 accessors."
		}
	}
	skins := array_of(d.root, "skins")
	if len(skins) > 1 {return {}, "Expected one ActionMeshV2 deformation skin."}
	if len(skins) == 1 {
		if error = surface_palette(&d, skins[0], &surface); error != "" {return}
	}
	sources := make([dynamic]Character_Primitive, context.temp_allocator)
	surface.character, error = character_from_document(&d, filepath.stem(path), path, {}, nil, strip_rig = true, bind_pose = true, deformation_mesh = true, sources = &sources)
	if error != "" {return}
	if len(sources) == 0 {return {}, "No active ActionMeshV2 mesh."}
	surface.parts = make([]Surface_Part, len(sources))
	for &part in surface.character.meshes {
		if len(part.vertices) == 0 || len(part.triangles) == 0 {return {}, "Empty ActionMeshV2 mesh part."}
		for p in part.vertices {
			if p - p != {} {return {}, "Invalid ActionMeshV2 bind position."}
		}
		surface.vertices += len(part.vertices)
	}
	if len(skins) == 0 {
		error = surface_morphs(&d, &surface, sources[:])
	} else {
		for source, i in sources {
			if error = surface_weights(&surface.parts[i], source, len(surface.character.meshes[i].vertices)); error != "" {return}
		}
		if error = load_skeleton(&d); error != "" {return}
		surface.clip, error = dense_clip(&d)
		if error != "" {return}
		surface.frames, surface.fps = surface.clip.frames, surface.clip.fps
		surface.bones = d.skeleton.bones
		surface.world = make([]matrix[4, 4]f32, len(surface.bones))
	}
	return
}

// The gallery sometimes adds a moving/scaling scene wrapper and animated
// camera. Fit the object's own deformation, not the camera or scene motion.
@(private)
surface_palette :: proc(d: ^Document, skin: json.Value, surface: ^Actionmesh_Surface) -> string {
	joints := array_of(skin, "joints")
	binds, ok := accessor(d, int(number_of(skin, "inverseBindMatrices", -1)))
	if len(joints) == 0 || len(joints) > 65536 || !ok || binds.kind != 5126 || binds.components != 16 || binds.count != len(joints) {
		return "Expected one inverse bind matrix per ActionMeshV2 joint."
	}
	member := make([]bool, len(d.nodes), context.temp_allocator)
	for joint in joints {
		n := int(number(joint))
		if n < 0 || n >= len(member) || member[n] {return "Invalid or duplicate ActionMeshV2 joint."}
		member[n] = true
	}
	wrappers := make([]bool, len(d.nodes), context.temp_allocator)
	for joint in joints {
		n := int(number(joint))
		if p := d.parent[n]; p >= 0 && !member[p] {
			for ancestor := p; ancestor >= 0; ancestor = d.parent[ancestor] {
				if member[ancestor] {return "A deformation joint has a non-joint between it and its parent."}
				wrappers[ancestor] = true
			}
			d.parent[n] = -1
			d.world[n] = model.transform_to_matrix(d.local[n])
		}
	}
	animation, valid := d.animations[0].(json.Object)
	if !valid {return "Invalid ActionMeshV2 animation."}
	channels := array_of(animation, "channels")
	animated := make([]u8, len(d.nodes), context.temp_allocator)
	kept := 0
	for channel in channels {
		target := object_of(channel, "target")
		n := int(number_of(target, "node", -1))
		if n < 0 || n >= len(member) {return "Invalid ActionMeshV2 animation target."}
		if !member[n] {
			if wrappers[n] || object_of(d.nodes[n], "camera") != nil || string_of(d.nodes[n], "name") == "input_camera" {continue}
			return "Expected animation channels targeting deformation joints."
		}
		mask: u8
		switch string_of(target, "path") {
		case "translation": mask = 1
		case "rotation":    mask = 2
		case "scale":       mask = 4
		case: return "Unsupported ActionMeshV2 joint animation channel."
		}
		if animated[n] & mask != 0 {return "Duplicate ActionMeshV2 joint animation channel."}
		animated[n] |= mask
		channels[kept] = channel
		kept += 1
	}
	resize(&channels, kept)
	animation["channels"] = channels
	select_bones(d)
	surface.palette = make([]Surface_Joint, len(joints))
	for joint, i in joints {
		entry := &surface.palette[i]
		entry.bone = d.bone_of[int(number(joint))]
		for col in 0 ..< 4 {
			for row in 0 ..< 4 {
				entry.inverse[row, col] = read_float(binds, i, col * 4 + row)
			}
		}
		for row in 0 ..< 3 {entry.inverse[row, 3] *= 100}
	}
	return ""
}

@(private)
surface_weights :: proc(part: ^Surface_Part, source: Character_Primitive, vertices: int) -> string {
	part.groups = len(source.joint_sets)
	if part.groups < 1 || part.groups > 2 || len(source.targets) != 0 {
		return "Expected a skinned ActionMeshV2 primitive with four or eight influences and no morphs."
	}
	for set in source.joint_sets {
		if set.joints.kind != 5121 && set.joints.kind != 5123 || set.joints.normalized ||
		   set.weights.kind != 5126 && !(set.weights.normalized && (set.weights.kind == 5121 || set.weights.kind == 5123)) {
			return "Invalid ActionMeshV2 joint or weight format."
		}
	}
	// The character importer has already range-checked the palette indices.
	part.weights = make([]model.Source_Influence, vertices * part.groups)
	for v in 0 ..< vertices {
		rows := part.weights[v * part.groups:][:part.groups]
		total: f32
		for set, j in source.joint_sets {
			for k in 0 ..< 4 {
				rows[j].joints[k] = u16(read_uint(set.joints, v, k))
				rows[j].weights[k] = read_float(set.weights, v, k)
				total += rows[j].weights[k]
			}
		}
		if !(math.abs(total - 1) < .0001) {return "Expected normalized deformation weights on every vertex."}
		for &row in rows {row.weights /= total}
	}
	return ""
}

@(private)
surface_morphs :: proc(d: ^Document, surface: ^Actionmesh_Surface, sources: []Character_Primitive) -> string {
	a := d.animations[0]
	sampler_list := array_of(a, "samplers")
	channels := array_of(a, "channels")
	if len(sampler_list) == 0 || len(channels) == 0 {return "Missing ActionMeshV2 morph animation."}
	first := int(number_of(channels[0], "sampler", -1))
	if first < 0 || first >= len(sampler_list) {return "Invalid morph sampler."}
	clock := int(number_of(sampler_list[first], "input", -1))
	frames, fps, error := deformation_timeline(d, clock, 1)
	if error != "" {return error}
	surface.frames, surface.fps = frames, fps
	orders := make([][]int, len(d.nodes), context.temp_allocator)
	for channel in channels {
		target := object_of(channel, "target")
		node := int(number_of(target, "node", -1))
		index := int(number_of(channel, "sampler", -1))
		if string_of(target, "path") != "weights" || node < 0 || node >= len(orders) || object_of(d.nodes[node], "mesh") == nil ||
		   orders[node] != nil || index < 0 || index >= len(sampler_list) {
			return "Expected one morph weights channel per ActionMeshV2 mesh node."
		}
		s := sampler_list[index]
		values, ok := accessor(d, int(number_of(s, "output", -1)))
		if !ok || values.components != 1 || values.kind != 5126 || values.count != frames * frames || int(number_of(s, "input", -1)) != clock || !dense_interpolation(s) {
			return "Expected one ActionMeshV2 morph target per frame on a shared timeline."
		}
		order := make([]int, frames, context.temp_allocator)
		for &active, f in order {
			active = -1
			for k in 0 ..< frames {
				weight := read_float(values, f * frames + k, 0)
				if weight == 0 {continue}
				if weight != 1 || active >= 0 {return "Expected exactly one active ActionMeshV2 morph per frame."}
				active = k
			}
			if active < 0 {return "Missing active ActionMeshV2 morph."}
		}
		orders[node] = order
	}
	for source, i in sources {
		order := orders[source.node]
		if order == nil || len(source.targets) != frames {return "ActionMeshV2 morph channels and mesh targets disagree."}
		part := &surface.parts[i]
		part.linear = 100 * source.linear
		part.deltas = make([]Accessor, frames)
		for target, f in order {
			delta, ok := accessor(d, int(number_of(source.targets[target], "POSITION", -1)))
			if !ok || delta.components != 3 || delta.kind != 5126 || delta.count != len(surface.character.meshes[i].vertices) {
				return "Invalid ActionMeshV2 POSITION morph target."
			}
			part.deltas[f] = delta
		}
	}
	return ""
}

// Uses the caller's output and the surface's joint scratch. Bind vertices
// remain unchanged even when evaluating the same frame more than once.
actionmesh_surface_frame :: proc(surface: ^Actionmesh_Surface, frame: int, destination: [][3]f32) -> string {
	if frame < 0 || frame >= surface.frames {return "ActionMeshV2 frame out of range."}
	if len(destination) != surface.vertices {return "ActionMeshV2 vertex count mismatch."}
	clip := &surface.clip
	for bone, i in surface.bones {
		at := frame * clip.bone_count + i
		local := model.transform_to_matrix({clip.translations[at] * 100, clip.rotations[at], clip.scales[at]})
		surface.world[i] = bone.parent < 0 ? local : surface.world[bone.parent] * local
	}
	for &joint in surface.palette {joint.pose = surface.world[joint.bone] * joint.inverse}
	out := destination
	for &part, i in surface.parts {
		bind := surface.character.meshes[i].vertices
		if part.groups == 0 {
			delta := part.deltas[frame]
			for p, v in bind {out[v] = p + part.linear * vector3(delta, v, false)}
		} else {
			for p, v in bind {
				point := [4]f32{p.x, p.y, p.z, 1}
				position: [3]f32
				for &row in part.weights[v * part.groups:][:part.groups] {
					for weight, k in row.weights {
						if weight > 0 {position += weight * (surface.palette[row.joints[k]].pose * point).xyz}
					}
				}
				out[v] = position
			}
		}
		for p in out[:len(bind)] {
			if p - p != {} {return "Non-finite ActionMeshV2 frame position."}
		}
		out = out[len(bind):]
	}
	return ""
}
