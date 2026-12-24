package weapon

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../../jsondoc"

// First-person arms for a weapon that comes without any: s&box's own Human
// arms hold it as Facepunch's viewmodels do, both hands fitted to the gun by
// the same solve as the third-person hold, with idle, fire and reload clips
// made for the actions the file has none for. The viewmodel holds the arms'
// bones and no arm mesh: the arms model is bone merged onto it in the prefab.

FIRST_PERSON_ARMS_MODEL :: "weapons/shared/first_person/v_first_person_arms_human.vmdl"

// The arms' skeleton and the idle poses of s&box's own viewmodels, seen from
// the eye at the origin looking along +X (inches).
@(private = "file")
ARMS_DATA := #load("data/pose_first_person.json", string)

First_Person_Arms :: struct {
	// The gun with the arms' bones and every clip, in the weapon's space.
	rig:        First_Person_Rig,
	character:  Character_Rig,
	grip:       Grip_Solution,
	// The gun's place seen from the eye.
	gun:        XForm,
	// What the viewmodel plays: the file's clips, and the made ones for idle,
	// fire and reload where it has none.
	animations: map[Animation_Role]Animation_Binding,
	events:     [dynamic]Weapon_Event,
	made:       [dynamic]string,
	// The arms' bones in the viewmodel, which no vertex of it uses, and the
	// gun's bones named like one of them, by the names they go by there: the
	// engine merges the arms onto every bone of the same name.
	bones:      []string,
	renamed:    map[string]string,
	// The bone its magazine moves on, "" without one.
	magazine:   string,
	// How the left hand reloads.
	reload:     string,
}

// Whether a weapon gets the arms: a gun, a melee weapon or one to throw whose
// file has none.
first_person_arms_wanted :: proc(a: ^Weapon_Analysis, setup: ^Weapon_Setup) -> bool {
	return setup.export_first_person && first_person_arms_missing(a, setup)
}

first_person_arms_missing :: proc(a: ^Weapon_Analysis, setup: ^Weapon_Setup) -> bool {
	return a.arm_count == 0 && !a.hands_only && (is_firearm(setup.type) || setup.type == .Melee || setup.type == .Throwable) && len(a.weapon_triangles) > 0
}

// The arms' skeleton and stock poses.
first_person_arms_data :: proc(allocator := context.allocator) -> (Character_Data, string) {
	return character_parse(ARMS_DATA, allocator)
}

// The stock pose nearest to how a weapon of this type and length is held.
// The stock rifles' idles leave the arms at rest (their graph poses them),
// so rifles take the SMG's.
@(private = "file")
arms_pose_key :: proc(t: Weapon_Type, length_in: f32) -> string {
	#partial switch t {
	case .Pistol: return "Pistol"
	case .Revolver: return "Revolver"
	case .Shotgun: return "Shotgun"
	case .Launcher:
		if length_in >= 32 {
			return "Launcher"
		}
	case .Custom:
		if length_in < 14 {
			return "Pistol"
		}
	}
	return "Smg"
}

// ---- placing the gun and the arms ---------------------------------------------------------------

// Where a stock viewmodel has its gun, seen from the eye: its trigger, and
// the height of its top.
@(private = "file")
Stock_Gun :: struct {
	trigger: Vec3,
	top:     f32,
}

@(private = "file")
stock_gun :: proc(key: string) -> Stock_Gun {
	switch key {
	case "Pistol": return {{12.75, -4.23, -3.23}, -1.33}
	case "Revolver": return {{11.44, -4.21, -4.13}, -1.55}
	case "Shotgun": return {{11.13, -4.6, -5.68}, -2.42}
	case "Launcher": return {{12.91, -6.21, -5.07}, 1.3}
	}
	return {{12.74, -5.15, -6.1}, -1.34}
}

// A stock gun's trigger from the firing wrist: where a gun's own is looked
// for when the file names none.
@(private = "file")
TRIGGER_FROM_WRIST :: Vec3{5.6, 0.8, 1.5}

// Nothing of a gun ahead of the eye comes further left than this, as no
// stock gun's does.
@(private = "file")
GUN_LEFT :: f32(-1.3)

// The gun moved to where the stock gun is on the screen: as high, by its
// trigger or its top, whichever is the lower, and as far to the right.
@(private = "file")
gun_framed :: proc(a: ^Weapon_Analysis, gun: XForm, wrist: Vec3, stock: Stock_Gun) -> XForm {
	out := gun
	trigger := transform_point(gun, wrist) + TRIGGER_FROM_WRIST
	if part := analysis_part(a, .Trigger); part != nil {
		trigger = transform_point(gun, part.center)
	}
	top, left := -F32_MAX, -F32_MAX
	for t in a.weapon_triangles {
		for k in 0 ..< 3 {
			p := transform_point(gun, a.asset.mesh.positions[a.asset.mesh.indices[t * 3 + k]])
			if p.x > 2 {
				top, left = max(top, p.z), max(left, p.y)
			}
		}
	}
	side := clamp(stock.trigger.y - trigger.y, -2, 2)
	out.pos.y += min(side, GUN_LEFT - left)
	out.pos.z += min(stock.top - top, stock.trigger.z + 0.75 - trigger.z)
	return out
}

// The support hand over the firing hand, as the stock pistols hold theirs:
// placed against the firing hand rather than the gun.
@(private = "file")
hands_together :: proc(c: ^Character_Rig, stock: []XForm, right: XForm) -> Hand_Pose {
	from := stock[c.right.hand]
	move := compose(right, inverse(from))
	surface := Grip_Surface{contact = from.pos, normal = UNIT_Y, axis = UNIT_Z}
	preset := grip_capture(&c.left, stock, surface, .Overlay, "", "", context.temp_allocator)
	return grip_apply(&preset, &c.left, {contact = right.pos, normal = rotate(move.rot, UNIT_Y), axis = rotate(move.rot, UNIT_Z)})
}

// ---- the arms' skin -----------------------------------------------------------------------------

// A point of the arms model's skin on up to four bones: the solve closes a
// hand of capsules, and the palm's heel and the web of the thumb are none.
@(private = "file")
Skin_Point :: struct {
	bones:   [4]int,
	weights: [4]f32,
	local:   [4]Vec3,
}

@(private = "file")
Hand_Skin :: [Side][]Skin_Point

@(private = "file")
hand_skin_load :: proc() -> (skin: Hand_Skin) {
	value, _, _ := jsondoc.parse(ARMS_DATA, context.temp_allocator)
	root, _ := value.(jsondoc.Object)
	sides, _ := jsondoc.get(root, "skin")
	number :: proc(v: jsondoc.Value) -> f32 {
		n, _ := strconv.parse_f32(string(v.(jsondoc.Number) or_else "0"))
		return n
	}
	for side in Side {
		list, _ := jsondoc.get(sides.(jsondoc.Object) or_else nil, side == .Right ? "R" : "L")
		points, _ := list.(jsondoc.Array)
		skin[side] = make([]Skin_Point, len(points), context.temp_allocator)
		for p, i in points {
			row, _ := p.(jsondoc.Array)
			for k in 0 ..< min(len(row) / 5, 4) {
				at := row[k * 5:]
				skin[side][i].bones[k] = int(number(at[0]))
				skin[side][i].weights[k] = number(at[1])
				skin[side][i].local[k] = {number(at[2]), number(at[3]), number(at[4])}
			}
		}
	}
	return
}

