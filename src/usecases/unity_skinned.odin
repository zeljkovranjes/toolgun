package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import ui "../domain/unityimport"
import "../formats/dmx"
import "../formats/model"
import uf "../formats/unity"
import "../formats/vmdl"

// A skinned character put together from a prefab, the way a built game
// keeps it (AssetRipper's export: Mesh assets with bind poses, the bones
// as the prefab's transforms): the skeleton is the bones and what lies
// between them and the model's root, at the prefab's pose; the meshes are
// skinned there; the clips its Animator's controller plays (generic
// transform curves by path) are sampled onto it.

@(private)
skinned_from_prefab :: proc(im: ^Unity_Import, g: ^ui.Graph, root: int, renderers: []int) -> (model_path: string, sequence: string, bones: []int, at: int) {
	at = root
	context.allocator = im.src.allocator
	root_inverse := linalg.inverse(ui.world_of(g, root))
	// Skeleton objects: every bone and the objects above it up to root.
	in_skeleton := make(map[int]bool, 64, context.temp_allocator)
	Renderer :: struct {
		object: int,
		mesh:   uf.Unity_Mesh,
		bones:  []int,
		refs:   []uf.Ref,
	}
	list := make([dynamic]Renderer, context.temp_allocator)
	for r in renderers {
		o := g.objects[r]
		smr: ^uf.Node
		scope := 0
		for c in o.components {
			if c.class_id == uf.CLASS_SKINNED_MESH_RENDERER {
				smr, scope = c.body, c.scope
			}
		}
		mesh_ref := uf.ref_of(smr, "m_Mesh")
		um, error := read_unity_mesh(im, mesh_ref.guid)
		if error != "" {
			note(im, "%s: %s's mesh %s", im.current, o.name, error)
			continue
		}
		bone_list := make([dynamic]int)
		for b in uf.items_of(smr, "m_Bones") {
			target, _ := ui.ref_target(g, scope, uf.as_ref(b))
			append(&bone_list, target)
			for i := target; i >= 0 && i != root; i = g.objects[i].parent {
				in_skeleton[i] = true
			}
		}
		materials := make([dynamic]uf.Ref)
		for m in uf.items_of(smr, "m_Materials") {
			append(&materials, uf.as_ref(m))
		}
		append(&list, Renderer{r, um, bone_list[:], clone_refs(im, materials[:])})
	}
	if len(list) == 0 {
		return
	}
	// Parents first: depth first from root.
	order := make([dynamic]int)
	index_of := make(map[int]int, len(in_skeleton), context.temp_allocator)
	visit :: proc(g: ^ui.Graph, i: int, in_skeleton: map[int]bool, order: ^[dynamic]int, index_of: ^map[int]int) {
		for c in g.objects[i].children {
			if in_skeleton[c] {
				index_of[c] = len(order)
				append(order, c)
				visit(g, c, in_skeleton, order, index_of)
			}
		}
	}
	visit(g, root, in_skeleton, &order, &index_of)
	if len(order) == 0 {
		// A mesh skinned to nothing (all on the root): one bone.
		index_of[root] = 0
		append(&order, root)
	}
	n := len(order)
	unity_worlds := make([]matrix[4, 4]f32, n, context.temp_allocator)
	parents := make([]int, n, context.temp_allocator)
	for o, i in order {
		unity_worlds[i] = root_inverse * ui.world_of(g, o)
		p := g.objects[o].parent
		parents[i] = -1
		if pi, ok := index_of[p]; ok && o != root {
			parents[i] = pi
		}
	}
	skeleton := model.Skeleton {
		bones       = make([]model.Bone, n),
		up_axis     = .Z,
		unit_meters = 0.0254,
		unit_stated = true,
	}
	sbox_worlds := make([]matrix[4, 4]f32, n, context.temp_allocator)
	for o, i in order {
		sbox_worlds[i] = sbox_frame(unity_worlds[i])
		local := sbox_worlds[i]
		if parents[i] >= 0 {
			local = linalg.inverse(sbox_worlds[parents[i]]) * local
		}
		t := model.transform_from_matrix(local)
		t.scale = {1, 1, 1}
		skeleton.bones[i] = {name = strings.clone(vmdl.bone_name(g.objects[o].name, context.temp_allocator)), parent = parents[i], rest = t}
	}
	// Bones of one name would merge in ModelDoc: numbered apart.
	for i in 0 ..< n {
		for j in 0 ..< i {
			if skeleton.bones[j].name == skeleton.bones[i].name {
				skeleton.bones[i].name = fmt.aprintf("%s_%d", skeleton.bones[i].name, i)
				break
			}
		}
	}
	meshes := make([]model.Mesh, len(list))
	materials := make([][]uf.Ref, len(list))
	for r, k in list {
		m := r.mesh.mesh
		out := m
		count := len(m.positions)
		out.positions = make([][3]f32, count)
		out.normals = make([][3]f32, len(m.normals))
		out.uvs = make([][2]f32, len(m.uvs))
		out.joints = make([][4]u16, count)
		out.weights = make([][4]f32, count)
		skin := make([]matrix[4, 4]f32, len(r.bones), context.temp_allocator)
		for b, i in r.bones {
			bind := i < len(r.mesh.bind_poses) ? r.mesh.bind_poses[i] : 1
			world := b >= 0 && b in index_of ? unity_worlds[index_of[b]] : 1
			skin[i] = world * bind
		}
		rigid := root_inverse * ui.world_of(g, r.object)
		for v in 0 ..< count {
			p, nrm: [3]f32
			weighted := len(m.weights) == count && len(skin) > 0
			total: f32 = 0
			if weighted {
				for k4 in 0 ..< 4 {
					w := m.weights[v][k4]
					j := int(m.joints[v][k4])
					if w <= 0 || j >= len(skin) {
						continue
					}
					p += w * ui.transform_point(skin[j], m.positions[v])
					if len(m.normals) == count {
						nrm += w * ui.transform_vector(skin[j], m.normals[v])
					}
					total += w
					b := r.bones[j]
					if bi, ok := index_of[b]; ok {
						out.joints[v][k4] = u16(bi)
						out.weights[v][k4] = w
					}
				}
			}
			if total <= 0 {
				p = ui.transform_point(rigid, m.positions[v])
				if len(m.normals) == count {
					nrm = ui.transform_vector(rigid, m.normals[v])
				}
				out.joints[v] = {0, 0, 0, 0}
				out.weights[v] = {1, 0, 0, 0}
			} else {
				p /= total
				sum := out.weights[v].x + out.weights[v].y + out.weights[v].z + out.weights[v].w
				if sum > 0 {
					out.weights[v] /= sum
				} else {
					out.weights[v] = {1, 0, 0, 0}
				}
			}
			out.positions[v] = ui.to_sbox_position(p)
			if len(m.normals) == count {
				out.normals[v] = linalg.normalize0(ui.to_sbox_direction(nrm))
			}
		}
		for uv, i in m.uvs {
			out.uvs[i] = {uv.x, 1 - uv.y}
		}
		meshes[k] = out
		materials[k] = r.refs
		for ref in r.refs {
			material_index(im, material_key(im, ref))
		}
	}
	// Clips its Animator plays.
	clips := make([dynamic]model.Clip)
	paths := make([]string, n, context.temp_allocator)
	for o, i in order {
		paths[i] = object_path(g, root, o)
	}
	avatar, has_avatar := animator_avatar(im, g, root)
	refs := make([dynamic]uf.Ref, context.temp_allocator)
	append(&refs, ..animator_clips(im, g, root))
	if has_avatar {
		for guid in im.chosen_clips {
			if !slice.contains(refs[:], uf.Ref{file_id = 7400000, guid = guid, type = 2}) {
				append(&refs, uf.Ref{file_id = 7400000, guid = guid, type = 2})
			}
		}
	}
	played := len(refs) - len(im.chosen_clips)
	for ref, r in refs {
		file := yaml_of(im, ref.guid)
		if file == nil {
			continue
		}
		for d in file.docs {
			if d.class_id != uf.CLASS_ANIMATION_CLIP {
				continue
			}
			ac := uf.read_anim_clip(d.body, im.src.allocator)
			if ac.humanoid {
				if !has_avatar {
					note(im, "%s: %s is a humanoid (muscle) clip, and the Animator has no human avatar (an Avatar asset) to turn its muscles into bones; it is left out", im.current, ac.name)
					continue
				}
				if clip, ok := sample_humanoid(ac, avatar, g, order[:], paths, parents, unity_worlds); ok {
					append(&clips, clip)
				}
				continue
			}
			if r >= played {
				// A chosen clip only goes on as a humanoid one.
				continue
			}
			if clip, ok := sample_clip(ac, g, order[:], paths, parents, unity_worlds, root); ok {
				append(&clips, clip)
			}
		}
	}
	name := ui.safe_name(g.objects[root].name, context.temp_allocator)
	asset := strings.concatenate({mirror_path(im, im.src.guids[current_guid(im)]), "_", name})
	i, _ := add_job(im, strings.concatenate({"skinned:", asset}, context.temp_allocator), {kind = .Yaml_Skinned, asset = asset, skeleton = skeleton, meshes = meshes, clips = clips[:], mesh_materials = materials})
	model_path = model_asset(im.jobs[i])
	bones = order[:]
	if len(clips) > 0 {
		sequence = clips[0].name
	}
	return
}

