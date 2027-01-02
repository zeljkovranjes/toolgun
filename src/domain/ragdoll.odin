// Ragdoll and hitboxes: physics bodies fitted to the skin each bone carries,
// joints between them limited as s&box's own Human ragdoll limits them, and
// hitboxes tagged as the Human's are, for any rigged character. Humanoids
// (found by the retargeter's mapping) get the Human's bodies and limits by
// role; other rigs (animals, props, tails) get a body per bone that carries
// enough skin, joined in chains.
package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"
import "../formats/vmdl"

// What a body is, which decides its joint's limits and its hitbox's tags.
Ragdoll_Part :: enum u8 {
	Other,
	Pelvis,
	// The lower spine body, between the pelvis and the chest.
	Spine,
	Chest,
	Neck,
	Head,
	Clavicle,
	Upper_Arm,
	Forearm,
	Hand,
	Thigh,
	Calf,
	Foot,
	Tail,
	// A chain bone of a rig that is no humanoid: a leg, a wing, an ear.
	Limb,
}

RAGDOLL_PART_NAMES := [Ragdoll_Part]string {
	.Other     = "other",
	.Pelvis    = "pelvis",
	.Spine     = "spine",
	.Chest     = "chest",
	.Neck      = "neck",
	.Head      = "head",
	.Clavicle  = "clavicle",
	.Upper_Arm = "upper arm",
	.Forearm   = "forearm",
	.Hand      = "hand",
	.Thigh     = "thigh",
	.Calf      = "calf",
	.Foot      = "foot",
	.Tail      = "tail",
	.Limb      = "limb",
}

Ragdoll_Shape :: enum u8 {
	Capsule,
	Box,
	// A capsule of no length.
	Sphere,
}

Ragdoll_Joint_Kind :: enum u8 {
	// A ball joint: a swing cone and a twist about the limb.
	Cone,
	// A hinge (knee, elbow): flexion one way from straight.
	Hinge,
}

// The limits a joint of one part gets. Angles in degrees; a hinge's are
// flexion from a straight limb, positive as the limb bends.
Ragdoll_Limit :: struct {
	kind:      Ragdoll_Joint_Kind,
	swing:     f32,
	twist_min: f32,
	twist_max: f32,
	flex_min:  f32,
	flex_max:  f32,
	friction:  f32,
}

// The ragdoll every part is mapped from: s&box's Human (models/citizen_human/
// human.vmdl), its joints' limits by the part of their child body and its
// hitboxes' tags by part and side.
Ragdoll_Reference :: struct {
	limits: [Ragdoll_Part]Ragdoll_Limit,
	tags:   [Ragdoll_Part][Side]string,
	// Where a part's cone is centred when not on the limb at rest: out
	// (towards the part's side), up and forward, as the Human's is at bind.
	// Zero for the limb's own direction.
	axes:   [Ragdoll_Part][3]f32,
	// The file the limits were read from; "" for the built-in copy.
	source: string,
	// Parts whose limits the file gave.
	read:   bit_set[Ragdoll_Part],
}

// The Human's own values (human_physicsjointlist and human_hitboxsetlist,
// s&box 26.12), for when no install is found; chain parts (tail, limb, other)
// have none there.
ragdoll_reference_default :: proc() -> (r: Ragdoll_Reference) {
	r.limits = {
		.Other     = {kind = .Cone, swing = 30, twist_min = -15, twist_max = 15, friction = 2},
		.Pelvis    = {kind = .Cone, swing = 20, twist_min = -20, twist_max = 20, friction = 4},
		.Spine     = {kind = .Cone, swing = 20, twist_min = -20, twist_max = 20, friction = 4},
		.Chest     = {kind = .Cone, swing = 25, twist_min = -20, twist_max = 20, friction = 3},
		.Neck      = {kind = .Cone, swing = 10, twist_min = -10, twist_max = 10, friction = 4},
		.Head      = {kind = .Cone, swing = 35, twist_min = -25, twist_max = 25, friction = 1.5},
		.Clavicle  = {kind = .Cone, swing = 10, twist_min = -10, twist_max = 10, friction = 4},
		.Upper_Arm = {kind = .Cone, swing = 60, twist_min = -19, twist_max = 19, friction = 1},
		.Forearm   = {kind = .Hinge, flex_min = 0, flex_max = 140, friction = 2},
		.Hand      = {kind = .Cone, swing = 60, twist_min = -40, twist_max = 40, friction = 4},
		.Thigh     = {kind = .Cone, swing = 75, twist_min = -30, twist_max = 30, friction = 2.5},
		.Calf      = {kind = .Hinge, flex_min = 0, flex_max = 130, friction = 1.8},
		.Foot      = {kind = .Cone, swing = 30, twist_min = -18, twist_max = 18, friction = 0.8},
		.Tail      = {kind = .Cone, swing = 30, twist_min = -20, twist_max = 20, friction = 2},
		.Limb      = {kind = .Cone, swing = 45, twist_min = -20, twist_max = 20, friction = 2},
	}
	// The Human's (and the Citizen's) shoulder cones point out, 19 degrees
	// down and 10 back, whatever the arm's rest: an arm can hang at the side
	// and reach up, from a T-pose as from an A-pose.
	r.axes[.Upper_Arm] = {0.928, -0.324, -0.183}
	r.tags[.Pelvis] = {.None = "stomach pelvis", .Left = "stomach pelvis", .Right = "stomach pelvis"}
	r.tags[.Spine] = {.None = "spine chest", .Left = "spine chest", .Right = "spine chest"}
	r.tags[.Chest] = r.tags[.Spine]
	r.tags[.Neck] = {.None = "neck head", .Left = "neck head", .Right = "neck head"}
	r.tags[.Head] = {.None = "head", .Left = "head", .Right = "head"}
	r.tags[.Clavicle] = {.None = "arm clavicle", .Left = "arm left clavicle", .Right = "arm right clavicle"}
	r.tags[.Upper_Arm] = {.None = "arm upper", .Left = "arm left upper", .Right = "arm right upper"}
	r.tags[.Forearm] = {.None = "arm lower", .Left = "arm left lower", .Right = "arm right lower"}
	r.tags[.Hand] = {.None = "hand", .Left = "left hand", .Right = "right hand"}
	r.tags[.Thigh] = {.None = "leg upper", .Left = "leg left upper", .Right = "leg right upper"}
	r.tags[.Calf] = {.None = "leg lower", .Left = "leg left lower", .Right = "leg right lower"}
	r.tags[.Foot] = {.None = "leg ankle", .Left = "leg left ankle", .Right = "leg right ankle"}
	r.tags[.Tail] = {.None = "tail", .Left = "tail left", .Right = "tail right"}
	r.tags[.Limb] = {.None = "limb", .Left = "limb left", .Right = "limb right"}
	r.tags[.Other] = {.None = "body", .Left = "body left", .Right = "body right"}
	return
}

// The reference read from a model's ragdoll (the Human's): each joint's
// limits under the part its child body plays, each hitbox's tags under its
// bone's part and side, over the built-in values for what the file lacks.
// Parts are read from the bone names (arm_upper_L, leg_lower_R, ankle_L, ...).
ragdoll_reference_read :: proc(physics: vmdl.Physics, source: string) -> (r: Ragdoll_Reference) {
	r = ragdoll_reference_default()
	r.source = source
	for j in physics.joints {
		child := read_name(j.child)
		parent := read_name(j.parent)
		part := part_of_kind(child.kind)
		if child.kind == .Spine && parent.kind == .Spine {
			part = .Chest
		}
		if part == .Other || part in r.read {
			continue
		}
		l := r.limits[part]
		l.friction = j.friction
		switch j.class {
		case .Conical:
			l.kind = .Cone
			if j.swing_limited {
				l.swing = j.swing
			}
			if j.twist_limited {
				l.twist_min, l.twist_max = j.twist_min, j.twist_max
			}
		case .Revolute:
			l.kind = .Hinge
			if j.limited {
				// A hinge flexes one way from straight: the side its range
				// lies on is flexion (the Human's knee runs -130..0).
				if j.max_angle <= 0 && j.min_angle < 0 {
					l.flex_min, l.flex_max = -j.max_angle, -j.min_angle
				} else {
					l.flex_min, l.flex_max = j.min_angle, j.max_angle
				}
			}
		case .Spherical, .Prismatic, .Weld, .Other:
			continue
		}
		r.limits[part] = l
		r.read += {part}
	}
	for h in physics.hitboxes {
		name := read_name(h.bone)
		part := part_of_kind(name.kind)
		if part == .Other || h.tags == "" {
			continue
		}
		// The reference model was parsed in scratch memory.
		r.tags[part][name.side] = strings.clone(h.tags)
		if part == .Spine {
			r.tags[.Chest][name.side] = r.tags[part][name.side]
		}
	}
	return
}

@(private)
part_of_kind :: proc(kind: Role_Kind) -> Ragdoll_Part {
	#partial switch kind {
	case .Hips:
		return .Pelvis
	case .Spine:
		return .Spine
	case .Neck:
		return .Neck
	case .Head:
		return .Head
	case .Clavicle:
		return .Clavicle
	case .Upper_Arm:
		return .Upper_Arm
	case .Forearm:
		return .Forearm
	case .Hand:
		return .Hand
	case .Thigh:
		return .Thigh
	case .Calf:
		return .Calf
	case .Foot:
		return .Foot
	case .Tail:
		return .Tail
	}
	return .Other
}

// One physics body: a shape on a bone, in the bone's frame and the model's
// units (rest pose, scale applied).
Ragdoll_Body :: struct {
	bone:     int,
	name:     string,
	part:     Ragdoll_Part,
	side:     Side,
	// The body it hangs from, -1 for the root.
	parent:   int,
	shape:    Ragdoll_Shape,
	// A capsule's ends (a sphere's centre twice) and radius.
	a, b:     [3]f32,
	radius:   f32,
	// A box: centre, turn and half sizes.
	center:   [3]f32,
	rotation: quaternion128,
	half:     [3]f32,
	// In cubic metres and kilograms.
	volume:   f32,
	mass:     f32,
	// The skin vertices it was fitted to, and the share of them its shape holds.
	vertices: int,
	covered:  f32,
	// The s&box surface it is of.
	surface:  string,
	// The body like it on the other side, -1 for none (ragdoll_find_twins).
	twin:     int,
}

// A joint between a body and the one it hangs from. Its frame is in the
// parent body's bone frame, at the child bone's origin: Z is the twist axis
// of a cone, the hinge axis of a hinge (positive flexes).
Ragdoll_Joint :: struct {
	parent, child: int,
	kind:          Ragdoll_Joint_Kind,
	origin:        [3]f32,
	rotation:      quaternion128,
	swing:         f32,
	twist_min:     f32,
	twist_max:     f32,
	// A hinge's range from the rest pose, and how bent the limb is at rest.
	min_angle:     f32,
	max_angle:     f32,
	rest_bend:     f32,
	friction:      f32,
}

