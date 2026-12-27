package weapon

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:slice"
import "core:strings"

Part_Detection :: struct {
	kind:       Part_Kind,
	bone:       string,
	meshes:     []string,
	center:     Vec3,
	confidence: f32,
	reason:     string,
	manual:     bool,
}

Point_Detection :: struct {
	bone:       string,
	local:      XForm,
	model:      XForm,
	confidence: f32,
	reason:     string,
	manual:     bool,
}

Grip_Style :: enum u8 {
	Wrap,
	Cradle,
	Pump,
	Overlay,
	Handle,
}

Grip_Candidate :: struct {
	surface:    Grip_Surface,
	style:      Grip_Style,
	confidence: f32,
	reason:     string,
	manual:     bool,
}

Orientation_Guess :: struct {
	to_canonical: Quat,
	confidence:   f32,
	reason:       string,
}

orientation_needs_fix :: proc "contextless" (o: Orientation_Guess) -> bool {
	return abs(o.to_canonical.w) < 0.9999
}

Type_Guess :: struct {
	type:       Weapon_Type,
	confidence: f32,
	reason:     string,
	scores:     [Weapon_Type]f32,
}

Bone_Motion :: struct {
	bone:            int,
	max_translation: f32,
	max_rotation:    f32,
	main_direction:  Vec3,
	peak_clip:       string,
	peak_frame:      int,
}

Analyze_Options :: struct {
	rotation:        Maybe(Quat),
	scale:           Maybe(f32),
	// Why scale was forced ("" says it was set by hand).
	scale_reason:    string,
	// The weapon's length set by hand, in: the scale that gives it (scale
	// wins when both are set).
	length:          Maybe(f32),
	// The automatic scale times this (0: none), and what it fits, e.g.
	// "the Citizen's hands" (Scale_Fit.Character).
	fit:             f32,
	fit_reason:      string,
	reference_clip:  string,
	// The frame of reference_clip; -1 picks it as the automatic read would
	// (its frame when it is the automatic clip, else 0).
	reference_frame: int,
	// Set by analyze itself when it reads a melee weapon again turned end
	// for end (its rotation then holds the guess and the turn).
	head_turned:     bool,
	// Set by analyze itself for its read at the real-world size, whose type
	// a weapon sized by hand or to the character keeps.
	type_probe:      bool,
}

// The analyzer's findings, in canonical space (muzzle +X, up +Z, inches).
Weapon_Analysis :: struct {
	source:                 ^Weapon_Asset,
	reference_clip:         string,
	reference_frame:        int,
	asset:                  Weapon_Asset,
	model_to_canonical:     Quat,
	canonical_offset:       Vec3,
	scale:                  f32,
	scale_reason:           string,
	// The scale the analysis would pick by itself, and why, also when the
	// scale was set by hand (the window's Auto shows and goes back to it).
	auto_scale:             f32,
	auto_scale_reason:      string,
	root_bone:              int,
	arm_bones:              []bool,
	arm_count:              int,
	source_origin:          Vec3,
	hands_only:             bool,
	weapon_triangles:       []int,
	second_weapon_bone:     string,
	second_weapon_triangles: []int,
	weapon_bounds:          Bounds,
	profile:                Shape_Profile,
	orientation:            Orientation_Guess,
	motion:                 []Bone_Motion,
	bore_start:             Vec3,
	bore_end:               Vec3,
	bore_diameter:          f32,
	parts:                  [dynamic]Part_Detection,
	muzzle:                 Maybe(Point_Detection),
	eject:                  Maybe(Point_Detection),
	type:                   Type_Guess,
	primary:                Maybe(Grip_Candidate),
	support:                Maybe(Grip_Candidate),
	support_areas:          [dynamic]Grip_Candidate,
	animations:             [dynamic]Animation_Guess,
	assigned:               map[Animation_Role]Animation_Guess,
	variants:               map[Animation_Role][dynamic]string,
	notes:                  [dynamic]string,
	weapon_bvh:             Mesh_Bvh,
	has_weapon_bvh:         bool,
}

analysis_length :: proc "contextless" (a: ^Weapon_Analysis) -> f32 {
	return b_size(a.weapon_bounds).x
}

analysis_dual :: proc "contextless" (a: ^Weapon_Analysis) -> bool {
	return a.second_weapon_bone != ""
}

analysis_part :: proc(a: ^Weapon_Analysis, kind: Part_Kind) -> ^Part_Detection {
	for &p in a.parts {
		if p.kind == kind {
			return &p
		}
	}
	return nil
}

weapon_bvh :: proc(a: ^Weapon_Analysis) -> Mesh_Bvh {
	if !a.has_weapon_bvh {
		a.weapon_bvh = bvh_build(&a.asset.mesh, a.weapon_triangles)
		a.has_weapon_bvh = true
	}
	return a.weapon_bvh
}

is_arm_bone :: proc "contextless" (a: ^Weapon_Analysis, b: int) -> bool {
	return b >= 0 && b < len(a.arm_bones) && a.arm_bones[b]
}

@(private = "file")
ARM_STRONG := []string{"arm", "arms", "hand", "hands", "finger", "thumb", "palm", "wrist", "elbow", "forearm", "upperarm", "clavicle", "shoulder", "camera", "cam", "spine", "neck", "head", "glove", "gloves", "sleeve", "watch", "pinky"}

Part_Name :: struct {
	kind:    Part_Kind,
	aliases: []string,
	joined:  []string,
}

PART_NAMES := []Part_Name {
	{.Magazine, {"mag", "magazine", "clip", "ammo", "drum", "cartridge", "mags"}, {"magazine", "magwell"}},
	{.Charging_Handle, {"charging", "charginghandle", "ch", "cockinghandle", "cocking"}, {"charginghandle", "chargehandle", "cockinghandle"}},
	{.Slide, {"slide", "slider"}, nil},
	{.Bolt, {"bolt", "carrier", "breech", "boltcarrier"}, {"boltcarrier"}},
	{.Trigger, {"trigger", "trig"}, nil},
	{.Hammer, {"hammer", "striker"}, nil},
	{.Cylinder, {"cylinder", "cyl", "revolver_drum"}, nil},
	{.Pump, {"pump", "forend", "foreend", "slidehandle"}, nil},
	{.Foregrip, {"foregrip", "vfg", "vertgrip", "frontgrip", "handstop", "angledgrip"}, {"foregrip", "frontgrip", "verticalgrip"}},
	{.Stock, {"stock", "butt", "buttstock"}, nil},
	{.Scope, {"scope", "optic", "sight", "reddot", "holo", "acog"}, nil},
	{.Barrel, {"barrel"}, nil},
}

// "mag", "Magazine_L", "pmag2", "UZI Mag", but not "magnum" or "image".
is_magazine_name :: proc(name: string) -> bool {
	tokens := split_tokens(name)
	if has_token(tokens, "mag", "magazine", "mags", "drum") {
		return true
	}
	for t in tokens {
		i := strings.index(t, "mag")
		if i < 0 || strings.contains(t, "magnum") || strings.contains(t, "image") || strings.contains(t, "magic") {
			continue
		}
		if len(t) - 3 <= 3 {
			return true
		}
	}
	return false
}

is_arm_bone_name :: proc(name: string) -> bool {
	tokens := split_tokens(name)
	if has_token(tokens, ..ARM_STRONG) {
		return true
	}
	joined := joined_tokens(tokens)
	return strings.contains(joined, "upperarm") || strings.contains(joined, "forearm") || strings.contains(joined, "lowerarm") || (len(tokens) >= 2 && has_token(tokens, "index", "middle", "ring", "little") && has_token(tokens, "l", "r", "left", "right", "0", "1", "2", "3", "01", "02", "03"))
}

is_socket_name :: proc(name: string) -> bool {
	return has_token(split_tokens(name), "item", "prop", "socket", "attach", "attachment", "holder", "weapon", "gun", "wpn")
}

@(private = "file")
is_weapon_name :: proc(name: string) -> bool {
	tokens := split_tokens(name)
	if has_token(tokens, "weapon", "gun", "wpn", "rifle", "pistol", "shotgun", "smg", "sniper", "launcher", "revolver") || names_a_type(name) {
		return true
	}
	for p in PART_NAMES {
		if has_token(tokens, ..p.aliases) {
			return true
		}
	}
	return false
}

// The first-person arm bones of a skeleton (FindArmBones); empty when the
// "arms" have no hand or take the whole skeleton.
find_arm_bones :: proc(s: ^Skeleton, allocator := context.allocator) -> (arms: []bool, count: int) {
	arms = make([]bool, len(s.bones), allocator)
	held := make([]bool, len(s.bones), context.temp_allocator)
	for b, i in s.bones {
		parent := b.parent
		if parent >= 0 && (held[parent] || (arms[parent] && is_socket_name(s.bones[parent].name))) {
			held[i] = true
			continue
		}
		if is_arm_bone_name(b.name) || (parent >= 0 && arms[parent] && !is_weapon_name(b.name)) {
			arms[i] = true
			count += 1
		}
	}
	if count >= len(s.bones) {
		slice.zero(arms)
		return arms, 0
	}
	hand_found := false
	for i in 0 ..< len(s.bones) {
		if arms[i] && has_token(split_tokens(s.bones[i].name), "hand", "hands", "finger", "thumb", "palm", "wrist", "index", "pinky") {
			hand_found = true
			break
		}
	}
	if !hand_found {
		slice.zero(arms)
		return arms, 0
	}
	return
}