// A Unity frame (relative to the root) in s&box's space, as a rigid frame.
@(private)
sbox_frame :: proc(unity: matrix[4, 4]f32) -> matrix[4, 4]f32 {
	m := ui.SBOX_FROM_UNITY * unity * linalg.inverse(ui.SBOX_FROM_UNITY)
	for c in 0 ..< 3 {
		col := [3]f32{m[0, c], m[1, c], m[2, c]}
		length := linalg.length(col)
		if length > 1e-12 {
			col /= length
		}
		m[0, c], m[1, c], m[2, c] = col.x, col.y, col.z
	}
	return m
}

// "Hips/Spine/Chest": an object's path from root, as clips name it.
@(private)
object_path :: proc(g: ^ui.Graph, root, object: int) -> string {
	parts := make([dynamic]string, context.temp_allocator)
	for i := object; i >= 0 && i != root; i = g.objects[i].parent {
		append(&parts, g.objects[i].name)
	}
	b := strings.builder_make(context.temp_allocator)
	for k := len(parts) - 1; k >= 0; k -= 1 {
		strings.write_string(&b, parts[k])
		if k > 0 {
			strings.write_byte(&b, '/')
		}
	}
	return strings.to_string(b)
}

// The clips an object's Animator (its controller's states and blend trees)
// or legacy Animation plays.
@(private)
animator_clips :: proc(im: ^Unity_Import, g: ^ui.Graph, root: int) -> []uf.Ref {
	out := make([dynamic]uf.Ref, context.temp_allocator)
	add :: proc(out: ^[dynamic]uf.Ref, ref: uf.Ref) {
		if ref.guid == "" {
			return
		}
		for r in out {
			if r.guid == ref.guid && r.file_id == ref.file_id {
				return
			}
		}
		append(out, ref)
	}
	if animation := ui.component_of(g.objects[root], uf.CLASS_ANIMATION); animation != nil {
		for a in uf.items_of(animation, "m_Animations") {
			add(&out, uf.as_ref(a))
		}
	}
	animator := ui.component_of(g.objects[root], uf.CLASS_ANIMATOR)
	if animator == nil {
		return out[:]
	}
	controller := uf.ref_of(animator, "m_Controller").guid
	file := yaml_of(im, controller)
	if file == nil {
		return out[:]
	}
	for d in file.docs {
		// AnimatorState (1102; Unity 4's State lists m_Motions, one per
		// layer) and BlendTree (206).
		switch d.class_id {
		case 1102:
			add(&out, uf.ref_of(d.body, "m_Motion"))
			for m in uf.items_of(d.body, "m_Motions") {
				add(&out, uf.as_ref(m))
			}
		case 206:
			for child in uf.items_of(d.body, "m_Childs") {
				add(&out, uf.ref_of(child, "m_Motion"))
			}
		}
	}
	return out[:]
}

