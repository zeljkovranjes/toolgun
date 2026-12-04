package weapon

import "core:fmt"
import "core:strings"

Bone :: struct {
	name:   string,
	// Always before the bone's own index; -1 for a root.
	parent: int,
	rest:   XForm,
}

// Bones sorted parents first, with their rest world transforms.
Skeleton :: struct {
	bones:      []Bone,
	rest_world: []XForm,
	index:      map[string]int,
}

Bone_Def :: struct {
	name:   string,
	// "" for a root.
	parent: string,
	rest:   XForm,
}

// A clip sampled at fps: frame f's local of bone b is frames[f*bones + b].
Clip :: struct {
	name:       string,
	fps:        f32,
	native_fps: f32,
	looping:    bool,
	bones:      int,
	frames:     []XForm,
}

frame_count :: proc "contextless" (c: Clip) -> int {
	return c.bones > 0 ? len(c.frames) / c.bones : 0
}

frame :: proc "contextless" (c: Clip, f: int) -> []XForm {
	n := frame_count(c)
	k := clamp(f, 0, max(n - 1, 0))
	return c.frames[k * c.bones:(k + 1) * c.bones]
}

// (frames - 1) / fps; 0 for an empty or one-frame clip.
duration :: proc "contextless" (c: Clip) -> f32 {
	n := frame_count(c)
	return n <= 1 ? 0 : f32(n - 1) / c.fps
}

bone_count :: #force_inline proc "contextless" (s: Skeleton) -> int {
	return len(s.bones)
}

index_of :: proc(s: Skeleton, name: string) -> int {
	if i, ok := s.index[name]; ok {
		return i
	}
	return -1
}

// A skeleton from definitions in any order, sorted stably parents first.
skeleton_create :: proc(defs: []Bone_Def, allocator := context.allocator) -> (s: Skeleton, error: string) {
	context.allocator = allocator
	n := len(defs)
	original := make(map[string]int, n, context.temp_allocator)
	for d, i in defs {
		if d.name == "" {
			return {}, fmt.aprintf("Bone at position %d has an empty name.", i)
		}
		if d.name in original {
			return {}, fmt.aprintf("Duplicate bone name '%s'.", d.name)
		}
		original[d.name] = i
	}
	for d in defs {
		if d.parent != "" && !(d.parent in original) {
			return {}, fmt.aprintf("Bone '%s' references unknown parent '%s'.", d.name, d.parent)
		}
		if d.parent == d.name {
			return {}, fmt.aprintf("Bone '%s' is its own parent.", d.name)
		}
	}
	placed := make([]int, n, context.temp_allocator)
	for &p in placed {
		p = -1
	}
	order := make([dynamic]int, 0, n, context.temp_allocator)
	for len(order) < n {
		progressed := false
		for d, i in defs {
			if placed[i] >= 0 {
				continue
			}
			if d.parent != "" && placed[original[d.parent]] < 0 {
				continue
			}
			placed[i] = len(order)
			append(&order, i)
			progressed = true
		}
		if !progressed {
			return {}, strings.clone("Bone hierarchy contains a parent cycle.")
		}
	}
	s.bones = make([]Bone, n)
	s.rest_world = make([]XForm, n)
	s.index = make(map[string]int, n)
	for k in 0 ..< n {
		d := defs[order[k]]
		parent := d.parent == "" ? -1 : placed[original[d.parent]]
		s.bones[k] = {d.name, parent, d.rest}
		s.rest_world[k] = parent < 0 ? d.rest : compose(s.rest_world[parent], d.rest)
		s.index[d.name] = k
	}
	return
}

// A skeleton whose bones are already sorted parents first.
skeleton_from_bones :: proc(bones: []Bone, allocator := context.allocator) -> Skeleton {
	context.allocator = allocator
	s := Skeleton {
		bones      = bones,
		rest_world = make([]XForm, len(bones)),
		index      = make(map[string]int, len(bones)),
	}
	for b, i in bones {
		s.rest_world[i] = b.parent < 0 ? b.rest : compose(s.rest_world[b.parent], b.rest)
		s.index[b.name] = i
	}
	return s
}

single_bone :: proc(name := "root", allocator := context.allocator) -> Skeleton {
	bones := make([]Bone, 1, allocator)
	bones[0] = {name, -1, XFORM_IDENTITY}
	return skeleton_from_bones(bones, allocator)
}

// Forward kinematics of locals into out.
pose_world :: proc "contextless" (s: Skeleton, locals: []XForm, out: []XForm) {
	for b, i in s.bones {
		out[i] = b.parent < 0 ? locals[i] : compose(out[b.parent], locals[i])
	}
}

pose_world_alloc :: proc(s: Skeleton, locals: []XForm, allocator := context.temp_allocator) -> []XForm {
	out := make([]XForm, len(s.bones), allocator)
	pose_world(s, locals, out)
	return out
}

rest_locals :: proc(s: Skeleton, allocator := context.allocator) -> []XForm {
	out := make([]XForm, len(s.bones), allocator)
	for b, i in s.bones {
		out[i] = b.rest
	}
	return out
}