@(private = "file")
NON_WEAPON_PARTS := []string{"arm", "arms", "hand", "hands", "glove", "gloves", "sleeve", "watch", "skin", "cloth", "cloths", "character", "fpsarms", "face", "head", "eye", "eyes", "hair", "teeth", "tongue", "background", "backdrop", "floor", "ground", "shadow", "camera", "light", "lamp", "sky", "skybox", "aim", "aimbottom", "crosshair", "collision", "collider", "ucx", "ubx"}

triangle_bounds :: proc(mesh: Tri_Mesh, tris: []int) -> Bounds {
	b := BOUNDS_EMPTY
	for t in tris {
		x, y, z := triangle(mesh, t)
		b = b_add(b_add(b_add(b, x), y), z)
	}
	return b
}

centroid :: proc(mesh: Tri_Mesh, tris: []int) -> Vec3 {
	sum: Vec3
	area: f32
	for t in tris {
		a, b, c := triangle(mesh, t)
		w := length(cross(b - a, c - a)) * 0.5 + 1e-6
		sum += (a + b + c) / 3 * w
		area += w
	}
	return area > 0 ? sum / area : Vec3{}
}

@(private = "file")
Group_Key :: struct {
	part, bone: int,
}

// The weapon's triangles: arms, scenery and parts far from the weapon left out.
@(private)
weapon_triangles :: proc(asset: ^Weapon_Asset, arms: []bool, dropped: ^[dynamic]string, allocator := context.allocator) -> []int {
	mesh := asset.mesh
	excluded := make([]bool, len(mesh.part_names), context.temp_allocator)
	// "Body" is a character's body beside first-person arms, but a gun's
	// receiver in a file without them (the Grease Gun's 'Body' holds the
	// magazine, bolt and stock): it is left out only when arms are there.
	has_arms := slice.contains(arms, true)
	for name, p in mesh.part_names {
		tokens := split_tokens(name)
		if has_token(tokens, ..NON_WEAPON_PARTS) || (has_arms && has_token(tokens, "body")) {
			excluded[p] = true
		}
	}
	by_part := make(map[Group_Key][dynamic]int, 64, context.temp_allocator)
	keys := make([dynamic]Group_Key, context.temp_allocator)
	for t in 0 ..< triangle_count(mesh) {
		part := int(mesh.triangle_part[t])
		if excluded[part] {
			continue
		}
		bone := triangle_bone(mesh, t)
		if bone >= 0 && arms[bone] {
			continue
		}
		k := Group_Key{part, bone}
		if !(k in by_part) {
			by_part[k] = make([dynamic]int, context.temp_allocator)
			append(&keys, k)
		}
		append(&by_part[k], t)
	}
	for ex, p in excluded {
		if !ex {
			continue
		}
		for tp in mesh.triangle_part {
			if int(tp) == p {
				append(dropped, mesh.part_names[p])
				break
			}
		}
	}
	if len(keys) == 0 {
		return nil
	}
	bounds := make(map[Group_Key]Bounds, len(keys), context.temp_allocator)
	main := keys[0]
	for k in keys {
		bounds[k] = triangle_bounds(mesh, by_part[k][:])
		if len(by_part[k]) > len(by_part[main]) {
			main = k
		}
	}
	main_count := len(by_part[main])
	cluster := make(map[Group_Key]bool, len(keys), context.temp_allocator)
	cluster[main] = true
	cb := bounds[main]
	changed := true
	for changed {
		changed = false
		diag := length(b_size(cb))
		for k in keys {
			if k in cluster {
				continue
			}
			b := bounds[k]
			size := b_size(b)
			thinnest := min(size.x, min(size.y, size.z))
			widest := max(size.x, max(size.y, size.z))
			flat := len(by_part[k]) <= 6 && thinnest < widest * 0.02 && length(size) > diag * 1.5
			if flat {
				continue
			}
			gap := length(vmax({0, 0, 0}, vmax(cb.min - b.max, b.min - cb.max)))
			small := f32(len(by_part[k])) < f32(main_count) * 0.25
			if gap <= diag * (small ? 0.06 : 0.35) && length(size) < diag * 3 {
				cluster[k] = true
				cb = b_union(cb, b)
				changed = true
			}
		}
	}
	for k in keys {
		if k in cluster {
			continue
		}
		if k.bone >= 0 {
			append(dropped, fmt.aprintf("%s / %s", mesh.part_names[k.part], asset.skeleton.bones[k.bone].name))
		} else {
			append(dropped, mesh.part_names[k.part])
		}
	}
	out := make([dynamic]int, allocator)
	for k in keys {
		if k in cluster {
			append(&out, ..by_part[k][:])
		}
	}
	slice.sort(out[:])
	return out[:]
}

@(private)
weapon_root :: proc(asset: ^Weapon_Asset, arms: []bool, tris: []int) -> int {
	s := asset.skeleton
	counts := make(map[int]int, 32, context.temp_allocator)
	order := make([dynamic]int, context.temp_allocator)
	for t in tris {
		b := triangle_bone(asset.mesh, t)
		if b >= 0 {
			if !(b in counts) {
				append(&order, b)
			}
			counts[b] += 1
		}
	}
	if len(order) == 0 {
		return 0
	}
	dominant := order[0]
	for b in order {
		if counts[b] > counts[dominant] {
			dominant = b
		}
	}
	bone := dominant
	for s.bones[bone].parent >= 0 && !arms[s.bones[bone].parent] {
		parent := s.bones[bone].parent
		name := split_tokens(s.bones[parent].name)
		if has_token(name, "root", "scene", "armature", "rootnode") && s.bones[parent].parent < 0 && counts[parent] == 0 {
			break
		}
		bone = parent
	}
	return bone
}

@(private = "file")
measure_motion :: proc(asset: ^Weapon_Asset, arms: []bool, allocator := context.allocator) -> []Bone_Motion {
	s := asset.skeleton
	out := make([dynamic]Bone_Motion, allocator)
	for b, i in s.bones {
		if arms[i] || b.parent < 0 {
			continue
		}
		rest := b.rest
		parent_world := s.rest_world[b.parent]
		max_t, max_r: f32
		dir: Vec3
		clip_name := ""
		peak := 0
		for c in asset.clips {
			for f in 0 ..< frame_count(c) {
				local := c.frames[f * c.bones + i]
				d := local.pos - rest.pos
				t := length(d)
				r := deg(q_angle_between(local.rot, rest.rot))
				if t > max_t {
					max_t = t
					dir = t > 1e-5 ? normalize(transform_vector(parent_world, d)) : Vec3{}
					clip_name = c.name
					peak = f
				}
				if r > max_r {
					max_r = r
					if max_t < 1e-3 {
						clip_name = c.name
						peak = f
					}
				}
			}
		}
		append(&out, Bone_Motion{i, max_t, max_r, dir, clip_name, peak})
	}
	return out[:]
}

// ---- orientation ----

Orientation_Hint :: struct {
	point:  Vec3,
	side:   f32,
	weight: f32,
}

orientation_hints :: proc(asset: ^Weapon_Asset, tris: []int, allocator := context.temp_allocator) -> []Orientation_Hint {
	mesh := asset.mesh
	hints := make([dynamic]Orientation_Hint, allocator)
	by_bone := make(map[int][dynamic]int, 32, context.temp_allocator)
	bone_order := make([dynamic]int, context.temp_allocator)
	by_part := make(map[int][dynamic]int, 32, context.temp_allocator)
	part_order := make([dynamic]int, context.temp_allocator)
	for t in tris {
		b := triangle_bone(mesh, t)
		if b >= 0 {
			if !(b in by_bone) {
				by_bone[b] = make([dynamic]int, context.temp_allocator)
				append(&bone_order, b)
			}
			append(&by_bone[b], t)
		}
		p := int(mesh.triangle_part[t])
		if !(p in by_part) {
			by_part[p] = make([dynamic]int, context.temp_allocator)
			append(&part_order, p)
		}
		append(&by_part[p], t)
	}
	consider :: proc(mesh: Tri_Mesh, name: string, group: []int, hints: ^[dynamic]Orientation_Hint) {
		tokens := split_tokens(name)
		if has_token(tokens, "trigger", "trig", "triggerguard") {
			append(hints, Orientation_Hint{centroid(mesh, group), -1, 2})
		} else if has_token(tokens, "carry", "carrying", "carryhandle") {
			// On top, to carry it by; not the grip.
			append(hints, Orientation_Hint{centroid(mesh, group), 1, 1})
		} else if has_token(tokens, "grip", "handle", "pistolgrip") && !has_token(tokens, "charging", "cocking") {
			append(hints, Orientation_Hint{centroid(mesh, group), -1, 1})
		} else if has_token(tokens, "scope", "optic", "sight", "reddot", "holo", "acog", "rail") {
			append(hints, Orientation_Hint{centroid(mesh, group), 1, 1})
		}
	}
	for b in bone_order {
		consider(mesh, asset.skeleton.bones[b].name, by_bone[b][:], &hints)
	}
	for p in part_order {
		consider(mesh, mesh.part_names[p], by_part[p][:], &hints)
	}
	// A trigger bone the mesh isn't skinned to (the P90 is skinned whole to
	// one bone, its trigger bone only animates) still marks the underside by
	// where it rests; its _end tip is the same trigger.
	for b, i in asset.skeleton.bones {
		if i in by_bone {
			continue
		}
		tokens := split_tokens(b.name)
		if has_token(tokens, "trigger", "trig") && !has_token(tokens, "end") {
			append(&hints, Orientation_Hint{asset.skeleton.rest_world[i].pos, -1, 2})
		}
	}
	return hints[:]
}