// A generic clip sampled onto a skeleton at its own rate: bones it does
// not move keep the prefab's pose.
@(private)
sample_clip :: proc(ac: uf.Anim_Clip, g: ^ui.Graph, order: []int, paths: []string, parents: []int, rest_worlds: []matrix[4, 4]f32, root: int) -> (clip: model.Clip, ok: bool) {
	n := len(order)
	rate := ac.sample_rate > 0 ? ac.sample_rate : 30
	length := max(ac.stop - ac.start, 0)
	frames := int(math.round(length * rate)) + 1
	if frames < 1 || frames > 100_000 {
		return
	}
	// Curves per bone.
	Bone_Curves :: struct {
		position, rotation, euler, scale: ^uf.Clip_Curve,
	}
	by_bone := make([]Bone_Curves, n, context.temp_allocator)
	any := false
	for &c in ac.curves {
		if c.class_id != uf.CLASS_TRANSFORM && c.kind != .Float {
			continue
		}
		for p, i in paths {
			if p != c.path {
				continue
			}
			#partial switch c.kind {
			case .Position:
				by_bone[i].position = &c
			case .Rotation:
				by_bone[i].rotation = &c
			case .Euler:
				by_bone[i].euler = &c
			case .Scale:
				by_bone[i].scale = &c
			}
			any = true
		}
	}
	if !any {
		return
	}
	clip = model.Clip {
		name         = strings.clone(ui.safe_name(ac.name, context.temp_allocator)),
		fps          = rate,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	rest := make([]ui.Local, n, context.temp_allocator)
	for o, i in order {
		rest[i] = ui.local_of(g.objects[o])
	}
	unity_world := make([]matrix[4, 4]f32, n, context.temp_allocator)
	sbox_world := make([]matrix[4, 4]f32, n, context.temp_allocator)
	for f in 0 ..< frames {
		t := ac.start + f32(f) / rate
		for i in 0 ..< n {
			l := rest[i]
			c := by_bone[i]
			if c.position != nil {
				for k in 0 ..< 3 {
					l.position[k] = uf.evaluate(c.position.parts[k], t, l.position[k])
				}
			}
			if c.rotation != nil {
				for k in 0 ..< 4 {
					l.rotation[k] = uf.evaluate(c.rotation.parts[k], t, l.rotation[k])
				}
			} else if c.euler != nil {
				e: [3]f32
				for k in 0 ..< 3 {
					e[k] = uf.evaluate(c.euler.parts[k], t)
				}
				l.rotation = ui.quat_to_unity_array(ui.unity_euler(e))
			}
			if c.scale != nil {
				for k in 0 ..< 3 {
					l.scale[k] = uf.evaluate(c.scale.parts[k], t, l.scale[k])
				}
			}
			store_local(&clip, f, i, l, rest, parents, rest_worlds, unity_world, sbox_world)
		}
	}
	return clip, true
}

