package domain

import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// What the animation tools (the check, the weight, the walk, holds and
// events) know about a model: which limb stands, which holds, what each bone
// carries and how heavy it is. Nothing here knows an animal. Legs and arms
// come from the body profile, which a user's contract corrects, and every
// limit is a share of the model's own size.

// What the user says about a model, over what is found (NAME.anim.json).
Anim_Contract :: struct {
	// Bones that stand on the ground, and bones that hold or reach instead.
	// Limbs not named here keep what was found.
	feet:   []string,
	hands:  []string,
	// Bones of limbs that do neither, whatever was found.
	neither: []string,
	// The whole body in kilograms; 0 for what its size gives.
	kilos:  f32,
	// Parts (limb slots, or trunk) that may be in each other.
	inside: [][2]string,
	limits: Anim_Limits,
	clips:  []Anim_Rule,
	// Names and kinds of limbs, over those found.
	limbs:  []Limb_Said,
}

// What the user says about one clip.
Anim_Rule :: struct {
	name:   string,
	loops:  Maybe(bool),
	// The clip it follows and the clip it leads to; "free" for none and ""
	// for the nearest one found.
	starts: string,
	ends:   string,
	// What is meant, and so not a fault.
	ignore: bit_set[Anim_Kind],
	// What stands still is held wherever it is: stairs, a ledge, a wall.
	uneven: bool,
}

// A point of the skin and the bones that move it.
Anim_Point :: struct {
	joints:  [4]u16,
	weights: [4]f32,
	rest:    [3]f32,
	// The bone that moves it most.
	bone:    int,
}

// A share of the body's weight, at a place in a bone's own space.
Anim_Mass :: struct {
	bone:  int,
	at:    [3]f32,
	kilos: f32,
}

// A limb that stands or holds.
Anim_Foot :: struct {
	limb:  int,
	slot:  string,
	// From where the limb joins the body to the bone that is held in place.
	chain: []int,
	// The bone held: the heel's where the limb ends in a toe, else its last.
	bone:  int,
	// The foot itself where it is a bone apart from the leg (anim_join.odin);
	// -1 where it is not.
	loose: int,
	// The skin it stands on, in Anim_Body.outline.
	soles: []int,
	// How high the bone is over the ground when it stands, which is all there
	// is to go by without skin.
	clear: f32,
}

Anim_Body :: struct {
	skeleton: Skeleton,
	// The skeleton in a pose that stands, when its rest does not.
	standing: Skeleton,
	profile:  Body_Profile,
	// The bone that carries the whole body.
	hips:     int,
	// Metres in one unit of the skeleton.
	meters:   f32,
	// The height of the ground along profile.up.
	ground:   f32,
	// The length every limit is a share of: the longest leg, or half the
	// body's height where that is more or nothing stands.
	size:     f32,
	children: [][]int,
	// How far the farthest skin each bone moves is from its joint: what a
	// turn of the bone is seen by.
	reach:    []f32,
	// Whether a bone moves any skin: a marker or an IK target does not show.
	seen:     []bool,
	// The ground is where the model's own space has it, as in an s&box model;
	// else a clip's feet may show it is elsewhere.
	grounded: bool,
	// The bones each bone moves, itself included.
	carried:  []int,
	// The skin's outermost points, bone by bone.
	outline:  []Anim_Point,
	feet:     []Anim_Foot,
	hands:    []Anim_Foot,
	masses:   []Anim_Mass,
	kilos:    f32,
	// The volumes parts are tested against each other with; no parts without
	// a skinned mesh.
	volumes:  Contact_Body,
	contract: Anim_Contract,
}

// Directions a bone's outermost points are looked for in: the faces, edges
// and corners of a cube.
@(private = "file")
ALL_ROUND := [?][3]f32 {
	{1, 0, 0}, {-1, 0, 0}, {0, 1, 0}, {0, -1, 0}, {0, 0, 1}, {0, 0, -1},
	{.707, .707, 0}, {.707, -.707, 0}, {-.707, .707, 0}, {-.707, -.707, 0},
	{.707, 0, .707}, {.707, 0, -.707}, {-.707, 0, .707}, {-.707, 0, -.707},
	{0, .707, .707}, {0, .707, -.707}, {0, -.707, .707}, {0, -.707, -.707},
	{.577, .577, .577}, {.577, .577, -.577}, {.577, -.577, .577}, {.577, -.577, -.577},
	{-.577, .577, .577}, {-.577, .577, -.577}, {-.577, -.577, .577}, {-.577, -.577, -.577},
}

// Skin this close to the ground at rest (a share of the height) is a sole.
@(private = "file")
SOLE :: f32(.04)