// Eigenvectors of the point covariance, largest spread first (Jacobi).
principal_axes :: proc(points: []Vec3) -> (axes: [3]Vec3, spread: [3]f32) {
	mean: Vec3
	for p in points {mean += p}
	mean /= f32(len(points))
	a: [3][3]f64
	for p in points {
		d := p - mean
		v := [3]f64{f64(d.x), f64(d.y), f64(d.z)}
		for i in 0 ..< 3 {
			for j in 0 ..< 3 {
				a[i][j] += v[i] * v[j]
			}
		}
	}
	e := [3][3]f64{{1, 0, 0}, {0, 1, 0}, {0, 0, 1}}
	for _ in 0 ..< 32 {
		for p in 0 ..< 2 {
			for q in p + 1 ..< 3 {
				if abs(a[p][q]) < 1e-12 {
					continue
				}
				theta := (a[q][q] - a[p][p]) / (2 * a[p][q])
				sgn: f64 = theta > 0 ? 1 : theta < 0 ? -1 : 0
				t := sgn / (abs(theta) + math.sqrt(theta * theta + 1))
				if theta == 0 {
					t = 1
				}
				c := 1 / math.sqrt(t * t + 1)
				sn := t * c
				for k in 0 ..< 3 {
					akp, akq := a[k][p], a[k][q]
					a[k][p] = c * akp - sn * akq
					a[k][q] = sn * akp + c * akq
				}
				for k in 0 ..< 3 {
					apk, aqk := a[p][k], a[q][k]
					a[p][k] = c * apk - sn * aqk
					a[q][k] = sn * apk + c * aqk
				}
				for k in 0 ..< 3 {
					ekp, ekq := e[k][p], e[k][q]
					e[k][p] = c * ekp - sn * ekq
					e[k][q] = sn * ekp + c * ekq
				}
			}
		}
	}
	order := [3]int{0, 1, 2}
	// Stable descending by eigenvalue.
	vals := [3]f64{a[0][0], a[1][1], a[2][2]}
	for i in 0 ..< 3 {
		for j in 0 ..< 2 - i {
			if vals[order[j]] < vals[order[j + 1]] {
				order[j], order[j + 1] = order[j + 1], order[j]
			}
		}
	}
	for k, i in order {
		axes[i] = normalize(Vec3{f32(e[0][k]), f32(e[1][k]), f32(e[2][k])})
		spread[i] = f32(math.sqrt(max(0, vals[k]) / f64(len(points))))
	}
	return
}

@(private = "file")
describe_axis :: proc(v: Vec3) -> string {
	a := vabs(v)
	if a.x > 0.999 {return v.x > 0 ? "+X" : "-X"}
	if a.y > 0.999 {return v.y > 0 ? "+Y" : "-Y"}
	if a.z > 0.999 {return v.z > 0 ? "+Z" : "-Z"}
	return fmt.tprintf("(%.2f, %.2f, %.2f)", v.x, v.y, v.z)
}

guess_orientation :: proc(mesh: Tri_Mesh, tris: []int, bounds: Bounds, hints: []Orientation_Hint, keep_slant := false, allocator := context.allocator) -> Orientation_Guess {
	points := make([dynamic]Vec3, 0, len(tris) * 4, context.temp_allocator)
	for t in tris {
		a, b, c := triangle(mesh, t)
		append(&points, a, b, c, (a + b + c) / 3)
	}
	if len(points) < 4 {
		return {QUAT_IDENTITY, 0.1, "not enough geometry"}
	}
	axes, _ := principal_axes(points[:])
	snap :: proc(v: Vec3) -> Vec3 {
		a := vabs(v)
		axis: Vec3
		if a.x >= a.y && a.x >= a.z {
			axis = {sign(v.x), 0, 0}
		} else if a.y >= a.z {
			axis = {0, sign(v.y), 0}
		} else {
			axis = {0, 0, sign(v.z)}
		}
		return dot(axis, v) > math.cos(rad(35)) ? axis : v
	}
	// How thick the shape is across an axis: its extent along two
	// directions square to it.
	thickness :: proc(points: []Vec3, f, hint: Vec3) -> f32 {
		u := normalize(hint - f * dot(hint, f))
		s := cross(f, u)
		u_lo, u_hi, s_lo, s_hi := F32_MAX, -F32_MAX, F32_MAX, -F32_MAX
		for p in points {
			u_lo, u_hi = min(u_lo, dot(p, u)), max(u_hi, dot(p, u))
			s_lo, s_hi = min(s_lo, dot(p, s)), max(s_hi, dot(p, s))
		}
		return (u_hi - u_lo) + (s_hi - s_lo)
	}
	// A grip, a stock drop or a scope skews a gun's main axis off its
	// barrel (the Sniper's by 14°), so it snaps to the file's nearest axis
	// within 35°. A weapon alone in its file (keep_slant: no arms to turn it
	// by) laid at a slant keeps its own axis when it is more than twice as
	// thick across the snapped axis as across its own: the RPG7, 22° up
	// from X, had its muzzle 17 in above the grip and the left hand 10 in
	// short. (A viewmodel's pose may slant its weapon too, remington's by
	// 13°, but its arms turn it.)
	forward := snap(axes[0])
	if keep_slant && forward != axes[0] && thickness(points[:], axes[0], axes[1]) * 2 < thickness(points[:], forward, axes[1]) {
		forward = axes[0]
	}
	up_axis := snap(normalize(axes[1] - forward * dot(axes[1], forward)))
	up_axis = normalize(up_axis - forward * dot(up_axis, forward))
	along :: #force_inline proc(p, f: Vec3) -> f32 {return dot(p, f)}
	extent :: proc(points: []Vec3, axis: Vec3) -> f32 {
		lo, hi := F32_MAX, -F32_MAX
		for p in points {
			lo, hi = min(lo, dot(p, axis)), max(hi, dot(p, axis))
		}
		return hi - lo
	}
	// A weapon is taller than it is wide. Where its points lie thickest says
	// otherwise when a dense part sits to its side: a revolver with its
	// cylinder swung out was read lying down.
	if across := cross(up_axis, forward); extent(points[:], across) > extent(points[:], up_axis) * 1.5 {
		up_axis = across
	}
	lo, hi := F32_MAX, -F32_MAX
	up_lo, up_hi := F32_MAX, -F32_MAX
	for p in points {
		lo = min(lo, dot(p, forward))
		hi = max(hi, dot(p, forward))
		up_lo = min(up_lo, dot(p, up_axis))
		up_hi = max(up_hi, dot(p, up_axis))
	}
	len_f := max(1e-4, hi - lo)
	side := cross(up_axis, forward)
	width_extent := max(1e-4, up_hi - up_lo)
	if len_f < width_extent * 1.25 {
		return compact_orientation(points[:], hints, allocator)
	}
	spread :: proc(points: []Vec3, forward, up_axis, side: Vec3, lo, len_f: f32, low: bool) -> f32 {
		min_u, max_u := F32_MAX, -F32_MAX
		min_s, max_s := F32_MAX, -F32_MAX
		any := false
		for p in points {
			u := (dot(p, forward) - lo) / len_f
			if low ? u < 0.12 : u > 0.88 {
				any = true
				min_u = min(min_u, dot(p, up_axis))
				max_u = max(max_u, dot(p, up_axis))
				min_s = min(min_s, dot(p, side))
				max_s = max(max_s, dot(p, side))
			}
		}
		return any ? (max_u - min_u) + (max_s - min_s) : 0
	}
	low_end := spread(points[:], forward, up_axis, side, lo, len_f, true)
	high_end := spread(points[:], forward, up_axis, side, lo, len_f, false)
	forward_sign: f32 = high_end <= low_end ? 1 : -1
	end_confidence := abs(high_end - low_end) / max(1e-3, max(high_end, low_end))
	up_min := up_lo
	up_len := max(1e-3, up_hi - up_lo)
	coverage :: proc(points: []Vec3, forward, up_axis: Vec3, lo, len_f, up_min, up_len: f32, top: bool) -> f32 {
		bins: bit_set[0 ..< 128]
		for p in points {
			u := (dot(p, up_axis) - up_min) / up_len
			if top ? u > 0.7 : u < 0.3 {
				bin := int((dot(p, forward) - lo) / len_f * 40)
				bins += {clamp(bin, 0, 127)}
			}
		}
		return f32(card(bins)) / 41
	}
	vote := (coverage(points[:], forward, up_axis, lo, len_f, up_min, up_len, true) - coverage(points[:], forward, up_axis, lo, len_f, up_min, up_len, false)) * 1.5
	if len(hints) > 0 {
		front := make([dynamic]f32, context.temp_allocator)
		for p in points {
			u := (dot(p, forward) - lo) / len_f
			if forward_sign > 0 ? u > 0.9 : u < 0.1 {
				append(&front, dot(p, up_axis))
			}
		}
		slice.sort(front[:])
		bore_up := len(front) > 0 ? front[len(front) / 2] : up_min + up_len * 0.5
		for h in hints {
			d := dot(h.point, up_axis) - bore_up
			if abs(d) < up_len * 0.03 {
				continue
			}
			vote += sign(d) * h.side * h.weight
		}
	}
	up_sign: f32 = vote >= 0 ? 1 : -1
	up_conf := clamp(abs(vote) / 2, 0, 1)
	f := forward * forward_sign
	u2 := up_axis * up_sign
	from := from_axes(f, cross(u2, f))
	to_canonical := q_normalize(conj(from))
	confidence := clamp(0.35 + end_confidence * 0.4 + up_conf * 0.6, 0, 1)
	// A shape three times longer than it is wide leaves no doubt about its
	// long axis, only about the ends and the top: below the trust line the
	// weapon stays as the file has it, so a sword standing up (the Katana)
	// measured 3.4 in across its blade. Turn it lying along X.
	if len_f >= width_extent * 3 {
		confidence = max(confidence, 0.5)
	}
	return {to_canonical, confidence, fmt.aprintf("forward %s, up %s", describe_axis(f), describe_axis(u2), allocator = allocator)}
}