// A hitbox on a bone, in its frame and the model's units.
Ragdoll_Hitbox :: struct {
	bone:   int,
	name:   string,
	// Its name among the ragdoll's hitboxes, no two the same: what an edit
	// goes by.
	key:    string,
	tags:   string,
	part:   Ragdoll_Part,
	side:   Side,
	// Fitted ones are capsules; a model's own can be a sphere, or a box along
	// the bone's axes with a and b its least and greatest corner.
	shape:  Ragdoll_Shape,
	a, b:   [3]f32,
	radius: f32,
	surface: string,
	// The model's list it is in ("" for Toolgun's), and ModelDoc's switch of
	// that name, both kept as the model has them.
	set:    string,
	translation_only: bool,
	// The key of the hitbox like it on the other side ("" for none), and
	// whether that one's ends run the other way.
	twin:   string,
	twin_turned: bool,
}

Ragdoll_Mode :: enum u8 {
	// Humanoid when the mapping finds an upright humanoid whose arms are no
	// wings, chains otherwise.
	Auto,
	Humanoid,
	Chain,
}

// The limb bodies of a humanoid: left and right roles and the part they play.
RAGDOLL_LIMBS :: [?]struct {
	roles: [2]Role,
	part:  Ragdoll_Part,
} {
	{{.Upper_Arm_L, .Upper_Arm_R}, .Upper_Arm},
	{{.Forearm_L, .Forearm_R}, .Forearm},
	{{.Hand_L, .Hand_R}, .Hand},
	{{.Thigh_L, .Thigh_R}, .Thigh},
	{{.Calf_L, .Calf_R}, .Calf},
	{{.Foot_L, .Foot_R}, .Foot},
}

RAGDOLL_SURFACE :: vmdl.PHYSICS_SURFACE
// s&box's flesh surface: the Human's bodies weigh their shapes' volume at it.
RAGDOLL_DENSITY :: 900
// How far a hinge's axis may tip, in degrees.
RAGDOLL_HINGE_PLAY :: 5
// What a body with wings weighs of that: its bones are hollow and much of its
// size is feathers.
RAGDOLL_WINGED :: f32(.5)
RAGDOLL_PERCENTILE :: 0.7
// A humanoid's mass at the default density: a person of RAGDOLL_PERSON_MASS
// kilograms at RAGDOLL_PERSON_HEIGHT metres, scaled by the cube of the height,
// times RAGDOLL_BUILD_MIN to RAGDOLL_BUILD_MAX (BMI 17 to 27 at 1.75 m).
RAGDOLL_PERSON_MASS :: 70
RAGDOLL_PERSON_HEIGHT :: 1.75
RAGDOLL_BUILD_MIN :: 0.75
RAGDOLL_BUILD_MAX :: 1.2
// The most a body may outweigh one jointed to it: a far lighter body (a thin
// strip of skin, a light head under a heavy trunk) makes the solver shake the
// ragdoll apart.
RAGDOLL_MASS_RATIO :: 10
// A shape's least thickness for its length: a capsule's radius, or a box's
// shorter sides, at least this share of its length.
RAGDOLL_MIN_THICKNESS :: 0.1

Ragdoll_Options :: struct {
	mode:          Ragdoll_Mode,
	// Kilograms per cubic metre; RAGDOLL_DENSITY (s&box's flesh) when 0.
	density:       f32,
	// The whole body's mass in kilograms, shared by volume; by density when 0
	// (a humanoid's, at the default density, kept to a person's of its height).
	total_mass:    f32,
	// The share of a body's skin its radius takes in (RAGDOLL_PERCENTILE when 0).
	percentile:    f32,
	capsules_only: bool,
	no_hitboxes:   bool,
	// The model's own hitboxes in place of fitted ones.
	own_hitboxes:  bool,
	// The s&box surface of every body and hitbox; "" for what the model has on
	// a bone already, RAGDOLL_SURFACE where it has none.
	surface:       string,
	// Bones that sway (their chains' bodies are Sway's): no humanoid's body is
	// on one, and the bodies of another rig leave them and what hangs from
	// them out.
	swayed:        []int,
	// The body's limbs (body_limbs): each gets bodies of its own and joints
	// that suit it. A humanoid's arms, legs and head stay the reference's.
	limbs:         []Named_Limb,
	// Model-space poses out of the model's clips, one after the other, that
	// the limbs' joints are measured by.
	poses:         []Transform,
}

Ragdoll :: struct {
	humanoid:    bool,
	bodies:      []Ragdoll_Body,
	joints:      []Ragdoll_Joint,
	hitboxes:    []Ragdoll_Hitbox,
	// Every hitbox was taken out by hand: the model is to have none.
	no_hitboxes_left: bool,
	total_mass:  f32,
	// The share of skinned vertices some shape holds at rest.
	coverage:    f32,
	// Metres per model unit.
	unit_meters: f32,
	notes:       []string,
}

// A point in a bone's frame (shapes and joint anchors) in model space, the
// bone posed at frame; bone scale does not size shapes.
ragdoll_point :: proc(frame: Transform, p: [3]f32) -> [3]f32 {
	return frame.translation + model.rotate(frame.rotation, p)
}

ragdoll_direction :: proc(q: quaternion128, v: [3]f32) -> [3]f32 {
	return model.rotate(q, v)
}

// Body index by bone index, -1 for none.
ragdoll_body_of :: proc(r: Ragdoll, bone: int) -> int {
	for b, i in r.bodies {
		if b.bone == bone {
			return i
		}
	}
	return -1
}

// ---- building ------------------------------------------------------------------