// Reads a model for the animation tools. ragdoll gives the weights: its
// bodies' masses, spread over the skin they move (no bodies: the skin's).
anim_body :: proc(skeleton, standing: Skeleton, meshes: []Mesh, profile: Body_Profile, hips: int, ragdoll: Ragdoll, contract: Anim_Contract, grounded := false, allocator := context.allocator) -> (body: Anim_Body) {
	context.allocator = allocator
	n := len(skeleton.bones)
	body.skeleton, body.standing, body.contract = skeleton, standing, contract
	body.profile, body.grounded = profile, grounded
	body.hips = hips
	body.meters = skeleton.unit_meters > 0 ? skeleton.unit_meters : 0.0254
	if n == 0 {
		return
	}
	anim_limb_jobs(skeleton, &body.profile, contract)

	children := make([][dynamic]int, n, context.temp_allocator)
	for &list in children {
		list.allocator = context.temp_allocator
	}
	body.carried = make([]int, n)
	for i := n - 1; i >= 0; i -= 1 {
		body.carried[i] += 1
		if parent := skeleton.bones[i].parent; parent >= 0 {
			body.carried[parent] += body.carried[i]
		}
	}
	for bone, i in skeleton.bones {
		if bone.parent >= 0 {
			append(&children[bone.parent], i)
		}
	}
	body.children = make([][]int, n)
	for list, i in children {
		body.children[i] = slice.clone(list[:])
	}

	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, rest)
	body.outline = anim_outline(skeleton, meshes)
	body.reach = make([]f32, n)
	for i := n - 1; i >= 0; i -= 1 {
		// A bone without skin of its own is seen by what hangs on it.
		if parent := skeleton.bones[i].parent; parent >= 0 {
			body.reach[parent] = max(body.reach[parent], linalg.length(rest[i].translation - rest[parent].translation))
		}
	}
	body.seen = make([]bool, n)
	slice.fill(body.seen, len(body.outline) == 0)
	for p in body.outline {
		for b := p.bone; b >= 0; b = skeleton.bones[b].parent {
			body.seen[b] = true
			body.reach[b] = max(body.reach[b], linalg.length(p.rest - rest[b].translation))
		}
	}

	up := profile.up
	body.ground = max(f32)
	for p in body.outline {
		body.ground = min(body.ground, linalg.dot(p.rest, up))
	}
	if len(body.outline) == 0 {
		for t in rest {
			body.ground = min(body.ground, linalg.dot(t.translation, up))
		}
	}
	anim_loose_feet(&body, rest)
	body.feet = anim_limb_ends(body, rest, .Leg)
	body.hands = anim_limb_ends(body, rest, .Arm)
	for foot in body.feet {
		length: f32
		for b, i in foot.chain[1:] {
			length += linalg.length(rest[b].translation - rest[foot.chain[i]].translation)
		}
		body.size = max(body.size, length)
	}
	body.size = max(body.size, profile.height * .5)
	anim_masses(&body, rest, ragdoll)
	if len(body.outline) > 0 {
		body.volumes = contact_body(skeleton, body.profile, meshes, DEFAULT_BODY, 2)
	}
	return
}

// Makes the limbs the contract names legs or arms, whatever they were found
// to be.
anim_limb_jobs :: proc(skeleton: Skeleton, profile: ^Body_Profile, contract: Anim_Contract) {
	if len(contract.feet) + len(contract.hands) + len(contract.neither) == 0 {
		return
	}
	limbs := slice.clone(profile.limbs)
	for &limb in limbs {
		for bone in limb.chain.bones {
			name := skeleton.bones[bone].name
			if anim_named(contract.feet, name) {
				limb.role, limb.contact_bone, limb.contact = .Leg, bone, DEFAULT_CONTACT
			} else if anim_named(contract.hands, name) {
				limb.role, limb.contact_bone = .Arm, -1
			} else if anim_named(contract.neither, name) {
				limb.role, limb.contact_bone = .Other, -1
			}
		}
	}
	profile.limbs = limbs
}

@(private = "file")
anim_named :: proc(names: []string, name: string) -> bool {
	for n in names {
		if strings.equal_fold(n, name) {
			return true
		}
	}
	return false
}