@(private = "file")
compact_orientation :: proc(points: []Vec3, hints: []Orientation_Hint, allocator := context.allocator) -> Orientation_Guess {
	min_z, max_z := F32_MAX, -F32_MAX
	for p in points {
		min_z = min(min_z, p.z)
		max_z = max(max_z, p.z)
	}
	height := max(1e-4, max_z - min_z)
	low := make([dynamic]Vec3, context.temp_allocator)
	for p in points {
		if p.z < min_z + height * 0.3 {
			append(&low, p)
		}
	}
	best := UNIT_X
	best_score := -F32_MAX
	scores := make([dynamic]f32, context.temp_allocator)
	for f in ([]Vec3{UNIT_X, -UNIT_X, UNIT_Y, -UNIT_Y}) {
		lo, hi := F32_MAX, -F32_MAX
		for p in points {
			lo = min(lo, dot(p, f))
			hi = max(hi, dot(p, f))
		}
		len_f := max(1e-4, hi - lo)
		grip_rear: f32
		if len(low) > 0 {
			sum: f32
			for p in low {sum += dot(p, f)}
			grip_rear = 0.5 - (sum / f32(len(low)) - lo) / len_f
		}
		side := cross(UNIT_Z, f)
		slice_spread :: proc(points: []Vec3, f, side: Vec3, lo, len_f: f32, rear: bool) -> f32 {
			min_z, max_z := F32_MAX, -F32_MAX
			min_s, max_s := F32_MAX, -F32_MAX
			any := false
			for p in points {
				u := (dot(p, f) - lo) / len_f
				if rear ? u < 0.2 : u > 0.8 {
					any = true
					min_z = min(min_z, p.z)
					max_z = max(max_z, p.z)
					min_s = min(min_s, dot(p, side))
					max_s = max(max_s, dot(p, side))
				}
			}
			return any ? (max_z - min_z) + (max_s - min_s) : 0
		}
		rear := slice_spread(points, f, side, lo, len_f, true)
		front := slice_spread(points, f, side, lo, len_f, false)
		thin_front := (rear - front) / max(1e-3, max(rear, front))
		score := grip_rear * 2 + thin_front
		for h in hints {
			if h.side < 0 {
				score += (0.5 - (dot(h.point, f) - lo) / len_f) * h.weight
			}
		}
		append(&scores, score)
		if score > best_score {
			best_score = score
			best = f
		}
	}
	slice.sort(scores[:])
	second := scores[len(scores) - 2]
	from := from_axes(best, cross(UNIT_Z, best))
	confidence := clamp(0.45 + (best_score - second) * 0.8, 0.3, 0.9)
	return {q_normalize(conj(from)), confidence, fmt.aprintf("compact shape; forward %s from grip and muzzle, up +Z", describe_axis(best), allocator = allocator)}
}

@(private = "file")
rotated_length :: proc(mesh: Tri_Mesh, tris: []int, rotation: Quat) -> f32 {
	lo, hi := F32_MAX, -F32_MAX
	for t in tris {
		for k in 0 ..< 3 {
			x := rotate(rotation, mesh.positions[mesh.indices[t * 3 + k]]).x
			lo = min(lo, x)
			hi = max(hi, x)
		}
	}
	return hi > lo ? hi - lo : 0
}

@(private = "file")
CLEAN_SCALES := []f32{1, 0.1, 0.01, 0.001, 10, 100, 1 / 2.54, 2.54, 0.254, 0.0254, 39.3701, 0.393701, 0.0393701, 0.00393701}

HUMAN_FOREARM :: f32(10.2)

// Elbow-to-wrist length of the file's arms, file units; false without arms.
forearm_length :: proc(s: ^Skeleton, arms: []bool, arm_count: int) -> (f32, bool) {
	if arm_count == 0 {
		return 0, false
	}
	best: f32
	found := false
	rest := s.rest_world
	for side in ([]Side{.Right, .Left}) {
		rig, ok := hand_rig_build(s, side, context.temp_allocator)
		if !ok || !arms[rig.hand] {
			continue
		}
		elbow := -1
		farthest: f32
		steps := 0
		for p := s.bones[rig.hand].parent; p >= 0 && steps < 4; p, steps = s.bones[p].parent, steps + 1 {
			tokens := split_tokens(s.bones[p].name)
			j := joined_tokens(tokens)
			if !has_token(tokens, "forearm", "fore", "elbow", "lowerarm") && !strings.contains(j, "lowerarm") && !strings.contains(j, "forearm") && !strings.contains(j, "armlower") {
				continue
			}
			d := distance(rest[rig.hand].pos, rest[p].pos)
			if d > farthest {
				farthest = d
				elbow = p
			}
		}
		if elbow < 0 {
			elbow = s.bones[rig.hand].parent
		}
		if elbow < 0 {
			continue
		}
		l := distance(rest[rig.hand].pos, rest[elbow].pos)
		if l > 1e-3 && (!found || l > best) {
			best = l
			found = true
		}
	}
	return best, found
}

// A uniform scale that gives the weapon a believable length; unit mix-ups
// win over arbitrary factors (WeaponAnalyzer.GuessScale).
guess_scale :: proc(length_in: f32, name_type: Maybe(Weapon_Type), allocator := context.allocator) -> (f32, string) {
	if !(length_in > 1e-4) {
		return 1, "no measurable length"
	}
	lo, hi: f32 = 5, 60
	if t, ok := name_type.?; ok {
		lo, hi = type_typical_length(t)
	}
	if length_in >= lo * 0.6 && length_in <= hi * 1.5 {
		return 1, "size looks right"
	}
	mid := math.sqrt(lo * hi)
	best: f32
	best_key := F32_MAX
	found := false
	for s in CLEAN_SCALES {
		if length_in * s >= lo * 0.75 && length_in * s <= hi * 1.3 {
			key := abs(math.ln(length_in * s / mid))
			if key < best_key {
				best_key = key
				best = s
				found = true
			}
		}
	}
	if found {
		return best, fmt.aprintf("%s in long before, %s in after (unit mix-up)", num1(length_in), num1(length_in * best), allocator = allocator)
	}
	factor := mid / length_in
	label := "weapon"
	if t, ok := name_type.?; ok {
		label = strings.to_lower(weapon_type_label(t), context.temp_allocator)
	}
	return factor, fmt.aprintf("%s in long; rescaled to a typical %s length", num1(length_in), label, allocator = allocator)
}

// C#'s "0.#" format.
num1 :: proc(v: f32) -> string {
	return trim_number(fmt.tprintf("%.1f", v))
}

num2 :: proc(v: f32) -> string {
	return trim_number(fmt.tprintf("%.2f", v))
}

num4 :: proc(v: f32) -> string {
	return trim_number(fmt.tprintf("%.4f", v))
}

trim_number :: proc(s: string) -> string {
	if !strings.contains(s, ".") {
		return s
	}
	out := strings.trim_right(s, "0")
	out = strings.trim_right(out, ".")
	if out == "-0" {
		return "0"
	}
	return out
}

