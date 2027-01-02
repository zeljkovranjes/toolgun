package dmx

import "core:fmt"
import "core:hash"
import "core:math"
import "core:mem"
import "core:strconv"
import "core:strings"

import "../model"

// DMX writing, as s&box's resource compiler takes model and animation sources,
// in the element layout of Valve's fbx2dmx, ported from humanoid-retargeter's
// DmxWriter and GltfModelDmxWriter. The elements are built first, then written
// as KeyValues2 text (keyvalues2_noids, humanoid-retargeter's) or as binary
// encoding 9 (s&box's own DMX files'), about a quarter of the size and
// written several times faster. Element ids are derived from the file's
// name, so the same input gives the same file.

Encoding :: enum u8 {
	// Text, unless it would be larger than BINARY_ABOVE bytes.
	Auto,
	Text,
	Binary,
}

BINARY_ABOVE :: 8 << 20

// A model DMX: the skeleton as a joint tree and each mesh as a skinned
// DmeMesh, one face set per part named by material_names[part.material]. The
// meshes are in the skeleton's rest pose and model space; the file declares the
// skeleton's up axis and keeps its units. Bones must carry no scale.
// forward_parity is the axis system's: 2 is fbx2dmx's; files of one model
// that differ in it compile a quarter turn apart about the up axis.
// unassigned gives the slot per mesh for faces with no material index.
write_model :: proc(skeleton: model.Skeleton, meshes: []model.Mesh, material_names: []string, name: string, encoding := Encoding.Auto, allocator := context.allocator, forward_parity: i32 = 2, unassigned: []string = nil) -> []byte {
	text_size := 4096 + len(skeleton.bones) * 400
	for m in meshes {
		text_size += len(m.positions) * (160 + 40 * len(m.extra_uvs)) + len(m.indices) * 8
		// Delta states write only moved vertices; this bounds them.
		text_size += len(m.morphs) * (len(m.positions) * 16 + 400)
	}
	d := Doc {
		name = name,
	}
	n := len(skeleton.bones)
	root := element(&d, "DmElement")
	model_node := element(&d, "DmeModel", element_id(name, "model"))
	joints := make([]^Node, n, context.temp_allocator)
	for b, i in skeleton.bones {
		joints[i] = element(&d, "DmeJoint", element_id(name, "joint:", b.name))
	}

	place(&d, root)
	set_string(root, "name", "root")
	set_element(root, "model", model_node)
	set_element(root, "skeleton", model_node)

	place(&d, model_node)
	set_string(model_node, "name", name)
	joint_transform(&d, model_node, model.TRANSFORM_IDENTITY)
	set_bool(model_node, "visible", true)
	children := make([dynamic]^Node, 0, n + len(meshes), context.temp_allocator)
	for b, i in skeleton.bones {
		if b.parent < 0 {
			append(&children, joints[i])
		}
	}
	dags := make([]^Node, len(meshes), context.temp_allocator)
	buffer: [24]byte
	for m, i in meshes {
		number := strconv.write_int(buffer[:], i64(i), 10)
		dags[i] = element(&d, "DmeDag", element_id(name, "dag:", number, m.name))
	}
	append(&children, ..dags)
	set_elements(model_node, "children", children[:])
	set_elements(model_node, "jointList", joints)
	axis_system(&d, model_node, skeleton.up_axis, forward_parity)

	for b, i in skeleton.bones {
		joint := joints[i]
		place(&d, joint)
		set_string(joint, "name", b.name)
		joint_transform(&d, joint, b.rest)
		set_bool(joint, "visible", true)
		kids := make([dynamic]^Node, 0, 4, context.temp_allocator)
		for c, k in skeleton.bones {
			if c.parent == i {
				append(&kids, joints[k])
			}
		}
		if len(kids) > 0 {
			set_elements(joint, "children", kids[:])
		}
	}

	controls := make([dynamic]string, context.temp_allocator)
	targets := make([dynamic]^Node, context.temp_allocator)
	for &m, i in meshes {
		number := strconv.write_int(buffer[:], i64(i), 10)
		mesh := element(&d, "DmeMesh", element_id(name, "mesh:", number, m.name))
		vertex_data := element(&d, "DmeVertexData", element_id(name, "vertices:", number, m.name))

		dag := dags[i]
		place(&d, dag)
		set_string(dag, "name", m.name)
		joint_transform(&d, dag, model.TRANSFORM_IDENTITY)
		set_element(dag, "shape", mesh)
		set_bool(dag, "visible", true)

		place(&d, mesh)
		set_string(mesh, "name", m.name)
		set_bool(mesh, "visible", true)
		set_element(mesh, "currentState", vertex_data)
		set_elements(mesh, "baseStates", {vertex_data})
		face_sets := make([]^Node, len(m.parts), context.temp_allocator)
		for part, p in m.parts {
			material := "default"
			if part.material >= 0 && part.material < len(material_names) {
				material = material_names[part.material]
			} else if i < len(unassigned) && unassigned[i] != "" {
				material = unassigned[i]
			}
			set := element(&d, "DmeFaceSet")
			set_string(set, "name", material)
			faces := make([dynamic]i32, 0, part.count / 3 * 4, context.temp_allocator)
			for t := part.first; t + 2 < part.first + part.count; t += 3 {
				append(&faces, i32(m.indices[t]), i32(m.indices[t + 1]), i32(m.indices[t + 2]), -1)
			}
			set_ints(set, "faces", faces[:])
			mtl := element(&d, "DmeMaterial")
			set_string(mtl, "name", material)
			set_string(mtl, "mtlName", material)
			set_element(set, "material", mtl)
			face_sets[p] = set
		}
		set_elements(mesh, "faceSets", face_sets)

		vertices := len(m.positions)
		identity := make([]i32, vertices, context.temp_allocator)
		for &v, k in identity {
			v = i32(k)
		}
		place(&d, vertex_data)
		set_string(vertex_data, "name", "bind")
		colored := len(m.colors) == vertices
		format := make([dynamic]string, 0, 6 + len(m.extra_uvs), context.temp_allocator)
		append(&format, "position$0", "normal$0", "texcoord$0")
		for _, set in m.extra_uvs {
			append(&format, fmt.tprintf("texcoord$%d", set + 1))
		}
		append(&format, "blendweights$0", "blendindices$0")
		if colored {
			append(&format, "color$0")
		}
		set_strings(vertex_data, "vertexFormat", format[:])
		set_int(vertex_data, "jointCount", 4)
		set_bool(vertex_data, "flipVCoordinates", false)
		set_floats(vertex_data, "position$0", .Vector3_Array, flat(m.positions))
		set_ints(vertex_data, "position$0Indices", identity)
		normals := m.normals
		if len(normals) != vertices {
			normals = face_normals(m, context.temp_allocator)
		}
		set_floats(vertex_data, "normal$0", .Vector3_Array, flat(normals))
		set_ints(vertex_data, "normal$0Indices", identity)
		// v grows downwards in the model, as image rows do, and in a DMX
		// whose flipVCoordinates is false (ModelDoc turns v over when it is
		// true): written as it is. No coordinates are (0, 0).
		uvs := len(m.uvs) == vertices ? m.uvs : make([][2]f32, vertices, context.temp_allocator)
		set_floats(vertex_data, "texcoord$0", .Vector2_Array, flat(uvs))
		set_ints(vertex_data, "texcoord$0Indices", identity)
		for values, set in m.extra_uvs {
			field := format[3 + set]
			set_floats(vertex_data, field, .Vector2_Array, flat(values))
			set_ints(vertex_data, strings.concatenate({field, "Indices"}, context.temp_allocator), identity)
		}
		if colored {
			set_floats(vertex_data, "color$0", .Vector4_Array, flat(m.colors))
			set_ints(vertex_data, "color$0Indices", identity)
		}
		// A mesh that is not skinned rides on the first bone.
		skinned := len(m.joints) == vertices && len(m.weights) == vertices
		weights := make([][4]f32, vertices, context.temp_allocator)
		indices := make([][4]i32, vertices, context.temp_allocator)
		for v in 0 ..< vertices {
			weights[v] = skinned ? normalized(m.weights[v]) : {1, 0, 0, 0}
			for k in 0 ..< 4 {
				joint := skinned && m.weights[v][k] > 0 ? int(m.joints[v][k]) : 0
				indices[v][k] = i32(joint < n ? joint : 0)
			}
		}
		set_floats(vertex_data, "blendweights$0", .Float_Array, flat(weights))
		set_ints(vertex_data, "blendindices$0", flat(indices))
		if write_deltas(&d, mesh, m, vertices, &controls) {
			append(&targets, mesh)
		}
	}
	if len(controls) > 0 {
		// Each morph becomes a flex controller of its own (s&box's morph),
		// as the Citizen's head DMX lays them out.
		combination := element(&d, "DmeCombinationOperator")
		set_string(combination, "name", "")
		inputs := make([]^Node, len(controls), context.temp_allocator)
		values := make([]f32, 3 * len(controls), context.temp_allocator)
		for control, k in controls {
			input := element(&d, "DmeCombinationInputControl")
			set_string(input, "name", control)
			set_strings(input, "rawControlNames", {control})
			set_bool(input, "stereo", false)
			set_bool(input, "eyelid", false)
			set_floats(input, "wrinkleScales", .Float_Array, make([]f32, 1, context.temp_allocator))
			inputs[k] = input
			values[k * 3 + 1], values[k * 3 + 2] = 0.5, 0.5
		}
		set_elements(combination, "controls", inputs)
		set_floats(combination, "controlValues", .Vector3_Array, values)
		set_floats(combination, "controlValuesLagged", .Vector3_Array, values)
		set_bool(combination, "useLaggedValues", false)
		set_elements(combination, "targets", targets[:])
		set_element(root, "combinationOperator", combination)
	}
	return write_doc(&d, pick(encoding, text_size), text_size, allocator)
}

