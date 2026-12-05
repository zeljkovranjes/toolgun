package fbx

import "core:math"
import "core:math/linalg"

import "../model"

// A camera a weapon file holds (its first-person view): the directions it
// looks along and holds up in its own bone's frame, in the file's axes.
Camera :: struct {
	name: string,
	look: [3]f32,
	up:   [3]f32,
	// Vertical field of view in degrees; 0 when the file does not say.
	fov:  f32,
}

// Everything the weapon importer takes from one FBX, read in one pass:
// the scene (animated part meshes and cameras count as bones, a file
// without any is a static prop with an empty skeleton), every take, the
// file's axes, its cameras and its full materials. material_source maps
// each scene material to its entry in materials (-1 for none).
Weapon_Read :: struct {
	scene:           model.Scene,
	clips:           []model.Clip,
	axes:            Axes,
	cameras:         []Camera,
	materials:       []model.Source_Material,
	material_source: []int,
	embedded:        []model.Embedded_Texture,
}

read_weapon :: proc(data: []byte, allocator := context.allocator) -> (w: Weapon_Read, error: string) {
	context.allocator = allocator
	root: Node
	if root, error = parse(data); error != "" {
		return
	}
	s: Loaded
	s.weapon = true
	if error = load_objects(&s, root); error != "" {
		return
	}
	if error = load_skeleton(&s, root); error != "" {
		return
	}
	w.axes = axes_of(root)
	w.scene.skeleton = s.skeleton
	w.scene.clips = clip_infos(&s)
	read_meshes(&s, &w.scene)
	w.clips = make([]model.Clip, len(s.stacks))
	for stack, i in s.stacks {
		w.clips[i] = sample_stack(&s, stack)
	}
	material_of: map[int]int
	w.materials, material_of = read_source_materials(&s, root)
	w.embedded = read_embedded(root)
	// The scene's materials in the order read_meshes takes them.
	order := make([dynamic]int, context.temp_allocator)
	seen := make(map[int]bool, 16, context.temp_allocator)
	for o, i in s.objects {
		if o.class != "Model" || o.sub != "Mesh" {
			continue
		}
		for c in s.connections {
			if c.parent == i && s.objects[c.child].class == "Material" && !seen[c.child] {
				seen[c.child] = true
				append(&order, c.child)
			}
		}
	}
	w.material_source = make([]int, len(w.scene.materials))
	for &m, k in w.material_source {
		m = -1
		if k < len(order) {
			if index, ok := material_of[order[k]]; ok {
				m = index
			}
		}
	}
	cameras := make([dynamic]Camera)
	for o, i in s.objects {
		if o.class != "Model" || o.sub != "Camera" || s.bone_of[i] < 0 {
			continue
		}
		append(&cameras, camera_of(&s, root, i))
	}
	w.cameras = cameras[:]
	return
}

// FBX 7 cameras look down their +X with +Y up; FBX 6 ones aim at a LookAt
// point with an Up vector, in the scene's space (FbxWeaponReader.CameraView).
@(private = "file")
camera_of :: proc(s: ^Loaded, root: Node, index: int) -> Camera {
	o := s.objects[index]
	c := Camera {
		name = o.name,
		look = {1, 0, 0},
		up   = {0, 1, 0},
	}
	look_at, has_look := child(o.node, "LookAt")
	position, has_position := child(o.node, "Position")
	if has_look && has_position && len(look_at.props) >= 3 && len(position.props) >= 3 {
		v :: proc(n: Node) -> [3]f32 {return {f32(prop_f64(n, 0)), f32(prop_f64(n, 1)), f32(prop_f64(n, 2))}}
		up: [3]f32 = {0, 1, 0}
		if u, has_up := child(o.node, "Up"); has_up && len(u.props) >= 3 {
			up = v(u)
		}
		dir := v(look_at) - v(position)
		if linalg.length2(dir) > 1e-8 {
			bone := s.bone_of[index]
			rest := s.skeleton.bones[bone].rest
			world := rest.rotation
			for p := s.skeleton.bones[bone].parent; p >= 0; p = s.skeleton.bones[p].parent {
				world = s.skeleton.bones[p].rest.rotation * world
			}
			to_local := linalg.normalize(conj(world))
			c.look = linalg.normalize(linalg.quaternion128_mul_vector3(to_local, linalg.normalize(dir)))
			c.up = linalg.normalize0(linalg.quaternion128_mul_vector3(to_local, up))
		}
	}
	c.fov = camera_fov(o.node)
	if c.fov == 0 {
		// The NodeAttribute connected to the camera model.
		for k in s.connections {
			if k.parent == index && s.objects[k.child].class == "NodeAttribute" {
				c.fov = camera_fov(s.objects[k.child].node)
				if c.fov != 0 {
					break
				}
			}
		}
	}
	return c
}

@(private = "file")
camera_fov :: proc(node: Node) -> f32 {
	props, ok := child(node, "Properties70")
	if !ok {
		return 0
	}
	get :: proc(props: Node, name: string) -> (f64, bool) {
		for p in props.children {
			if len(p.props) > 4 && prop_string(p, 0) == name {
				return prop_f64(p, 4), true
			}
		}
		return 0, false
	}
	if y, has := get(props, "FieldOfViewY"); has && y > 1 && y < 179 {
		return f32(y)
	}
	if x, has := get(props, "FieldOfView"); has && x > 1 && x < 179 {
		aspect: f64 = 16.0 / 9.0
		if r, has_r := get(props, "FilmAspectRatio"); has_r && r > 0.1 {
			aspect = r
		}
		return f32(2 * math.atan(math.tan(x * math.PI / 360) / aspect) * 180 / math.PI)
	}
	return 0
}

@(private = "file")
conj :: proc(q: quaternion128) -> quaternion128 {
	return quaternion(w = real(q), x = -imag(q), y = -jmag(q), z = -kmag(q))
}