// The skin's mean and greatest depth in the weapon, inches; the first tenth
// of an inch is a hand pressing on it.
@(private = "file")
skin_sunk :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, skin: []Skin_Point) -> (mean, worst: f32) {
	shape := hand_shape_of(r.hand, pose)
	for p in skin {
		at: Vec3
		for w, k in p.weights {
			if w > 0 {
				at += transform_point(shape.joint_world[p.bones[k]], p.local[k]) * w
			}
		}
		if c, ok := bvh_closest(r.weapon^, at, 1.5); ok && c.inside && c.distance > 0.1 {
			mean += c.distance - 0.1
			worst = max(worst, c.distance)
		}
	}
	return mean / f32(max(len(skin), 1)), worst
}

// How deep the stock viewmodels' hands sit in their own guns, about.
@(private = "file")
SUNK_MEAN :: f32(0.012)
@(private = "file")
SUNK_WORST :: f32(0.35)

// A hand whose skin sinks deeper into the gun than a stock one's, moved and
// turned a little at a time, its fingers closed again each time, for as long
// as it comes out without losing its hold.
@(private = "file")
hand_relieved :: proc(r: ^Grasp_Request, pose: Hand_Pose, skin: []Skin_Point) -> Hand_Pose {
	cost :: proc(r: ^Grasp_Request, pose: ^Hand_Pose, skin: []Skin_Point) -> f32 {
		mean, worst := skin_sunk(r, pose, skin)
		return mean * 60 + max(0, worst - 0.2) * 4 - quality_score(grasp_evaluate(r, pose)) * 0.5
	}
	out := pose
	if mean, worst := skin_sunk(r, &out, skin); mean < SUNK_MEAN && worst < SUNK_WORST {
		return out
	}
	Job :: struct {
		r:     ^Grasp_Request,
		skin:  []Skin_Point,
		from:  Hand_Pose,
		step:  f32,
		poses: [12]Hand_Pose,
		costs: [12]f32,
	}
	best := cost(r, &out, skin)
	job := Job{r = r, skin = skin}
	for step in ([?]f32{0.24, 0.12, 0.06}) {
		for _ in 0 ..< 4 {
			job.from, job.step = out, step
			parallel_for(12, proc(i: int, data: rawptr) {
				d := (^Job)(data)
				axis: Vec3
				axis[i / 2 % 3] = i % 2 == 0 ? 1 : -1
				wrist := d.from.wrist
				if i < 6 {
					wrist.pos += axis * d.step
				} else {
					turn := axis_angle(axis, d.step * 0.5)
					pivot := d.r.surface.contact
					wrist = {pivot + rotate(turn, wrist.pos - pivot), q_normalize(q_mul(turn, wrist.rot))}
				}
				d.poses[i] = hand_pose_open(d.r.hand, wrist)
				close_hand(d.r, &d.poses[i])
				d.costs[i] = cost(d.r, &d.poses[i], d.skin)
			}, &job)
			win := -1
			for c, i in job.costs {
				if c < best - 0.01 {
					best, win = c, i
				}
			}
			if win < 0 {
				break
			}
			out = job.poses[win]
		}
	}
	return out
}

@(private = "file")
wrap_angle :: proc "contextless" (x: f32) -> f32 {
	return x - 2 * math.PI * math.round(x / (2 * math.PI))
}

// The turn of a hand about its forearm, against rest, in radians.
@(private)
forearm_twist :: proc(pose: ^Character_Pose, arm: ^Hand_Rig) -> f32 {
	angle :: proc(q: Quat) -> f32 {
		_, twist := swing_twist(q, UNIT_X)
		return 2 * math.atan2(twist.x, twist.w)
	}
	return wrap_angle(angle(pose.locals[arm.hand].rot) - angle(arm.skeleton.bones[arm.hand].rest.rot))
}

// The share of a hand's twist each of the forearm's three twist bones takes,
// measured on the stock viewmodels' clips.
@(private = "file")
TWIST_SHARE := [3]f32{0, 0.26, 0.48}

@(private = "file")
forearm_untwist :: proc(pose: ^Character_Pose, arm: ^Hand_Rig, twist: f32) {
	s := arm.skeleton
	for share, k in TWIST_SHARE {
		b := index_of(s^, fmt.tprintf("arm_lower_%s_twistctrl%d", arm.side == .Right ? "R" : "L", k))
		if b >= 0 {
			pose.locals[b].rot = q_normalize(q_mul(s.bones[b].rest.rot, axis_angle(UNIT_X, twist * share)))
		}
	}
	pose.dirty = true
}

// The arm moved whole, as the stock viewmodels move theirs: a first-person
// arm has no body behind it.
@(private = "file")
arm_shift :: proc(pose: ^Character_Pose, arm: ^Hand_Rig, by: Vec3) {
	world := pose_world_of(pose)[arm.clavicle]
	world.pos += by
	pose_set_world(pose, arm.clavicle, world)
}

// The hand on its target, the shoulder following where the arm is too short.
@(private)
arm_reach :: proc(pose: ^Character_Pose, arm: ^Hand_Rig, target: XForm) {
	world := pose_world_of(pose)
	upper, lower, hand := world[arm.upper_arm].pos, world[arm.lower_arm].pos, world[arm.hand].pos
	limit := (distance(upper, lower) + distance(lower, hand)) * 0.985
	if d := target.pos - upper; length(d) > limit {
		arm_shift(pose, arm, d * (1 - limit / length(d)))
	}
	arm_ik_solve(pose, arm, target)
}

