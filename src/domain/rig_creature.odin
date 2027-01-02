package domain

import "base:runtime"
import "core:fmt"
import "core:strings"

// None keeps the reference-based humanoid wizard. Auto never consults the
// file name, mesh names, weights or animation channels to classify a body.
Creature_Kind :: enum u8 {None, Auto, Quadruped, Winged_Humanoid, Bird, Dragon, Spider, Insect, Snake, Generic, Existing}
CREATURE_IDS := [Creature_Kind]string{
	.None = "", .Auto = "auto", .Quadruped = "quadruped", .Winged_Humanoid = "winged-humanoid",
	.Bird = "bird", .Dragon = "dragon", .Spider = "spider", .Insect = "insect",
	.Snake = "snake", .Generic = "generic", .Existing = "existing",
}
CREATURE_NAMES := [Creature_Kind]string{
	.None = "Humanoid", .Auto = "Auto detect", .Quadruped = "Quadruped", .Winged_Humanoid = "Winged humanoid",
	.Bird = "Bird or bat", .Dragon = "Dragon", .Spider = "Spider", .Insect = "Insect",
	.Snake = "Snake or worm", .Generic = "Generic branches", .Existing = "Edit existing rig",
}
CREATURE_BONE_LIMIT :: 512

// Applied in order so a newly added joint can parent the next one, or a
// user can remove and replace a leaf while keeping its animation name.
Rig_Bone_Edit :: struct {
	remove: bool,
	value:  string,
}

@(private)
creature_add :: proc(bones: ^[dynamic]Rig_Bone, name: string, parent: int, position: [3]f32, rotation: quaternion128 = 1) -> int {
	id := strings.clone(name)
	append(bones, Rig_Bone{role = id, name = id, parent = parent, position = position, rotation = rotation, deform = true})
	return len(bones^) - 1
}

// FBX can enumerate children before parents. Never reinterpret a file-order
// parent index as a generated index. A forest needs a common export root.
@(private)
creature_import_bones :: proc(c: ^Rig_Character) -> ([]Rig_Bone, string) {
	src := c.existing_bones
	if len(src) == 0 {
		return nil, "No skeleton in the file. Choose Auto detect to create one."
	}
	if len(src) > CREATURE_BONE_LIMIT {
		return nil, "Too many bones for interactive creature binding (maximum 512)."
	}
	roots := 0
	for b in src {
		if b.parent < 0 {
			roots += 1
		}
	}
	order := make([]int, len(src), context.temp_allocator)
	bones := make([dynamic]Rig_Bone, 0, len(src)+1)
	if roots > 1 {
		// At the origin and unturned, so that what a clip of the file says of
		// its roots still holds under it. It moves no skin of its own.
		creature_add(&bones, "armature_root", -1, {})
		bones[0].deform = false
	}
	left := len(src)
	for left > 0 {
		before := left
		for b, i in src {
			if order[i] != 0 || b.parent >= len(src) || b.parent >= 0 && order[b.parent] == 0 {
				continue
			}
			parent := b.parent >= 0 ? order[b.parent]-1 : (roots > 1 ? 0 : -1)
			order[i] = creature_add(&bones, b.name, parent, b.position, b.rotation) + 1
			left -= 1
		}
		if left == before {
			return nil, "Source skeleton has a cycle or invalid parent."
		}
	}
	return bones[:], ""
}