// Bone i's Unity local transform on frame f, into the clip in s&box's space
// (parents first: their worlds this frame are already in unity_world).
@(private)
store_local :: proc(clip: ^model.Clip, f, i: int, l: ui.Local, rest: []ui.Local, parents: []int, rest_worlds, unity_world, sbox_world: []matrix[4, 4]f32) {
	local := ui.unity_matrix(l.position, l.rotation, l.scale)
	if parents[i] >= 0 {
		unity_world[i] = unity_world[parents[i]] * local
	} else {
		// A top bone: under the objects between it and root, at rest.
		parent_rest := rest_worlds[i] * linalg.inverse(ui.unity_matrix(rest[i].position, rest[i].rotation, rest[i].scale))
		unity_world[i] = parent_rest * local
	}
	sbox_world[i] = sbox_frame(unity_world[i])
	pose := sbox_world[i]
	if parents[i] >= 0 {
		pose = linalg.inverse(sbox_world[parents[i]]) * pose
	}
	tr := model.transform_from_matrix(pose)
	n := clip.bone_count
	clip.translations[f * n + i] = tr.translation
	clip.rotations[f * n + i] = tr.rotation
	clip.scales[f * n + i] = {1, 1, 1}
}

@(private)
write_skinned :: proc(im: ^Unity_Import, job: ^Model_Job) {
	names := make_names()
	refs := job.mesh_materials
	meshes := make([]model.Mesh, len(job.meshes), context.temp_allocator)
	for m, k in job.meshes {
		meshes[k] = m
		assign_materials(im, &meshes[k], k < len(refs) ? refs[k] : nil, &names)
	}
	dmx_asset, ok := write_dmx(im, job, "", job.skeleton, meshes, names.names[:])
	if !ok {
		return
	}
	entries := make([dynamic]vmdl.Anim_Entry, context.temp_allocator)
	for clip in job.clips {
		asset := strings.concatenate({job.asset, "_", clip.name, ".dmx"})
		data := dmx.write_animation(job.skeleton, clip, clip.name, options = {forward_parity = 1})
		if write_out(im, asset_file(im, asset), data) {
			append(&entries, vmdl.Anim_Entry{name = clip.name, source = asset, looping = true})
		}
	}
	im.result.animations += len(entries)
	write_vmdl(im, job, {
		meshes = {{name = "mesh", filename = dmx_asset}},
		remaps = names.remaps[:],
		animations = entries[:],
		root_bone = len(job.skeleton.bones) > 0 ? job.skeleton.bones[0].name : "",
	})
}