// An arm brought from the stock pose to its hand's target: moved with the
// hand and its elbow swung round the arm until the wrist bends and twists
// least, the forearm clears the gun and the shoulder stays off the screen.
@(private)
arm_place :: proc(pose: ^Character_Pose, arm: ^Hand_Rig, target: XForm, bvh: ^Mesh_Bvh, gun: XForm) {
	stock_twist := forearm_twist(pose, arm)
	delta := target.pos - pose_world_of(pose)[arm.hand].pos
	to_gun := inverse(gun)
	best := F32_MAX
	chosen := slice.clone(pose.locals, context.temp_allocator)
	trial := pose_clone(pose, context.temp_allocator)
	for share in ([?]f32{1, 0.75, 0.5, 0.25, 0}) {
		for back in ([?]f32{0, -3, -6}) {
			for swing := f32(-75); swing <= 75; swing += 15 {
				copy(trial.locals, pose.locals)
				trial.dirty = true
				arm_shift(&trial, arm, delta * share + UNIT_X * back)
				world := pose_world_of(&trial)
				axis := normalize(world[arm.hand].pos - world[arm.upper_arm].pos)
				pose_set_world_rotation(&trial, arm.upper_arm, q_mul(axis_angle(axis, rad(swing)), world[arm.upper_arm].rot))
				arm_reach(&trial, arm, target)
				bend := wrist_bend(&trial, arm)
				twist := deg(wrap_angle(forearm_twist(&trial, arm) - stock_twist))
				world = pose_world_of(&trial)
				shoulder, elbow, wrist := world[arm.upper_arm].pos, world[arm.lower_arm].pos, world[arm.hand].pos
				cost := bend * bend / 900 + twist * twist / 1600 + abs(swing) / 150 + abs(back) / 12
				// The screen's lower edge at a wide field of view, with the
				// sleeve's own thickness.
				if over := shoulder.z + 3 + max(shoulder.x, 0) * 0.65; shoulder.x > -1 && over > 0 {
					cost += 2 + over
				}
				// The stock elbows hang under their hands.
				if over := elbow.z - wrist.z + 3; over > 0 {
					cost += over * 0.35
				}
				for u in ([?]f32{0.15, 0.4, 0.65}) {
					p := transform_point(to_gun, lerp3(elbow, wrist, u))
					if near, ok := bvh_closest(bvh^, p, 1.6); ok {
						cost += (1.6 - distance(near.point, p)) * 1.5
					}
				}
				if cost < best {
					best = cost
					copy(chosen, trial.locals)
				}
			}
		}
	}
	copy(pose.locals, chosen)
	pose.dirty = true
}

// ---- the gun's own moving parts -----------------------------------------------------------------

@(private = "file")
Gun_Part :: struct {
	kind:   Part_Kind,
	bone:   int,
	bounds: Bounds,
}

// The gun's rig with a bone for each part that moves: parts the file keeps
// as meshes of one bone, and a magazine that is only a loose piece of a
// single mesh, get their own. Its body is bone 0.
@(private = "file")
Gun_Rig :: struct {
	defs:      [dynamic]Bone_Def,
	parent:    [dynamic]int,
	rest:      [dynamic]XForm,
	mesh:      Tri_Mesh,
	triangles: []int,
	// The file's clips, on the first `source` bones.
	clips:     []Clip,
	source:    int,
	parts:     [dynamic]Gun_Part,
}

@(private = "file")
gun_rig_build :: proc(a: ^Weapon_Analysis, keep, reloads: []string, hands: ^Skeleton, renamed: ^map[string]string) -> (g: Gun_Rig) {
	rig := export_rig_build(a, keep, reloads)
	s := &rig.asset.skeleton
	for b in s.bones {
		for h in hands.bones {
			if equal_fold(b.name, h.name) {
				renamed[b.name] = strings.concatenate({"gun_", b.name})
			}
		}
	}
	named :: proc(renamed: ^map[string]string, name: string) -> string {
		return renamed[name] or_else name
	}
	g.defs = make([dynamic]Bone_Def)
	g.parent = make([dynamic]int)
	g.rest = make([dynamic]XForm)
	g.parts = make([dynamic]Gun_Part)
	for b, i in s.bones {
		append(&g.defs, Bone_Def{named(renamed, b.name), b.parent >= 0 ? named(renamed, s.bones[b.parent].name) : "", b.rest})
		append(&g.parent, b.parent)
		append(&g.rest, s.rest_world[i])
	}
	g.mesh, g.triangles, g.clips, g.source = rig.asset.mesh, rig.triangles, rig.asset.clips, len(s.bones)
	for kind in ([?]Part_Kind{.Magazine, .Slide, .Pump, .Trigger}) {
		tris: []int
		if part := analysis_part(a, kind); part != nil {
			if b := index_of(s^, part.bone); b > 0 {
				if own := triangles_of_bone(&rig.asset, b); len(own) > 0 {
					append(&g.parts, Gun_Part{kind, b, triangle_bounds(g.mesh, own)})
				}
				continue
			}
			list := make([dynamic]int, context.temp_allocator)
			for t in a.weapon_triangles {
				if slice.contains(part.meshes, g.mesh.part_names[g.mesh.triangle_part[t]]) {
					append(&list, t)
				}
			}
			tris = list[:]
		}
		if len(tris) == 0 && kind == .Magazine {
			tris = loose_magazine(a)
		}
		if len(tris) > 0 && len(tris) * 2 < len(a.weapon_triangles) {
			gun_part_split(&g, kind, tris)
		}
	}
	return
}

@(private = "file")
gun_part_split :: proc(g: ^Gun_Rig, kind: Part_Kind, tris: []int) {
	bounds := triangle_bounds(g.mesh, tris)
	name := strings.to_lower(fmt.tprint(kind))
	for i := 0; i < len(g.defs); i += 1 {
		if equal_fold(g.defs[i].name, name) {
			name, i = strings.concatenate({name, "_part"}), -1
		}
	}
	at := XForm{b_center(bounds), QUAT_IDENTITY}
	bone := len(g.defs)
	append(&g.defs, Bone_Def{name, g.defs[0].name, to_local(g.rest[0], at)})
	append(&g.parent, 0)
	append(&g.rest, at)
	for t in tris {
		for k in 0 ..< 3 {
			g.mesh.vertex_bone[g.mesh.indices[t * 3 + k]] = i32(bone)
		}
	}
	append(&g.parts, Gun_Part{kind, bone, bounds})
}

// The loose pieces of the gun's mesh that make up the magazine the analysis
// found by the gun's outline: joined to nothing else, inside its width and
// ending at its bottom. Empty when the magazine is part of the gun's body.
@(private = "file")
loose_magazine :: proc(a: ^Weapon_Analysis) -> []int {
	region, ok := magazine_region(a)
	if !ok || !strings.has_prefix(region.reason, "drop below") {
		return nil
	}
	box := Bounds{region.center - region.half_extents, region.center + region.half_extents}
	mesh := &a.asset.mesh
	// Vertices at one place are one: exporters split them at UV seams.
	at := make(map[[3]i32]i32, len(mesh.positions), context.temp_allocator)
	parent := make([]i32, len(mesh.positions), context.temp_allocator)
	for p, v in mesh.positions {
		key := [3]i32{i32(math.round(p.x * 500)), i32(math.round(p.y * 500)), i32(math.round(p.z * 500))}
		first, found := at[key]
		if !found {
			first = i32(v)
			at[key] = first
		}
		parent[v] = first
	}
	find :: proc(parent: []i32, v: i32) -> i32 {
		root := v
		for parent[root] != root {
			parent[root] = parent[parent[root]]
			root = parent[root]
		}
		return root
	}
	for t in a.weapon_triangles {
		for k in 1 ..< 3 {
			parent[find(parent, mesh.indices[t * 3 + k])] = find(parent, mesh.indices[t * 3])
		}
	}
	pieces := make(map[i32]Bounds, 64, context.temp_allocator)
	for t in a.weapon_triangles {
		root := find(parent, mesh.indices[t * 3])
		b := pieces[root] or_else BOUNDS_EMPTY
		x, y, z := triangle(mesh^, t)
		pieces[root] = b_add(b_add(b_add(b, x), y), z)
	}
	// The magazine itself reaches the outline's bottom; its details (a floor
	// plate, rounds) lie inside it.
	magazine := BOUNDS_EMPTY
	for _, b in pieces {
		if b.min.x > box.min.x - 0.75 && b.max.x < box.max.x + 0.75 && b.min.z < box.min.z + 0.6 && b_size(b).z > b_size(box).z * 0.6 && b.max.z < box.max.z + b_size(box).z {
			magazine = b_union(magazine, b)
		}
	}
	if magazine.min.x > magazine.max.x {
		return nil
	}
	out := make([dynamic]int, context.temp_allocator)
	lo, hi := magazine.min - 0.1, magazine.max + 0.1
	for t in a.weapon_triangles {
		b := pieces[find(parent, mesh.indices[t * 3])]
		if b.min.x > lo.x && b.min.y > lo.y && b.min.z > lo.z && b.max.x < hi.x && b.max.y < hi.y && b.max.z < hi.z {
			append(&out, t)
		}
	}
	return out[:]
}