// Each bone's outermost skin, enough to see the floor and the size of a turn
// by without moving every vertex of a dense mesh on every frame.
@(private = "file")
anim_outline :: proc(skeleton: Skeleton, meshes: []Mesh) -> []Anim_Point {
	n := len(skeleton.bones)
	Best :: struct {
		mesh, vertex: int,
		far:          f32,
	}
	best := make([][len(ALL_ROUND)]Best, n, context.temp_allocator)
	for &row in best {
		row = {}
		for &b in row {
			b.mesh, b.far = -1, min(f32)
		}
	}
	strongest :: proc(m: Mesh, v, bones: int) -> (bone: int) {
		bone = -1
		most: f32
		for k in 0 ..< 4 {
			if w := m.weights[v][k]; w > most && int(m.joints[v][k]) < bones {
				bone, most = int(m.joints[v][k]), w
			}
		}
		return
	}
	for m, mi in meshes {
		if len(m.joints) != len(m.positions) || len(m.weights) != len(m.positions) {
			continue
		}
		for p, v in m.positions {
			bone := strongest(m, v, n)
			if bone < 0 {
				continue
			}
			for way, k in ALL_ROUND {
				if far := linalg.dot(p, way); far > best[bone][k].far {
					best[bone][k] = {mi, v, far}
				}
			}
		}
	}
	points := make([dynamic]Anim_Point)
	for &row, bone in best {
		for b, k in row {
			if b.mesh < 0 {
				break
			}
			known := false
			for other in row[:k] {
				known ||= other.mesh == b.mesh && other.vertex == b.vertex
			}
			if !known {
				m := meshes[b.mesh]
				append(&points, Anim_Point{m.joints[b.vertex], m.weights[b.vertex], m.positions[b.vertex], bone})
			}
		}
	}
	return points[:]
}

// The limbs of a role, each with the bone to hold and the skin it stands on.
@(private = "file")
anim_limb_ends :: proc(body: Anim_Body, rest: []Transform, role: Limb_Role) -> []Anim_Foot {
	up := body.profile.up
	ends := make([dynamic]Anim_Foot)
	for limb, i in body.profile.limbs {
		bones := limb.chain.bones
		if limb.role != role || len(bones) < 2 {
			continue
		}
		last := len(bones) - 1
		if at, found := slice.linear_search(bones, limb.contact_bone); found && role == .Leg {
			last = at
			// Knees over the hips leave the hip's joint the lowest, and no leg
			// stands on its hip.
			if last == 0 {
				last = len(bones) - 1
			}
			// A toe rolls while the heel's bone is what the leg puts down.
			if last >= 3 && read_name(body.skeleton.bones[bones[last]].name).kind == .Toe {
				last -= 1
			}
		} else {
			for b, k in bones {
				if read_name(body.skeleton.bones[b].name).kind == .Hand {
					last = k
				}
			}
		}
		end := Anim_Foot {
			limb  = i,
			slot  = limb.slot,
			chain = bones[:last + 1],
			bone  = bones[last],
			loose = -1,
		}
		if at := limb.contact_bone; role == .Leg && at >= 0 && !slice.contains(bones, at) {
			end.loose = at
		}
		soles := make([dynamic]int)
		low := max(f32)
		for p, k in body.outline {
			if anim_below(body.skeleton, p.bone, end.bone) || (end.loose >= 0 && anim_below(body.skeleton, p.bone, end.loose)) {
				low = min(low, linalg.dot(p.rest, up))
				append(&soles, k)
			}
		}
		if role == .Leg {
			kept := 0
			for k in soles {
				if linalg.dot(body.outline[k].rest, up) - low <= SOLE * body.profile.height {
					soles[kept] = k
					kept += 1
				}
			}
			resize(&soles, kept)
		}
		end.soles = soles[:]
		end.clear = linalg.dot(rest[end.bone].translation, up) - body.ground
		append(&ends, end)
	}
	return ends[:]
}

// Whether a bone is top or hangs on it.
anim_below :: proc(skeleton: Skeleton, bone, top: int) -> bool {
	for b := bone; b >= 0; b = skeleton.bones[b].parent {
		if b == top {
			return true
		}
	}
	return false
}

// Points each ragdoll body's weight is spread over at most.
@(private = "file")
MASS_POINTS :: 24

