package usecases

import "core:math"
import "core:math/linalg"
import "core:strings"

import ui "../domain/unityimport"
import "../formats/model"
import uf "../formats/unity"

// A built game's humanoid (muscle) clips, as AssetRipper exports them, on
// the model whose Animator plays them: every frame's muscles and body
// rotation turned into the avatar's bone rotations
// (unityimport.human_rotations, as HumanPoseHandler sets a pose) and the
// hips placed by the body's centre (unityimport.hips_position).

// The human avatar of the Animator on root (an Avatar asset, as a built
// game's export has it); ok false for none or a generic one.
@(private)
animator_avatar :: proc(im: ^Unity_Import, g: ^ui.Graph, root: int) -> (avatar: uf.Human_Avatar, ok: bool) {
	animator := ui.component_of(g.objects[root], uf.CLASS_ANIMATOR)
	if animator == nil {
		return
	}
	file := yaml_of(im, uf.ref_of(animator, "m_Avatar").guid)
	if file == nil {
		return
	}
	for d in file.docs {
		if d.class_id == uf.CLASS_AVATAR {
			return uf.read_avatar(d.body, im.src.allocator)
		}
	}
	return
}

// A humanoid clip sampled onto a skeleton through its avatar: bones that
// are not human keep the prefab's pose.
@(private)
sample_humanoid :: proc(ac: uf.Anim_Clip, avatar: uf.Human_Avatar, g: ^ui.Graph, order: []int, paths: []string, parents: []int, rest_worlds: []matrix[4, 4]f32) -> (clip: model.Clip, ok: bool) {
	n := len(order)
	rate := ac.sample_rate > 0 ? ac.sample_rate : 30
	frames := int(math.round(max(ac.stop - ac.start, 0) * rate)) + 1
	if frames < 1 || frames > 100_000 {
		return
	}
	// The Animator's curves: muscles, the body's position and rotation
	// (by name, or by AssetRipper's binding index: RootT 7-9, RootQ 10-13).
	muscles: [ui.MUSCLE_COUNT]^uf.Float_Curve
	root_t: [3]^uf.Float_Curve
	root_q: [4]^uf.Float_Curve
	any := false
	for &c in ac.curves {
		if c.kind != .Float || c.class_id != uf.CLASS_ANIMATOR || c.path != "" {
			continue
		}
		if m := ui.muscle_index(c.attribute); m >= 0 {
			muscles[m] = &c.parts[0]
			any = true
			continue
		}
		switch c.attribute {
		case "RootT.x", "7":
			root_t[0] = &c.parts[0]
		case "RootT.y", "8":
			root_t[1] = &c.parts[0]
		case "RootT.z", "9":
			root_t[2] = &c.parts[0]
		case "RootQ.x", "10":
			root_q[0] = &c.parts[0]
		case "RootQ.y", "11":
			root_q[1] = &c.parts[0]
		case "RootQ.z", "12":
			root_q[2] = &c.parts[0]
		case "RootQ.w", "13":
			root_q[3] = &c.parts[0]
		}
	}
	if !any {
		return
	}
	// Each bone's avatar node, by its path under the Animator. Only the
	// hips and the nodes under them take the pose: the human skeleton's
	// root stands for the Animator at the identity, where the transforms
	// above the hips (an Armature turned upright) keep the prefab's pose.
	hips := avatar.bones[0]
	posed := make([]bool, len(avatar.nodes), context.temp_allocator)
	for node, j in avatar.nodes {
		posed[j] = j == hips || (node.parent >= 0 && node.parent < j && posed[node.parent])
	}
	node_of := make([]int, n, context.temp_allocator)
	for &k, i in node_of {
		k = -1
		for node, j in avatar.nodes {
			if posed[j] && node.path == paths[i] {
				k = j
				break
			}
		}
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
	rotations := make([]quaternion128, len(avatar.nodes), context.temp_allocator)
	values: [ui.MUSCLE_COUNT]f32
	for f in 0 ..< frames {
		t := ac.start + f32(f) / rate
		for c, m in muscles {
			values[m] = c != nil ? uf.evaluate(c^, t) : 0
		}
		body_position: [3]f32
		for c, k in root_t {
			if c != nil {
				body_position[k] = uf.evaluate(c^, t)
			}
		}
		q := [4]f32{0, 0, 0, 1}
		for c, k in root_q {
			if c != nil {
				q[k] = uf.evaluate(c^, t, q[k])
			}
		}
		body_rotation := linalg.normalize(quaternion(w = q[3], x = q[0], y = q[1], z = q[2]))
		ui.human_rotations(avatar, values[:], body_rotation, rotations)
		hips_at := ui.hips_position(avatar, rotations, body_position, body_rotation)
		for i in 0 ..< n {
			l := rest[i]
			if k := node_of[i]; k >= 0 {
				l.rotation = ui.quat_to_unity_array(rotations[k])
				if k == hips {
					l.position = hips_at
				}
			}
			store_local(&clip, f, i, l, rest, parents, rest_worlds, unity_world, sbox_world)
		}
	}
	return clip, true
}