@(private = "file")
gun_part :: proc(g: ^Gun_Rig, kind: Part_Kind) -> ^Gun_Part {
	for &p in g.parts {
		if p.kind == kind {
			return &p
		}
	}
	return nil
}

// Which way a magazine comes out, and how far until it is clear: out of a
// pistol's grip along it, else the side it sticks out of the gun most.
@(private = "file")
magazine_exit :: proc(a: ^Weapon_Analysis, g: ^Gun_Rig, mag: ^Gun_Part, pistol: bool) -> Vec3 {
	out := -UNIT_Z
	if pistol {
		if p, ok := a.primary.?; ok {
			if axis := normalize(p.surface.axis); abs(axis.z) > 0.6 {
				out = axis.z > 0 ? -axis : axis
			}
		}
	} else {
		rest := BOUNDS_EMPTY
		for t in g.triangles {
			for k in 0 ..< 3 {
				v := g.mesh.indices[t * 3 + k]
				if p := g.mesh.positions[v]; int(g.mesh.vertex_bone[v]) != mag.bone && p.x > mag.bounds.min.x && p.x < mag.bounds.max.x {
					rest = b_add(rest, p)
				}
			}
		}
		if rest.min.x <= rest.max.x {
			sides := [4]f32{rest.min.z - mag.bounds.min.z, mag.bounds.max.z - rest.max.z, mag.bounds.max.y - rest.max.y, rest.min.y - mag.bounds.min.y}
			ways := [4]Vec3{-UNIT_Z, UNIT_Z, UNIT_Y, -UNIT_Y}
			best := 0
			for s, i in sides {
				if s > sides[best] + 0.15 {
					best = i
				}
			}
			out = ways[best]
		}
	}
	return out * clamp(dot(vabs(out), b_size(mag.bounds)) + 0.75, 2, 10)
}

// ---- the clips --------------------------------------------------------------------------------------

// Where the left hand is headed at a moment of a clip.
@(private = "file")
Hand_Place :: enum u8 {
	// Its hold on the gun; below the screen for a gun held in one hand.
	Home,
	// On the magazine (or where the rounds go in), moving with it.
	Magazine,
	// The same, the magazine drawn out of the gun.
	Pulled,
	// Below the screen, fetching ammunition.
	Low,
}

@(private = "file")
Hand_Key :: struct {
	time:  f32,
	place: Hand_Place,
}

// The left wrist while it is below the screen, seen from the eye.
@(private)
LOW :: Vec3{8, 3, -17}

@(private)
Clip_Maker :: struct {
	a:         ^Weapon_Analysis,
	type:      Weapon_Type,
	arms:      ^First_Person_Arms,
	gun_rig:   ^Gun_Rig,
	skeleton:  ^Skeleton,
	idle:      Character_Pose,
	// The arms' bones in the viewmodel.
	to_out:    []int,
	home:      XForm,
	home_hand: Hand_Pose,
	has_home:  bool,
	// The hand on the magazine, on the weapon, and the way it comes out.
	mag:       XForm,
	mag_hand:  Hand_Pose,
	has_mag:   bool,
	exit:      Vec3,
	pump_held: bool,
	// Which way the hand backs off each hold, on the weapon.
	home_off:  Vec3,
	mag_off:   Vec3,
	// A melee weapon's tip and the side its knuckles face, on the weapon.
	tip, edge: Vec3,
}

// How each type of gun kicks: inches back, degrees up, and the clip's length.
@(private = "file")
Kick :: struct {
	back, up, seconds: f32,
}

@(private = "file")
kick_of :: proc(t: Weapon_Type) -> Kick {
	#partial switch t {
	case .Pistol: return {0.8, 6, 0.35}
	case .Revolver: return {0.9, 9, 0.45}
	case .Smg: return {0.4, 1.4, 0.25}
	case .Sniper: return {1.2, 4.5, 0.6}
	case .Shotgun: return {1.2, 5, 0.5}
	case .Launcher: return {1, 3, 0.6}
	}
	return {0.55, 1.8, 0.3}
}

@(private)
ease :: proc "contextless" (x, from, to: f32) -> f32 {
	return smoothstep(clamp((x - from) / (to - from), 0, 1))
}

// 0 to 1 at peak and back, without a corner; 0 again at the clip's end.
@(private)
pulse :: proc "contextless" (t, peak, seconds: f32) -> f32 {
	x := t / peak
	return x * math.exp(1 - x) * (1 - ease(t / seconds, 0.7, 1))
}

// Rises from a to b and falls from c to d, eased.
@(private)
plateau :: proc "contextless" (u, a, b, c, d: f32) -> f32 {
	return ease(u, a, b) * (1 - ease(u, c, d))
}

// The gun's own motion in a clip, about the firing wrist: position (inches)
// and angles (pitch down, yaw left, roll, in degrees), seen from the eye.
@(private)
gun_motion :: proc(m: ^Clip_Maker, role: Animation_Role, t, seconds: f32) -> (pos, angles: Vec3) {
	// How a reload holds the gun: raised, its magazine turned to the left hand.
	RAISED :: Vec3{-0.4, 0.3, 0.5}
	TILTED :: Vec3{-6, 0, 14}
	u := t / seconds
	#partial switch role {
	case .Idle, .Ads_Idle, .Walk, .Sprint:
		w := 2 * math.PI * u
		return {0, 0.03 * math.sin(2 * w), 0.05 * math.sin(w)}, {-0.2 * math.sin(w), 0, 0.12 * math.sin(2 * w)}
	case .Fire, .Fire_Empty, .Ads_Fire:
		k := kick_of(m.type)
		back, up := pulse(t, 0.03, seconds), pulse(t, 0.045, seconds)
		return {-k.back * back, 0, 0.12 * k.back * up}, {-k.up * up, 0, 0}
	case .Reload, .Tactical_Reload, .Empty_Reload:
		e := plateau(u, 0.02, 0.2, 0.8, 0.98)
		return RAISED * e, TILTED * e
	case .Reload_Start:
		return RAISED * ease(u, 0, 1), TILTED * ease(u, 0, 1)
	case .Reload_Insert:
		return RAISED, TILTED
	case .Reload_End:
		return RAISED * (1 - ease(u, 0, 1)), TILTED * (1 - ease(u, 0, 1))
	case .Draw:
		e := 1 - ease(u, 0, 0.75)
		return {-2 * e, 0, -9 * e}, {25 * e, 0, 0}
	case .Holster:
		e := ease(u, 0, 1)
		return {-2 * e, 0, -9 * e}, {25 * e, 0, 0}
	}
	return
}