// Points are the editable layer. Topology stays immutable while a worker
// solves a copy of the wizard. Rebuild the export profile on structural
// edits only, after validating the entire new hierarchy.
rig_creature_replace :: proc(w: ^Rig_Wizard, kind: Creature_Kind, bones: []Rig_Bone, corrected: bool, allocator := context.allocator) -> string {
	context.allocator = allocator
	if w.character == nil || kind == .None || kind == .Auto || len(bones) < 2 || len(bones) > CREATURE_BONE_LIMIT {
		return "A creature needs 2 to 512 joints."
	}
	p := new(Rig_Profile)
	p^ = {version = 1, id = CREATURE_IDS[kind], name = CREATURE_NAMES[kind], maximum_influences = 4, bones = make([]Rig_Bone_Definition, len(bones))}
	for b, i in bones {
		if b.parent < -1 || b.parent >= i || !rig_finite(b.position) || b.name == "" || b.role != b.name || strings.contains_any(b.name, "\r\n\t\x00") {
			return "Invalid creature joint name, position or parent."
		}
		p.bones[i] = {role = b.role, name = b.name, parent = b.parent < 0 ? "" : bones[b.parent].role, required = true, deform = b.deform}
	}
	if problem := rig_profile_validate(p); problem != "" {
		return problem
	}
	if problem := rig_vmdl_bone_names_validate(bones); problem != "" {
		return problem
	}
	lo, hi, _ := creature_bounds(w.character)
	a := rig_anatomy_new()
	a.height = hi.y - lo.y
	a.symmetry_plane_x = (lo.x + hi.x)*.5
	for b in bones {
		point := Rig_Landmark{role = b.name, position = b.position, confidence = corrected ? 1 : .5, corrected = corrected}
		if !corrected && w.anatomy != nil {
			if old, ok := rig_anatomy_find(w.anatomy, b.role); ok && old.corrected && old.position == b.position {
				point = old
			}
		}
		append(&a.points, point)
	}
	append(&a.warnings, ..w.character.import_warnings)
	if kind == .Generic {
		append(&a.warnings, "Geometry branches only. Check the joint paths and add or remove bones before binding.")
	}
	w.profile, w.creature, w.creature_bones = p, kind, bones
	w.anatomy, w.rig, w.step = a, nil, .Body
	w.revision += 1
	return ""
}

rig_creature_detect :: proc(w: ^Rig_Wizard, c: ^Rig_Character, requested: Creature_Kind, allocator := context.allocator) -> string {
	context.allocator = allocator
	previous := rig_progress_enter(w.progress)
	defer rig_progress_leave(previous)
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rig_progress_stage(.Body)
	kind := requested
	bones: []Rig_Bone
	if requested == .Existing {
		problem: string
		bones, problem = creature_import_bones(c)
		if problem != "" {
			return problem
		}
	} else {
		shape, problem := creature_sample(c)
		if problem != "" {
			return problem
		}
		if kind == .Auto {
			kind = creature_classify(shape)
		}
		switch kind {
		case .None, .Auto, .Existing:
			return "Select a creature profile."
		case .Quadruped, .Winged_Humanoid, .Bird, .Dragon:
			bones = creature_vertebrate(shape, kind)
		case .Spider, .Insect:
			bones = creature_arthropod(shape, kind)
		case .Snake, .Generic:
			bones = creature_medial(shape, kind, w.creature_facing != .Auto)
			if kind == .Generic && len(bones) == 1 {
				// A round body may have no distinct protrusion. Give the
				// editor a movable handle on its widest axis, not fake limbs.
				d := shape.hi-shape.lo
				axis := d.x > d.y ? 0 : 1
				if d.z > d[axis] {
					axis = 2
				}
				point := bones[0].position
				point[axis] += point[axis] > (shape.lo[axis]+shape.hi[axis])*.5 ? -.25*d[axis] : .25*d[axis]
				root := bones[0]
				bones = make([]Rig_Bone, 2)
				bones[0] = root
				bones[1] = {name = "branch_1_1", role = "branch_1_1", parent = 0, position = point, rotation = 1, deform = true}
			}
		}
	}
	if rig_cancelled() {
		return RIG_CANCELLED
	}
	next := w^
	next.character, next.anatomy = c, nil
	if error := rig_creature_replace(&next, kind, bones, false); error != "" {
		return error
	}
	if requested == .Auto {
		append(&next.anatomy.warnings, fmt.aprintf("Detected %s. Check the front direction and joints before binding.", CREATURE_NAMES[kind]))
	}
	w^ = next
	return ""
}

@(private)
creature_edited :: proc(w: ^Rig_Wizard, extra := 0) -> []Rig_Bone {
	bones := make([]Rig_Bone, len(w.creature_bones)+extra)
	copy(bones, w.creature_bones)
	for p, i in w.anatomy.points {
		bones[i].position = p.position
	}
	return bones
}

// The name a new bone gets: the one asked for, or the next free number.
@(private = "file")
creature_bone_name :: proc(w: ^Rig_Wizard, name: string) -> (role, error: string) {
	role = strings.trim_space(name)
	if role == "" {
		for n := 1;; n += 1 {
			role = fmt.tprintf("bone_%02d", n)
			found := false
			for b in w.creature_bones {
				if strings.equal_fold(b.name, role) {
					found = true
					break
				}
			}
			if !found {
				break
			}
		}
	}
	if len(role) > 128 || strings.contains_any(role, "=\r\n\t/\\\x00") {
		return "", "Use a short bone name without slashes, equals signs or controls."
	}
	return strings.clone(role), ""
}