@(private = "file")
drop_spare_magazines :: proc(asset: ^Weapon_Asset, tris: []int, dropped: ^[dynamic]string, allocator := context.allocator) -> []int {
	mesh := asset.mesh
	groups := make(map[int][dynamic]int, 8, context.temp_allocator)
	order := make([dynamic]int, context.temp_allocator)
	body := make([dynamic]int, context.temp_allocator)
	for t in tris {
		bone := triangle_bone(mesh, t)
		if bone >= 0 && is_magazine_name(asset.skeleton.bones[bone].name) {
			if !(bone in groups) {
				groups[bone] = make([dynamic]int, context.temp_allocator)
				append(&order, bone)
			}
			append(&groups[bone], t)
		} else {
			append(&body, t)
		}
	}
	if len(order) < 2 || len(body) == 0 {
		return tris
	}
	m := mesh
	bvh := bvh_build(&m, body[:], context.temp_allocator)
	gaps := make(map[int]f32, len(order), context.temp_allocator)
	best_gap := F32_MAX
	for b in order {
		g := groups[b]
		gap := F32_MAX
		step := max(1, len(g) / 200)
		for i := 0; i < len(g); i += step {
			x, _, _ := triangle(mesh, g[i])
			if c, ok := bvh_closest(bvh, x, gap); ok {
				gap = min(gap, c.inside ? 0 : c.distance)
			}
		}
		gaps[b] = gap
		best_gap = min(best_gap, gap)
	}
	size := length(b_size(triangle_bounds(mesh, body[:])))
	spares := make([dynamic]int, context.temp_allocator)
	for b in order {
		if gaps[b] > best_gap + size * 0.01 {
			append(&spares, b)
		}
	}
	if len(spares) == 0 || len(spares) == len(order) {
		return tris
	}
	for s in spares {
		append(dropped, fmt.aprintf("%s (spare magazine)", asset.skeleton.bones[s].name))
	}
	out := make([dynamic]int, allocator)
	for t in tris {
		if !slice.contains(spares[:], triangle_bone(mesh, t)) {
			append(&out, t)
		}
	}
	return out[:]
}

// The clip frame showing the weapon assembled: idle frame 0 preferred, else
// where named magazines sit closest to the rest of the weapon.
reference_pose :: proc(asset: ^Weapon_Asset, preferred := "", preferred_frame := -1) -> (clip: ^Clip, f: int) {
	if len(asset.clips) == 0 {
		return nil, 0
	}
	if preferred != "" {
		if c := find_clip(asset, preferred); c != nil {
			if preferred_frame >= 0 {
				return c, clamp(preferred_frame, 0, max(frame_count(c^) - 1, 0))
			}
			// A setup that names only the clip (the library's): the frame the
			// automatic read picks in it, so the weapon is read in the same
			// pose as when the setup was made.
			if auto, auto_frame := reference_pose(asset); auto == c {
				return c, auto_frame
			}
			return c, 0
		}
	}
	Guessed :: struct {
		clip:  ^Clip,
		guess: Animation_Guess,
	}
	guesses := make([dynamic]Guessed, context.temp_allocator)
	for &c in asset.clips {
		if !strings.has_suffix(c.name, " start pose") {
			append(&guesses, Guessed{&c, classify_animation(c.name, allocator = context.temp_allocator)})
		}
	}
	for &c in asset.clips {
		if c.looping && classify_animation(c.name, allocator = context.temp_allocator).role == .Unknown {
			append(&guesses, Guessed{&c, {c.name, .Idle, 0.3, "a rest", .Any}})
		}
	}
	Candidate :: struct {
		clip:  ^Clip,
		frame: int,
	}
	candidates := make([dynamic]Candidate, context.temp_allocator)
	add :: proc(guesses: []Guessed, role: Animation_Role, last: bool, candidates: ^[dynamic]Candidate) {
		group := make([dynamic]Guessed, context.temp_allocator)
		for g in guesses {
			if g.guess.role == role {
				append(&group, g)
			}
		}
		slice.stable_sort_by(group[:], proc(a, b: Guessed) -> bool {return a.guess.confidence > b.guess.confidence})
		for g in group {
			append(candidates, Candidate{g.clip, last ? frame_count(g.clip^) - 1 : 0})
		}
	}
	add(guesses[:], .Idle, false, &candidates)
	add(guesses[:], .Reload, true, &candidates)
	add(guesses[:], .Empty_Reload, true, &candidates)
	add(guesses[:], .Tactical_Reload, true, &candidates)
	add(guesses[:], .Fire, false, &candidates)
	add(guesses[:], .Draw, true, &candidates)
	append(&candidates, Candidate{&asset.clips[0], 0})
	mag_bones := make([]bool, len(asset.skeleton.bones), context.temp_allocator)
	any_mag := false
	for b, i in asset.skeleton.bones {
		if is_magazine_name(b.name) {
			mag_bones[i] = true
			any_mag = true
		}
	}
	if !any_mag {
		return candidates[0].clip, candidates[0].frame
	}
	arms, _ := find_arm_bones(&asset.skeleton, context.temp_allocator)
	best := candidates[0]
	best_gap := F32_MAX
	seen := make([dynamic]Candidate, context.temp_allocator)
	for cand in candidates {
		if slice.contains(seen[:], cand) {
			continue
		}
		append(&seen, cand)
		posed := asset_with_reference_pose(asset, cand.clip, cand.frame, context.temp_allocator)
		mesh := posed.mesh
		body := make([dynamic]int, context.temp_allocator)
		mags := make(map[int][dynamic]int, 4, context.temp_allocator)
		for t in 0 ..< triangle_count(mesh) {
			bone := triangle_bone(mesh, t)
			if bone < 0 || arms[bone] {
				continue
			}
			if mag_bones[bone] {
				if !(bone in mags) {
					mags[bone] = make([dynamic]int, context.temp_allocator)
				}
				append(&mags[bone], t)
			} else {
				append(&body, t)
			}
		}
		if len(mags) == 0 || len(body) == 0 {
			return candidates[0].clip, candidates[0].frame
		}
		bvh := bvh_build(&posed.mesh, body[:], context.temp_allocator)
		gap := F32_MAX
		for _, tris in mags {
			step := max(1, len(tris) / 150)
			for i := 0; i < len(tris); i += step {
				x, _, _ := triangle(mesh, tris[i])
				if c, ok := bvh_closest(bvh, x, gap); ok {
					gap = min(gap, c.inside ? 0 : c.distance)
				}
			}
		}
		if gap < best_gap - 1e-3 {
			best_gap = gap
			best = cand
		}
		if best_gap <= 0.01 {
			break
		}
	}
	return best.clip, best.frame
}

// toolgun's extension of the library: a file with its own first-person
// arms says which way the weapon points (away from the shoulders, towards
// the hands) and which way is up (across the reach from the right shoulder
// to the left). The shape's guess alone holds some files upside down,
// rolled 90 degrees or facing back; such a guess is turned to agree, only
// about and along the weapon's long axis.
arms_orientation :: proc(s: ^Skeleton, arms: []bool, rotation: Quat) -> (fixed: Quat, changed: bool) {
	r, has_r := hand_rig_build(s, .Right, context.temp_allocator)
	l, has_l := hand_rig_build(s, .Left, context.temp_allocator)
	if !has_r || !has_l || r.upper_arm < 0 || l.upper_arm < 0 || r.hand >= len(arms) || l.hand >= len(arms) || !arms[r.hand] || !arms[l.hand] {
		return rotation, false
	}
	w := s.rest_world
	left := w[l.upper_arm].pos - w[r.upper_arm].pos
	reach := (w[r.hand].pos + w[l.hand].pos) * 0.5 - (w[r.upper_arm].pos + w[l.upper_arm].pos) * 0.5
	if length(left) < 1e-4 || length(reach) < 1e-4 {
		return rotation, false
	}
	left = normalize(left)
	forward := reach - left * dot(reach, left)
	if length(forward) < 1e-4 {
		return rotation, false
	}
	forward = normalize(forward)
	up := cross(forward, left)
	back := conj(rotation)
	f := rotate(back, UNIT_X)
	u := rotate(back, UNIT_Z)
	if dot(f, forward) < -0.3 {
		f = -f
		changed = true
	}
	side := cross(u, f)
	best, best_dot := u, dot(u, up)
	for c in ([3]Vec3{-u, side, -side}) {
		if d := dot(c, up); d > best_dot {
			best, best_dot = c, d
		}
	}
	if best != u && dot(u, up) < 0.4 && best_dot > 0.6 {
		u = best
		changed = true
	}
	if !changed {
		return rotation, false
	}
	return q_normalize(conj(from_axes(f, cross(u, f)))), true
}