// The left hand's way through a clip. With a clip of the file's own, its
// magazine's motion says when the hand is on it.
@(private = "file")
hand_keys :: proc(m: ^Clip_Maker, role: Animation_Role, own: ^Clip, seconds: f32) -> []Hand_Key {
	keys := make([dynamic]Hand_Key, context.temp_allocator)
	mag := gun_part(m.gun_rig, .Magazine)
	#partial switch role {
	case .Reload, .Tactical_Reload, .Empty_Reload:
		if own != nil && mag != nil && m.has_mag && mag.bone < own.bones {
			leave, back := leave_and_return(own, mag.bone, 0.1)
			if l, left := leave.?; left {
				// There before it leaves and home by the end, whatever the
				// clip leaves it for either.
				reach := clamp(0.35 / seconds, 0.05, 0.3)
				on := max(l - 0.02, 0.1)
				off := max(min((back.? or_else 1) + 0.02, 1 - reach), on)
				append(&keys, Hand_Key{max(on - reach, 0), .Home}, Hand_Key{on, .Magazine}, Hand_Key{off, .Magazine}, Hand_Key{1, .Home})
				if off + reach < 1 {
					keys[3].time = off + reach
				}
				break
			}
		}
		switch {
		case own != nil && seconds < 1:
			// Too short for the hand to leave the gun and come back.
			append(&keys, Hand_Key{0, .Home})
		case own == nil && mag != nil && m.has_mag:
			append(&keys, Hand_Key{0.05, .Home}, Hand_Key{0.23, .Magazine}, Hand_Key{0.27, .Magazine}, Hand_Key{0.36, .Pulled}, Hand_Key{0.49, .Low}, Hand_Key{0.54, .Low}, Hand_Key{0.68, .Pulled}, Hand_Key{0.77, .Magazine}, Hand_Key{0.82, .Magazine}, Hand_Key{0.97, .Home})
		case m.has_mag:
			append(&keys, Hand_Key{0.05, .Home}, Hand_Key{0.25, .Low}, Hand_Key{0.38, .Low}, Hand_Key{0.58, .Pulled}, Hand_Key{0.68, .Magazine}, Hand_Key{0.76, .Magazine}, Hand_Key{0.95, .Home})
		case:
			append(&keys, Hand_Key{0.05, .Home}, Hand_Key{0.28, .Low}, Hand_Key{0.6, .Low}, Hand_Key{0.88, .Home})
		}
	case .Reload_Start:
		append(&keys, Hand_Key{0.1, .Home}, Hand_Key{1, .Low})
	case .Reload_Insert:
		at: Hand_Place = m.has_mag ? .Magazine : .Low
		append(&keys, Hand_Key{0, .Low}, Hand_Key{0.5, at}, Hand_Key{0.6, at}, Hand_Key{1, .Low})
	case .Reload_End:
		append(&keys, Hand_Key{0, .Low}, Hand_Key{0.75, .Home})
	case:
		append(&keys, Hand_Key{0, .Home})
	}
	return keys[:]
}

// The left wrist (seen from the eye) and fingers at a place, the gun at gun
// and its magazine and pump moved on it.
@(private = "file")
hand_at :: proc(m: ^Clip_Maker, place: Hand_Place, gun, mag_move, pump_move: XForm) -> (XForm, Hand_Pose) {
	switch place {
	case .Home:
		if m.has_home {
			return compose(gun, m.pump_held ? compose(pump_move, m.home) : m.home), m.home_hand
		}
	case .Magazine:
		return compose(gun, compose(mag_move, m.mag)), m.mag_hand
	case .Pulled:
		return compose(gun, {m.mag.pos + m.exit, m.mag.rot}), m.mag_hand
	case .Low:
	}
	return {LOW, compose(gun, m.has_mag ? m.mag : m.home).rot}, m.has_mag ? m.mag_hand : m.home_hand
}

// The hand between its keys. Leaving or taking its hold on the gun it opens
// and backs off before it goes anywhere, so no finger is dragged through the
// gun. free is 0 on the gun and 1 below the screen.
@(private = "file")
hand_along :: proc(m: ^Clip_Maker, keys: []Hand_Key, u: f32, gun, mag_move, pump_move: XForm) -> (at: XForm, fingers: Hand_Pose, free: f32) {
	loose :: proc(m: ^Clip_Maker, place: Hand_Place) -> f32 {
		return place == .Low || place == .Home && !m.has_home ? 1 : place == .Pulled ? 0.5 : 0
	}
	k := 0
	for k + 1 < len(keys) && keys[k + 1].time <= u {
		k += 1
	}
	from, from_hand := hand_at(m, keys[k].place, gun, mag_move, pump_move)
	if k + 1 >= len(keys) || u <= keys[k].time || keys[k].place == keys[k + 1].place {
		return from, from_hand, loose(m, keys[k].place)
	}
	to, to_hand := hand_at(m, keys[k + 1].place, gun, mag_move, pump_move)
	x := (u - keys[k].time) / (keys[k + 1].time - keys[k].time)
	if keys[k].place != .Home && keys[k + 1].place != .Home {
		s := ease(x, 0, 1)
		return {lerp3(from.pos, to.pos, s), slerp(from.rot, to.rot, s)}, hand_pose_lerp(from_hand, to_hand, s), lerp(loose(m, keys[k].place), loose(m, keys[k + 1].place), s)
	}
	s := ease(x, 0.12, 0.88)
	at = {lerp3(from.pos, to.pos, s), slerp(from.rot, to.rot, s)}
	fingers = hand_pose_lerp(from_hand, to_hand, s)
	open: f32
	for place, end in ([2]Hand_Place{keys[k].place, keys[k + 1].place}) {
		off := place == .Home && m.has_home ? m.home_off : place == .Magazine ? m.mag_off : {}
		if off == {} {
			continue
		}
		away := end == 0 ? plateau(x, 0, 0.35, 0.5, 0.9) : plateau(x, 0.1, 0.5, 0.65, 1)
		at.pos += rotate(gun.rot, off) * away * min(distance(from.pos, to.pos) * 0.35, 2)
		open = max(open, end == 0 ? plateau(x, 0, 0.3, 0.5, 0.9) : plateau(x, 0.1, 0.5, 0.6, 1))
	}
	for kind in fingers.has {
		for &f in fingers.flex[kind][:fingers.flex_count[kind]] {
			f *= 1 - 0.55 * open
		}
	}
	return at, fingers, lerp(loose(m, keys[k].place), loose(m, keys[k + 1].place), s)
}