// Fits a ragdoll to a rigged model in its rest pose: meshes in the
// skeleton's model space and units, unit_meters metres to a unit.
ragdoll_build :: proc(skeleton: Skeleton, meshes: []Mesh, mapping: Bone_Mapping, reference: Ragdoll_Reference, options: Ragdoll_Options, unit_meters: f32, allocator := context.allocator) -> (result: Ragdoll, error: string) {
	n := len(skeleton.bones)
	if n == 0 {
		return {}, "the model has no bones"
	}
	notes := make([dynamic]string, allocator)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	rig := analyze(skeleton, context.temp_allocator)
	height := max(rig.height, 1e-3)

	// Every skinned vertex: where it is, its strongest bone, and the skin
	// area it stands for (a third of its triangles'), so dense insides (teeth,
	// eyes, a tongue) count for little and the surface for much. rigid is the
	// one bone a whole mesh hangs from (a held sword, a shield), -1 otherwise.
	points := make([dynamic][3]f32, context.temp_allocator)
	strongest := make([dynamic]i32, context.temp_allocator)
	rigid := make([dynamic]i32, context.temp_allocator)
	influences := make([dynamic][4]u16, context.temp_allocator)
	weights := make([dynamic][4]f32, context.temp_allocator)
	areas := make([dynamic]f32, context.temp_allocator)
	for m in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		first := len(points)
		mesh_bone := i32(-2)
		area := make([]f32, len(m.positions), context.temp_allocator)
		for t := 0; t + 2 < len(m.indices); t += 3 {
			a, b, c := m.indices[t], m.indices[t + 1], m.indices[t + 2]
			if int(a) >= len(area) || int(b) >= len(area) || int(c) >= len(area) {
				continue
			}
			third := linalg.length(linalg.cross(m.positions[b] - m.positions[a], m.positions[c] - m.positions[a])) / 6
			area[a] += third
			area[b] += third
			area[c] += third
		}
		for p, v in m.positions {
			if area[v] <= 0 {
				continue
			}
			best, best_w := -1, f32(0)
			for k in 0 ..< 4 {
				j := int(m.joints[v][k])
				if m.weights[v][k] > best_w && j < n {
					best, best_w = j, m.weights[v][k]
				}
			}
			if best < 0 {
				continue
			}
			switch {
			case mesh_bone == -2:
				mesh_bone = best_w >= 0.99 ? i32(best) : -1
			case mesh_bone != i32(best) || best_w < 0.99:
				mesh_bone = -1
			}
			append(&points, p)
			append(&strongest, i32(best))
			append(&influences, m.joints[v])
			append(&weights, m.weights[v])
			append(&areas, area[v])
		}
		for _ in first ..< len(points) {
			append(&rigid, max(mesh_bone, -1))
		}
	}
	if len(points) == 0 {
		append(&notes, "the model has no skinned mesh: shapes are sized from the bones")
	}

	humanoid := false
	profile := build_profile(skeleton, mapping, context.temp_allocator)
	switch options.mode {
	case .Humanoid:
		if missing := humanoid_missing(mapping); missing != "" {
			return {}, fmt.aprintf("the mapping finds no %s: choose the chain mode, or map the bones in the retargeter", missing)
		}
		humanoid = true
	case .Chain:
	case .Auto:
		humanoid = humanoid_missing(mapping) == "" && upright(rig, mapping) && !arms_are_wings(profile, mapping)
	}

	// What sways keeps its hitboxes: its skin, and the bones they are on.
	swaying := Swaying_Skin {
		bones     = make([dynamic]int, context.temp_allocator),
		parts     = make([dynamic]Ragdoll_Part, context.temp_allocator),
		sides     = make([dynamic]Side, context.temp_allocator),
		points    = make([dynamic][3]f32, context.temp_allocator),
		strongest = make([dynamic]i32, context.temp_allocator),
		areas     = make([dynamic]f32, context.temp_allocator),
	}
	if !humanoid && len(options.swayed) > 0 {
		chain_bodies(skeleton, rig, points[:], strongest[:], &swaying.bones, &swaying.parts, &swaying.sides)
		loose := make([]bool, n, context.temp_allocator)
		for bone in options.swayed {
			loose[bone] = true
		}
		for b, i in skeleton.bones {
			loose[i] ||= b.parent >= 0 && loose[b.parent]
		}
		for i := len(swaying.bones) - 1; i >= 0; i -= 1 {
			if !loose[swaying.bones[i]] {
				ordered_remove(&swaying.bones, i)
				ordered_remove(&swaying.parts, i)
				ordered_remove(&swaying.sides, i)
			}
		}
		kept := 0
		for v in 0 ..< len(points) {
			if !loose[strongest[v]] {
				points[kept], strongest[kept], rigid[kept], influences[kept], weights[kept], areas[kept] = points[v], strongest[v], rigid[v], influences[v], weights[v], areas[v]
				kept += 1
				continue
			}
			// To the nearest bone with a hitbox above it, or all of a small
			// chain to its first bone.
			bone := int(strongest[v])
			for !slice.contains(swaying.bones[:], bone) {
				if parent := skeleton.bones[bone].parent; parent >= 0 && loose[parent] {
					bone = parent
					continue
				}
				append(&swaying.bones, bone)
				append(&swaying.parts, Ragdoll_Part.Other)
				append(&swaying.sides, side_of(rig, bone))
			}
			append(&swaying.points, points[v])
			append(&swaying.strongest, i32(bone))
			append(&swaying.areas, areas[v])
		}
		resize(&points, kept)
		resize(&strongest, kept)
		resize(&rigid, kept)
		resize(&influences, kept)
		resize(&weights, kept)
		resize(&areas, kept)
		append(&notes, fmt.aprintf("%d bones that sway get hitboxes and no bodies: Sway has those", len(options.swayed)))
	}

	// The bodies, parents first.
	body_bone := make([dynamic]int, context.temp_allocator)
	body_part := make([dynamic]Ragdoll_Part, context.temp_allocator)
	body_side := make([dynamic]Side, context.temp_allocator)
	add_body :: proc(bones: ^[dynamic]int, parts: ^[dynamic]Ragdoll_Part, sides: ^[dynamic]Side, bone: int, part: Ragdoll_Part, side: Side) {
		if bone < 0 || slice.contains(bones[:], bone) {
			return
		}
		append(bones, bone)
		append(parts, part)
		append(sides, side)
	}
	if humanoid {
		b := mapping.bones
		add_body(&body_bone, &body_part, &body_side, b[.Hips], .Pelvis, .None)
		spines := make([dynamic]int, context.temp_allocator)
		for role in ([3]Role{.Spine_1, .Spine_2, .Spine_3}) {
			if b[role] >= 0 && b[role] != b[.Hips] && !slice.contains(spines[:], b[role]) {
				append(&spines, b[role])
			}
		}
		if len(spines) >= 2 {
			add_body(&body_bone, &body_part, &body_side, spines[0], .Spine, .None)
		}
		if len(spines) >= 1 {
			add_body(&body_bone, &body_part, &body_side, spines[len(spines) - 1], .Chest, .None)
		}
		add_body(&body_bone, &body_part, &body_side, b[.Head], .Head, .None)
		for limb in RAGDOLL_LIMBS {
			add_body(&body_bone, &body_part, &body_side, b[limb.roles[0]], limb.part, .Left)
			add_body(&body_bone, &body_part, &body_side, b[limb.roles[1]], limb.part, .Right)
		}
		// Parents first, so a body's parent is found before it.
		sorted_by_bone(&body_bone, &body_part, &body_side)
	} else {
		chain_bodies(skeleton, rig, points[:], strongest[:], &body_bone, &body_part, &body_side)
	}
	neck := neck_bones(skeleton, rig, mapping, profile, strongest[:], options.swayed)
	if humanoid && neck.length < RAGDOLL_LONG_NECK * height {
		neck.bones = nil
	}
	neck_bodies(neck, &body_bone, &body_part, &body_side)
	limbs := make([dynamic]Named_Limb, 0, len(options.limbs), context.temp_allocator)
	for limb in options.limbs {
		if !humanoid || limb.kind == .Tail || limb.kind == .Wing {
			append(&limbs, limb)
		}
	}
	// The tree the bodies hang in: the skeleton's, with each limb whole.
	tree := skeleton
	if len(limbs) > 0 {
		parents := limb_parents(skeleton, limbs[:])
		tree.bones = slice.clone(skeleton.bones, context.temp_allocator)
		for &b, i in tree.bones {
			b.parent = parents[i]
		}
		limb_bodies(skeleton, world, parents, points[:], strongest[:], limbs[:], options.swayed, &body_bone, &body_part, &body_side)
	}
	if len(body_bone) == 0 {
		return {}, "no bone carries enough of the skin for a body"
	}
	count := len(body_bone)
	is_body := make([]int, n, context.temp_allocator)
	slice.fill(is_body, -1)
	for bone, i in body_bone {
		is_body[bone] = i
	}
	body_parent := body_tree(tree, rig, world, &body_bone, &body_part, &body_side, is_body)

	// Which body each bone's skin goes to: its own, else its nearest body
	// ancestor's; a humanoid's neck goes to the head, bones above the
	// root body to the root body.
	owner := make([]int, n, context.temp_allocator)
	for bone in 0 ..< n {
		owner[bone] = -1
		for at := bone; at >= 0 && owner[bone] < 0; at = tree.bones[at].parent {
			owner[bone] = is_body[at]
		}
	}
	if humanoid && mapping.bones[.Head] >= 0 {
		head := is_body[mapping.bones[.Head]]
		for at := skeleton.bones[mapping.bones[.Head]].parent; at >= 0 && is_body[at] < 0; at = skeleton.bones[at].parent {
			owner[at] = head
		}
	}
	for bone in 0 ..< n {
		if owner[bone] < 0 {
			owner[bone] = 0
		}
	}

	// A humanoid's props: a mesh that hangs whole from a bone below a hand or
	// a foot that is no body of its own (a weapon slot) is held, not worn, and
	// left out of the fit, the masses and the hitboxes.
	if humanoid {
		kept, dropped := 0, 0
		prop_bones := make([dynamic]string, context.temp_allocator)
		for v in 0 ..< len(points) {
			bone := int(rigid[v])
			if bone >= 0 && is_body[bone] < 0 && (body_part[owner[bone]] == .Hand || body_part[owner[bone]] == .Foot) {
				dropped += 1
				if !slice.contains(prop_bones[:], skeleton.bones[bone].name) {
					append(&prop_bones, skeleton.bones[bone].name)
				}
				continue
			}
			points[kept], strongest[kept], influences[kept], weights[kept], areas[kept] = points[v], strongest[v], influences[v], weights[v], areas[v]
			kept += 1
		}
		if dropped > 0 {
			resize(&points, kept)
			resize(&strongest, kept)
			resize(&influences, kept)
			resize(&weights, kept)
			resize(&areas, kept)
			append(&notes, fmt.aprintf("the meshes held by %s (%d vertices) are props: left out of the shapes, masses and hitboxes", strings.join(prop_bones[:], ", ", context.temp_allocator), dropped))
		}
	}

	bodies := make([]Ragdoll_Body, count, allocator)
	for bone, i in body_bone {
		bodies[i] = {
			bone     = bone,
			name     = skeleton.bones[bone].name,
			part     = body_part[i],
			side     = body_side[i],
			parent   = body_parent[i],
			rotation = 1,
		}
	}

	// Each vertex goes to the body its weights favour most.
	vertex_body := make([]i32, len(points), context.temp_allocator)
	for v in 0 ..< len(points) {
		share: [8]f32
		ids: [8]int
		used := 0
		for k in 0 ..< 4 {
			j := int(influences[v][k])
			w := weights[v][k]
			if w <= 0 || j >= n {
				continue
			}
			o := owner[j]
			found := false
			for u in 0 ..< used {
				if ids[u] == o {
					share[u] += w
					found = true
				}
			}
			if !found {
				ids[used], share[used] = o, w
				used += 1
			}
		}
		best := 0
		for u in 1 ..< used {
			if share[u] > share[best] {
				best = u
			}
		}
		vertex_body[v] = i32(ids[best])
	}

	// Fit each body in its bone's frame.
	percentile := options.percentile > 0 ? options.percentile : RAGDOLL_PERCENTILE
	local := make([dynamic][3]f32, 0, len(points), context.temp_allocator)
	local_area := make([dynamic]f32, 0, len(points), context.temp_allocator)
	child_body := make([]int, count, context.temp_allocator)
	child_count := make([]int, count, context.temp_allocator)
	slice.fill(child_body, -1)
	for b in bodies {
		if b.parent >= 0 {
			child_count[b.parent] += 1
		}
	}
	find_children(bodies, child_body)
	for &body, i in bodies {
		clear(&local)
		clear(&local_area)
		frame := world[body.bone]
		for v in 0 ..< len(points) {
			if int(vertex_body[v]) == i {
				append(&local, bone_local(frame, points[v]))
				append(&local_area, areas[v])
			}
		}
		// A humanoid's hand or foot keeps the skin within its forearm's or
		// calf's length of its joint: a sword or a shield weighted to the
		// hand is no part of the body.
		if humanoid && (body.part == .Hand || body.part == .Foot) && body.parent >= 0 {
			reach := linalg.length(frame.translation - world[bodies[body.parent].bone].translation)
			kept := 0
			for p, k in local {
				if linalg.length(p) <= reach {
					local[kept], local_area[kept] = p, local_area[k]
					kept += 1
				}
			}
			if kept >= 4 && f32(kept) < f32(len(local)) * 0.95 {
				append(&notes, fmt.aprintf("%s: skin beyond its %s's length (a prop or weapon) is left out of its shape", body.name, body.part == .Hand ? "forearm" : "calf"))
			}
			if kept >= 4 {
				resize(&local, kept)
				resize(&local_area, kept)
			}
		}
		body.vertices = len(local)
		axis: [3]f32
		limb := body.part == .Upper_Arm || body.part == .Forearm || body.part == .Thigh || body.part == .Calf || body.part == .Neck || (!humanoid && child_count[i] == 1 && body.parent >= 0)
		if limb && child_body[i] >= 0 {
			axis = bone_local(frame, world[bodies[child_body[i]].bone].translation)
		}
		// A head stands up, whatever its hair or ears make its widest way.
		if humanoid && body.part == .Head {
			axis = model.rotate(linalg.quaternion_inverse(frame.rotation), rig.up)
		}
		if len(local) < 4 {
			fallback_shape(&body, frame, world, bodies[:], child_body[i], height)
			append(&notes, fmt.aprintf("%s carries too little skin: its shape is sized from the bone", body.name))
			continue
		}
		// The torso and head stay capsules, as the Human's are; feet, hands and
		// a chain's other bodies may be boxes.
		box_allowed := !options.capsules_only && (body.part == .Foot || body.part == .Hand || body.part == .Other)
		fit_shape(&body, local[:], local_area[:], axis, percentile, box_allowed, height)
	}

	separate(bodies, world, height)
	if len(limbs) > 0 && !humanoid {
		clear_bodies(bodies, world, height)
		find_children(bodies, child_body)
	}
	tell_overlaps(bodies, world, height, &notes)

	// Volumes and masses: room two shapes share counts once.
	density := options.density > 0 ? options.density : RAGDOLL_DENSITY
	shared := make([]f32, count, context.temp_allocator)
	shared_volumes(bodies, world, height, shared)
	total := f32(0)
	for &b, i in bodies {
		b.volume = shared[i] * unit_meters * unit_meters * unit_meters
		b.mass = b.volume * density
		total += b.mass
	}
	flesh := total
	if !humanoid && len(limbs) > 0 && total > 0 {
		cube := unit_meters * unit_meters * unit_meters * density
		if volume, closed := skin_volume(meshes, total / cube); closed {
			flesh = volume * cube
		}
		for limb in limbs {
			if limb.kind == .Wing {
				flesh *= RAGDOLL_WINGED
				break
			}
		}
	}
	// Jointed bodies within RAGDOLL_MASS_RATIO of each other: the lighter one
	// gains (a total mass scales them all, which keeps the ratios).
	for _ in 0 ..< count {
		changed := false
		for &b in bodies {
			if b.parent < 0 {
				continue
			}
			p := &bodies[b.parent]
			if b.mass * RAGDOLL_MASS_RATIO < p.mass {
				b.mass, changed = p.mass / RAGDOLL_MASS_RATIO, true
			} else if p.mass * RAGDOLL_MASS_RATIO < b.mass {
				p.mass, changed = b.mass / RAGDOLL_MASS_RATIO, true
			}
		}
		if !changed {
			break
		}
	}
	total = 0
	for b in bodies {
		total += b.mass
	}
	if options.total_mass > 0 && total > 0 {
		k := options.total_mass / total
		for &b in bodies {
			b.mass *= k
		}
		total = options.total_mass
	} else if !humanoid && len(limbs) > 0 && total > 0 {
		for &b in bodies {
			b.mass *= flesh / total
		}
		total = flesh
	} else if humanoid && total > 0 && (options.density <= 0 || options.density == RAGDOLL_DENSITY) {
		// A humanoid weighs what a person of its height and build does: a
		// 70 kg, 1.75 m adult scaled by the cube of the height, between
		// RAGDOLL_BUILD_MIN and RAGDOLL_BUILD_MAX of that. Shapes heavier
		// than that hold armour, gear, hair or loose clothes, which take
		// room but weigh less than flesh.
		low, high := max(f32), min(f32)
		for p in points {
			h := linalg.dot(p, rig.up)
			low, high = min(low, h), max(high, h)
		}
		meters := (len(points) > 0 ? high - low : height) * unit_meters
		typical := RAGDOLL_PERSON_MASS * math.pow(meters / RAGDOLL_PERSON_HEIGHT, 3)
		want := clamp(total, typical * RAGDOLL_BUILD_MIN, typical * RAGDOLL_BUILD_MAX)
		if want != total {
			k := want / total
			for &b in bodies {
				b.mass *= k
			}
			append(&notes, fmt.aprintf("its shapes weigh %.0f kg as flesh, %s a person %.2f m tall (%.0f to %.0f kg): it weighs %.0f kg", total, want < total ? "more than" : "less than", meters, typical * RAGDOLL_BUILD_MIN, typical * RAGDOLL_BUILD_MAX, want))
			total = want
		}
		if meters < 1.4 || meters > 2.1 {
			append(&notes, fmt.aprintf("it stands %.2f m tall: masses grow with the cube of the size (%.0f kg at 1.75 m)", meters, total * math.pow(RAGDOLL_PERSON_HEIGHT / meters, 3)))
		}
	}

	// Coverage: the skin area inside its own body's shape, and inside any.
	inside_any, skin := f32(0), f32(0)
	held := make([]f32, count, context.temp_allocator)
	owned := make([]f32, count, context.temp_allocator)
	for v in 0 ..< len(points) {
		own := int(vertex_body[v])
		skin += areas[v]
		owned[own] += areas[v]
		if shape_holds(bodies[own], bone_local(world[bodies[own].bone], points[v]), height) {
			held[own] += areas[v]
			inside_any += areas[v]
			continue
		}
		for b, i in bodies {
			if i != own && shape_holds(b, bone_local(world[b.bone], points[v]), height) {
				inside_any += areas[v]
				break
			}
		}
	}
	for &b, i in bodies {
		b.covered = owned[i] > 0 ? held[i] / owned[i] : 0
	}

	joints := make([dynamic]Ragdoll_Joint, 0, count, allocator)
	for b, i in bodies {
		if b.parent < 0 {
			continue
		}
		append(&joints, make_joint(bodies, i, child_body[i], world, rig, reference, humanoid, skeleton))
	}

	hitboxes: []Ragdoll_Hitbox
	if !options.no_hitboxes && !options.own_hitboxes {
		hitboxes = make_hitboxes(skeleton, mapping, humanoid, bodies, reference, world, points[:], areas[:], strongest[:], swaying, height, allocator)
	}

	result = {
		humanoid    = humanoid,
		bodies      = bodies,
		joints      = joints[:],
		hitboxes    = hitboxes,
		total_mass  = total,
		coverage    = skin > 0 ? inside_any / skin : 0,
		unit_meters = unit_meters,
		notes       = notes[:],
	}
	if len(limbs) > 0 {
		limb_joints(&result, skeleton, rig, world, limbs[:], options.poses)
	}
	neck_joints(&result, skeleton, world, neck, height, options.poses)
	return result, ""
}