@(private = "file")
anim_masses :: proc(body: ^Anim_Body, rest: []Transform, ragdoll: Ragdoll) {
	n := len(body.skeleton.bones)
	// The body each bone's skin hangs on: its own, or the nearest above it.
	of := make([]int, n, context.temp_allocator)
	heavy := make([]f32, max(len(ragdoll.bodies), 1), context.temp_allocator)
	for &b, i in of {
		b = -1
		for up := i; up >= 0 && b < 0; up = body.skeleton.bones[up].parent {
			for r, k in ragdoll.bodies {
				if r.bone == up {
					b = k
				}
			}
		}
		b = max(b, 0)
	}
	for r, i in ragdoll.bodies {
		heavy[i] = r.mass
	}
	if len(ragdoll.bodies) == 0 {
		heavy[0] = 1
	}
	groups := make([][dynamic]Anim_Mass, len(heavy), context.temp_allocator)
	for &g in groups {
		g.allocator = context.temp_allocator
	}
	for p in body.outline {
		append(&groups[of[p.bone]], Anim_Mass{p.bone, model.transform_point(model.transform_inverse(rest[p.bone]), p.rest), 0})
	}
	total: f32
	masses := make([dynamic]Anim_Mass)
	for &g, i in groups {
		if len(g) == 0 {
			// No skin of its own: the whole of it at the body's joint.
			if i >= len(ragdoll.bodies) {
				continue
			}
			append(&g, Anim_Mass{bone = ragdoll.bodies[i].bone})
		}
		step := max(1, (len(g) + MASS_POINTS - 1) / MASS_POINTS)
		count := (len(g) + step - 1) / step
		for k := 0; k < len(g); k += step {
			m := g[k]
			m.kilos = heavy[i] / f32(count)
			append(&masses, m)
		}
		total += heavy[i]
	}
	wanted := body.contract.kilos > 0 ? body.contract.kilos : total
	if total > 0 {
		for &m in masses {
			m.kilos *= wanted / total
		}
	}
	body.masses, body.kilos = masses[:], wanted
}

// A clip on a body, worked out once for every tool: where each bone and each
// point of the outline is on every frame, and when the feet stand.
Anim_Take :: struct {
	clip:   Clip,
	rule:   Anim_Rule,
	loops:  bool,
	// Model-space poses, frame after frame.
	world:  []Transform,
	// The outline's points, frame after frame.
	skin:   [][3]f32,
	// The height of the ground in this clip along up.
	ground: f32,
	// The ground's own speed (units a second) under a clip that walks in
	// place.
	belt:   [3]f32,
	// Runs of frames each of body.feet stands.
	stands: [][]Contact_Interval,
}

anim_take :: proc(body: Anim_Body, clip: Clip, loops: bool, allocator := context.allocator) -> (take: Anim_Take) {
	context.allocator = allocator
	take.clip, take.loops, take.ground = clip, loops, body.ground
	for rule in body.contract.clips {
		if strings.equal_fold(rule.name, clip.name) {
			take.rule = rule
		}
	}
	if said, ok := take.rule.loops.?; ok {
		take.loops = said
	}
	n, k := len(body.skeleton.bones), len(body.outline)
	take.world = make([]Transform, clip.frames * n)
	take.skin = make([][3]f32, clip.frames * k)
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(body.skeleton, rest)
	for &t in rest {
		t = model.transform_inverse(t)
	}
	// Each point where it is in the space of every bone it hangs on.
	local := make([][4][3]f32, k, context.temp_allocator)
	for p, i in body.outline {
		for j in 0 ..< 4 {
			if p.weights[j] > 0 {
				local[i][j] = model.transform_point(rest[p.joints[j]], p.rest)
			}
		}
	}
	for f in 0 ..< clip.frames {
		world := take.world[f * n:][:n]
		global_pose(body.skeleton, clip, f, world)
		out := take.skin[f * k:][:k]
		for p, i in body.outline {
			sum: f32
			at: [3]f32
			for w, j in p.weights {
				if w > 0 {
					at += w * model.transform_point(world[p.joints[j]], local[i][j])
					sum += w
				}
			}
			out[i] = at / max(sum, 1e-6)
		}
	}
	anim_find_stands(body, &take)
	return
}

// A sole's place on a frame, or its bone's where the foot has no skin.
anim_sole :: proc(body: Anim_Body, take: Anim_Take, foot: Anim_Foot, frame, sole: int) -> [3]f32 {
	if len(foot.soles) == 0 {
		return take.world[frame * len(body.skeleton.bones) + foot.bone].translation
	}
	return take.skin[frame * len(body.outline) + foot.soles[sole]]
}

// The sole a foot presses on in a frame: its lowest.
anim_lowest_sole :: proc(body: Anim_Body, take: Anim_Take, foot: Anim_Foot, frame: int) -> (sole: int, height: f32) {
	height = max(f32)
	if len(foot.soles) == 0 {
		return 0, linalg.dot(anim_sole(body, take, foot, frame, 0), body.profile.up) - foot.clear
	}
	for i in 0 ..< len(foot.soles) {
		if h := linalg.dot(anim_sole(body, take, foot, frame, i), body.profile.up); h < height {
			sole, height = i, h
		}
	}
	return
}

// A foot this much higher than the ground (a share of the height) hangs.
@(private = "file")
HANGS :: f32(.07)