@(private = "file")
lerp :: proc "contextless" (a, b, t: f32) -> f32 {
	return a + (b - a) * t
}

// A hand's target turned until its wrist bends no more than most degrees
// against the forearm that reaches it, the turn about the forearm kept.
@(private = "file")
wrist_eased :: proc(pose: ^Character_Pose, arm: ^Hand_Rig, target: XForm, most: f32) -> XForm {
	arm_reach(pose, arm, target)
	lower := pose_world_of(pose)[arm.lower_arm].rot
	rest := arm.skeleton.bones[arm.hand].rest.rot
	swing, twist := swing_twist(q_mul(q_mul(conj(lower), target.rot), conj(rest)), UNIT_X)
	bend := deg(q_angle_between(QUAT_IDENTITY, swing))
	if bend <= most {
		return target
	}
	return {target.pos, q_normalize(q_mul(lower, q_mul(q_mul(slerp(QUAT_IDENTITY, swing, most / bend), twist), rest)))}
}

// One clip of the viewmodel: the gun's parts from the file's clip (own) or
// made, the gun's motion, and both arms solved to it on every frame.
@(private)
clip_make :: proc(m: ^Clip_Maker, name: string, role: Animation_Role, own: ^Clip, move: ^Melee_Move = nil) -> Clip {
	g := m.gun_rig
	arms := m.arms
	c := &arms.character
	n := len(m.skeleton.bones)
	fps, seconds := f32(30), default_seconds(role)
	mag, pump, slide, trigger := gun_part(g, .Magazine), gun_part(g, .Pump), gun_part(g, .Slide), gun_part(g, .Trigger)
	if move != nil {
		fps, seconds = move.fps, move.seconds
	} else if own != nil {
		fps = own.fps > 0 ? own.fps : 30
		seconds = f32(max(frame_count(own^) - 1, 1)) / fps
	} else if role == .Idle {
		seconds = 4
	} else if role == .Fire {
		fps, seconds = 60, pump != nil ? 0.95 : kick_of(m.type).seconds
	}
	frames := own != nil ? frame_count(own^) : int(math.round(seconds * fps)) + 1
	seconds = f32(max(frames - 1, 1)) / fps
	clip := Clip{name = name, fps = fps, native_fps = fps, looping = role_loops(role), bones = n, frames = make([]XForm, frames * n)}
	swaps := own == nil && role == .Reload && mag != nil && m.has_mag
	keys := hand_keys(m, role, own, seconds)
	pivot := transform_point(arms.gun, arms.grip.right.wrist.pos)
	eye := inverse(arms.gun)
	pose := pose_clone(&m.idle, context.temp_allocator)
	locals := make([]XForm, len(g.defs), context.temp_allocator)
	world := make([]XForm, len(g.defs), context.temp_allocator)
	twists := [Side]f32{.Right = forearm_twist(&m.idle, &c.right), .Left = forearm_twist(&m.idle, &c.left)}
	place :: proc(g: ^Gun_Rig, world, locals: []XForm, bone: int, at: XForm) {
		world[bone] = at
		locals[bone] = to_local(world[g.parent[bone]], at)
	}
	slid :: proc(g: ^Gun_Rig, world, locals: []XForm, p: ^Gun_Part, back: f32) {
		if p != nil {
			place(g, world, locals, p.bone, {world[p.bone].pos - UNIT_X * back, world[p.bone].rot})
		}
	}
	moved :: proc(g: ^Gun_Rig, world: []XForm, p: ^Gun_Part) -> XForm {
		return p != nil ? compose(world[p.bone], inverse(g.rest[p.bone])) : XFORM_IDENTITY
	}
	for f in 0 ..< frames {
		t := f32(f) / fps
		u := t / seconds
		// The gun's parts, on the gun at rest.
		for d, i in g.defs {
			locals[i] = own != nil && i < g.source ? own.frames[f * own.bones + i] : d.rest
			world[i] = g.parent[i] < 0 ? locals[i] : compose(world[g.parent[i]], locals[i])
		}
		pull: f32
		if own == nil && move == nil && role == .Fire {
			pull = pulse(t, 0.03, seconds)
			if slide != nil && m.type == .Pistol {
				slid(g, world, locals, slide, plateau(t, 0.005, 0.035, 0.05, 0.12) * min(b_size(slide.bounds).x * 0.28, 2))
			}
			if pump != nil {
				slid(g, world, locals, pump, plateau(t, 0.35, 0.52, 0.58, 0.78) * clamp(b_size(pump.bounds).x * 0.45, 1.5, 3))
			}
			slid(g, world, locals, trigger, 0.1 * pull)
		}
		gun: XForm
		shoulder: Maybe(XForm)
		if move != nil {
			gun, shoulder = melee_at(m, move, t)
		} else {
			pos, angles := gun_motion(m, role, t, seconds)
			turn := eye_rotation(angles)
			gun = compose({pivot + pos - rotate(turn, pivot), turn}, arms.gun)
		}
		left, left_hand, free := hand_along(m, keys, u, gun, moved(g, world, mag), moved(g, world, pump))
		copy(pose.locals, m.idle.locals)
		pose.dirty = true
		if free > 0 {
			left = wrist_eased(&pose, &c.left, left, lerp(90, 25, free))
		}
		// The magazine stays in the hand from the pull to the insert.
		if swaps && u > 0.25 && u < 0.795 {
			on_gun := compose(to_local(gun, left), inverse(m.mag))
			place(g, world, locals, mag.bone, compose(on_gun, g.rest[mag.bone]))
		}
		out := clip.frames[f * n:(f + 1) * n]
		for d, i in g.defs {
			out[m.skeleton.index[d.name]] = g.parent[i] < 0 ? compose(compose(eye, gun), locals[i]) : locals[i]
		}
		// The arms, from the idle pose every frame so none drifts.
		copy(pose.locals, m.idle.locals)
		pose.dirty = true
		if by, has := shoulder.?; has {
			pose_set_world(&pose, c.right.clavicle, compose(by, pose_world_of(&pose)[c.right.clavicle]))
		}
		right_hand := arms.grip.right
		right_hand.flex[.Index][1] += 0.1 * pull
		arm_reach(&pose, &c.right, compose(gun, right_hand.wrist))
		arm_ik_apply_fingers(&pose, &c.right, &right_hand)
		arm_reach(&pose, &c.left, left)
		arm_ik_apply_fingers(&pose, &c.left, &left_hand)
		for side in Side {
			// Followed from the last frame's, never the other way round.
			arm := side == .Right ? &c.right : &c.left
			twists[side] += wrap_angle(forearm_twist(&pose, arm) - twists[side])
			forearm_untwist(&pose, arm, twists[side])
		}
		posed := pose_world_of(&pose)
		for k, i in m.to_out {
			out[k] = m.skeleton.bones[k].parent < 0 ? compose(eye, posed[i]) : pose.locals[i]
		}
	}
	align_quaternion_signs(&clip)
	return clip
}