// A mesh's morphs as delta states: the positions (and normals) each moves,
// by index into its base state. Adds each morph's name to controls once;
// false when the mesh has no morph. A morph that moves nothing is kept as
// an empty state, so the model still has its control.
@(private = "file")
write_deltas :: proc(d: ^Doc, mesh: ^Node, m: model.Mesh, vertices: int, controls: ^[dynamic]string) -> bool {
	states := make([dynamic]^Node, 0, len(m.morphs), context.temp_allocator)
	for morph in m.morphs {
		if len(morph.deltas) != vertices {
			continue
		}
		values := make([dynamic]f32, context.temp_allocator)
		index := make([dynamic]i32, context.temp_allocator)
		for delta, v in morph.deltas {
			if abs(delta.x) + abs(delta.y) + abs(delta.z) > 1e-6 {
				append(&values, delta.x, delta.y, delta.z)
				append(&index, i32(v))
			}
		}
		normals := len(morph.normal_deltas) == vertices
		state := element(d, "DmeVertexDeltaData")
		set_string(state, "name", morph.name)
		set_strings(state, "vertexFormat", normals ? []string{"position$0", "normal$0"} : []string{"position$0"})
		set_int(state, "jointCount", 0)
		set_bool(state, "flipVCoordinates", false)
		set_bool(state, "corrected", true)
		set_floats(state, "position$0", .Vector3_Array, values[:])
		set_ints(state, "position$0Indices", index[:])
		if normals {
			normal_values := make([dynamic]f32, context.temp_allocator)
			normal_index := make([dynamic]i32, context.temp_allocator)
			for delta, v in morph.normal_deltas {
				if abs(delta.x) + abs(delta.y) + abs(delta.z) > 1e-4 {
					append(&normal_values, delta.x, delta.y, delta.z)
					append(&normal_index, i32(v))
				}
			}
			set_floats(state, "normal$0", .Vector3_Array, normal_values[:])
			set_ints(state, "normal$0Indices", normal_index[:])
		}
		append(&states, state)
		known := false
		for c in controls {
			known ||= c == morph.name
		}
		if !known {
			append(controls, morph.name)
		}
	}
	if len(states) == 0 {
		return false
	}
	set_elements(mesh, "deltaStates", states[:])
	weights := make([]f32, 2 * len(states), context.temp_allocator)
	set_floats(mesh, "deltaStateWeights", .Vector2_Array, weights)
	set_floats(mesh, "deltaStateWeightsLagged", .Vector2_Array, weights)
	return true
}

// How an animation DMX is laid out beyond its clip.
Animation_Options :: struct {
	// The axis system's forward parity: 1 for s&box's Z-up X-forward data, 2
	// (0 here) for the FBX convention fbx2dmx inherits.
	forward_parity: i32,
	// Bones that keep their joint and bind but get no channels, so the model's
	// constraints drive them (twist helpers); nil for none.
	excluded:       []bool,
	// Names the DmeModel the file's model rather than its skeleton, so ModelDoc
	// (a SkeletonFile, an AnimGraph2 .skel) reads it as a model source.
	model_skeleton: bool,
}