// The humanoid roles a ragdoll needs that the mapping lacks, as text; "" when
// it has them all.
humanoid_missing :: proc(mapping: Bone_Mapping) -> string {
	NEEDED :: [?]Role{.Hips, .Head, .Upper_Arm_L, .Upper_Arm_R, .Forearm_L, .Forearm_R, .Thigh_L, .Thigh_R, .Calf_L, .Calf_R}
	for role in NEEDED {
		if mapping.bones[role] < 0 {
			return ROLE_NAMES[role]
		}
	}
	return ""
}

// The head stands over the hips: a biped, not a dog whose front legs map as
// arms.
@(private)
upright :: proc(rig: Rig, mapping: Bone_Mapping) -> bool {
	hips, head := mapping.bones[.Hips], mapping.bones[.Head]
	d := rig.position[head] - rig.position[hips]
	l := linalg.length(d)
	return l > 0 && linalg.dot(d / l, rig.up) > 0.7
}

// Whether what the mapping takes for arms is a pair of wings: a bird with its
// head up is no person.
@(private)
arms_are_wings :: proc(profile: Body_Profile, mapping: Bone_Mapping) -> bool {
	for limb in profile.limbs {
		if limb.role == .Wing && (slice.contains(limb.chain.bones, mapping.bones[.Upper_Arm_L]) || slice.contains(limb.chain.bones, mapping.bones[.Upper_Arm_R])) {
			return true
		}
	}
	return false
}

// Sorts the body lists by bone index, parents first.
@(private)
sorted_by_bone :: proc(bones: ^[dynamic]int, parts: ^[dynamic]Ragdoll_Part, sides: ^[dynamic]Side) {
	for i in 1 ..< len(bones) {
		for k := i; k > 0 && bones[k] < bones[k - 1]; k -= 1 {
			bones[k], bones[k - 1] = bones[k - 1], bones[k]
			parts[k], parts[k - 1] = parts[k - 1], parts[k]
			sides[k], sides[k - 1] = sides[k - 1], sides[k]
		}
	}
}

// A rig that is no humanoid: a body for each bone carrying enough skin (its
// own and its small children's), not fingers, toes, a jaw or helpers.
@(private)
chain_bodies :: proc(skeleton: Skeleton, rig: Rig, points: [][3]f32, strongest: []i32, bones: ^[dynamic]int, parts: ^[dynamic]Ragdoll_Part, sides: ^[dynamic]Side) {
	n := len(skeleton.bones)
	own := make([]int, n, context.temp_allocator)
	low := make([][3]f32, n, context.temp_allocator)
	high := make([][3]f32, n, context.temp_allocator)
	for i in 0 ..< n {
		low[i], high[i] = max(f32), min(f32)
	}
	for v, k in strongest {
		own[v] += 1
		low[v] = linalg.min(low[v], points[k])
		high[v] = linalg.max(high[v], points[k])
	}
	total := len(strongest)
	least := max(12, total / 150)
	body := make([]bool, n, context.temp_allocator)
	// Children first: a bone whose skin is too little or too small for a
	// body (a toe, a finger, a helper) gives it to its parent.
	for i := n - 1; i >= 0; i -= 1 {
		name := rig.names[i]
		minor := name.helper || name.kind == .Thumb || name.kind == .Index || name.kind == .Middle || name.kind == .Ring || name.kind == .Pinky || name.kind == .Toe || name.kind == .Jaw || name.kind == .Ear || name.kind == .Antenna
		extent := own[i] > 0 ? linalg.length(high[i] - low[i]) : 0
		parent := skeleton.bones[i].parent
		if !minor && own[i] >= least && extent >= rig.height * 0.06 {
			body[i] = true
		} else if parent >= 0 && own[i] > 0 {
			own[parent] += own[i]
			low[parent] = linalg.min(low[parent], low[i])
			high[parent] = linalg.max(high[parent], high[i])
		}
	}
	// No skin at all: the root carries the ragdoll alone.
	if total == 0 {
		for i in 0 ..< n {
			if skeleton.bones[i].parent < 0 {
				body[i] = true
				break
			}
		}
	}
	for i in 0 ..< n {
		if !body[i] {
			continue
		}
		name := rig.names[i]
		part := part_of_kind(name.kind)
		if part == .Other && skeleton.bones[i].parent >= 0 {
			part = .Limb
		}
		if part == .Spine {
			part = .Chest
		}
		append(bones, i)
		append(parts, part)
		append(sides, side_of(rig, i))
	}
}

// Each body's parent body: the body of its bone's nearest ancestor that has
// one. Of the bodies with none, the one over the most bodies is the root;
// each other hangs from the root's tree where its bone is nearest (a horse's
// hooves hang from its root bone beside the trunk: each from its lower leg).
// When that happens the bodies are put in order again, the root first and
// every parent before its children, and is_body follows.
@(private)
body_tree :: proc(skeleton: Skeleton, rig: Rig, world: []Transform, bones: ^[dynamic]int, parts: ^[dynamic]Ragdoll_Part, sides: ^[dynamic]Side, is_body: []int) -> []int {
	count := len(bones^)
	parents := make([]int, count, context.temp_allocator)
	for bone, i in bones^ {
		parents[i] = -1
		for at := skeleton.bones[bone].parent; at >= 0; at = skeleton.bones[at].parent {
			if is_body[at] >= 0 {
				parents[i] = is_body[at]
				break
			}
		}
	}
	under := make([]int, count, context.temp_allocator)
	for i in 0 ..< count {
		for at := i; at >= 0; at = parents[at] {
			under[at] += 1
		}
	}
	root, orphans := 0, 0
	for i in 0 ..< count {
		if parents[i] < 0 {
			orphans += 1
			if under[i] > under[root] {
				root = i
			}
		}
	}
	in_order := true
	for p, i in parents {
		in_order &&= p < i
	}
	if orphans == 1 && in_order {
		return parents
	}
	rooted := make([]bool, count, context.temp_allocator)
	for i in 0 ..< count {
		at := i
		for parents[at] >= 0 {
			at = parents[at]
		}
		rooted[i] = at == root
	}
	for i in 0 ..< count {
		if parents[i] >= 0 || i == root {
			continue
		}
		p := world[bones[i]].translation
		best, best_distance := root, max(f32)
		for j in 0 ..< count {
			if !rooted[j] {
				continue
			}
			bone := bones[j]
			a := world[bone].translation
			d := linalg.length(p - a)
			for c in rig.children[bone] {
				d = min(d, ragdoll_segment_distance(p, a, world[c].translation))
			}
			// An end bone (a lower leg whose tip is no bone) reaches on as
			// far again as its parent bone does.
			if parent := skeleton.bones[bone].parent; len(rig.children[bone]) == 0 && parent >= 0 {
				d = min(d, ragdoll_segment_distance(p, a, 2 * a - world[parent].translation))
			}
			if d < best_distance {
				best, best_distance = j, d
			}
		}
		parents[i] = best
	}
	// Parents first, children in their old order.
	order := make([dynamic]int, 0, count, context.temp_allocator)
	append(&order, root)
	for k := 0; k < len(order); k += 1 {
		for i in 0 ..< count {
			if parents[i] == order[k] {
				append(&order, i)
			}
		}
	}
	moved_to := make([]int, count, context.temp_allocator)
	for i, k in order {
		moved_to[i] = k
	}
	old_bones := slice.clone(bones^[:], context.temp_allocator)
	old_parts := slice.clone(parts^[:], context.temp_allocator)
	old_sides := slice.clone(sides^[:], context.temp_allocator)
	out := make([]int, count, context.temp_allocator)
	for i, k in order {
		bones^[k], parts^[k], sides^[k] = old_bones[i], old_parts[i], old_sides[i]
		out[k] = parents[i] >= 0 ? moved_to[parents[i]] : -1
		is_body[old_bones[i]] = k
	}
	return out
}