// The left hand on the magazine: of the holds round it, the one its fingers
// and its arm take best.
@(private = "file")
hand_on_magazine :: proc(m: ^Clip_Maker, bvh: ^Mesh_Bvh, skin: []Skin_Point) {
	region, ok := magazine_region(m.a)
	surface, has := region.surface.?
	if !ok || !has {
		return
	}
	style: Grip_Style = surface.normal.z < -0.6 ? .Cradle : .Wrap
	right := hand_shape_of(&m.arms.character.right, &m.arms.grip.right)
	options := GRIP_OPTIONS_DEFAULT
	Job :: struct {
		m:       ^Clip_Maker,
		steps:   []Search_Step,
		bvh:     ^Mesh_Bvh,
		right:   ^Hand_Shape,
		options: ^Grip_Options,
		poses:   []Hand_Pose,
		scores:  []f32,
	}
	steps := search_steps(bvh, {surface = surface, style = style, confidence = region.confidence, reason = region.reason})
	job := Job{m, steps, bvh, &right, &options, make([]Hand_Pose, len(steps), context.temp_allocator), make([]f32, len(steps), context.temp_allocator)}
	parallel_for(len(steps), proc(i: int, data: rawptr) {
		d := (^Job)(data)
		arm := &d.m.arms.character.left
		request := build_request(d.m.a, d.steps[i].grip, arm, d.bvh, d.options, false, d.right, nil)
		pose := procedural_solve(&request)
		trial := pose_clone(&d.m.idle, context.temp_allocator)
		arm_reach(&trial, arm, compose(d.m.arms.gun, pose.wrist))
		d.poses[i] = pose
		d.scores[i] = quality_score(grasp_evaluate(&request, &pose)) - bend_penalty(wrist_bend(&trial, arm)) - abs(wrap_angle(forearm_twist(&trial, arm) - forearm_twist(&d.m.idle, arm))) * 0.8
	}, &job)
	best := 0
	for s, i in job.scores {
		if s > job.scores[best] {
			best = i
		}
	}
	request := build_request(m.a, steps[best].grip, &m.arms.character.left, bvh, &options, false, &right, nil)
	m.mag_hand, m.has_mag = hand_relieved(&request, job.poses[best], skin), true
	m.mag, m.mag_off = m.mag_hand.wrist, normalize(steps[best].grip.surface.normal)
}

// Whether a clip moves something of the gun that can be seen: some files
// animate a magazine bone that no part of the mesh follows.
@(private = "file")
clip_shows :: proc(g: ^Gun_Rig, clip: ^Clip) -> bool {
	drawn := make([]bool, len(g.defs), context.temp_allocator)
	for t in g.triangles {
		for b := int(g.mesh.vertex_bone[g.mesh.indices[t * 3]]); b > 0; b = g.parent[b] {
			drawn[b] = true
		}
	}
	first := frame(clip^, 0)
	for f in 1 ..< frame_count(clip^) {
		for x, b in frame(clip^, f) {
			if drawn[b] && (distance(x.pos, first[b].pos) > 0.05 || q_angle_between(x.rot, first[b].rot) > 0.02) {
				return true
			}
		}
	}
	return false
}

// Every clip the setup plays with the arms on it, and the made ones for the
// actions it has none for.
@(private = "file")
arms_clips :: proc(m: ^Clip_Maker, setup: ^Weapon_Setup) -> []Clip {
	arms := m.arms
	clips := make([dynamic]Clip)
	arms.animations = make(map[Animation_Role]Animation_Binding)
	arms.events = make([dynamic]Weapon_Event)
	arms.made = make([dynamic]string)
	source := Weapon_Asset{clips = m.gun_rig.clips}
	taken := make(map[string]bool, 16, context.temp_allocator)
	for role in ROLES_ALL {
		binding, has := setup.weapon_animations[role]
		if !has || binding.clip == "" {
			continue
		}
		if role == .Reload {
			if own := find_clip(&source, binding.clip); own != nil && !clip_shows(m.gun_rig, own) {
				continue
			}
		}
		arms.animations[role] = binding
		names := make([dynamic]string, context.temp_allocator)
		append(&names, binding.clip)
		append(&names, ..binding.variants[:])
		for name in names {
			key := strings.to_lower(engine_sequence(name, context.temp_allocator), context.temp_allocator)
			if own := find_clip(&source, name); own != nil && frame_count(own^) > 0 && !taken[key] {
				taken[key] = true
				append(&clips, clip_make(m, own.name, role, own))
			}
		}
	}
	for e in setup.events {
		if e.role in arms.animations {
			append(&arms.events, e)
		}
	}
	magazine, pump := gun_part(m.gun_rig, .Magazine) != nil, gun_part(m.gun_rig, .Pump) != nil
	reloads := false
	for role in ([?]Animation_Role{.Reload, .Tactical_Reload, .Empty_Reload, .Reload_Insert}) {
		reloads ||= role in arms.animations
	}
	for role in ([?]Animation_Role{.Idle, .Fire, .Reload}) {
		if role in arms.animations || role == .Reload && reloads {
			continue
		}
		name := strings.to_lower(fmt.tprint(role))
		if taken[name] {
			name = strings.concatenate({"arms_", name})
		}
		append(&clips, clip_make(m, name, role, nil))
		append(&arms.made, name)
		arms.animations[role] = {clip = name, confidence = 1, variants = make([dynamic]string)}
		#partial switch role {
		case .Fire:
			append(&arms.events, Weapon_Event{role, .Fire, 0, false}, Weapon_Event{role, .MuzzleFlash, 0, false})
			if setup.eject != nil {
				append(&arms.events, Weapon_Event{role, .ShellEject, pump ? 0.5 : 0.12, false})
			}
		case .Reload:
			if m.has_mag {
				if magazine {
					append(&arms.events, Weapon_Event{role, .MagazineDetach, 0.27, false})
				}
				append(&arms.events, Weapon_Event{role, .MagazineInsert, magazine ? 0.77 : 0.68, false})
			}
			append(&arms.events, Weapon_Event{role, .ReloadComplete, 0.95, false})
		}
	}
	return clips[:]
}

// ---- the viewmodel ----------------------------------------------------------------------------------