// An animation DMX of one clip on its skeleton: a position and an orientation
// channel per bone, a key per frame, or with keys (per channel, 2 * bone for
// its position and 2 * bone + 1 for its orientation) only on the frames
// listed, ascending. Bones must carry no scale.
write_animation :: proc(skeleton: model.Skeleton, clip: model.Clip, name: string, encoding := Encoding.Auto, keys: [][]i32 = nil, options := Animation_Options{}, allocator := context.allocator) -> []byte {
	n := len(skeleton.bones)
	frames := max(clip.frames, 1)
	text_size := 8192 + n * (2000 + frames * 70)
	d := Doc {
		name = name,
	}
	fps := clip.fps > 0 ? clip.fps : 30
	root := element(&d, "DmElement")
	list := element(&d, "DmeAnimationList", element_id(name, "animationList"))
	joints := make([]^Node, n, context.temp_allocator)
	transforms := make([]^Node, n, context.temp_allocator)
	for b, i in skeleton.bones {
		joints[i] = element(&d, "DmeJoint", element_id(name, "joint:", b.name))
		transforms[i] = element(&d, "DmeTransform", element_id(name, "transform:", b.name))
	}

	place(&d, root)
	set_string(root, "name", "root")
	skeleton_node := element(&d, "DmeModel")
	set_string(skeleton_node, "name", name)
	transform := element(&d, "DmeTransform")
	set_floats(transform, "position", .Vector3, {0, 0, 0})
	set_floats(transform, "orientation", .Quaternion, {0, 0, 0, 1})
	set_element(skeleton_node, "transform", transform)
	set_element(skeleton_node, "shape", nil)
	set_bool(skeleton_node, "visible", true)
	roots := make([dynamic]^Node, 0, 4, context.temp_allocator)
	for b, i in skeleton.bones {
		if b.parent < 0 {
			append(&roots, joints[i])
		}
	}
	set_elements(skeleton_node, "children", roots[:])
	set_elements(skeleton_node, "jointList", joints)
	bind := element(&d, "DmeTransformList")
	set_string(bind, "name", "bind")
	bind_transforms := make([]^Node, n, context.temp_allocator)
	for &b, i in skeleton.bones {
		t := element(&d, "DmeTransform")
		set_string(t, "name", b.name)
		set_floats(t, "position", .Vector3, b.rest.translation[:])
		set_floats(t, "orientation", .Quaternion, xyzw(b.rest.rotation))
		bind_transforms[i] = t
	}
	set_elements(bind, "transforms", bind_transforms)
	set_elements(skeleton_node, "baseStates", {bind})
	axis_system(&d, skeleton_node, skeleton.up_axis, options.forward_parity)
	set_element(skeleton_node, "animationList", list)
	set_element(root, options.model_skeleton ? "model" : "skeleton", skeleton_node)
	set_element(root, "animationList", list)

	place(&d, list)
	set_string(list, "name", "anim")
	channels_clip := element(&d, "DmeChannelsClip")
	set_string(channels_clip, "name", name)
	time_frame := element(&d, "DmeTimeFrame")
	set_floats(time_frame, "start", .Time, {0})
	set_floats(time_frame, "duration", .Time, {f32(frames - 1) / fps})
	set_floats(time_frame, "offset", .Time, {0})
	set_floats(time_frame, "scale", .Float, {1})
	set_element(channels_clip, "timeFrame", time_frame)
	set_floats(channels_clip, "color", .Color, {0, 0, 0, 0})
	set_string(channels_clip, "text", "")
	set_bool(channels_clip, "mute", false)
	set_elements(channels_clip, "trackGroups", nil)
	set_floats(channels_clip, "displayScale", .Float, {1})
	// Every channel's keys fall on the same times.
	times := make([]f32, frames, context.temp_allocator)
	for &t, f in times {
		t = f32(f) / fps
	}
	channels := make([dynamic]^Node, 0, 2 * n, context.temp_allocator)
	for b, i in skeleton.bones {
		if options.excluded != nil && options.excluded[i] {
			continue
		}
		position_keys, orientation_keys: []i32
		if len(keys) == 2 * n {
			position_keys, orientation_keys = keys[2 * i], keys[2 * i + 1]
		}
		append(&channels, channel(&d, b.name, transforms[i], clip, i, times, position_keys, true))
		append(&channels, channel(&d, b.name, transforms[i], clip, i, times, orientation_keys, false))
	}
	set_elements(channels_clip, "channels", channels[:])
	set_int(channels_clip, "frameRate", i32(math.round(fps)))
	set_elements(list, "animations", {channels_clip})

	for &b, i in skeleton.bones {
		t := transforms[i]
		place(&d, t)
		set_string(t, "name", b.name)
		set_floats(t, "position", .Vector3, b.rest.translation[:])
		set_floats(t, "orientation", .Quaternion, xyzw(b.rest.rotation))
	}
	for b, i in skeleton.bones {
		joint := joints[i]
		place(&d, joint)
		set_string(joint, "name", b.name)
		set_element(joint, "transform", transforms[i])
		set_element(joint, "shape", nil)
		set_bool(joint, "visible", true)
		kids := make([dynamic]^Node, 0, 4, context.temp_allocator)
		for c, k in skeleton.bones {
			if c.parent == i {
				append(&kids, joints[k])
			}
		}
		set_elements(joint, "children", kids[:])
	}
	return write_doc(&d, pick(encoding, text_size), text_size, allocator)
}

// An animation recovered from a compiled model, as humanoid-retargeter's
// ValveResourceFormat writes it (ModelExtract.ToDmxAnim): a channel pair per
// bone (positions that never move get two extra keys before 0, without which
// ModelDoc drops the channel), the root motion as the model's own transform
// (_p, _o), and a weight channel per flex controller. Each frame's poses are
// at frame * bone count + bone; flex values at frame * controller count + k;
// motion is position and yaw in degrees per frame, or nil.
Recovered_Animation :: struct {
	skeleton:  model.Skeleton,
	fps:       f32,
	frames:    int,
	positions: [][3]f32,
	rotations: []quaternion128,
	flex:      []string,
	weights:   []f32,
	motion:    [][4]f32,
	// Also names the skeleton the file's model, which skeleton importers
	// (.skel) look for.
	is_model:  bool,
}