// Puts a new bone halfway between a bone and one of its children, which then
// hangs from it: a knee a leg lacks, one more joint in a neck.
rig_creature_insert_bone :: proc(w: ^Rig_Wizard, parent, child, name: string, allocator := context.allocator) -> (role, error: string) {
	context.allocator = allocator
	if w.creature == .None || w.anatomy == nil {
		return "", "Open a creature armature first."
	}
	above, below := rig_landmark_index(w.anatomy.points[:], parent), rig_landmark_index(w.anatomy.points[:], child)
	if above < 0 || below < 0 {
		return "", fmt.aprintf("There is no joint %s.", above < 0 ? parent : child)
	}
	if w.creature_bones[below].parent != above {
		at := w.creature_bones[below].parent
		return "", fmt.aprintf("%s does not hang from %s but from %s.", child, parent, at >= 0 ? w.creature_bones[at].name : "nothing")
	}
	if role, error = creature_bone_name(w, name); error != "" {
		return
	}
	bones := creature_edited(w, 1)
	copy(bones[below+1:], bones[below:len(bones)-1])
	for &b in bones[below+1:] {
		if b.parent >= below {
			b.parent += 1
		}
	}
	bones[below+1].parent = below
	bones[below] = {role = role, name = role, parent = above, position = (bones[above].position+bones[below+1].position)*.5, rotation = bones[above].rotation, deform = true}
	if error = rig_creature_replace(w, w.creature, bones, false); error != "" {
		return "", error
	}
	w.anatomy.points[below].corrected = true
	return role, ""
}

rig_creature_add_bone :: proc(w: ^Rig_Wizard, parent, name: string, allocator := context.allocator) -> (role, error: string) {
	context.allocator = allocator
	if w.creature == .None || w.anatomy == nil {
		return "", "Open a creature armature first."
	}
	i := rig_landmark_index(w.anatomy.points[:], parent)
	if i < 0 {
		return "", "Select a parent joint."
	}
	if role, error = creature_bone_name(w, name); error != "" {
		return
	}
	bones := creature_edited(w, 1)
	b := bones[i]
	height := w.anatomy.height
	if height < .0001 {
		lo, hi, _ := creature_bounds(w.character)
		height = max(hi.x-lo.x, hi.z-lo.z)
	}
	step := [3]f32{0, height*.08, 0}
	if b.parent >= 0 {
		d := b.position-bones[b.parent].position
		if rig_length_sq(d) > RIG_NEAR_ZERO_LENGTH_SQ {
			step = rig_normalize(d) * min(rig_length(d), height*.15)
		}
	}
	bones[len(bones)-1] = {role = role, name = role, parent = i, position = b.position+step, rotation = b.rotation, deform = true}
	if error = rig_creature_replace(w, w.creature, bones, false); error != "" {
		return "", error
	}
	w.anatomy.points[len(bones)-1].corrected = true
	return role, ""
}

rig_creature_remove_bone :: proc(w: ^Rig_Wizard, role: string, allocator := context.allocator) -> string {
	context.allocator = allocator
	if w.creature == .None || w.anatomy == nil {
		return "Open a creature armature first."
	}
	i := rig_landmark_index(w.anatomy.points[:], role)
	if i <= 0 {
		return "Choose a non-root joint."
	}
	for b in w.creature_bones {
		if b.parent == i {
			return "Remove the children of this joint first."
		}
	}
	bones := creature_edited(w)
	copy(bones[i:], bones[i+1:])
	bones = bones[:len(bones)-1]
	for &b in bones[i:] {
		if b.parent > i {
			b.parent -= 1
		}
	}
	return rig_creature_replace(w, w.creature, bones, false)
}

@(private)
creature_generate :: proc(w: ^Rig_Wizard, allocator: runtime.Allocator) -> string {
	context.allocator = allocator
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	rig_progress_stage(.Skinning)
	bones := creature_edited(w)
	weights, report, problem := creature_bind(w.character, bones)
	if rig_cancelled() {
		return RIG_CANCELLED
	}
	if problem != "" {
		return problem
	}
	rig := new(Rig_Generated)
	rig^ = {profile = w.profile, anatomy = w.anatomy, bones = bones, weights = weights, report = report}
	if e := rig_export_validate(w.character, rig, {}); e != "" {
		return e
	}
	w.rig, w.step = rig, .Validation
	w.revision += 1
	return ""
}