// The arms on a gun: held where the stock viewmodels hold theirs, the hands
// on its grips (primary, support), and its clips.
first_person_arms_build :: proc(a: ^Weapon_Analysis, setup: ^Weapon_Setup, primary: Grip_Candidate, support: Maybe(Grip_Candidate), backend: ^Grip_Backend, keep, reloads: []string, allocator := context.allocator) -> (arms: ^First_Person_Arms, error: string) {
	context.allocator = allocator
	data := new(Character_Data)
	data^, error = first_person_arms_data()
	if error != "" {
		return
	}
	arms = new(First_Person_Arms)
	c := &arms.character
	c^, _ = character_rig_from(&data.skeleton)
	// A throwable is held and moved in one hand as a melee weapon is.
	thrown := setup.type == .Throwable
	melee := setup.type == .Melee || thrown
	key := melee ? "Melee" : arms_pose_key(setup.type, analysis_length(a))
	reference := character_pose(&data.skeleton, slice.clone(data.poses[key]))
	primary, support := primary, support
	if other, two := support.?; melee && !thrown && two && setup.use_support_hand {
		melee_left_up(&reference, data.poses["Smg"])
		primary, support = melee_spread(a, setup, primary, other)
	}
	options := GRIP_OPTIONS_DEFAULT
	options.wrist_preference = 0
	options.use_support_hand = setup.use_support_hand
	options.index_on_trigger = setup.index_on_trigger
	options.backend = backend
	options.keep_support = melee
	arms.grip = grip_solve(a, primary, support, c, &reference, options)
	grip := &arms.grip
	stock := slice.clone(pose_world_of(&reference), context.temp_allocator)
	tip, edge := UNIT_X, Vec3{}
	if melee {
		edge = melee_edge(a, c, &grip.right)
		blade := !thrown || !throw_in_fingers(setup)
		if blade {
			arms.gun = melee_held(a, &grip.right, edge, stock[c.right.hand].pos, grip.left != nil)
		} else {
			// The throw swings what is up and ahead in the hand.
			arms.gun = throw_held(grip.right_request.surface)
			tip, edge = rotate(conj(arms.gun.rot), UNIT_Z), rotate(conj(arms.gun.rot), UNIT_X)
		}
	} else {
		arms.gun = gun_framed(a, compose(stock[c.hold_bone], grip.weapon_in_hold), grip.right.wrist.pos, stock_gun(key))
	}
	skin := hand_skin_load()
	grip.right = hand_relieved(&grip.right_request, grip.right, skin[.Right])
	grip.right_quality = grasp_evaluate(&grip.right_request, &grip.right)
	if request, has := &grip.left_request.?; has && request.style != .Overlay {
		left := hand_relieved(request, grip.left.? or_else {}, skin[.Left])
		grip.left, grip.left_quality = left, grasp_evaluate(request, &left)
	}
	if request, has := grip.left_request.?; has && request.style == .Overlay && (key == "Pistol" || key == "Revolver") {
		left := hands_together(c, stock, grip.right.wrist)
		grip.left, grip.left_quality, grip.left_source = left, grasp_evaluate(&request, &left), "s&box's own two-handed pistol hold"
	}
	// The idle pose: each arm moved and swung to its hand.
	bvh := weapon_bvh(a)
	m := Clip_Maker{a = a, type = setup.type, arms = arms, idle = reference, tip = tip, edge = edge}
	idle := &m.idle
	arm_place(idle, &c.right, compose(arms.gun, grip.right.wrist), &bvh, arms.gun)
	arm_ik_apply_fingers(idle, &c.right, &grip.right)
	if left, has := grip.left.?; has {
		m.home, m.home_hand, m.has_home = left.wrist, left, true
		m.home_off = normalize(grip.left_request.?.surface.normal)
		arm_place(idle, &c.left, compose(arms.gun, left.wrist), &bvh, arms.gun)
		arm_ik_apply_fingers(idle, &c.left, &left)
		grip.left_bend = wrist_bend(idle, &c.left)
	} else {
		// Held in one hand: the other waits below the screen.
		m.home = to_local(arms.gun, {LOW, pose_world_of(idle)[c.left.hand].rot})
		m.home_hand = hand_pose_open(&c.left, m.home)
		arm_reach(idle, &c.left, compose(arms.gun, m.home))
	}
	forearm_untwist(idle, &c.right, forearm_twist(idle, &c.right))
	forearm_untwist(idle, &c.left, forearm_twist(idle, &c.left))
	grip.posed = pose_clone(idle)
	grip.right_bend = wrist_bend(idle, &c.right)
	grip.right_reach, grip.left_reach = {reached = true}, {reached = true}
	// The viewmodel's rig: the gun's bones, then the arms'.
	arms.renamed = make(map[string]string)
	g := gun_rig_build(a, keep, reloads, &data.skeleton, &arms.renamed)
	m.gun_rig = &g
	eye := inverse(arms.gun)
	world := pose_world_of(idle)
	defs := make([dynamic]Bone_Def, context.temp_allocator)
	append(&defs, ..g.defs[:])
	arms.bones = make([]string, len(data.skeleton.bones))
	for b, i in data.skeleton.bones {
		append(&defs, Bone_Def{b.name, b.parent < 0 ? "" : data.skeleton.bones[b.parent].name, b.parent < 0 ? compose(eye, world[i]) : idle.locals[i]})
		arms.bones[i] = b.name
	}
	skeleton: Skeleton
	if skeleton, error = skeleton_create(defs[:]); error != "" {
		return
	}
	m.skeleton = &skeleton
	m.to_out = make([]int, len(data.skeleton.bones), context.temp_allocator)
	for b, i in data.skeleton.bones {
		m.to_out[i] = skeleton.index[b.name]
	}
	hand_on_magazine(&m, &bvh, skin[.Left])
	mag := gun_part(&g, .Magazine)
	if mag != nil {
		arms.magazine = g.defs[mag.bone].name
		m.exit = magazine_exit(a, &g, mag, setup.type == .Pistol)
	} else {
		// Nothing comes out: the hand feeds the gun from just off it.
		m.mag.pos += m.mag_off * 0.6
		m.exit = m.mag_off * 1.5
	}
	if pump := gun_part(&g, .Pump); pump != nil && m.has_home {
		held, _ := support.?
		m.pump_held = b_dist_sq(pump.bounds, held.surface.contact) < 0.25
	}
	arms.reload = melee ? "" : !m.has_mag ? "the left hand fetches ammunition from below" : mag != nil ? "the left hand changes the magazine" : "the left hand loads it from below"
	clips := thrown ? throw_clips(&m) : melee ? melee_clips(&m) : arms_clips(&m, setup)
	for &b, v in g.mesh.vertex_bone {
		b = i32(skeleton.index[g.defs[b].name])
		g.mesh.joints[v], g.mesh.weights[v] = {b, 0, 0, 0}, {1, 0, 0, 0}
	}
	arms.rig = {
		asset = {
			name = a.asset.name,
			kind = a.asset.kind,
			source_path = a.asset.source_path,
			skeleton = skeleton,
			mesh = g.mesh,
			clips = clips,
			attachments = a.asset.attachments,
		},
		triangles = g.triangles,
		camera_axes = QUAT_IDENTITY,
		eye = eye,
		eye_source = "the added first-person arms",
	}
	return arms, ""
}