write_recovered_animation :: proc(a: Recovered_Animation, name: string, allocator := context.allocator) -> []byte {
	n := len(a.skeleton.bones)
	d := Doc {
		name = name,
	}
	rate := max(a.fps, 1)
	root := element(&d, "DmElement")
	place(&d, root)
	set_string(root, "name", "root")
	skeleton := element(&d, "DmeModel", element_id(name, "skeleton"))
	set_string(skeleton, "name", "")
	transform := element(&d, "DmeTransform", element_id(name, "skeleton transform"))
	set_string(transform, "name", "")
	set_floats(transform, "position", .Vector3, {0, 0, 0})
	set_floats(transform, "orientation", .Quaternion, {0, 0, 0, 1})
	set_element(skeleton, "transform", transform)
	set_element(skeleton, "shape", nil)
	set_bool(skeleton, "visible", true)
	joints := make([]^Node, n, context.temp_allocator)
	transforms := make([]^Node, n, context.temp_allocator)
	for &b, i in a.skeleton.bones {
		joints[i] = element(&d, "DmeJoint", element_id(name, "joint:", b.name))
		transforms[i] = element(&d, "DmeTransform", element_id(name, "transform:", b.name))
		set_string(transforms[i], "name", b.name)
		set_floats(transforms[i], "position", .Vector3, b.rest.translation[:])
		set_floats(transforms[i], "orientation", .Quaternion, xyzw(b.rest.rotation))
	}
	roots := make([dynamic]^Node, 0, 4, context.temp_allocator)
	for b, i in a.skeleton.bones {
		if b.parent < 0 {
			append(&roots, joints[i])
		}
	}
	set_elements(skeleton, "children", roots[:])
	joint_list := make([]^Node, n + 1, context.temp_allocator)
	joint_list[0] = skeleton
	copy(joint_list[1:], joints)
	set_elements(skeleton, "jointList", joint_list)
	set_elements(skeleton, "baseStates", nil)
	axes := element(&d, "DmeAxisSystem")
	set_string(axes, "name", "")
	set_int(axes, "upAxis", 3)
	set_int(axes, "forwardParity", 1)
	set_int(axes, "coordSys", 0)
	set_element(skeleton, "axisSystem", axes)
	for b, i in a.skeleton.bones {
		joint := joints[i]
		set_string(joint, "name", b.name)
		set_element(joint, "transform", transforms[i])
		set_element(joint, "shape", nil)
		set_bool(joint, "visible", true)
		kids := make([dynamic]^Node, 0, 4, context.temp_allocator)
		for c, k in a.skeleton.bones {
			if c.parent == i {
				append(&kids, joints[k])
			}
		}
		set_elements(joint, "children", kids[:])
	}

	list := element(&d, "DmeAnimationList", element_id(name, "animationList"))
	set_string(list, "name", "")
	clip := element(&d, "DmeChannelsClip", element_id(name, "clip"))
	set_string(clip, "name", "")
	time_frame := element(&d, "DmeTimeFrame")
	set_string(time_frame, "name", "")
	duration: f32 = a.frames > 0 ? f32(a.frames - 1) / rate : 0
	set_floats(time_frame, "start", .Time, {0})
	set_floats(time_frame, "duration", .Time, {duration})
	set_floats(time_frame, "offset", .Time, {0})
	set_floats(time_frame, "scale", .Float, {1})
	set_element(clip, "timeFrame", time_frame)
	set_floats(clip, "color", .Color, {0, 0, 0, 0})
	set_string(clip, "text", "")
	set_bool(clip, "mute", false)
	set_elements(clip, "trackGroups", nil)
	set_floats(clip, "displayScale", .Float, {1})
	channels := make([dynamic]^Node, 0, 2 * n + 2 + len(a.flex), context.temp_allocator)
	times := make([]f32, a.frames, context.temp_allocator)
	for &t, f in times {
		t = f32(f) / rate
	}
	if a.frames > 0 {
		if a.motion != nil {
			positions := make([][3]f32, a.frames, context.temp_allocator)
			rotations := make([][4]f32, a.frames, context.temp_allocator)
			for f in 0 ..< a.frames {
				m := a.motion[f]
				positions[f] = m.xyz
				half := m[3] * 0.0174532925 / 2
				rotations[f] = {0, 0, math.sin(half), math.cos(half)}
			}
			append(&channels, recovered_channel(&d, "_p", transform, "position", .Vector3_Array, flat(positions), times, true))
			append(&channels, recovered_channel(&d, "_o", transform, "orientation", .Quaternion_Array, flat(rotations), times, false))
		}
		for b, i in a.skeleton.bones {
			positions := make([][3]f32, a.frames, context.temp_allocator)
			rotations := make([][4]f32, a.frames, context.temp_allocator)
			for f in 0 ..< a.frames {
				positions[f] = a.positions[f * n + i]
				q := a.rotations[f * n + i]
				rotations[f] = {imag(q), jmag(q), kmag(q), real(q)}
			}
			append(&channels, recovered_channel(&d, concat(b.name, "_p"), transforms[i], "position", .Vector3_Array, flat(positions), times, true))
			append(&channels, recovered_channel(&d, concat(b.name, "_o"), transforms[i], "orientation", .Quaternion_Array, flat(rotations), times, false))
		}
		nf := len(a.flex)
		for flex, k in a.flex {
			target := element(&d, "DmElement")
			set_string(target, "name", flex)
			set_floats(target, "flexWeight", .Float, {0})
			values := make([]f32, a.frames, context.temp_allocator)
			for f in 0 ..< a.frames {
				values[f] = a.weights[f * nf + k]
			}
			append(&channels, recovered_channel(&d, concat(flex, "_flex_channel"), target, "flexWeight", .Float_Array, values, times, false))
		}
	}
	set_elements(clip, "channels", channels[:])
	set_floats(clip, "frameRate", .Float, {a.fps})
	set_elements(list, "animations", {clip})

	tags := element(&d, "DmeExportTags")
	set_string(tags, "name", "exportTags")
	// ModelDoc imports DMX animations only from this application.
	set_string(tags, "app", "sfm")
	set_string(tags, "source", "Generated with toolgun")
	set_element(root, "skeleton", skeleton)
	set_element(root, "animationList", list)
	set_element(root, "exportTags", tags)
	if a.is_model {
		set_element(root, "model", skeleton)
	}
	return write_binary(&d, allocator)
}

// One channel of a recovered animation, a key per time. A position channel
// that never moves gets two keys before 0 (ModelDoc's no-motion workaround).
@(private = "file")
recovered_channel :: proc(d: ^Doc, name: string, target: ^Node, attribute: string, type: Type, values: []f32, times: []f32, position: bool) -> ^Node {
	keys_times := times
	keys := values
	if position && len(times) > 0 && !moves(values) {
		keys_times = make([]f32, len(times) + 2, context.temp_allocator)
		keys = make([]f32, len(values) + 6, context.temp_allocator)
		keys_times[0], keys_times[1] = -0.1, -0.05
		copy(keys_times[2:], times)
		keys[0], keys[1], keys[2] = values[0], values[1], values[2] + 0.0001
		keys[3], keys[4], keys[5] = values[0], values[1], values[2]
		copy(keys[6:], values)
	}
	c := element(d, "DmeChannel")
	set_string(c, "name", name)
	set_element(c, "fromElement", nil)
	set_string(c, "fromAttribute", "")
	set_int(c, "fromIndex", 0)
	set_element(c, "toElement", target)
	set_string(c, "toAttribute", attribute)
	set_int(c, "toIndex", 0)
	set_int(c, "mode", 3)
	kind := type == .Vector3_Array ? "Vector3" : type == .Quaternion_Array ? "Quaternion" : "Float"
	log_name := type == .Vector3_Array ? "vector3 log" : type == .Quaternion_Array ? "quaternion log" : "float log"
	log := element(d, concat(concat("Dme", kind), "Log"))
	set_string(log, "name", log_name)
	layer := element(d, concat(concat("Dme", kind), "LogLayer"))
	set_string(layer, "name", log_name)
	set_floats(layer, "times", .Time_Array, keys_times)
	set_ints(layer, "curvetypes", nil)
	set_floats(layer, "values", type, keys)
	set_elements(log, "layers", {layer})
	set_element(log, "curveinfo", nil)
	set_bool(log, "usedefaultvalue", false)
	#partial switch type {
	case .Vector3_Array:
		set_floats(log, "defaultvalue", .Vector3, {0, 0, 0})
	case .Quaternion_Array:
		set_floats(log, "defaultvalue", .Quaternion, {0, 0, 0, 0})
	case:
		set_floats(log, "defaultvalue", .Float, {0})
	}
	for axis in ([?]string{"bookmarksX", "bookmarksY", "bookmarksZ"}) {
		set_floats(log, axis, .Time_Array, nil)
	}
	set_element(c, "log", log)
	return c
}