@(private = "file")
anim_find_stands :: proc(body: Anim_Body, take: ^Anim_Take) {
	take.stands = make([][]Contact_Interval, len(body.feet))
	if take.clip.frames < 2 || len(body.feet) == 0 {
		return
	}
	options := DEFAULT_FOOT_CONTACTS
	options.uneven = take.rule.uneven
	options.uneven_held = .2
	// Times and speeds are a person's. Steps take as long as the root of the
	// size says: what is a gap for one is a whole step of something small, and
	// a giant's foot goes through the air as slowly for its size as a person's
	// drags.
	slow := math.sqrt(body.size * body.meters / 9.81) / .3
	// Three frames are always filled: that is what one kicked frame takes out
	// of a stand, and it is no footfall.
	options.fill_gap *= clamp(slow, min(3 / (take.clip.fps * options.fill_gap), 1), 1)
	options.toe_speed_scale /= max(slow, 1)
	options.heel_speed /= max(slow, 1)
	options.treadmill /= max(slow, 1)
	found := detect_foot_contacts(body.skeleton, take.clip, body.profile, options, body.standing, context.temp_allocator)
	for foot, i in body.feet {
		for leg in found.legs {
			if leg.slot == foot.slot {
				runs, _ := merge_intervals(leg.heel, leg.ball, take.clip.frames)
				take.stands[i] = slice.clone(runs)
			}
		}
	}
	// A rest that hangs in the air or a clip set elsewhere: the ground is
	// where its feet stand.
	up := body.profile.up
	// A foot that hangs still in the air, as in a swim or a fall, stands on
	// nothing, where it is known how high the ground is.
	if body.grounded && !take.rule.uneven {
		for foot, i in body.feet {
			kept := 0
			for run in take.stands[i] {
				_, height := anim_lowest_sole(body, take^, foot, (run.first + run.last) / 2)
				if abs(height - body.ground) < HANGS * body.profile.height {
					take.stands[i][kept] = run
					kept += 1
				}
			}
			take.stands[i] = take.stands[i][:kept]
		}
	}
	heights := make([dynamic]f32, context.temp_allocator)
	moves := make([dynamic][3]f32, context.temp_allocator)
	for foot, i in body.feet {
		for run in take.stands[i] {
			for f in run.first ..= run.last {
				sole, height := anim_lowest_sole(body, take^, foot, f)
				append(&heights, height)
				if f < run.last {
					d := anim_sole(body, take^, foot, f + 1, sole) - anim_sole(body, take^, foot, f, sole)
					append(&moves, (d - up * linalg.dot(d, up)) * take.clip.fps)
				}
			}
		}
	}
	if len(heights) > 0 {
		slice.sort(heights[:])
		if middle := heights[len(heights) / 2]; !body.grounded && abs(middle - body.ground) > .1 * body.profile.height {
			take.ground = middle
		}
	}
	if found.ground != {} && len(moves) > 0 {
		for axis in 0 ..< 3 {
			line := make([]f32, len(moves), context.temp_allocator)
			for m, i in moves {
				line[i] = m[axis]
			}
			slice.sort(line)
			take.belt[axis] = line[len(line) / 2]
		}
	}
}

// Whether a clip that does not say so comes round to where it began: its last
// pose no further from its first than two frames' move, and it is not one move
// out of a stance and back.
anim_comes_round :: proc(body: Anim_Body, clip: Clip) -> bool {
	if clip.frames < 8 {
		return false
	}
	n := clip.bone_count
	gap, step: f32
	for i in 0 ..< min(n, len(body.skeleton.bones)) {
		last := (clip.frames - 1) * n + i
		gap = max(gap, rotation_degrees(clip.rotations[i], clip.rotations[last]))
		step = max(step, rotation_degrees(clip.rotations[i], clip.rotations[n + i]), rotation_degrees(clip.rotations[last], clip.rotations[last - n]))
	}
	return gap <= max(2 * step, .5) && step > .05 && !clip_plays_once(clip)
}

// Turns a length of the skeleton into millimetres.
anim_mm :: proc(body: Anim_Body, length: f32) -> f32 {
	return length * body.meters * 1000
}

// The part of q that turns about a unit axis, in radians.
anim_turn_about :: proc(q: quaternion128, axis: [3]f32) -> f32 {
	along := linalg.dot([3]f32{imag(q), jmag(q), kmag(q)}, axis)
	turn := 2 * math.atan2(along, real(q))
	return turn > math.PI ? turn - 2 * math.PI : turn < -math.PI ? turn + 2 * math.PI : turn
}