// Inspects a weapon: separates it from any arms, brings it into canonical
// space, measures parts and motion, classifies it and its clips and finds
// its grips (WeaponAnalyzer.Analyze).
analyze :: proc(source_in: ^Weapon_Asset, options: Analyze_Options = {}, allocator := context.allocator) -> ^Weapon_Analysis {
	context.allocator = allocator
	loaded := source_in
	source := source_in^
	reference, reference_frame := reference_pose(source_in, options.reference_clip, options.reference_frame)
	origin: Vec3
	if reference != nil {
		bind_arms, _ := find_arm_bones(&loaded.skeleton, context.temp_allocator)
		bind_dropped := make([dynamic]string, context.temp_allocator)
		bind_tris := weapon_triangles(loaded, bind_arms, &bind_dropped, context.temp_allocator)
		bind_root := len(bind_tris) > 0 ? weapon_root(loaded, bind_arms, bind_tris) : 0
		posed := asset_with_reference_pose(loaded, reference, reference_frame)
		back := compose(loaded.skeleton.rest_world[bind_root], inverse(posed.skeleton.rest_world[bind_root]))
		source = asset_moved(&posed, back)
		origin = transform_point(back, origin)
	}
	source_arms, source_arm_count := find_arm_bones(&source.skeleton)
	dropped := make([dynamic]string)
	source_tris := weapon_triangles(&source, source_arms, &dropped)
	hands_only := len(source_tris) == 0 && source_arm_count > 0
	if len(source_tris) == 0 {
		source_tris = make([]int, triangle_count(source.mesh))
		for i in 0 ..< len(source_tris) {
			source_tris[i] = i
		}
	}
	source_tris = drop_spare_magazines(&source, source_tris, &dropped)
	dual: Dual_Pair
	has_dual := false
	if !hands_only {
		dual, has_dual = find_dual_weapons(&source, source_arms, source_tris)
	}
	second_tris: []int
	if has_dual {
		second_tris = dual.left_triangles
		kept := make([dynamic]int)
		for t in source_tris {
			if !slice.contains(second_tris, t) {
				append(&kept, t)
			}
		}
		source_tris = kept[:]
	}
	source_bounds := triangle_bounds(source.mesh, source_tris)
	orientation := guess_orientation(source.mesh, source_tris, source_bounds, orientation_hints(&source, source_tris), keep_slant = source_arm_count == 0)
	rotation, has_rotation := options.rotation.?
	if !has_rotation {
		rotation = orientation.confidence >= 0.45 ? orientation.to_canonical : QUAT_IDENTITY
	}
	turned_by_arms := false
	if !has_rotation && source_arm_count > 0 {
		rotation, turned_by_arms = arms_orientation(&source.skeleton, source_arms, rotation)
	}
	rot_length := rotated_length(source.mesh, source_tris, rotation)
	auto_scale, auto_reason := guess_scale(rot_length, type_from_names(&source))
	if forearm, ok := forearm_length(&source.skeleton, source_arms, source_arm_count); ok && (forearm * auto_scale < 7 || forearm * auto_scale > 15) {
		auto_scale = HUMAN_FOREARM / forearm
		auto_reason = fmt.aprintf("sized by its first-person arms (forearm %s units)", num2(forearm))
	}
	real_scale := auto_scale
	if options.fit > 0 && abs(options.fit - 1) > 1e-3 {
		auto_scale *= options.fit
		auto_reason = fmt.aprintf("%s, times %s to fit %s", auto_reason, num2(options.fit), options.fit_reason)
	}
	scale, scale_reason := auto_scale, auto_reason
	if forced, ok := options.scale.?; ok && forced > 1e-6 {
		scale, scale_reason = forced, options.scale_reason != "" ? options.scale_reason : "set by hand"
	} else if l, has_length := options.length.?; has_length && l > 1e-3 && rot_length > 1e-6 {
		scale, scale_reason = l / rot_length, fmt.aprintf("set by hand to %s in long", num1(l))
	}
	asset: Weapon_Asset
	if abs(scale - 1) < 1e-6 && abs(rotation.w) > 0.99999 {
		asset = source
	} else {
		asset = asset_transformed(&source, rotation, scale)
	}
	origin = rotate(rotation, origin) * scale
	centre := b_center(triangle_bounds(asset.mesh, source_tris))
	if length(centre) > 1e-3 {
		asset = asset_moved(&asset, {-centre, QUAT_IDENTITY})
	}
	arms, arm_count := find_arm_bones(&asset.skeleton)
	bounds := triangle_bounds(asset.mesh, source_tris)
	a := new(Weapon_Analysis)
	a^ = {
		source             = loaded,
		asset              = asset,
		model_to_canonical = rotation,
		canonical_offset   = -centre,
		scale              = scale,
		scale_reason       = scale_reason,
		auto_scale         = auto_scale,
		auto_scale_reason  = auto_reason,
		arm_bones          = arms,
		arm_count          = arm_count,
		hands_only         = hands_only,
		source_origin      = origin - centre,
		weapon_triangles   = source_tris,
		second_weapon_triangles = second_tris,
		weapon_bounds      = bounds,
		orientation        = orientation,
		parts              = make([dynamic]Part_Detection),
		support_areas      = make([dynamic]Grip_Candidate),
		animations         = make([dynamic]Animation_Guess),
		assigned           = make(map[Animation_Role]Animation_Guess),
		variants           = make(map[Animation_Role][dynamic]string),
		notes              = make([dynamic]string),
	}
	if reference != nil {
		a.reference_clip = reference.name
		a.reference_frame = reference_frame
	}
	if has_dual {
		a.second_weapon_bone = source.skeleton.bones[dual.left].name
	}
	a.root_bone = weapon_root(&a.asset, arms, source_tris)
	a.motion = measure_motion(&a.asset, arms)
	a.profile = profile_build(a.asset.mesh, source_tris)
	a.bore_start, a.bore_end, a.bore_diameter = find_bore(a.profile, bounds)
	if arm_count > 0 {
		append(&a.notes, fmt.aprintf("First-person arms found (%d bones); they are excluded from the weapon.", arm_count))
	}
	for d in dropped {
		append(&a.notes, fmt.aprintf("Ignored '%s' (not part of the weapon).", d))
	}
	if _, forced := options.rotation.?; orientation_needs_fix(orientation) && (!forced || options.head_turned) && orientation.confidence >= 0.45 {
		append(&a.notes, fmt.aprintf("Weapon was turned to face forward (%s).", orientation.reason))
	}
	if options.head_turned {
		append(&a.notes, "Weapon was turned end for end so its head or blade points forward, as a gun's muzzle does.")
	}
	if turned_by_arms {
		append(&a.notes, "Weapon was turned to agree with its first-person arms: it points away from the shoulders, with its top on the arms' up side.")
	}
	if abs(scale - 1) > 1e-3 {
		append(&a.notes, fmt.aprintf("Weapon scaled by %s (%s).", num4(scale), scale_reason))
	}
	detect_parts(a)
	a.type = classify_weapon(a)
	// The type is the shape's at its real size: the Grease Gun made 1.3 times
	// bigger by hand (32 in) stays an SMG rather than becoming a rifle.
	if abs(scale / real_scale - 1) > 1e-3 && !options.type_probe {
		probe := options
		probe.scale, probe.scale_reason, probe.length, probe.fit, probe.type_probe = real_scale, "", nil, 0, true
		a.type = analyze(source_in, probe, context.temp_allocator).type
		a.type.reason = strings.clone(a.type.reason)
	}
	a.muzzle = detect_muzzle(a)
	a.eject = detect_eject(a)
	classify_animations(a)
	find_grips(a)
	// A melee weapon faces its head or blade, as a gun faces its muzzle: the
	// orientation guess points the thinner end forward, which is a hammer's
	// or a machete's handle, and the hold then bent the Sledgehammer's left
	// wrist 115° round its handle (the Katana, blade forward: 34°).
	if analysis_bladed(a) && !has_rotation && !options.head_turned {
		if p, ok := a.primary.?; ok && p.surface.axis.x < -0.5 {
			again := options
			again.rotation = q_normalize(q_mul(axis_angle(UNIT_Z, math.PI), rotation))
			again.head_turned = true
			return analyze(source_in, again, allocator)
		}
	}
	return a
}

@(private = "file")
find_bore :: proc(p: Shape_Profile, bounds: Bounds) -> (start, end: Vec3, diameter: f32) {
	last := p.count - 1
	for last > 0 && !p_has(p, last) {
		last -= 1
	}
	n := max(1, int(f32(p.count) * 0.1))
	zs := make([dynamic]f32, context.temp_allocator)
	ys := make([dynamic]f32, context.temp_allocator)
	ds := make([dynamic]f32, context.temp_allocator)
	for i := last; i >= max(0, last - n); i -= 1 {
		if !p_has(p, i) {
			continue
		}
		append(&zs, (p.top[i] + p.bottom[i]) * 0.5)
		append(&ys, (p.left[i] + p.right[i]) * 0.5)
		append(&ds, min(p_height(p, i), p_width(p, i)))
	}
	median :: proc(v: []f32) -> f32 {
		slice.sort(v)
		return v[len(v) / 2]
	}
	z := len(zs) > 0 ? median(zs[:]) : b_center(bounds).z
	y := len(ys) > 0 ? median(ys[:]) : b_center(bounds).y
	d := len(ds) > 0 ? median(ds[:]) : min(b_size(bounds).y, b_size(bounds).z) * 0.3
	return {bounds.min.x, y, z}, {bounds.max.x, y, z}, d
}

@(private = "file")
part_center :: proc(a: ^Weapon_Analysis, bone: int) -> (Vec3, bool) {
	tris := make([dynamic]int, context.temp_allocator)
	for t in a.weapon_triangles {
		if triangle_bone(a.asset.mesh, t) == bone {
			append(&tris, t)
		}
	}
	if len(tris) == 0 {
		return {}, false
	}
	return centroid(a.asset.mesh, tris[:]), true
}

@(private = "file")
motion_agrees :: proc(kind: Part_Kind, m: Bone_Motion) -> f32 {
	along_x := abs(m.main_direction.x)
	#partial switch kind {
	case .Magazine:
		return m.max_translation > 2 ? 1 : m.max_translation > 0.5 ? 0.5 : 0
	case .Slide, .Bolt, .Charging_Handle, .Pump:
		return m.max_translation > 0.3 && along_x > 0.7 ? 1 : m.max_translation > 0.1 ? 0.5 : 0
	case .Trigger:
		return m.max_rotation > 3 || (m.max_translation > 0.02 && m.max_translation < 0.5) ? 1 : 0
	case .Hammer:
		return m.max_rotation > 10 ? 1 : 0
	case .Cylinder:
		return m.max_rotation > 20 ? 1 : 0
	}
	return 0.5
}