// Whether consecutive positions ever differ by 0.01 or more.
@(private = "file")
moves :: proc(values: []f32) -> bool {
	count := len(values) / 3
	if count <= 1 {
		return false
	}
	for i in 1 ..< count {
		dx := values[3 * i] - values[3 * i - 3]
		dy := values[3 * i + 1] - values[3 * i - 2]
		dz := values[3 * i + 2] - values[3 * i - 1]
		if math.sqrt(dx * dx + dy * dy + dz * dz) >= 0.01 {
			return true
		}
	}
	return false
}

@(private = "file")
pick :: proc(encoding: Encoding, text_size: int) -> Encoding {
	if encoding == .Auto {
		return text_size > BINARY_ABOVE ? .Binary : .Text
	}
	return encoding
}

// One bone's position or orientation channel, a key on every frame or on the
// frames kept lists; orientations stay on one hemisphere so the engine's
// interpolation between keys does not take the long way round.
@(private = "file")
channel :: proc(d: ^Doc, bone: string, transform: ^Node, clip: model.Clip, index: int, all_times: []f32, kept: []i32, position: bool) -> ^Node {
	times := all_times
	if kept != nil {
		times = make([]f32, len(kept), context.temp_allocator)
		for f, k in kept {
			times[k] = all_times[f]
		}
	}
	frames := len(times)
	frame_of :: proc(kept: []i32, k, frames: int) -> int {
		f := kept != nil ? int(kept[k]) : k
		return min(f, max(frames - 1, 0))
	}
	c := element(d, "DmeChannel")
	set_string(c, "name", concat(bone, position ? "_p" : "_o"))
	set_element(c, "fromElement", nil)
	set_string(c, "fromAttribute", "")
	set_int(c, "fromIndex", 0)
	set_element(c, "toElement", transform)
	set_string(c, "toAttribute", position ? "position" : "orientation")
	set_int(c, "toIndex", 0)
	set_int(c, "mode", 3)
	log_name := position ? "vector3 log" : "quaternion log"
	log := element(d, position ? "DmeVector3Log" : "DmeQuaternionLog")
	set_string(log, "name", log_name)
	layer := element(d, position ? "DmeVector3LogLayer" : "DmeQuaternionLogLayer")
	set_string(layer, "name", log_name)
	set_floats(layer, "times", .Time_Array, times)
	set_ints(layer, "curvetypes", nil)
	if position {
		values := make([][3]f32, frames, context.temp_allocator)
		for &p, k in values {
			p = clip.frames > 0 ? clip.translations[frame_of(kept, k, clip.frames) * clip.bone_count + index] : {}
		}
		set_floats(layer, "values", .Vector3_Array, flat(values))
	} else {
		values := make([][4]f32, frames, context.temp_allocator)
		previous: quaternion128 = 1
		for &v, k in values {
			q: quaternion128 = clip.frames > 0 ? clip.rotations[frame_of(kept, k, clip.frames) * clip.bone_count + index] : 1
			if k > 0 && real(q) * real(previous) + imag(q) * imag(previous) + jmag(q) * jmag(previous) + kmag(q) * kmag(previous) < 0 {
				q = -q
			}
			previous = q
			v = {imag(q), jmag(q), kmag(q), real(q)}
		}
		set_floats(layer, "values", .Quaternion_Array, flat(values))
	}
	append(&layer.attributes, Attribute_Out{name = "compressed", type = .Binary})
	set_elements(log, "layers", {layer})
	set_element(log, "curveinfo", nil)
	set_bool(log, "usedefaultvalue", false)
	if position {
		set_floats(log, "defaultvalue", .Vector3, {0, 0, 0})
	} else {
		set_floats(log, "defaultvalue", .Quaternion, {0, 0, 0, 1})
	}
	for axis in ([?]string{"bookmarksX", "bookmarksY", "bookmarksZ"}) {
		set_floats(log, axis, .Time_Array, nil)
	}
	set_element(c, "log", log)
	return c
}

// Smooth normals from the triangles, for a mesh whose file had none.
@(private = "file")
face_normals :: proc(m: model.Mesh, allocator := context.allocator) -> [][3]f32 {
	out := make([][3]f32, len(m.positions), allocator)
	for t := 0; t + 2 < len(m.indices); t += 3 {
		a, b, c := m.indices[t], m.indices[t + 1], m.indices[t + 2]
		if int(max(a, b, c)) >= len(m.positions) {
			continue
		}
		pa, pb, pc := m.positions[a], m.positions[b], m.positions[c]
		e1, e2 := pb - pa, pc - pa
		normal := [3]f32{e1.y * e2.z - e1.z * e2.y, e1.z * e2.x - e1.x * e2.z, e1.x * e2.y - e1.y * e2.x}
		out[a] += normal
		out[b] += normal
		out[c] += normal
	}
	for &normal in out {
		length := math.sqrt(normal.x * normal.x + normal.y * normal.y + normal.z * normal.z)
		normal = length > 1e-12 ? normal / length : {0, 0, 1}
	}
	return out
}

// Weights that add up to one; none at all goes wholly to the first bone.
@(private = "file")
normalized :: proc(w: [4]f32) -> [4]f32 {
	clean := [4]f32{max(w.x, 0), max(w.y, 0), max(w.z, 0), max(w.w, 0)}
	total := clean.x + clean.y + clean.z + clean.w
	return total > 1e-8 ? clean / total : {1, 0, 0, 0}
}

@(private = "file")
joint_transform :: proc(d: ^Doc, owner: ^Node, transform: model.Transform) {
	t := transform
	node := element(d, "DmeTransform")
	set_string(node, "name", "transform")
	set_floats(node, "position", .Vector3, t.translation[:])
	set_floats(node, "orientation", .Quaternion, xyzw(t.rotation))
	set_floats(node, "scale", .Float, {1})
	set_element(owner, "transform", node)
}