// Of two children of a body, the one its limb runs on to: a limb part, or the
// one farther from it.
@(private)
chain_child_preferred :: proc(bodies: []Ragdoll_Body, parent, candidate, current: int) -> bool {
	limb :: proc(p: Ragdoll_Part) -> bool {
		return p == .Forearm || p == .Hand || p == .Calf || p == .Foot || p == .Chest || p == .Spine
	}
	pp := bodies[parent].part
	#partial switch pp {
	case .Upper_Arm, .Forearm, .Thigh, .Calf:
		return limb(bodies[candidate].part) && !limb(bodies[current].part)
	}
	return false
}

@(private)
bone_local :: proc(frame: Transform, p: [3]f32) -> [3]f32 {
	return model.rotate(linalg.quaternion_inverse(frame.rotation), p - frame.translation)
}

@(private)
bone_world :: proc(frame: Transform, p: [3]f32) -> [3]f32 {
	return frame.translation + model.rotate(frame.rotation, p)
}

// The value below which share q (0..1) of the weight lies; sorts values and
// weights together.
@(private)
percentile_of :: proc(values, weights: []f32, q: f32) -> f32 {
	if len(values) == 0 {
		return 0
	}
	Pair :: struct {
		value, weight: f32,
	}
	pairs := make([]Pair, len(values), context.temp_allocator)
	total := f32(0)
	for v, i in values {
		pairs[i] = {v, weights[i]}
		total += weights[i]
	}
	slice.sort_by(pairs, proc(a, b: Pair) -> bool {return a.value < b.value})
	want := q * total
	sum := f32(0)
	for p in pairs {
		sum += p.weight
		if sum >= want {
			return p.value
		}
	}
	return pairs[len(pairs) - 1].value
}

// Fits a capsule (or a box when that holds the skin in less room and boxes
// are allowed) to points in the bone's frame, each standing for its skin
// area: along axis when it is given (a limb's bone), else along the skin's
// principal axis; its radius takes in `percentile` of the skin, its ends 2 to
// 98 percent along.
@(private)
fit_shape :: proc(body: ^Ragdoll_Body, points: [][3]f32, areas: []f32, axis: [3]f32, percentile: f32, allow_box: bool, height: f32) {
	center: [3]f64
	total: f64
	for p, i in points {
		w := f64(areas[i])
		center += {f64(p.x), f64(p.y), f64(p.z)} * w
		total += w
	}
	center /= max(total, 1e-30)
	cov: matrix[3, 3]f64
	for p, i in points {
		w := f64(areas[i])
		d := [3]f64{f64(p.x), f64(p.y), f64(p.z)} - center
		for r in 0 ..< 3 {
			for c in 0 ..< 3 {
				cov[r, c] += d[r] * d[c] * w
			}
		}
	}
	values, vectors := symmetric_eigen(cov)
	order := [3]int{0, 1, 2}
	for i in 0 ..< 3 {
		for k := i; k > 0 && values[order[k]] > values[order[k - 1]]; k -= 1 {
			order[k], order[k - 1] = order[k - 1], order[k]
		}
	}
	axes: [3][3]f32
	for i in 0 ..< 3 {
		c := order[i]
		axes[i] = linalg.normalize0([3]f32{f32(vectors[0, c]), f32(vectors[1, c]), f32(vectors[2, c])})
	}
	c := [3]f32{f32(center.x), f32(center.y), f32(center.z)}
	d := linalg.length(axis) > 1e-6 ? linalg.normalize(axis) : axes[0]

	ts := make([]f32, len(points), context.temp_allocator)
	rs := make([]f32, len(points), context.temp_allocator)
	for p, i in points {
		t := linalg.dot(p - c, d)
		ts[i] = t
		rs[i] = linalg.length(p - c - t * d)
	}
	lo := percentile_of(ts, areas, 0.02)
	hi := percentile_of(ts, areas, 0.98)
	radius := max(percentile_of(rs, areas, percentile), height * 0.004, (hi - lo) * RAGDOLL_MIN_THICKNESS)
	// The caps reach half a radius past the skin's ends, as the Human's do:
	// the skin along the limb stays inside the cylinder.
	mid := (lo + hi) * 0.5
	half := (hi - lo) * 0.5 - radius * 0.5
	capsule := body^
	capsule.radius = radius
	if half > radius * 0.05 {
		capsule.shape = .Capsule
		capsule.a, capsule.b = c + (mid - half) * d, c + (mid + half) * d
	} else {
		capsule.shape = .Sphere
		capsule.a, capsule.b = c + mid * d, c + mid * d
	}
	if allow_box {
		box := body^
		box.shape = .Box
		low, high: [3]f32
		values3 := make([]f32, len(points), context.temp_allocator)
		for k in 0 ..< 3 {
			for p, i in points {
				values3[i] = linalg.dot(p - c, axes[k])
			}
			low[k] = percentile_of(values3, areas, 0.02)
			high[k] = percentile_of(values3, areas, 0.98)
		}
		box.half = linalg.max((high - low) * 0.5, [3]f32{height * 0.004, height * 0.004, height * 0.004})
		thin := max(box.half.x, box.half.y, box.half.z) * RAGDOLL_MIN_THICKNESS
		box.half = linalg.max(box.half, [3]f32{thin, thin, thin})
		box.center = c + axes[0] * (low[0] + high[0]) * 0.5 + axes[1] * (low[1] + high[1]) * 0.5 + axes[2] * (low[2] + high[2]) * 0.5
		box.rotation = basis_rotation(axes[0], axes[1])
		if shape_volume(box) < shape_volume(capsule) * 0.8 {
			body^ = box
			return
		}
	}
	body^ = capsule
}

// A body with too little skin: a capsule along its bone (to its chain child,
// or a tenth of the height on for an end bone), its radius a fifth of that.
@(private)
fallback_shape :: proc(body: ^Ragdoll_Body, frame: Transform, world: []Transform, bodies: []Ragdoll_Body, child: int, height: f32) {
	tip := [3]f32{height * 0.1, 0, 0}
	if child >= 0 {
		tip = bone_local(frame, world[bodies[child].bone].translation)
	}
	length := max(linalg.length(tip), height * 0.02)
	body.shape = .Capsule
	body.radius = length * 0.2
	dir := linalg.normalize0(tip)
	if linalg.length(dir) == 0 {
		dir = {1, 0, 0}
	}
	body.a = dir * body.radius
	body.b = dir * max(length - body.radius, body.radius)
}

// A rotation whose X and Y axes are x and (y made square to x).
@(private)
basis_rotation :: proc(x, y: [3]f32) -> quaternion128 {
	X := linalg.normalize(x)
	Y := linalg.normalize0(y - linalg.dot(y, X) * X)
	if linalg.length(Y) < 0.5 {
		Y = any_perpendicular(X)
	}
	Z := linalg.cross(X, Y)
	m := matrix[3, 3]f32{
		X.x, Y.x, Z.x,
		X.y, Y.y, Z.y,
		X.z, Y.z, Z.z,
	}
	return linalg.normalize(linalg.quaternion_from_matrix3_f32(m))
}

@(private)
any_perpendicular :: proc(v: [3]f32) -> [3]f32 {
	other := abs(v.x) < 0.9 ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
	return linalg.normalize(linalg.cross(v, other))
}

// Eigenvalues and eigenvectors (columns) of a symmetric 3x3 matrix, by
// Jacobi rotations.
@(private)
symmetric_eigen :: proc(m: matrix[3, 3]f64) -> (values: [3]f64, vectors: matrix[3, 3]f64) {
	a := m
	vectors = 1
	for _ in 0 ..< 32 {
		off := abs(a[0, 1]) + abs(a[0, 2]) + abs(a[1, 2])
		if off < 1e-12 * (abs(a[0, 0]) + abs(a[1, 1]) + abs(a[2, 2]) + 1e-30) {
			break
		}
		for pq in ([3][2]int{{0, 1}, {0, 2}, {1, 2}}) {
			p, q := pq[0], pq[1]
			if abs(a[p, q]) < 1e-30 {
				continue
			}
			theta := (a[q, q] - a[p, p]) / (2 * a[p, q])
			t := math.sign(theta) / (abs(theta) + math.sqrt(theta * theta + 1))
			if theta == 0 {
				t = 1
			}
			cs := 1 / math.sqrt(t * t + 1)
			sn := t * cs
			for k in 0 ..< 3 {
				akp, akq := a[k, p], a[k, q]
				a[k, p] = cs * akp - sn * akq
				a[k, q] = sn * akp + cs * akq
			}
			for k in 0 ..< 3 {
				apk, aqk := a[p, k], a[q, k]
				a[p, k] = cs * apk - sn * aqk
				a[q, k] = sn * apk + cs * aqk
			}
			for k in 0 ..< 3 {
				vkp, vkq := vectors[k, p], vectors[k, q]
				vectors[k, p] = cs * vkp - sn * vkq
				vectors[k, q] = sn * vkp + cs * vkq
			}
		}
	}
	return {a[0, 0], a[1, 1], a[2, 2]}, vectors
}

// A shape's volume in cubed model units.
@(private)
shape_volume :: proc(b: Ragdoll_Body) -> f32 {
	switch b.shape {
	case .Box:
		return 8 * b.half.x * b.half.y * b.half.z
	case .Capsule, .Sphere:
		l := linalg.length(b.b - b.a)
		return math.PI * b.radius * b.radius * l + 4.0 / 3.0 * math.PI * b.radius * b.radius * b.radius
	}
	return 0
}