@(private = "file")
guess_from_motion :: proc(m: Bone_Motion, center: Vec3, bore: f32, a: ^Weapon_Analysis) -> (kind: Part_Kind, conf: f32, reason: string, ok: bool) {
	along_x := abs(m.main_direction.x)
	below := center.z < bore - a.bore_diameter
	clip := strings.to_lower(m.peak_clip, context.temp_allocator)
	if m.max_translation > 3 && below && strings.contains(clip, "reload") {
		return .Magazine, 0.7, fmt.aprintf("leaves the weapon during '%s'", m.peak_clip), true
	}
	if m.max_translation > 3 && below {
		return .Magazine, 0.5, "moves far below the bore", true
	}
	length := analysis_length(a)
	if m.max_translation > 0.3 && m.max_translation < 4 && along_x > 0.8 && !below {
		slide_like := triangle_count(a.asset.mesh) > 0 && length < 13
		return slide_like ? .Slide : .Bolt, 0.55, "slides back along the barrel", true
	}
	trigger_x := a.weapon_bounds.min.x + length * 0.4
	if p := analysis_part(a, .Trigger); p != nil {
		trigger_x = p.center.x
	}
	if m.max_translation > 0.5 && along_x > 0.8 && below && length > 20 && center.x > trigger_x + 3 {
		return .Pump, 0.45, "slides along under the barrel", true
	}
	if m.max_rotation > 25 && length < 16 && abs(center.y - a.bore_start.y) < a.bore_diameter * 2 && m.max_translation < 0.2 && center.z > bore - a.bore_diameter * 2 {
		return .Cylinder, 0.4, "rotates around the bore axis", true
	}
	if m.max_rotation > 3 && m.max_rotation < 40 && below && m.max_translation < 0.3 {
		return .Trigger, 0.4, "pivots below the receiver", true
	}
	return
}

@(private = "file")
detect_parts :: proc(a: ^Weapon_Analysis) {
	s := a.asset.skeleton
	mesh := a.asset.mesh
	bore := a.bore_start.z
	candidates := make([dynamic]Part_Detection, context.temp_allocator)
	for m in a.motion {
		name := s.bones[m.bone].name
		tokens := split_tokens(name)
		joined := joined_tokens(tokens)
		center, ok := part_center(a, m.bone)
		if !ok {
			center = s.rest_world[m.bone].pos
		}
		for pn in PART_NAMES {
			named := has_token(tokens, ..pn.aliases) || (pn.kind == .Magazine && is_magazine_name(name))
			for j in pn.joined {
				if strings.contains(joined, j) {
					named = true
				}
			}
			if !named {
				continue
			}
			if pn.kind == .Magazine && contains_token(tokens, "clip") && m.max_translation < 1 {
				continue
			}
			conf := 0.75 + motion_agrees(pn.kind, m) * 0.25
			reason := fmt.aprintf("bone '%s'", name)
			if m.max_translation > 0.1 || m.max_rotation > 3 {
				reason = fmt.aprintf("bone '%s', moves in '%s'", name, m.peak_clip)
			}
			append(&candidates, Part_Detection{kind = pn.kind, bone = name, center = center, confidence = conf, reason = reason})
		}
	}
	for m in a.motion {
		name := s.bones[m.bone].name
		taken := false
		for c in candidates {
			if c.bone == name {
				taken = true
			}
		}
		if taken || m.bone == a.root_bone {
			continue
		}
		owns := false
		for t in a.weapon_triangles {
			if triangle_bone(mesh, t) == m.bone {
				owns = true
				break
			}
		}
		if !owns {
			continue
		}
		center, ok := part_center(a, m.bone)
		if !ok {
			center = s.rest_world[m.bone].pos
		}
		if kind, conf, reason, guessed := guess_from_motion(m, center, bore, a); guessed {
			append(&candidates, Part_Detection{kind = kind, bone = name, center = center, confidence = conf, reason = reason})
		}
	}
	for pname, p in mesh.part_names {
		tokens := split_tokens(pname)
		joined := joined_tokens(tokens)
		for pn in PART_NAMES {
			named := has_token(tokens, ..pn.aliases)
			for j in pn.joined {
				if strings.contains(joined, j) {
					named = true
				}
			}
			if !named {
				continue
			}
			tris := make([dynamic]int, context.temp_allocator)
			for t in a.weapon_triangles {
				if int(mesh.triangle_part[t]) == p {
					append(&tris, t)
				}
			}
			if len(tris) == 0 {
				continue
			}
			meshes := make([]string, 1)
			meshes[0] = pname
			append(&candidates, Part_Detection{kind = pn.kind, meshes = meshes, center = centroid(mesh, tris[:]), confidence = 0.65, reason = fmt.aprintf("mesh '%s'", pname)})
		}
	}
	// One per kind, in the order the kinds first appear; the best wins.
	kinds := make([dynamic]Part_Kind, context.temp_allocator)
	for c in candidates {
		if !slice.contains(kinds[:], c.kind) {
			append(&kinds, c.kind)
		}
	}
	for k in kinds {
		best := -1
		best_score := -F32_MAX
		meshes := make([dynamic]string)
		for c, i in candidates {
			if c.kind != k {
				continue
			}
			score := c.confidence + (c.bone != "" ? 0.05 : 0)
			if score > best_score {
				best_score = score
				best = i
			}
			for m in c.meshes {
				if !slice.contains(meshes[:], m) {
					append(&meshes, m)
				}
			}
		}
		p := candidates[best]
		if len(meshes) > 0 {
			p.meshes = meshes[:]
		}
		append(&a.parts, p)
	}
}

@(private = "file")
MUZZLE_NAMES := []string{"muzzle", "flash", "muzzleflash", "barrelend", "tip", "fx", "shoot", "bullet", "spawn"}
@(private = "file")
EJECT_NAMES := []string{"eject", "ejection", "shell", "brass", "casing", "ejectionport", "shelleject"}

EJECT_ROTATION := from_axes(normalize(Vec3{-0.25, -1, 0.45}), UNIT_Z)

@(private = "file")
detect_muzzle :: proc(a: ^Weapon_Analysis) -> Maybe(Point_Detection) {
	s := a.asset.skeleton
	root_name := s.bones[a.root_bone].name
	for att in a.asset.attachments {
		if has_token(split_tokens(att.name), ..MUZZLE_NAMES) {
			bone := index_of(s, att.bone)
			world := bone >= 0 ? compose(s.rest_world[bone], att.local) : att.local
			return Point_Detection{bone = att.bone, local = att.local, model = world, confidence = 0.95, reason = fmt.aprintf("attachment '%s'", att.name)}
		}
	}
	for b, i in s.bones {
		if is_arm_bone(a, i) {
			continue
		}
		tokens := split_tokens(b.name)
		if !has_token(tokens, "muzzle", "flash", "muzzleflash", "barrelend") && !strings.contains(joined_tokens(tokens), "muzzle") {
			continue
		}
		world := XForm{s.rest_world[i].pos, QUAT_IDENTITY}
		return Point_Detection{bone = b.name, local = to_local(s.rest_world[i], world), model = world, confidence = 0.9, reason = fmt.aprintf("bone '%s'", b.name)}
	}
	bvh := weapon_bvh(a)
	if bvh_empty(bvh) {
		return nil
	}
	length := analysis_length(a)
	front := a.bore_end + UNIT_X * 2
	hit, ok := bvh_raycast(bvh, front, -UNIT_X, length + 4)
	point := a.bore_end
	if ok && hit.point.x > a.weapon_bounds.max.x - length * 0.08 {
		point = {a.weapon_bounds.max.x, a.bore_end.y, a.bore_end.z}
	}
	model := XForm{point, QUAT_IDENTITY}
	return Point_Detection {
		bone = root_name,
		local = to_local(s.rest_world[a.root_bone], model),
		model = model,
		confidence = a.type.type == .Melee ? 0.2 : 0.6,
		reason = "front of the barrel",
	}
}

@(private = "file")
detect_eject :: proc(a: ^Weapon_Analysis) -> Maybe(Point_Detection) {
	s := a.asset.skeleton
	for att in a.asset.attachments {
		if has_token(split_tokens(att.name), ..EJECT_NAMES) {
			bone := index_of(s, att.bone)
			world := bone >= 0 ? compose(s.rest_world[bone], att.local) : att.local
			return Point_Detection{bone = att.bone, local = att.local, model = world, confidence = 0.95, reason = fmt.aprintf("attachment '%s'", att.name)}
		}
	}
	for b, i in s.bones {
		if is_arm_bone(a, i) || !has_token(split_tokens(b.name), ..EJECT_NAMES) {
			continue
		}
		world := XForm{s.rest_world[i].pos, EJECT_ROTATION}
		return Point_Detection{bone = b.name, local = to_local(s.rest_world[i], world), model = world, confidence = 0.9, reason = fmt.aprintf("bone '%s'", b.name)}
	}
	bvh := weapon_bvh(a)
	if bvh_empty(bvh) {
		return nil
	}
	mag := analysis_part(a, .Magazine)
	trigger := analysis_part(a, .Trigger)
	sb := analysis_part(a, .Slide)
	if sb == nil {
		sb = analysis_part(a, .Bolt)
	}
	length := analysis_length(a)
	x: f32
	if mag != nil {
		x = mag.center.x
	} else if trigger != nil {
		x = trigger.center.x + 1.2
	} else {
		x = a.weapon_bounds.min.x + length * 0.45
	}
	if sb != nil && mag == nil {
		x = sb.center.x
	}
	z := a.bore_start.z + a.bore_diameter * 0.25
	// The side at the bore's height, or the nearest to there that has one: a
	// gun of loose parts is open here and there.
	hit: Mesh_Hit
	ok := false
	search: for down in ([5]f32{0, -0.5, 0.5, -1, -1.5}) {
		for along in ([7]f32{0, 0.75, -0.75, 1.5, -1.5, 3, -3}) {
			hit, ok = bvh_raycast(bvh, {x + along, a.weapon_bounds.min.y - 2, z + down}, UNIT_Y, b_size(a.weapon_bounds).y + 4)
			if ok {
				break search
			}
		}
	}
	if !ok {
		return nil
	}
	model := XForm{hit.point, EJECT_ROTATION}
	return Point_Detection {
		bone = s.bones[a.root_bone].name,
		local = to_local(s.rest_world[a.root_bone], model),
		model = model,
		confidence = mag != nil || sb != nil ? 0.55 : 0.35,
		reason = "right side of the receiver",
	}
}