@(private = "file")
axis_system :: proc(d: ^Doc, owner: ^Node, up: model.Up_Axis, forward_parity: i32 = 2) {
	letter := "Z"
	number: i32 = 3
	switch up {
	case .Y:
		letter, number = "Y", 2
	case .X:
		letter, number = "X", 1
	case .Z:
	}
	set_string(owner, "upAxis", letter)
	axes := element(d, "DmeAxisSystem")
	set_int(axes, "upAxis", number)
	set_int(axes, "forwardParity", forward_parity > 0 ? forward_parity : 2)
	set_int(axes, "coordSys", 0)
	set_element(owner, "axisSystem", axes)
}

// ---- the elements --------------------------------------------------------------

@(private = "file")
Id :: [36]byte

// A GUID-shaped id from a hash of the file's name and the element's path.
@(private = "file")
element_id :: proc(name: string, parts: ..string) -> (id: Id) {
	a := hash.fnv64a(transmute([]byte)name)
	b := hash.fnv64a(transmute([]byte)name, 0x84222325cbf29ce4)
	for p in parts {
		a = hash.fnv64a(transmute([]byte)p, a ~ 0x9e3779b97f4a7c15)
		b = hash.fnv64a(transmute([]byte)p, b)
	}
	digits := "0123456789abcdef"
	at := 0
	for k in 0 ..< 32 {
		if k == 8 || k == 12 || k == 16 || k == 20 {
			id[at] = '-'
			at += 1
		}
		word := k < 16 ? a : b
		id[at] = digits[(word >> uint(60 - (k % 16) * 4)) & 0xf]
		at += 1
	}
	return
}

// Whether a file is a model write_model wrote under this name: no other program
// gives its elements these ids.
is_own_model :: proc(data: []byte, name: string) -> bool {
	id := element_id(name, "model")
	bytes := id_bytes(id)
	return strings.contains(string(data), string(id[:])) || strings.contains(string(data), string(bytes[:]))
}

// Attribute types, by their text names; binary encoding 9 numbers them in
// this order from 1 (arrays from 33).
@(private = "file")
Type :: enum u8 {
	Element,
	Int,
	Float,
	Bool,
	String,
	Binary,
	Time,
	Color,
	Vector2,
	Vector3,
	Vector4,
	Quaternion,
	Element_Array,
	Int_Array,
	Float_Array,
	String_Array,
	Time_Array,
	Vector2_Array,
	Vector3_Array,
	Vector4_Array,
	Quaternion_Array,
}

@(private = "file")
TYPE_NAMES := [Type]string {
	.Element          = "element",
	.Int              = "int",
	.Float            = "float",
	.Bool             = "bool",
	.String           = "string",
	.Binary           = "binary",
	.Time             = "time",
	.Color            = "color",
	.Vector2          = "vector2",
	.Vector3          = "vector3",
	.Vector4          = "vector4",
	.Quaternion       = "quaternion",
	.Element_Array    = "element_array",
	.Int_Array        = "int_array",
	.Float_Array      = "float_array",
	.String_Array     = "string_array",
	.Time_Array       = "time_array",
	.Vector2_Array    = "vector2_array",
	.Vector3_Array    = "vector3_array",
	.Vector4_Array    = "vector4_array",
	.Quaternion_Array = "quaternion_array",
}

// Binary encoding 9's numbers: element 1 ... quaternion 13, arrays 32 more.
@(private = "file")
TYPE_CODES := [Type]u8 {
	.Element          = 1,
	.Int              = 2,
	.Float            = 3,
	.Bool             = 4,
	.String           = 5,
	.Binary           = 6,
	.Time             = 7,
	.Color            = 8,
	.Vector2          = 9,
	.Vector3          = 10,
	.Vector4          = 11,
	.Quaternion       = 13,
	.Element_Array    = 33,
	.Int_Array        = 34,
	.Float_Array      = 35,
	.String_Array     = 37,
	.Time_Array       = 39,
	.Vector2_Array    = 41,
	.Vector3_Array    = 42,
	.Vector4_Array    = 43,
	.Quaternion_Array = 45,
}

// Floats per item of a float-valued type.
@(private = "file")
TYPE_WIDTHS := [Type]int {
	.Float            = 1,
	.Time             = 1,
	.Color            = 4,
	.Vector2          = 2,
	.Vector3          = 3,
	.Vector4          = 4,
	.Quaternion       = 4,
	.Float_Array      = 1,
	.Time_Array       = 1,
	.Vector2_Array    = 2,
	.Vector3_Array    = 3,
	.Vector4_Array    = 4,
	.Quaternion_Array = 4,
	.Element          = 0,
	.Int              = 0,
	.Bool             = 0,
	.String           = 0,
	.Binary           = 0,
	.Element_Array    = 0,
	.Int_Array        = 0,
	.String_Array     = 0,
}

// A value: floats for float-valued types (one item for a scalar or vector),
// ints, a bool, a string, an element (nil for none) or a list of them. A
// binary value is always empty here.
@(private = "file")
Value_Out :: union {
	[]f32,
	i32,
	[]i32,
	bool,
	string,
	[]string,
	^Node,
	[]^Node,
}

@(private = "file")
Attribute_Out :: struct {
	name:  string,
	type:  Type,
	value: Value_Out,
}

@(private = "file")
Node :: struct {
	type:       string,
	// Zero for an element the text writes inline; binary derives one.
	id:         Id,
	// Its place in the element table (binary), and whether text writes it at
	// the top level, with its id, rather than where it is referenced.
	index:      int,
	placed:     bool,
	attributes: [dynamic]Attribute_Out,
}

// The elements of a file, in the temp allocator: all of them in the order
// made (the first is the root), and those written at the top level of text.
@(private = "file")
Doc :: struct {
	name:  string,
	all:   [dynamic]^Node,
	top:   [dynamic]^Node,
}

@(private = "file")
element :: proc(d: ^Doc, type: string, id: Id = {}) -> ^Node {
	if d.all == nil {
		d.all = make([dynamic]^Node, context.temp_allocator)
		d.top = make([dynamic]^Node, context.temp_allocator)
	}
	n := new(Node, context.temp_allocator)
	n^ = {
		type       = type,
		id         = id,
		index      = len(d.all),
		attributes = make([dynamic]Attribute_Out, 0, 8, context.temp_allocator),
	}
	append(&d.all, n)
	return n
}

// Writes n at the top level of text (where it comes in this order).
@(private = "file")
place :: proc(d: ^Doc, n: ^Node) {
	n.placed = true
	append(&d.top, n)
}

@(private = "file")
set_string :: proc(n: ^Node, name, value: string) {
	append(&n.attributes, Attribute_Out{name, .String, value})
}

@(private = "file")
set_strings :: proc(n: ^Node, name: string, values: []string) {
	append(&n.attributes, Attribute_Out{name, .String_Array, clone(values)})
}