// A shape's bounds in model space, the bone posed at frame.
@(private)
shape_bounds :: proc(b: Ragdoll_Body, frame: Transform) -> (low, high: [3]f32) {
	low, high = max(f32), min(f32)
	switch b.shape {
	case .Box:
		for corner in 0 ..< 8 {
			s := [3]f32{corner & 1 != 0 ? 1 : -1, corner & 2 != 0 ? 1 : -1, corner & 4 != 0 ? 1 : -1}
			p := bone_world(frame, b.center + model.rotate(b.rotation, s * b.half))
			low, high = linalg.min(low, p), linalg.max(high, p)
		}
	case .Capsule, .Sphere:
		wa, wb := bone_world(frame, b.a), bone_world(frame, b.b)
		r := [3]f32{b.radius, b.radius, b.radius}
		low, high = linalg.min(wa, wb) - r, linalg.max(wa, wb) + r
	}
	return
}

// Each body's share of the room the shapes fill together, in cubed model
// units: where shapes overlap (a torso's capsules, a shoulder in the chest)
// the room counts once, split evenly between them. Each shape is sampled on
// a grid fine for its size; its exact volume is scaled by the share of its
// samples it keeps.
@(private)
shared_volumes :: proc(bodies: []Ragdoll_Body, world: []Transform, height: f32, out: []f32) {
	count := len(bodies)
	lows := make([][3]f32, count, context.temp_allocator)
	highs := make([][3]f32, count, context.temp_allocator)
	for b, i in bodies {
		lows[i], highs[i] = shape_bounds(b, world[b.bone])
	}
	near := make([dynamic]int, 0, count, context.temp_allocator)
	for b, i in bodies {
		out[i] = shape_volume(b)
		clear(&near)
		for k in 0 ..< count {
			if k != i && lows[k].x <= highs[i].x && lows[k].y <= highs[i].y && lows[k].z <= highs[i].z && lows[i].x <= highs[k].x && lows[i].y <= highs[k].y && lows[i].z <= highs[k].z {
				append(&near, k)
			}
		}
		if len(near) == 0 {
			continue
		}
		// Fine enough for the body's thickness, at most about 20 000 samples.
		thinnest := b.shape == .Box ? min(b.half.x, b.half.y, b.half.z) : b.radius
		size := highs[i] - lows[i]
		step := max(min(height / 150, thinnest / 3), math.pow(size.x * size.y * size.z / 20000, 1.0 / 3))
		if step <= 0 {
			continue
		}
		frame := world[b.bone]
		cells: [3]int
		for k in 0 ..< 3 {
			cells[k] = max(int(math.ceil((highs[i][k] - lows[i][k]) / step)), 1)
		}
		inside, kept: f64
		for z in 0 ..< cells.z {
			for y in 0 ..< cells.y {
				for x in 0 ..< cells.x {
					p := lows[i] + ([3]f32{f32(x), f32(y), f32(z)} + 0.5) * step
					if !shape_holds(b, bone_local(frame, p), 0) {
						continue
					}
					sharing := 1
					for k in near {
						if p.x >= lows[k].x && p.y >= lows[k].y && p.z >= lows[k].z && p.x <= highs[k].x && p.y <= highs[k].y && p.z <= highs[k].z && shape_holds(bodies[k], bone_local(world[bodies[k].bone], p), 0) {
							sharing += 1
						}
					}
					inside += 1
					kept += 1 / f64(sharing)
				}
			}
		}
		if inside > 0 {
			out[i] *= f32(kept / inside)
		}
	}
}

// Whether p (in the body's bone frame) lies in its shape, give or take a
// thousandth of `height` (none at 0).
@(private)
shape_holds :: proc(b: Ragdoll_Body, p: [3]f32, height: f32) -> bool {
	slack := height * 0.001
	switch b.shape {
	case .Box:
		q := model.rotate(linalg.quaternion_inverse(b.rotation), p - b.center)
		return abs(q.x) <= b.half.x + slack && abs(q.y) <= b.half.y + slack && abs(q.z) <= b.half.z + slack
	case .Capsule, .Sphere:
		return ragdoll_segment_distance(p, b.a, b.b) <= b.radius + slack
	}
	return false
}

ragdoll_segment_distance :: proc(p, a, b: [3]f32) -> f32 {
	ab := b - a
	l2 := linalg.dot(ab, ab)
	t := l2 > 0 ? clamp(linalg.dot(p - a, ab) / l2, 0, 1) : 0
	return linalg.length(p - (a + t * ab))
}

// The closest distance between segments p1-q1 and p2-q2.
@(private)
segments_distance :: proc(p1, q1, p2, q2: [3]f32) -> f32 {
	d1, d2, r := q1 - p1, q2 - p2, p1 - p2
	a, e, f := linalg.dot(d1, d1), linalg.dot(d2, d2), linalg.dot(d2, r)
	s, t: f32
	if a <= 1e-12 && e <= 1e-12 {
		return linalg.length(p1 - p2)
	}
	if a <= 1e-12 {
		t = clamp(f / e, 0, 1)
	} else {
		c := linalg.dot(d1, r)
		if e <= 1e-12 {
			s = clamp(-c / a, 0, 1)
		} else {
			b := linalg.dot(d1, d2)
			denom := a * e - b * b
			s = denom != 0 ? clamp((b * f - c * e) / denom, 0, 1) : 0
			t = (b * s + f) / e
			if t < 0 {
				t = 0
				s = clamp(-c / a, 0, 1)
			} else if t > 1 {
				t = 1
				s = clamp((b - c) / a, 0, 1)
			}
		}
	}
	return linalg.length((p1 + d1 * s) - (p2 + d2 * t))
}

// A body's shape as a capsule in model space: a box as one along its longest
// side, as wide as its widest other side.
@(private)
world_capsule :: proc(b: Ragdoll_Body, frame: Transform) -> (a, c: [3]f32, radius: f32) {
	switch b.shape {
	case .Box:
		long := 0
		for k in 1 ..< 3 {
			if b.half[k] > b.half[long] {
				long = k
			}
		}
		radius = max(b.half[(long + 1) % 3], b.half[(long + 2) % 3])
		axis: [3]f32
		axis[long] = max(b.half[long] - radius, 0)
		axis = model.rotate(b.rotation, axis)
		return bone_world(frame, b.center - axis), bone_world(frame, b.center + axis), radius
	case .Capsule, .Sphere:
	}
	return bone_world(frame, b.a), bone_world(frame, b.b), b.radius
}

// Bodies that are not joined collide with each other: where two overlap at
// rest, the ragdoll would push itself apart when it spawns. Each overlap is
// taken out where it costs the least skin: a capsule's end near the other
// body is pulled back along it (to no less than half its length), then both
// radii shrink (to no less than three quarters).
@(private)
separate :: proc(bodies: []Ragdoll_Body, world: []Transform, height: f32) {
	count := len(bodies)
	Fitted :: struct {
		length, radius: f32,
	}
	fitted := make([]Fitted, count, context.temp_allocator)
	for b, i in bodies {
		fitted[i] = {linalg.length(b.b - b.a), b.radius}
	}
	margin := height * 0.002
	for _ in 0 ..< 8 {
		changed := false
		for i in 0 ..< count {
			for j in i + 1 ..< count {
				if bodies[i].parent == j || bodies[j].parent == i {
					continue
				}
				a1, b1, r1 := world_capsule(bodies[i], world[bodies[i].bone])
				a2, b2, r2 := world_capsule(bodies[j], world[bodies[j].bone])
				overlap := r1 + r2 + margin - segments_distance(a1, b1, a2, b2)
				if overlap <= 0 {
					continue
				}
				changed = true
				// Pull back the ends that reach towards the other body.
				for k in ([2]int{i, j}) {
					b := &bodies[k]
					if b.shape != .Capsule {
						continue
					}
					other := k == i ? j : i
					oa, ob, _ := world_capsule(bodies[other], world[bodies[other].bone])
					wa, wb, _ := world_capsule(b^, world[b.bone])
					near_a := segments_distance(wa, wa, oa, ob) < segments_distance(wb, wb, oa, ob)
					length := linalg.length(b.b - b.a)
					room := length - fitted[k].length * 0.5
					step := min(overlap * 0.5, room)
					if step <= 0 {
						continue
					}
					d := (b.b - b.a) / max(length, 1e-9)
					if near_a {
						b.a += d * step
					} else {
						b.b -= d * step
					}
				}
				a1, b1, r1 = world_capsule(bodies[i], world[bodies[i].bone])
				a2, b2, r2 = world_capsule(bodies[j], world[bodies[j].bone])
				overlap = r1 + r2 + margin - segments_distance(a1, b1, a2, b2)
				if overlap <= 0 {
					continue
				}
				// Then the radii, each by its share.
				ci, cj := bodies[i].shape != .Box, bodies[j].shape != .Box
				if ci {
					shrink(&bodies[i], max(r1 - overlap * (cj ? r1 / (r1 + r2) : 1), fitted[i].radius * 0.75))
				}
				if cj {
					shrink(&bodies[j], max(r2 - overlap * (ci ? r2 / (r1 + r2) : 1), fitted[j].radius * 0.75))
				}
			}
		}
		if !changed {
			break
		}
	}
}

// Each body's child that it runs on to, -1 for none.
@(private)
find_children :: proc(bodies: []Ragdoll_Body, child_body: []int) {
	slice.fill(child_body, -1)
	for b, i in bodies {
		if b.parent >= 0 && (child_body[b.parent] < 0 || chain_child_preferred(bodies, b.parent, i, child_body[b.parent])) {
			child_body[b.parent] = i
		}
	}
}

// Says which bodies are still in each other.
@(private)
tell_overlaps :: proc(bodies: []Ragdoll_Body, world: []Transform, height: f32, notes: ^[dynamic]string) {
	for i in 0 ..< len(bodies) {
		for j in i + 1 ..< len(bodies) {
			if bodies[i].parent == j || bodies[j].parent == i {
				continue
			}
			a1, b1, r1 := world_capsule(bodies[i], world[bodies[i].bone])
			a2, b2, r2 := world_capsule(bodies[j], world[bodies[j].bone])
			if overlap := r1 + r2 - segments_distance(a1, b1, a2, b2); overlap > height * 0.01 {
				append(notes, fmt.aprintf("%s and %s overlap at rest by %.0f%% of the height", bodies[i].name, bodies[j].name, overlap / height * 100))
			}
		}
	}
}

// A capsule's radius set to r, no larger than it was.
@(private)
shrink :: proc(b: ^Ragdoll_Body, r: f32) {
	b.radius = min(b.radius, r)
}

// Where a body runs from its joint: to the body next on it, else to its
// shape's far end.
@(private)
ragdoll_way :: proc(bodies: []Ragdoll_Body, child, next: int, world: []Transform) -> [3]f32 {
	c := bodies[child]
	origin := world[c.bone].translation
	dir: [3]f32
	if next >= 0 {
		dir = world[bodies[next].bone].translation - origin
	}
	if linalg.length(dir) < 1e-6 {
		a, b, _ := world_capsule(c, world[c.bone])
		center := (a + b) * 0.5
		far := linalg.length(a - origin) > linalg.length(b - origin) ? a : b
		dir = linalg.length(far - origin) > 1e-6 ? far - origin : center - origin
	}
	if linalg.length(dir) < 1e-6 {
		dir = model.rotate(world[c.bone].rotation, {1, 0, 0})
	}
	return linalg.normalize(dir)
}