// ---- weapon type ----

type_from_names :: proc(asset: ^Weapon_Asset) -> Maybe(Weapon_Type) {
	scores: [Weapon_Type]f32
	any := false
	order := make([dynamic]Weapon_Type, context.temp_allocator)
	add :: proc(text: string, weight: f32, scores: ^[Weapon_Type]f32, any: ^bool, order: ^[dynamic]Weapon_Type) {
		for t in named_types(text) {
			scores[t] += weight
			any^ = true
			if !slice.contains(order[:], t) {
				append(order, t)
			}
		}
	}
	add(asset.name, 1.6, &scores, &any, &order)
	add(filepath.stem(file_name_of(asset.source_path)), 1.6, &scores, &any, &order)
	for n in asset.mesh.part_names {
		add(n, 0.5, &scores, &any, &order)
	}
	if !any {
		return nil
	}
	best := order[0]
	for t in order {
		if scores[t] > scores[best] {
			best = t
		}
	}
	return best
}

has_stock :: proc(a: ^Weapon_Analysis) -> bool {
	p := a.profile
	length := analysis_length(a)
	if length < 16 {
		return false
	}
	rear_end := p.min_x + length * 0.22
	tall, total := 0, 0
	for i := 0; i < p.count && p_x(p, i) < rear_end; i += 1 {
		if !p_has(p, i) {
			continue
		}
		total += 1
		if p_height(p, i) > a.bore_diameter * 2.5 && p_height(p, i) > 2.2 {
			tall += 1
		}
	}
	return total > 0 && f32(tall) > f32(total) * 0.5
}

classify_weapon :: proc(a: ^Weapon_Analysis) -> Type_Guess {
	scores: [Weapon_Type]f32
	reasons: [Weapon_Type]string
	has_reason: bit_set[Weapon_Type]
	score :: proc(scores: ^[Weapon_Type]f32, reasons: ^[Weapon_Type]string, has_reason: ^bit_set[Weapon_Type], t: Weapon_Type, s: f32, why: string) {
		scores[t] += s
		if s > 0 && (t not_in has_reason^ || s >= 0.5) {
			reasons[t] = why
			has_reason^ += {t}
		}
	}
	Source :: struct {
		text:   string,
		weight: f32,
	}
	sources := make([dynamic]Source, context.temp_allocator)
	append(&sources, Source{a.asset.name, 1.6}, Source{filepath.stem(file_name_of(a.asset.source_path)), 1.6})
	for n in a.asset.mesh.part_names {
		append(&sources, Source{n, 0.5})
	}
	for b, i in a.asset.skeleton.bones {
		if !is_arm_bone(a, i) {
			append(&sources, Source{b.name, 0.35})
		}
	}
	for c in a.asset.clips {
		append(&sources, Source{c.name, 0.25})
	}
	for src in sources {
		for t in named_types(src.text) {
			w := t == .Item || t == .Melee || t == .Unarmed ? src.weight * 2.5 : src.weight
			score(&scores, &reasons, &has_reason, t, w, fmt.aprintf("name '%s'", src.text))
		}
	}
	length := analysis_length(a)
	bore := a.bore_diameter
	has_mag := analysis_part(a, .Magazine) != nil
	has_trigger := analysis_part(a, .Trigger) != nil
	has_pump := analysis_part(a, .Pump) != nil
	has_slide := analysis_part(a, .Slide) != nil
	has_bolt := analysis_part(a, .Bolt) != nil
	has_scope := analysis_part(a, .Scope) != nil
	stock := has_stock(a)
	if a.hands_only {
		score(&scores, &reasons, &has_reason, .Unarmed, 3, "arms holding nothing")
	}
	cylinder := analysis_part(a, .Cylinder)
	real_cylinder := cylinder != nil && len(cylinder.meshes) > 0 && len(a.asset.mesh.part_names) > 1 && len(cylinder.meshes) < len(a.asset.mesh.part_names)
	if real_cylinder {
		score(&scores, &reasons, &has_reason, .Revolver, 1.2, "rotating cylinder")
	}
	firearm_parts := has_trigger || has_mag || has_slide || has_bolt || has_pump || real_cylinder
	if has_slide {score(&scores, &reasons, &has_reason, .Pistol, 0.8, "slide")}
	if has_pump {score(&scores, &reasons, &has_reason, .Shotgun, 1.0, "pump")}
	has_insert, has_start, has_end := false, false, false
	for c in a.asset.clips {
		#partial switch classify_animation(c.name, allocator = context.temp_allocator).role {
		case .Reload_Insert: has_insert = true
		case .Reload_Start: has_start = true
		case .Reload_End: has_end = true
		}
	}
	if has_insert || (has_start && has_end) {
		score(&scores, &reasons, &has_reason, .Shotgun, 1.2, "reloads shell by shell")
	}
	if has_scope && has_bolt && length > 34 {
		score(&scores, &reasons, &has_reason, .Sniper, 0.8, "long, scoped, bolt action")
	}
	if length > 4 && length < 12 && !stock {
		why := fmt.aprintf("compact (%s in)", num1(length))
		score(&scores, &reasons, &has_reason, .Pistol, firearm_parts ? 0.9 : 0.3, why)
		score(&scores, &reasons, &has_reason, .Revolver, firearm_parts ? 0.4 : 0.1, why)
	}
	if length >= 11 && length < 27 {score(&scores, &reasons, &has_reason, .Smg, 0.6, fmt.aprintf("%s in long", num1(length)))}
	if length >= 25 && length < 42 && stock {score(&scores, &reasons, &has_reason, .Rifle, 0.8, fmt.aprintf("%s in with a stock", num1(length)))}
	if length >= 25 && length < 42 && !stock {score(&scores, &reasons, &has_reason, .Rifle, 0.4, fmt.aprintf("%s in long", num1(length)))}
	if length >= 40 {
		why := fmt.aprintf("very long (%s in)", num1(length))
		score(&scores, &reasons, &has_reason, .Sniper, 0.5, why)
		score(&scores, &reasons, &has_reason, .Launcher, 0.2, why)
	}
	if bore > 2.2 && length > 20 {score(&scores, &reasons, &has_reason, .Launcher, 1.0, fmt.aprintf("wide bore (%s in)", num1(bore)))}
	if bore > 0.75 && bore < 1.6 && length > 24 {score(&scores, &reasons, &has_reason, .Shotgun, 0.3, "wide barrel")}
	no_reload := true
	for c in a.asset.clips {
		if strings.contains(strings.to_lower(c.name, context.temp_allocator), "reload") {
			no_reload = false
		}
	}
	if !has_trigger && !has_mag && no_reload {
		size := b_size(a.weapon_bounds)
		thin := max(size.y, size.z) < length * 0.3
		score(&scores, &reasons, &has_reason, .Melee, thin ? 0.7 : 0.35, "no trigger, magazine or reload")
		if !firearm_parts {
			score(&scores, &reasons, &has_reason, .Item, length < 16 && !thin ? 0.9 : length < 16 ? 0.5 : 0.2, "no firearm parts")
		}
	}
	if has_mag && !stock && length < 13 {score(&scores, &reasons, &has_reason, .Pistol, 0.3, "magazine, no stock")}
	// Ordered by score, stable in enum order.
	order := make([dynamic]Weapon_Type, context.temp_allocator)
	for t in Weapon_Type {
		if t != .Custom {
			append(&order, t)
		}
	}
	Ctx :: struct {
		s: ^[Weapon_Type]f32,
	}
	ctx := Ctx{&scores}
	context.user_ptr = &ctx
	slice.stable_sort_by(order[:], proc(x, y: Weapon_Type) -> bool {
		s := (^Ctx)(context.user_ptr).s
		return s[x] > s[y]
	})
	best := order[0]
	if scores[best] < 0.3 {
		return {.Custom, 0.2, "not enough evidence", scores}
	}
	runner_up := scores[order[1]]
	confidence := clamp(0.4 + (scores[best] - runner_up) * 0.35 + min(scores[best], 2) * 0.1, 0.25, 0.98)
	return {best, confidence, best in has_reason ? reasons[best] : "", scores}
}