@(private = "file")
set_int :: proc(n: ^Node, name: string, value: i32) {
	append(&n.attributes, Attribute_Out{name, .Int, value})
}

@(private = "file")
set_bool :: proc(n: ^Node, name: string, value: bool) {
	append(&n.attributes, Attribute_Out{name, .Bool, value})
}

// Floats of a float-valued type; values must outlive the writing (scalars
// and vectors are copied).
@(private = "file")
set_floats :: proc(n: ^Node, name: string, type: Type, values: []f32) {
	v := values
	if TYPE_WIDTHS[type] == len(values) && type < .Element_Array {
		v = clone(values)
	}
	append(&n.attributes, Attribute_Out{name, type, v})
}

// Ints; values must outlive the writing.
@(private = "file")
set_ints :: proc(n: ^Node, name: string, values: []i32) {
	append(&n.attributes, Attribute_Out{name, .Int_Array, values})
}

@(private = "file")
set_element :: proc(n: ^Node, name: string, value: ^Node) {
	append(&n.attributes, Attribute_Out{name, .Element, value})
}

@(private = "file")
set_elements :: proc(n: ^Node, name: string, values: []^Node) {
	append(&n.attributes, Attribute_Out{name, .Element_Array, clone(values)})
}

@(private = "file")
clone :: proc(values: []$T) -> []T {
	out := make([]T, len(values), context.temp_allocator)
	copy(out, values)
	return out
}

@(private = "file")
concat :: proc(a, b: string) -> string {
	out := make([]byte, len(a) + len(b), context.temp_allocator)
	copy(out, a)
	copy(out[len(a):], b)
	return string(out)
}

// Vectors (or other fixed arrays) as their flat items, without copying.
@(private = "file")
flat :: proc(values: [][$N]$T) -> []T {
	return ([^]T)(raw_data(values))[:len(values) * N]
}

@(private = "file")
xyzw :: proc(q: quaternion128) -> []f32 {
	out := make([]f32, 4, context.temp_allocator)
	out[0], out[1], out[2], out[3] = imag(q), jmag(q), kmag(q), real(q)
	return out
}

@(private = "file")
write_doc :: proc(d: ^Doc, encoding: Encoding, text_size: int, allocator := context.allocator) -> []byte {
	if encoding == .Binary {
		return write_binary(d, allocator)
	}
	return write_text(d, text_size, allocator)
}

// ---- text ----------------------------------------------------------------------

@(private = "file")
TEXT_HEADER :: "<!-- dmx encoding keyvalues2_noids 4 format model 22 -->"

@(private = "file")
Text :: struct {
	out:    [dynamic]byte,
	indent: int,
}

// The top-level elements in order, each but the root with its id; the others
// inline where referenced.
@(private = "file")
write_text :: proc(d: ^Doc, size: int, allocator := context.allocator) -> []byte {
	w := Text {
		out = make([dynamic]byte, 0, size, allocator),
	}
	append(&w.out, TEXT_HEADER)
	append(&w.out, "\r\n")
	for n, k in d.top {
		begin(&w, n.type)
		if k > 0 {
			id := n.id
			tabs(&w)
			append(&w.out, `"id" "elementid" "`)
			append(&w.out, ..id[:])
			append(&w.out, "\"\r\n")
		}
		text_attributes(&w, n)
		w.indent -= 1
		line(&w, "}")
		append(&w.out, "\r\n")
	}
	return w.out[:]
}

@(private = "file")
text_attributes :: proc(w: ^Text, n: ^Node) {
	for &a in n.attributes {
		#partial switch a.type {
		case .Element:
			target := a.value.(^Node)
			if target != nil && !target.placed {
				tabs(w)
				quoted(w, a.name)
				append(&w.out, ' ')
				quoted(w, target.type)
				append(&w.out, "\r\n")
				line(w, "{")
				w.indent += 1
				text_attributes(w, target)
				w.indent -= 1
				line(w, "}")
				continue
			}
			head(w, a.name, "element")
			if target != nil {
				id := target.id
				append(&w.out, ..id[:])
			}
			append(&w.out, "\"\r\n")
		case .Element_Array:
			array_head(w, a.name, a.type)
			items := a.value.([]^Node)
			for item, i in items {
				last := i == len(items) - 1
				if item.placed {
					id := item.id
					tabs(w)
					append(&w.out, `"element" "`)
					append(&w.out, ..id[:])
					append(&w.out, last ? "\"\r\n" : "\",\r\n")
					continue
				}
				begin(w, item.type)
				text_attributes(w, item)
				w.indent -= 1
				line(w, last ? "}" : "},")
			}
			array_end(w)
		case .Binary:
			// Always empty: the form Valve's tools write.
			tabs(w)
			quoted(w, a.name)
			append(&w.out, ` "binary" `)
			append(&w.out, "\r\n")
			line(w, `"`)
			line(w, `"`)
		case .String:
			head(w, a.name, "string")
			escaped(w, a.value.(string))
			append(&w.out, "\"\r\n")
		case .String_Array:
			array_head(w, a.name, a.type)
			items := a.value.([]string)
			for s, i in items {
				tabs(w)
				quoted(w, s)
				append(&w.out, i == len(items) - 1 ? "\r\n" : ",\r\n")
			}
			array_end(w)
		case .Int:
			buffer: [24]byte
			head(w, a.name, "int")
			append(&w.out, strconv.write_int(buffer[:], i64(a.value.(i32)), 10))
			append(&w.out, "\"\r\n")
		case .Bool:
			head(w, a.name, "bool")
			append(&w.out, a.value.(bool) ? "1" : "0")
			append(&w.out, "\"\r\n")
		case .Int_Array:
			buffer: [24]byte
			array_head(w, a.name, a.type)
			items := a.value.([]i32)
			for v, i in items {
				tabs(w)
				append(&w.out, '"')
				append(&w.out, strconv.write_int(buffer[:], i64(v), 10))
				append(&w.out, i == len(items) - 1 ? "\"\r\n" : "\",\r\n")
			}
			array_end(w)
		case:
			values := a.value.([]f32)
			if a.type < .Element_Array {
				head(w, a.name, TYPE_NAMES[a.type])
				numbers(w, values)
				append(&w.out, "\"\r\n")
				continue
			}
			array_head(w, a.name, a.type)
			width := TYPE_WIDTHS[a.type]
			count := len(values) / width
			for i in 0 ..< count {
				tabs(w)
				append(&w.out, '"')
				numbers(w, values[i * width:][:width])
				append(&w.out, i == count - 1 ? "\"\r\n" : "\",\r\n")
			}
			array_end(w)
		}
	}
}

@(private = "file")
tabs :: proc(w: ^Text) {
	for _ in 0 ..< w.indent {
		append(&w.out, '\t')
	}
}