// The joint between body `child` and its parent body.
@(private)
make_joint :: proc(bodies: []Ragdoll_Body, child, next: int, world: []Transform, rig: Rig, reference: Ragdoll_Reference, humanoid: bool, skeleton: Skeleton) -> Ragdoll_Joint {
	c := bodies[child]
	p := bodies[c.parent]
	frame := world[p.bone]
	origin := world[c.bone].translation
	dir := ragdoll_way(bodies, child, next, world)
	limit := reference.limits[c.part]
	j := Ragdoll_Joint {
		parent    = c.parent,
		child     = child,
		kind      = limit.kind,
		origin    = bone_local(frame, origin),
		swing     = limit.swing,
		twist_min = limit.twist_min,
		twist_max = limit.twist_max,
		friction  = limit.friction,
	}
	switch limit.kind {
	case .Cone:
		// Z along the limb, or where the reference centres this part's cone
		// (the Human's shoulders: out, a little down and back), turned
		// towards the limb until the rest pose lies well inside the cone.
		z := dir
		if stock := reference.axes[c.part]; humanoid && linalg.length(stock) > 0 {
			lateral := c.side == .Right ? -rig.left : rig.left
			want := linalg.normalize(lateral * stock.x + rig.up * stock.y + rig.forward * stock.z)
			room := max(limit.swing - 20, 0) * math.RAD_PER_DEG
			apart := math.acos(clamp(linalg.dot(want, dir), -1, 1))
			if apart > room && apart > 1e-4 {
				// From the limb towards the stock axis, `room` of the way.
				t := room / apart
				want = linalg.normalize(math.sin((1 - t) * apart) * dir + math.sin(t * apart) * want)
			}
			z = want
		}
		x := rig.forward - linalg.dot(rig.forward, z) * z
		if linalg.length(x) < 0.2 {
			x = rig.up - linalg.dot(rig.up, z) * z
		}
		xn := linalg.normalize(x)
		j.rotation = basis_rotation(xn, linalg.cross(z, xn))
	case .Hinge:
		upper := origin - world[p.bone].translation
		u := linalg.length(upper) > 1e-6 ? linalg.normalize(upper) : dir
		// The side the limb flexes to: an elbow forwards, a knee backwards,
		// a limb already bent the way it is bent.
		flex := c.part == .Forearm && humanoid ? rig.forward : -rig.forward
		bend := dir - linalg.dot(dir, u) * u
		bent := linalg.length(bend) > math.sin(f32(5) * math.RAD_PER_DEG)
		angle := math.acos(clamp(linalg.dot(u, dir), -1, 1)) * math.DEG_PER_RAD
		axis: [3]f32
		switch {
		case bent && (linalg.dot(bend, flex) >= 0 || !humanoid):
			axis = linalg.cross(u, dir)
			j.rest_bend = angle
		case bent:
			// Bent backwards at rest (a hyperextended knee): the anatomical axis.
			f := flex - linalg.dot(flex, u) * u
			axis = linalg.cross(u, f)
			j.rest_bend = -angle
		case:
			f := flex - linalg.dot(flex, dir) * dir
			if linalg.length(f) < 1e-3 {
				f = any_perpendicular(dir)
			}
			axis = linalg.cross(dir, f)
		}
		axis = linalg.normalize(axis)
		j.min_angle = limit.flex_min - j.rest_bend
		j.max_angle = limit.flex_max - j.rest_bend
		x := dir - linalg.dot(dir, axis) * axis
		if linalg.length(x) < 1e-3 {
			x = any_perpendicular(axis)
		}
		xn := linalg.normalize(x)
		j.rotation = basis_rotation(xn, linalg.cross(axis, xn))
	}
	// Into the parent bone's frame.
	j.rotation = linalg.normalize(linalg.quaternion_inverse(frame.rotation) * j.rotation)
	return j
}

// The skin of the bones that sway, each vertex by the bone its hitbox is on.
@(private = "file")
Swaying_Skin :: struct {
	bones:     [dynamic]int,
	parts:     [dynamic]Ragdoll_Part,
	sides:     [dynamic]Side,
	points:    [dynamic][3]f32,
	strongest: [dynamic]i32,
	areas:     [dynamic]f32,
}

// Hitboxes: a humanoid's on every role the Human has one (pelvis, each
// spine bone, neck, head, clavicles, arms, hands, legs, feet), a body's own
// shape where the bone is a body and a capsule fitted to the bone's skin
// otherwise; another rig's on each body, and on what sways of it.
@(private = "file")
make_hitboxes :: proc(skeleton: Skeleton, mapping: Bone_Mapping, humanoid: bool, bodies: []Ragdoll_Body, reference: Ragdoll_Reference, world: []Transform, points: [][3]f32, areas: []f32, strongest: []i32, swaying: Swaying_Skin, height: f32, allocator := context.allocator) -> []Ragdoll_Hitbox {
	out := make([dynamic]Ragdoll_Hitbox, allocator)
	add :: proc(out: ^[dynamic]Ragdoll_Hitbox, skeleton: Skeleton, bodies: []Ragdoll_Body, reference: Ragdoll_Reference, world: []Transform, points: [][3]f32, areas: []f32, strongest: []i32, height: f32, bone: int, part: Ragdoll_Part, side: Side, allocator := context.allocator) {
		if bone < 0 {
			return
		}
		for h in out {
			if h.bone == bone {
				return
			}
		}
		h := Ragdoll_Hitbox {
			bone = bone,
			name = strings.concatenate({"HB_", skeleton.bones[bone].name}, allocator),
			tags = reference.tags[part][side],
			part = part,
			side = side,
		}
		body := -1
		for b, i in bodies {
			if b.bone == bone {
				body = i
			}
		}
		if body >= 0 {
			b := bodies[body]
			if b.shape == .Box {
				a, c, r := world_capsule(b, world[bone])
				h.a, h.b, h.radius = bone_local(world[bone], a), bone_local(world[bone], c), r
			} else {
				h.a, h.b, h.radius = b.a, b.b, b.radius
			}
		} else {
			local := make([dynamic][3]f32, context.temp_allocator)
			local_area := make([dynamic]f32, context.temp_allocator)
			for p, v in points {
				if int(strongest[v]) == bone {
					append(&local, bone_local(world[bone], p))
					append(&local_area, areas[v])
				}
			}
			if len(local) < 8 {
				return
			}
			fitted := Ragdoll_Body{rotation = 1}
			fit_shape(&fitted, local[:], local_area[:], {}, RAGDOLL_PERCENTILE, false, height)
			h.a, h.b, h.radius = fitted.a, fitted.b, fitted.radius
		}
		append(out, h)
	}
	if humanoid {
		b := mapping.bones
		HITBOX_ROLES :: [?]struct {
			role: Role,
			part: Ragdoll_Part,
			side: Side,
		} {
			{.Hips, .Pelvis, .None},
			{.Spine_1, .Spine, .None},
			{.Spine_2, .Spine, .None},
			{.Spine_3, .Chest, .None},
			{.Neck, .Neck, .None},
			{.Head, .Head, .None},
			{.Clavicle_R, .Clavicle, .Right},
			{.Upper_Arm_R, .Upper_Arm, .Right},
			{.Forearm_R, .Forearm, .Right},
			{.Hand_R, .Hand, .Right},
			{.Clavicle_L, .Clavicle, .Left},
			{.Upper_Arm_L, .Upper_Arm, .Left},
			{.Forearm_L, .Forearm, .Left},
			{.Hand_L, .Hand, .Left},
			{.Thigh_R, .Thigh, .Right},
			{.Calf_R, .Calf, .Right},
			{.Foot_R, .Foot, .Right},
			{.Thigh_L, .Thigh, .Left},
			{.Calf_L, .Calf, .Left},
			{.Foot_L, .Foot, .Left},
		}
		for h in HITBOX_ROLES {
			add(&out, skeleton, bodies, reference, world, points, areas, strongest, height, b[h.role], h.part, h.side, allocator)
		}
	} else {
		for body in bodies {
			add(&out, skeleton, bodies, reference, world, points, areas, strongest, height, body.bone, body.part, body.side, allocator)
		}
		for bone, i in swaying.bones {
			add(&out, skeleton, bodies, reference, world, swaying.points[:], swaying.areas[:], swaying.strongest[:], height, bone, swaying.parts[i], swaying.sides[i], allocator)
		}
	}
	return out[:]
}

// ---- edits ---------------------------------------------------------------------

// A change to one body or its joint (the GUI's sliders, the CLI's --body and
// --joint): sizes as factors of what was fitted, angles in degrees. Zero
// leaves a value as it is.
Ragdoll_Edit :: struct {
	radius_scale: f32,
	length_scale: f32,
	mass:         f32,
	swing:        f32,
	twist:        f32,
	flex_max:     f32,
	surface:      string,
}

// Applies an edit to body `body` and the joint above it; the total mass and
// volumes follow.
ragdoll_edit :: proc(r: ^Ragdoll, body: int, e: Ragdoll_Edit) {
	if body < 0 || body >= len(r.bodies) {
		return
	}
	b := &r.bodies[body]
	density := b.volume > 0 ? b.mass / b.volume : RAGDOLL_DENSITY
	// The share of its shape's room the body keeps from its neighbours.
	whole := shape_volume(b^) * r.unit_meters * r.unit_meters * r.unit_meters
	kept := whole > 0 && b.volume > 0 ? b.volume / whole : 1
	switch b.shape {
	case .Box:
		// Both scales use the original long axis, even if a radius edit
		// makes a transverse extent larger than it.
		long := 0
		for k in 1 ..< 3 {
			if b.half[k] > b.half[long] {
				long = k
			}
		}
		for k in 0 ..< 3 {
			factor := k == long ? e.length_scale : e.radius_scale
			if factor > 0 {
				b.half[k] *= factor
			}
		}
	case .Capsule, .Sphere:
		if e.radius_scale > 0 {
			b.radius *= e.radius_scale
		}
		if e.length_scale > 0 {
			mid := (b.a + b.b) * 0.5
			b.a = mid + (b.a - mid) * e.length_scale
			b.b = mid + (b.b - mid) * e.length_scale
		}
	}
	if e.radius_scale > 0 || e.length_scale > 0 {
		b.volume = shape_volume(b^) * r.unit_meters * r.unit_meters * r.unit_meters * kept
		b.mass = b.volume * density
	}
	if e.mass > 0 {
		b.mass = e.mass
	}
	if e.surface != "" {
		b.surface = e.surface
	}
	for &j in r.joints {
		if j.child != body {
			continue
		}
		switch j.kind {
		case .Cone:
			if e.swing > 0 {
				j.swing = e.swing
			}
			if e.twist > 0 {
				j.twist_min, j.twist_max = -e.twist, e.twist
			}
		case .Hinge:
			if e.flex_max > 0 {
				j.max_angle = e.flex_max - j.rest_bend
			}
		}
	}
	r.total_mass = 0
	for x in r.bodies {
		r.total_mass += x.mass
	}
}

// ---- ModelDoc ------------------------------------------------------------------

// The ragdoll as ModelDoc nodes, in the mesh file's units: model units
// divided by scale (the model's ScaleAndMirror). Shapes and joints are kept
// in folders by region, as the Human's are; masses go into body markups.
// Bones go by the names s&box compiles them to (vmdl.bone_name).
ragdoll_modeldoc :: proc(r: Ragdoll, skeleton: Skeleton, scale: f32, allocator := context.allocator) -> vmdl.Physics {
	context.allocator = allocator
	k := scale > 0 ? 1 / scale : 1
	folder_of :: proc(r: Ragdoll, b: Ragdoll_Body) -> string {
		if !r.humanoid {
			return "Ragdoll"
		}
		#partial switch b.part {
		case .Upper_Arm, .Forearm, .Hand, .Clavicle:
			return "Arms"
		case .Thigh, .Calf, .Foot:
			return "Legs"
		}
		return "Body"
	}
	FOLDERS :: [?]string{"Body", "Arms", "Legs", "Ragdoll"}
	shapes := make([dynamic]vmdl.Physics_Shape, 0, len(r.bodies))
	markups := make([dynamic]vmdl.Body_Markup, 0, len(r.bodies))
	for folder in FOLDERS {
		for b in r.bodies {
			if folder_of(r, b) != folder {
				continue
			}
			s := vmdl.Physics_Shape {
				bone    = vmdl.bone_name(b.name),
				folder  = folder,
				surface = b.surface,
			}
			switch b.shape {
			case .Capsule:
				s.class = .Capsule
				s.radius, s.point0, s.point1 = b.radius * k, b.a * k, b.b * k
			case .Sphere:
				s.class = .Sphere
				s.radius, s.point0, s.point1 = b.radius * k, b.a * k, b.a * k
			case .Box:
				s.class = .Box
				s.origin = b.center * k
				s.angles = qangle(b.rotation)
				s.dimensions = b.half * 2 * k
			}
			append(&shapes, s)
		}
	}
	for b in r.bodies {
		append(&markups, vmdl.Body_Markup{body = vmdl.bone_name(b.name), mass = b.mass})
	}
	joints := make([dynamic]vmdl.Physics_Joint, 0, len(r.joints))
	for folder in FOLDERS {
		for j in r.joints {
			c := r.bodies[j.child]
			if folder_of(r, c) != folder {
				continue
			}
			out := vmdl.Physics_Joint {
				parent   = vmdl.bone_name(r.bodies[j.parent].name),
				child    = vmdl.bone_name(c.name),
				origin   = j.origin * k,
				angles   = qangle(j.rotation),
				friction = j.friction,
				folder   = folder,
			}
			switch j.kind {
			case .Cone:
				out.class = .Conical
				out.swing_limited, out.swing = true, j.swing
				out.twist_limited, out.twist_min, out.twist_max = true, j.twist_min, j.twist_max
			case .Hinge:
				// A cone with a little play whose twist runs about the hinge
				// axis keeps the limb in its plane, its twist range the flexion
				// range: in s&box elbows fold to the front and knees to the
				// back from it, as on the Human with its revolute joints.
				out.class = .Conical
				out.swing_limited, out.swing = true, RAGDOLL_HINGE_PLAY
				out.twist_limited, out.twist_min, out.twist_max = true, j.min_angle, j.max_angle
			}
			append(&joints, out)
		}
	}
	hitboxes := make([dynamic]vmdl.Hitbox, 0, len(r.hitboxes))
	for h in r.hitboxes {
		out := vmdl.Hitbox {
			name             = vmdl.bone_name(h.name),
			bone             = vmdl.bone_name(skeleton.bones[h.bone].name),
			tags             = h.tags,
			surface          = h.surface,
			set              = h.set,
			translation_only = h.translation_only,
			radius           = h.radius * k,
			point0           = h.a * k,
			point1           = h.b * k,
		}
		switch h.shape {
		case .Capsule:
		case .Sphere:
			out.class = .Sphere
		case .Box:
			out.class = .Box
		}
		append(&hitboxes, out)
	}
	return {shapes = shapes[:], joints = joints[:], hitboxes = hitboxes[:], markups = markups[:]}
}

// A rotation as ModelDoc's angles: pitch, yaw and roll in degrees, the
// rotation being yaw about Z after pitch about Y after roll about X.
qangle :: proc(q: quaternion128) -> [3]f32 {
	m := linalg.matrix3_from_quaternion_f32(q)
	pitch := math.asin(clamp(-m[2, 0], -1, 1))
	yaw := math.atan2(m[1, 0], m[0, 0])
	roll := math.atan2(m[2, 1], m[2, 2])
	return {pitch * math.DEG_PER_RAD, yaw * math.DEG_PER_RAD, roll * math.DEG_PER_RAD}
}

// The rotation ModelDoc's angles name.
qangle_rotation :: proc(angles: [3]f32) -> quaternion128 {
	pitch := angles.x * math.RAD_PER_DEG
	yaw := angles.y * math.RAD_PER_DEG
	roll := angles.z * math.RAD_PER_DEG
	qz := linalg.quaternion_angle_axis_f32(yaw, {0, 0, 1})
	qy := linalg.quaternion_angle_axis_f32(pitch, {0, 1, 0})
	qx := linalg.quaternion_angle_axis_f32(roll, {1, 0, 0})
	return linalg.normalize(qz * qy * qx)
}

// ---- comparing -----------------------------------------------------------------

// How a generated body compares with a model's own on the same bone: the
// distance between their centres, their radii and lengths (model units).
Ragdoll_Compare :: struct {
	bone:          string,
	own_radius:    f32,
	ours_radius:   f32,
	own_length:    f32,
	ours_length:   f32,
	center_offset: f32,
	// Joint limits: swing or hinge range, ours and the model's.
	own_limit:     string,
	ours_limit:    string,
}

// Compares a ragdoll with a model's own (ModelDoc nodes in the mesh file's
// units, scale the model's ScaleAndMirror), bone by bone.
ragdoll_compare :: proc(r: Ragdoll, own: vmdl.Physics, scale: f32, allocator := context.allocator) -> []Ragdoll_Compare {
	context.allocator = allocator
	out := make([dynamic]Ragdoll_Compare)
	s := scale > 0 ? scale : 1
	for b in r.bodies {
		for shape in own.shapes {
			if shape.bone != b.name && shape.bone != vmdl.bone_name(b.name, context.temp_allocator) {
				continue
			}
			c := Ragdoll_Compare {
				bone        = b.name,
				ours_radius = b.radius,
			}
			ours_a, ours_b := b.a, b.b
			if b.shape == .Box {
				long := 0
				for k in 1 ..< 3 {
					if b.half[k] > b.half[long] {
						long = k
					}
				}
				c.ours_radius = max(b.half[(long + 1) % 3], b.half[(long + 2) % 3])
				axis: [3]f32
				axis[long] = b.half[long] - c.ours_radius
				ours_a, ours_b = b.center - model.rotate(b.rotation, axis), b.center + model.rotate(b.rotation, axis)
			}
			c.ours_length = linalg.length(ours_b - ours_a) + 2 * c.ours_radius
			own_a, own_b := shape.point0 * s, shape.point1 * s
			c.own_radius = shape.radius * s
			if shape.class == .Box {
				own_a, own_b = shape.origin * s, shape.origin * s
				c.own_radius = max(shape.dimensions.x, shape.dimensions.y, shape.dimensions.z) * s * 0.5
			}
			c.own_length = linalg.length(own_b - own_a) + 2 * c.own_radius
			c.center_offset = linalg.length((own_a + own_b) * 0.5 - (ours_a + ours_b) * 0.5)
			for j in r.joints {
				if j.child == ragdoll_body_of(r, b.bone) {
					c.ours_limit = limit_text(j.kind == .Cone, j.swing, j.twist_min, j.twist_max, j.min_angle, j.max_angle)
				}
			}
			for j in own.joints {
				if j.child == b.name || j.child == vmdl.bone_name(b.name, context.temp_allocator) {
					c.own_limit = limit_text(j.class == .Conical, j.swing, j.twist_min, j.twist_max, j.min_angle, j.max_angle)
				}
			}
			append(&out, c)
			break
		}
	}
	return out[:]
}

// A joint's limits in the CLI's words: "cone 60, twist -19..19" or "hinge 0..140".
limit_text :: proc(cone: bool, swing, twist_min, twist_max, min_angle, max_angle: f32, allocator := context.allocator) -> string {
	if cone {
		return fmt.aprintf("cone %.0f, twist %.0f..%.0f", swing, twist_min, twist_max, allocator = allocator)
	}
	return fmt.aprintf("hinge %.0f..%.0f", min_angle, max_angle, allocator = allocator)
}

// ---- test pose -----------------------------------------------------------------

// The model posed with every joint at `amount` of its limits (-1..1): hinges
// flexed (or straightened past rest at negative amounts), cones swung about
// their X axis and twisted. out gets each bone's model-space transform.
ragdoll_pose :: proc(r: Ragdoll, skeleton: Skeleton, amount: f32, out: []Transform) {
	n := len(skeleton.bones)
	joint_of := make([]int, n, context.temp_allocator)
	slice.fill(joint_of, -1)
	for j, i in r.joints {
		joint_of[r.bodies[j.child].bone] = i
	}
	// The rest pose, for a joint whose parent body's bone comes later in the
	// skeleton (a hoof that hangs from the root bone, jointed to its leg).
	rest: []Transform
	for b, i in skeleton.bones {
		pose := b.parent >= 0 ? model.transform_mul(out[b.parent], b.rest) : b.rest
		if k := joint_of[i]; k >= 0 {
			j := r.joints[k]
			above := r.bodies[j.parent].bone
			parent_world: Transform
			if above < i {
				parent_world = out[above]
			} else {
				if rest == nil {
					rest = make([]Transform, n, context.temp_allocator)
					model.rest_world(skeleton, rest)
				}
				parent_world = rest[above]
			}
			frame := linalg.normalize(parent_world.rotation * j.rotation)
			delta: quaternion128
			switch j.kind {
			case .Cone:
				swing := linalg.quaternion_angle_axis_f32(amount * j.swing * math.RAD_PER_DEG, {1, 0, 0})
				twist := linalg.quaternion_angle_axis_f32(amount * (amount > 0 ? j.twist_max : -j.twist_min) * math.RAD_PER_DEG, {0, 0, 1})
				delta = swing * twist
			case .Hinge:
				angle := amount > 0 ? amount * j.max_angle : -amount * j.min_angle
				delta = linalg.quaternion_angle_axis_f32(angle * math.RAD_PER_DEG, {0, 0, 1})
			}
			turn := linalg.normalize(frame * delta * linalg.quaternion_inverse(frame))
			pose.rotation = linalg.normalize(turn * pose.rotation)
		}
		out[i] = pose
	}
}