@(private = "file")
line :: proc(w: ^Text, text: string) {
	tabs(w)
	append(&w.out, text)
	append(&w.out, "\r\n")
}

@(private = "file")
begin :: proc(w: ^Text, type: string) {
	tabs(w)
	quoted(w, type)
	append(&w.out, "\r\n")
	line(w, "{")
	w.indent += 1
}

// `"name" "type" "`, the value to follow.
@(private = "file")
head :: proc(w: ^Text, name, type: string) {
	tabs(w)
	quoted(w, name)
	append(&w.out, ' ')
	quoted(w, type)
	append(&w.out, ` "`)
}

@(private = "file")
array_head :: proc(w: ^Text, name: string, type: Type) {
	tabs(w)
	quoted(w, name)
	append(&w.out, ' ')
	quoted(w, TYPE_NAMES[type])
	append(&w.out, " \r\n")
	line(w, "[")
	w.indent += 1
}

@(private = "file")
array_end :: proc(w: ^Text) {
	w.indent -= 1
	line(w, "]")
}

@(private = "file")
quoted :: proc(w: ^Text, text: string) {
	append(&w.out, '"')
	escaped(w, text)
	append(&w.out, '"')
}

// What the text form cannot hold, escaped.
@(private = "file")
escaped :: proc(w: ^Text, text: string) {
	for i in 0 ..< len(text) {
		c := text[i]
		switch c {
		case '"', '\\':
			append(&w.out, '\\', c)
		case '\r', '\n':
			append(&w.out, ' ')
		case:
			append(&w.out, c)
		}
	}
}

// Numbers apart by spaces, in the shortest form that reads back the same, never
// with an exponent; specks below a nanounit are 0.
@(private = "file")
numbers :: proc(w: ^Text, values: []f32) {
	buffer: [64]byte
	for v, i in values {
		if i > 0 {
			append(&w.out, ' ')
		}
		if abs(v) < 1e-9 || math.is_nan(v) || math.is_inf(v) {
			append(&w.out, '0')
			continue
		}
		append(&w.out, strconv.write_float(buffer[:], f64(v), 'f', -1, 32, {}))
	}
}

// ---- binary --------------------------------------------------------------------

@(private = "file")
BINARY_HEADER :: "<!-- dmx encoding binary 9 format model 22 -->\n\x00"

// Encoding 9: no prefix elements; the string table (element types and
// names, attribute names, single string values); each element's type, name
// and GUID; then each element's attributes, its name among them no more.
// Little-endian; element references are table indices, -1 for none; time
// is in ten-thousandths of a second.
@(private = "file")
write_binary :: proc(d: ^Doc, allocator := context.allocator) -> []byte {
	table := make(map[string]i32, 256, context.temp_allocator)
	table_order := make([dynamic]string, context.temp_allocator)
	intern :: proc(table: ^map[string]i32, order: ^[dynamic]string, s: string) -> i32 {
		if index, ok := table[s]; ok {
			return index
		}
		index := i32(len(order))
		table[s] = index
		append(order, s)
		return index
	}
	names := make([]string, len(d.all), context.temp_allocator)
	size := len(BINARY_HEADER) + 16
	for n, k in d.all {
		intern(&table, &table_order, n.type)
		for a in n.attributes {
			#partial switch v in a.value {
			case string:
				if a.name == "name" {
					names[k] = v
				}
				intern(&table, &table_order, v)
			case []f32:
				size += len(v) * 4 + 9
			case []i32:
				size += len(v) * 4 + 9
			case []^Node:
				size += len(v) * 4 + 9
			case []string:
				for s in v {
					size += len(s) + 1
				}
			}
			intern(&table, &table_order, a.name)
			size += 9
		}
		intern(&table, &table_order, names[k])
		size += 24 + 4
	}
	for s in table_order {
		size += len(s) + 1
	}

	out := make([dynamic]byte, 0, size, allocator)
	append(&out, BINARY_HEADER)
	put_i32(&out, 0)
	put_i32(&out, i32(len(table_order)))
	for s in table_order {
		append(&out, s)
		append(&out, 0)
	}
	put_i32(&out, i32(len(d.all)))
	for n, k in d.all {
		put_i32(&out, table[n.type])
		put_i32(&out, table[names[k]])
		id := guid(d, n)
		append(&out, ..id[:])
	}
	for n in d.all {
		count := len(n.attributes)
		for a in n.attributes {
			count -= a.name == "name" && a.type == .String ? 1 : 0
		}
		put_i32(&out, i32(count))
		for a in n.attributes {
			if a.name == "name" && a.type == .String {
				continue
			}
			put_i32(&out, table[a.name])
			append(&out, TYPE_CODES[a.type])
			switch v in a.value {
			case nil:
				// The empty binary value.
				put_i32(&out, 0)
			case ^Node:
				put_i32(&out, v != nil ? i32(v.index) : -1)
			case []^Node:
				put_i32(&out, i32(len(v)))
				for e in v {
					put_i32(&out, i32(e.index))
				}
			case i32:
				put_i32(&out, v)
			case []i32:
				put_i32(&out, i32(len(v)))
				append(&out, ..mem.slice_to_bytes(v))
			case bool:
				append(&out, v ? 1 : 0)
			case string:
				put_i32(&out, table[v])
			case []string:
				put_i32(&out, i32(len(v)))
				for s in v {
					append(&out, s)
					append(&out, 0)
				}
			case []f32:
				if a.type >= .Element_Array {
					put_i32(&out, i32(len(v) / TYPE_WIDTHS[a.type]))
				}
				#partial switch a.type {
				case .Time, .Time_Array:
					for t in v {
						put_i32(&out, i32(math.round(t * 10000)))
					}
				case .Color:
					for c in v {
						append(&out, u8(clamp(c, 0, 255)))
					}
				case:
					append(&out, ..mem.slice_to_bytes(v))
				}
			}
		}
	}
	return out[:]
}

@(private = "file")
put_i32 :: proc(out: ^[dynamic]byte, v: i32) {
	v := v
	append(out, ..mem.ptr_to_bytes(&v))
}

// An element's 16 GUID bytes: its id's, or for one text writes inline one
// derived from the file's name and its place.
@(private = "file")
guid :: proc(d: ^Doc, n: ^Node) -> (bytes: [16]byte) {
	id := n.id
	if id == {} {
		buffer: [24]byte
		id = element_id(d.name, "element:", strconv.write_int(buffer[:], i64(n.index), 10))
	}
	return id_bytes(id)
}

@(private = "file")
id_bytes :: proc(id: Id) -> (bytes: [16]byte) {
	k := 0
	for c in id {
		if c == '-' {
			continue
		}
		digit := c <= '9' ? c - '0' : c - 'a' + 10
		bytes[k / 2] |= k % 2 == 0 ? digit << 4 : digit
		k += 1
	}
	return
}
