package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../formats/model"
import "../formats/vmdl"

// Sway's chains: measuring them, making and reshaping them by hand, reading
// the ones a model already has and writing them as ModelDoc's nodes.

// Where each bone is at rest, in model space.
@(private)
sway_rest_positions :: proc(skeleton: Skeleton) -> [][3]f32 {
	n := len(skeleton.bones)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	position := make([][3]f32, n, context.temp_allocator)
	for w, i in world {
		position[i] = w.translation
	}
	return position
}

// A chain's length: along its bones, then its last stretch.
@(private)
sway_measure :: proc(chain: ^Sway_Chain, position: [][3]f32) {
	chain.length = chain.tip
	for b, k in chain.bones[1:] {
		chain.length += linalg.length(position[b] - position[chain.bones[k]])
	}
}

// How thick a strand is taken to be when no skin says: a quarter of a
// stretch of it.
@(private)
sway_default_radius :: proc(stretch: f32) -> f32 {
	return max(stretch * 0.25, 1e-3)
}

// Both the original name and the one s&box compiles it to. Build once
// rather than allocating every name again for each shape and joint.
@(private)
sway_bone_index :: proc(skeleton: Skeleton) -> map[string]int {
	names := make(map[string]int, len(skeleton.bones), context.temp_allocator)
	for b, i in skeleton.bones {
		name := strings.to_lower(b.name, context.temp_allocator)
		names[name] = i
		names[vmdl.bone_name(name, context.temp_allocator)] = i
	}
	return names
}

// What the skin says of each bone: whether it or a bone below it carries any,
// and, of the skin it carries most, how far that reaches and where its middle is.
@(private)
Sway_Skin :: struct {
	skinned:   bool,
	low, high: [3]f32,
	carries:   []bool,
	reach:     []f32,
	middle:    [][3]f32,
}

// The bone a vertex follows most, -1 for none.
@(private = "file")
sway_strongest :: proc(m: Mesh, v, bone_count: int) -> int {
	strongest, most := -1, f32(0)
	for joint, k in m.joints[v] {
		if j := int(joint); j < bone_count && m.weights[v][k] > max(most, 0.01) {
			strongest, most = j, m.weights[v][k]
		}
	}
	return strongest
}

@(private)
sway_skin :: proc(skeleton: Skeleton, meshes: []Mesh, position: [][3]f32) -> (skin: Sway_Skin) {
	n := len(skeleton.bones)
	skin.carries = make([]bool, n, context.temp_allocator)
	skin.reach = make([]f32, n, context.temp_allocator)
	skin.middle = make([][3]f32, n, context.temp_allocator)
	held := make([]f32, n, context.temp_allocator)
	skin.low, skin.high = position[0], position[0]
	for m in meshes {
		skin.skinned ||= len(m.joints) > 0
		for v in 0 ..< min(len(m.joints), len(m.weights), len(m.positions)) {
			for joint, k in m.joints[v] {
				if int(joint) < n && m.weights[v][k] > 0.01 {
					skin.carries[joint] = true
				}
			}
			if b := sway_strongest(m, v, n); b >= 0 {
				at := m.positions[v]
				skin.low, skin.high = linalg.min(skin.low, at), linalg.max(skin.high, at)
				skin.reach[b] = max(skin.reach[b], linalg.length(at - position[b]))
				skin.middle[b] += at
				held[b] += 1
			}
		}
	}
	for &c, i in skin.middle {
		c = held[i] > 0 ? c / held[i] : position[i]
	}
	for i := n - 1; i >= 0; i -= 1 {
		if p := skeleton.bones[i].parent; p >= 0 && skin.carries[i] {
			skin.carries[p] = true
		}
	}
	return
}

// A chain's last stretch: it points at the middle of the skin its last bone
// carries (else on the way the chain came), as far as that skin reaches.
@(private)
sway_set_tip :: proc(chain: ^Sway_Chain, skin: Sway_Skin, position: [][3]f32, up: [3]f32, height: f32) {
	end := chain.bones[len(chain.bones) - 1]
	middle := skin.middle[end] - position[end]
	way := middle
	if linalg.length(way) < height * 0.005 {
		way = position[end] - position[len(chain.bones) > 1 ? chain.bones[len(chain.bones) - 2] : chain.attach]
	}
	chain.tip_way = linalg.length(way) > 1e-6 ? linalg.normalize(way) : -up
	// Twice as far as the middle of that skin, and no further than it reaches.
	chain.tip = skin.reach[end] > 0 ? min(skin.reach[end], max(linalg.length(middle) * 2, height * 0.01)) : height * 0.03
}

// How thick each strand is: how far, on average, the skin a bone carries
// most lies from the bone's own stretch (unless thick is false: the model has
// said it already). And, for a flap, which way it opens.
@(private)
sway_fit :: proc(chains: []Sway_Chain, meshes: []Mesh, rig: Rig, height: f32, thick := true) {
	n := len(rig.position)
	owner := make([]int, n, context.temp_allocator)
	place := make([]int, n, context.temp_allocator)
	away := make([]f32, n, context.temp_allocator)
	held := make([]f32, n, context.temp_allocator)
	// How the skin of each chain spreads across it (the sums of a matrix).
	spread := make([]matrix[3, 3]f32, len(chains), context.temp_allocator)
	for &o in owner {
		o = -1
	}
	for c, ci in chains {
		for b, k in c.bones {
			owner[b], place[b] = ci, k
		}
	}
	for m in meshes {
		for v in 0 ..< min(len(m.joints), len(m.weights), len(m.positions)) {
			bone := sway_strongest(m, v, n)
			if bone < 0 || owner[bone] < 0 {
				continue
			}
			c := chains[owner[bone]]
			k := place[bone]
			a := rig.position[bone]
			b := k + 1 < len(c.bones) ? rig.position[c.bones[k + 1]] : a + c.tip_way * c.tip
			ab := b - a
			along := linalg.dot(ab, ab) > 0 ? clamp(linalg.dot(m.positions[v] - a, ab) / linalg.dot(ab, ab), 0, 1) : 0
			off := m.positions[v] - (a + ab * along)
			away[bone] += linalg.length(off)
			held[bone] += 1
			spread[owner[bone]] += linalg.outer_product(off, off)
		}
	}
	for &c, ci in chains {
		for b, k in c.bones {
			if thick {
				radius := held[b] > 0 ? away[b] / held[b] : sway_default_radius(c.length / f32(len(c.bones)))
				c.radii[k] = clamp(radius, height * 0.004, height * 0.05)
			}
		}
		// Only bodies that share a joint pass through each other. The two on
		// either side of a bone are no thicker than leaves its stretch between
		// them, or they push the chain crooked. Where that would leave them too
		// thin to hold a hinge straight, sway_body draws them back instead.
		for k in 1 ..< len(c.bones) - 1 {
			stretch := linalg.length(rig.position[c.bones[k + 1]] - rig.position[c.bones[k]])
			if sway_short(stretch, height) {
				continue
			}
			c.radii[k - 1], c.radii[k + 1] = min(c.radii[k - 1], stretch * 0.45), min(c.radii[k + 1], stretch * 0.45)
		}
		sway_face(&c, spread[ci], rig)
	}
}

// What a chain's body weighs beside the one before it; a longer chain's a little
// more, for its last to weigh this much of its first.
@(private = "file")
SWAY_LIGHTER :: 0.35
@(private = "file")
SWAY_LIGHTEST :: 0.0001

// The highest frequency a weld's spring is given: past it s&box's solver adds
// speed to a long chain, first in a ragdoll, and it never comes to rest.
@(private = "file")
SWAY_FIRMEST :: 70

// How tall a body is (metres) whose chains weigh what they would of water.
@(private = "file")
SWAY_PERSON :: 1.83

// The least a chain's body weighs (kilograms).
@(private = "file")
SWAY_LEAST_MASS :: 2e-6

// How many times what the chains weigh the tool's own bodies do together where
// they hang on no ragdoll. Eight skirt strips on one body fly apart at 2, and
// hold at 4.
@(private = "file")
SWAY_OUTWEIGHS :: 6

// What a body weighs that is there only for a chain to lie on (kilograms; 0
// would leave it its shape's weight).
@(private = "file")
SWAY_WEIGHTLESS :: 0.05

// Whether a stretch between two bones is too short to keep the bodies on
// either side of it apart by their thickness alone.
@(private = "file")
sway_short :: proc(stretch, height: f32) -> bool {
	return stretch * 0.45 < height * 0.004
}

// The body of a chain's bone at place k: from one end to the other in the
// model, from the bone to the next or to the end of what the last one carries.
// Beside a stretch of no length to speak of it starts or stops its own
// thickness short of it.
@(private)
sway_body :: proc(c: Sway_Chain, k: int, position: [][3]f32, height: f32) -> (from, to: [3]f32) {
	from = position[c.bones[k]]
	last := k + 1 == len(c.bones)
	to = last ? from + c.tip_way * c.tip : position[c.bones[k + 1]]
	length := linalg.length(to - from)
	if length < 1e-6 {
		return
	}
	back := (to - from) / length * min(c.radii[k], length * 0.4)
	if k >= 2 && sway_short(linalg.length(position[c.bones[k]] - position[c.bones[k - 1]]), height) {
		from += back
	}
	if k + 2 < len(c.bones) && sway_short(linalg.length(position[c.bones[k + 2]] - position[c.bones[k + 1]]), height) {
		to -= back
	}
	return
}

// How much stronger than one bone alone needs it each swayed bone's spring is
// to be. s&box gives a weld's spring the strength that swings the one body it
// holds about its own middle; a chain's first bone carries all the others, on a
// long arm. The square root of what hangs from the bone (as it turns about the
// bone) over that body's own share: times the frequency and the damping, and the
// chain swings as often as they say. 1 for a bone no chain sways.
//
// mass is what each body is to weigh (kilograms): SWAY_LIGHTER of the one before
// it. Bodies alike would have a chain's first spring outdo its last a hundred
// times over, more than the solver can hold; this way a chain of twelve is as
// steady as one of three. A loose chain's bodies weigh alike, for it to swing as
// one. No spring is set above SWAY_FIRMEST (scale is what brings a chain's down
// to it): one stronger throws the chain about, and none could be seen to give.
@(private)
sway_strength :: proc(chains: []Sway_Chain, skeleton: Skeleton, position: [][3]f32, height: f32) -> (strength, mass, scale: []f32) {
	n := len(skeleton.bones)
	strength = make([]f32, n, context.temp_allocator)
	mass = make([]f32, n, context.temp_allocator)
	scale = make([]f32, len(chains), context.temp_allocator)
	turn := make([]f32, n, context.temp_allocator)
	carried := make([]f32, n, context.temp_allocator)
	middle := make([][3]f32, n, context.temp_allocator)
	for c in chains {
		if !c.settings.on || c.attach < 0 {
			continue
		}
		for b, k in c.bones {
			// A capsule of one density: a cylinder and the ball of its two ends.
			from, to := sway_body(c, k, position, height)
			l, r := linalg.length(to - from), max(c.radii[k], 1e-4)
			tube, ball := r * r * l, r * r * r * 4 / 3
			mass[b] = tube + ball
			turn[b] = (tube * (l * l / 12 + r * r / 4) + ball * (r * r * 2 / 5 + l * l / 4 + l * r * 3 / 8)) / mass[b]
			middle[b] = (from + to) / 2
		}
	}
	// A chain hung from the body weighs what its bodies would of water, on a
	// body as tall as a person; one hung from another goes on where that is.
	for c in chains {
		if !c.settings.on || c.attach < 0 {
			continue
		}
		lighter: f32 = c.hold.loose ? 1 : max(SWAY_LIGHTER, math.pow(SWAY_LIGHTEST, 1 / f32(max(len(c.bones) - 1, 1))))
		whole, shares, share := f32(0), f32(0), f32(1)
		for b in c.bones {
			whole += mass[b]
			shares += share
			share *= lighter
		}
		share = 1
		for b in c.bones {
			mass[b] = whole * math.PI / (height * height * height) * 6100 * share / shares
			share *= lighter
		}
	}
	above :: proc(skeleton: Skeleton, mass: []f32, bone: int) -> int {
		p := skeleton.bones[bone].parent
		for p >= 0 && mass[p] == 0 {
			p = skeleton.bones[p].parent
		}
		return p
	}
	for b in 0 ..< n {
		if mass[b] == 0 {
			continue
		}
		if p := above(skeleton, mass, b); p >= 0 {
			mass[b] = min(mass[b], mass[p])
		}
		turn[b] *= mass[b]
		for at := b; at >= 0; at = above(skeleton, mass, at) {
			arm := middle[b] - position[at]
			carried[at] += turn[b] + mass[b] * linalg.dot(arm, arm)
		}
	}
	for b in 0 ..< n {
		strength[b] = 1
		if mass[b] > 0 {
			own := turn[b]
			if p := above(skeleton, mass, b); p >= 0 {
				own = own * turn[p] / (own + turn[p])
			}
			strength[b] = math.sqrt(carried[b] / own)
		}
	}
	// Each bone now swings as often as the setting on the one before it. As
	// their bends add up the whole chain swings slower: how much slower is its
	// lowest mode, found by bending it under its own swing a few times over.
	Bend :: struct {
		off, turned: f32,
	}
	for c in chains {
		count := len(c.bones)
		if !c.settings.on || c.attach < 0 || count < 2 {
			continue
		}
		bend := make([]Bend, count, context.temp_allocator)
		next := make([]Bend, count, context.temp_allocator)
		for b, k in c.bones {
			bend[k] = {linalg.length(middle[b] - position[c.bones[0]]), 1}
		}
		pace: f32 = 1
		for _ in 0 ..< 4 {
			slice.zero(next)
			for hinge, i in c.bones {
				load: f32
				for b, k in c.bones[i:] {
					load += mass[b] * bend[i + k].off * linalg.length(middle[b] - position[hinge]) + turn[b] * bend[i + k].turned
				}
				taper := sway_taper(i, count)
				angle := load / (carried[hinge] * taper * taper)
				for b, k in c.bones[i:] {
					next[i + k].off += angle * linalg.length(middle[b] - position[hinge])
					next[i + k].turned += angle
				}
			}
			given, taken, most: f32
			for b, k in c.bones {
				given += mass[b] * bend[k].off * next[k].off + turn[b] * bend[k].turned * next[k].turned
				taken += mass[b] * next[k].off * next[k].off + turn[b] * next[k].turned * next[k].turned
				most = max(most, next[k].turned)
			}
			pace = math.sqrt(given / taken)
			for &b, k in bend {
				b = {next[k].off / most, next[k].turned / most}
			}
		}
		for b in c.bones {
			strength[b] /= pace
		}
	}
	for c, ci in chains {
		firmest: f32
		for b, k in c.bones {
			firmest = max(firmest, c.settings.stiffness * strength[b] * sway_taper(k, len(c.bones)))
		}
		scale[ci] = firmest > SWAY_FIRMEST ? SWAY_FIRMEST / firmest : 1
	}
	return
}

// The most swings a second a chain can be given, where that is fewer than its
// stiffness asks for; 0 where it is not.
sway_most_swings :: proc(chains: []Sway_Chain, skeleton: Skeleton, height: f32, allocator := context.allocator) -> []f32 {
	_, _, scale := sway_strength(chains, skeleton, sway_rest_positions(skeleton), height)
	most := make([]f32, len(chains), allocator)
	for c, i in chains {
		if c.settings.on && !c.hold.loose && c.hold.joint != .Prismatic && scale[i] < 1 {
			most[i] = c.settings.stiffness * scale[i]
		}
	}
	return most
}

// How near a point is to the line between two others.
@(private = "file")
sway_off_line :: proc(p, a, b: [3]f32) -> f32 {
	ab := b - a
	l2 := linalg.dot(ab, ab)
	return linalg.length(p - (a + ab * (l2 > 0 ? clamp(linalg.dot(p - a, ab) / l2, 0, 1) : 0)))
}

// How near two stretches come to each other: exact where an end of one is the
// nearest, near enough where they cross.
@(private = "file")
sway_apart :: proc(a, b, c, d: [3]f32) -> (near: f32) {
	near = max(f32)
	for i in 0 ..= 8 {
		u := f32(i) / 8
		near = min(near, sway_off_line(a + (b - a) * u, c, d), sway_off_line(c + (d - c) * u, a, b))
	}
	return
}

// How far from the bone it is fastened to a chain's end may lie, of the body's
// height.
@(private = "file")
SWAY_END_REACH :: 0.15

// Fastens a chain's far end to a bone as well, bone -1 to let it go again. Says
// why where it cannot be: the end stays as it was then.
sway_fasten :: proc(chain: ^Sway_Chain, skeleton: Skeleton, bone: int, height, unit_meters: f32) -> string {
	if bone < 0 {
		chain.end = {}
		return ""
	}
	name := skeleton.bones[bone].name
	for at := bone; at >= 0; at = skeleton.bones[at].parent {
		if at == chain.bones[0] {
			return fmt.tprintf("%s is part of the chain or hangs from it. Choose a bone of the body.", name)
		}
	}
	if bone == chain.attach && len(chain.bones) < 3 {
		return fmt.tprintf("%s hangs from %s already, and is too short to be fastened there at both ends.", chain.name, name)
	}
	// The end is held where it is at rest: the bone, or a stretch from it to
	// a bone below, has to pass near there.
	position := sway_rest_positions(skeleton)
	last := chain.bones[len(chain.bones) - 1]
	end := position[last] + chain.tip_way * chain.tip
	near := linalg.length(end - position[bone])
	for b, i in skeleton.bones {
		if b.parent == bone && i != chain.bones[0] {
			near = min(near, sway_off_line(end, position[bone], position[i]))
		}
	}
	if near > height * SWAY_END_REACH {
		return fmt.tprintf("The end of %s is %.0f cm from %s, too far to fasten there. Move the end of the chain to it in the model first.", chain.name, near * unit_meters * 100, name)
	}
	chain.end = {bone, name}
	return ""
}

// The bone a chain's far end is held to; "" for none, as with a chain nothing
// holds.
sway_end_name :: proc(c: Sway_Chain) -> string {
	return c.hold.joint != .Null ? c.end.name : ""
}

// A stretch of the body for loose chains to lie on: a leg bone for flaps and
// skirts, or one side of a torso bone for what hangs on the back or chest.
Sway_Part :: struct {
	bone:     int,
	from, to: [3]f32,
	radius:   f32,
	torso:    bool,
}

// The body's thighs, shins and torso, by the mapping or by their own names. A
// leg's thickness is the s&box Human's for one this long, as a skirt's own skin
// says nothing of the leg in it. No bone of a chain is one of them.
sway_parts :: proc(skeleton: Skeleton, meshes: []Mesh, chains: []Sway_Chain, mapping: Bone_Mapping, allocator := context.allocator) -> []Sway_Part {
	rig := analyze(skeleton, context.temp_allocator)
	parts := make([dynamic]Sway_Part, 0, 16, allocator)
	loose := make([]bool, len(skeleton.bones), context.temp_allocator)
	for c in chains {
		for b in c.bones {
			loose[b] = true
		}
	}
	// A shin hangs below its thigh, and a foot below its shin.
	below :: proc(skeleton: Skeleton, bone, above: int) -> bool {
		at := skeleton.bones[bone].parent
		for at >= 0 && at != above {
			at = skeleton.bones[at].parent
		}
		return at >= 0
	}
	kinds := [3]Role_Kind{.Thigh, .Calf, .Foot}
	for roles, side in ([2][3]Role{{.Thigh_L, .Calf_L, .Foot_L}, {.Thigh_R, .Calf_R, .Foot_R}}) {
		bones := [3]int{-1, -1, -1}
		for role, k in roles {
			if k > 0 && bones[k - 1] < 0 {
				break
			}
			if b := mapping.bones[role]; b >= 0 && !loose[b] && (k == 0 || below(skeleton, b, bones[k - 1])) {
				bones[k] = b
				continue
			}
			for name, i in rig.names {
				if !name.helper && !loose[i] && name.kind == kinds[k] && name.side == (side == 0 ? Side.Left : .Right) && (k == 0 || below(skeleton, i, bones[k - 1])) {
					bones[k] = i
					break
				}
			}
		}
		for share, k in ([2]f32{0.215, 0.145}) {
			if bones[k] >= 0 && bones[k + 1] >= 0 {
				from, to := rig.position[bones[k]], rig.position[bones[k + 1]]
				// From a bit below the joint.
				append(&parts, Sway_Part{bones[k], from + (to - from) * 0.2, to, linalg.length(to - from) * share, false})
			}
		}
	}
	sway_torso(&parts, rig, meshes, mapping)
	return parts[:]
}

// How thick the s&box Human's torso is at a place between its hips (0) and its
// neck (1), and how far before its bones its middle is, of the way between the
// two; and how far from the middle its two sides are.
@(private = "file")
SWAY_TORSO := [4][3]f32{{0, 0.238, -0.018}, {0.26, 0.205, 0.006}, {0.5, 0.22, -0.006}, {0.75, 0.234, -0.013}}
@(private = "file")
SWAY_TORSO_SIDE :: 0.12

// The torso, from the hips up to the neck: two capsules side by side on each
// bone, as it is wider than it is deep. They are as thick as the skin the model
// has there, or as the Human's where it has none (clothing).
@(private = "file")
sway_torso :: proc(parts: ^[dynamic]Sway_Part, rig: Rig, meshes: []Mesh, mapping: Bone_Mapping) {
	hips, neck, head := mapping.bones[.Hips], mapping.bones[.Neck], mapping.bones[.Head]
	for name, i in rig.names {
		if name.helper {
			continue
		}
		#partial switch name.kind {
		case .Hips:
			hips = hips < 0 ? i : hips
		case .Neck:
			neck = neck < 0 ? i : neck
		case .Head:
			head = head < 0 ? i : head
		}
	}
	top := neck >= 0 ? neck : head
	if top < 0 {
		return
	}
	line := make([dynamic]int, 0, 8, context.temp_allocator)
	for at := rig.skeleton.bones[top].parent; at >= 0; at = rig.skeleton.bones[at].parent {
		inject_at(&line, 0, at)
	}
	first, found_hips := slice.linear_search(line[:], hips)
	if !found_hips {
		// The hips stand beside the spine: it starts with its own first bone.
		for first = 0; first < len(line) && line[first] != mapping.bones[.Spine_1] && rig.names[line[first]].kind != .Spine; {
			first += 1
		}
	}
	spine := line[first:]
	if len(spine) < 2 {
		return
	}
	base := rig.position[spine[0]]
	crown := rig.position[top]
	if neck < 0 {
		// Where the Human's neck is on the way to its head.
		crown = base + (crown - base) * 0.86
	}
	length := linalg.length(crown - base)
	if length <= 0 {
		return
	}
	along := (crown - base) / length
	left := linalg.normalize(rig.left - along * linalg.dot(rig.left, along))
	front := linalg.cross(left, along)

	// What the model's own skin says of each bone: how far it lies behind and
	// in front of the bones beside the middle, and how far out it reaches.
	Depth :: struct {
		sum:   [2]f32,
		count: [2]int,
		wide:  f32,
	}
	depths := make([]Depth, len(spine), context.temp_allocator)
	for m in meshes {
		for v in 0 ..< min(len(m.joints), len(m.weights), len(m.positions)) {
			k, found := slice.linear_search(spine, sway_strongest(m, v, len(rig.position)))
			if !found {
				continue
			}
			off := m.positions[v] - rig.position[spine[k]]
			next := k + 1 < len(spine) ? rig.position[spine[k + 1]] : crown
			way := next - rig.position[spine[k]]
			share := linalg.dot(off, along) / max(linalg.dot(way, along), length * 0.01)
			if k == len(spine) - 1 && share > 0.5 {
				// The shoulders slope to the neck there.
				continue
			}
			off -= way * share
			aside := abs(linalg.dot(off, left)) / length
			depths[k].wide = max(depths[k].wide, aside)
			if aside > 0.03 && aside < SWAY_TORSO_SIDE {
				deep := linalg.dot(off, front)
				depths[k].sum[int(deep > 0)] += abs(deep)
				depths[k].count[int(deep > 0)] += 1
			}
		}
	}
	for bone, k in spine {
		from, to := rig.position[bone], k + 1 < len(spine) ? rig.position[spine[k + 1]] : crown
		place := linalg.dot((from + to) / 2 - base, along) / length
		human := SWAY_TORSO[0]
		for step in 1 ..< len(SWAY_TORSO) {
			a, b := SWAY_TORSO[step - 1], SWAY_TORSO[step]
			if place > a.x {
				human = linalg.lerp(a, b, min((place - a.x) / (b.x - a.x), 1))
			}
		}
		radius, middle, side := human.y * length, human.z * length, SWAY_TORSO_SIDE * length
		d := depths[k]
		own := min(d.count[0], d.count[1]) >= 8
		if own {
			behind, before := d.sum[0] / f32(d.count[0]), d.sum[1] / f32(d.count[1])
			thick := (behind + before) / 2
			// Straps and pouches are no torso.
			own = thick > radius * 0.5 && thick < radius * 2
			if own {
				radius, middle = thick, (before - behind) / 2
				side = clamp(d.wide * length - radius, 0, side)
			}
		}
		if !own && linalg.dot(along, rig.up) < 0.7 {
			// The Human's says nothing of an animal's.
			continue
		}
		if k == 0 {
			from -= along * length * 0.08
		}
		if k == len(spine) - 1 {
			// It ends at the shoulders, below the neck.
			way := to - from
			to = from + way * max(1 - radius / max(linalg.length(way), 1e-6), 0)
		}
		for out in ([2]f32{side, -side}) {
			off := front * middle + left * out
			append(parts, Sway_Part{bone, from + off, to + off, radius, true})
			if side == 0 {
				break
			}
		}
	}
}

// Whether a part of the body is there for a chain to lie on. hips is the
// lowest bone of the torso.
@(private = "file")
sway_lies_on :: proc(c: Sway_Chain, part: Sway_Part, parts: []Sway_Part, skeleton: Skeleton, hips: int) -> bool {
	if !part.torso {
		// One that hangs from the leg itself swings clear of it.
		for at := c.attach; at >= 0; at = skeleton.bones[at].parent {
			if at == part.bone {
				return false
			}
		}
		return c.preset == .Flap || c.preset == .Skirt
	}
	if c.preset == .Flap {
		// One on the hips lies on the legs, one on the head on neither.
		for p in parts {
			if p.torso && p.bone == c.attach && c.attach != hips {
				return true
			}
		}
		return false
	}
	return c.preset == .Wire || c.preset == .Ribbon || c.preset == .Charm || c.preset == .Hair
}

// Whether a chain's bone at place k is jointed to a bone's body: the two do not
// collide then.
sway_shares_joint :: proc(c: Sway_Chain, k, bone: int) -> bool {
	return k == 0 && c.attach == bone || k == len(c.bones) - 1 && sway_end_name(c) != "" && c.end.bone == bone
}

// The parts of the body that chains lie on, as thick as their bodies are.
sway_rests :: proc(parts: []Sway_Part, chains: []Sway_Chain, skeleton: Skeleton, height: f32, allocator := context.allocator) -> []Sway_Part {
	position := sway_rest_positions(skeleton)
	out := make([dynamic]Sway_Part, allocator)
	for part in parts {
		if radius := sway_part_radius(part, parts, chains, skeleton, position, height); radius > 0 {
			thick := part
			thick.radius = radius
			append(&out, thick)
		}
	}
	return out[:]
}

// How thick a part's body is: so that chains lie on the skin, less a flat
// chain's own thickness; 0 where none that is to lie there comes near, or where
// one would start out inside it.
@(private = "file")
sway_part_radius :: proc(part: Sway_Part, parts: []Sway_Part, chains: []Sway_Chain, skeleton: Skeleton, position: [][3]f32, height: f32) -> f32 {
	hips := -1
	for p in parts {
		if p.torso {
			hips = p.bone
			break
		}
	}
	near_one, thick, free := false, f32(0), max(f32)
	for c in chains {
		if !c.settings.on || c.attach < 0 {
			continue
		}
		lies := sway_lies_on(c, part, parts, skeleton, hips)
		for _, k in c.bones {
			if sway_shares_joint(c, k, part.bone) {
				continue
			}
			a, b := sway_body(c, k, position, height)
			if near := sway_apart(a, b, part.from, part.to); near < part.radius * 2.5 {
				free = min(free, near - c.radii[k])
				near_one ||= lies
				if lies && (c.preset == .Flap || c.preset == .Skirt || c.preset == .Ribbon) {
					thick = max(thick, c.radii[k])
				}
			}
		}
	}
	if !near_one {
		return 0
	}
	radius := min(part.radius - thick * 0.6 + (part.torso ? 0 : height * 0.012), free * 0.95)
	if least := part.radius * 0.25; radius < least {
		radius = free > least ? least : 0
	}
	return radius
}

// Which way a chain opens if it is a flap: across its width where its skin is
// wide and thin, and away from the bone it hangs from.
@(private = "file")
sway_face :: proc(c: ^Sway_Chain, spread: matrix[3, 3]f32, rig: Rig) {
	along := sway_along(c^, rig.position)
	from := c.attach >= 0 ? rig.position[c.bones[0]] - rig.position[c.attach] : [3]f32{}
	from -= along * linalg.dot(from, along)
	out := from
	u := linalg.normalize(linalg.orthogonal(along))
	v := linalg.cross(along, u)
	uu, uv, vv := linalg.dot(u, spread * u), linalg.dot(u, spread * v), linalg.dot(v, spread * v)
	half := math.sqrt((uu - vv) * (uu - vv) / 4 + uv * uv)
	// Its width is more than twice its thickness.
	if wide, thin := (uu + vv) / 2 + half, (uu + vv) / 2 - half; wide > 4 * max(thin, 0) && wide > 0 {
		turn := 0.5 * math.atan2(2 * uv, uu - vv)
		out = linalg.cross(along, u * math.cos(turn) + v * math.sin(turn))
	}
	c.out, c.face, c.side = {}, .Side, 0
	wide_way := linalg.length(out) > 1e-6 ? linalg.normalize(out) : {}
	best: f32
	for axis in ([2]Sway_Axis{.Side, .Front}) {
		_, direction := sway_way(rig, along, axis)
		if near := linalg.dot(out, direction); abs(near) > best {
			best, c.face = abs(near), axis
			// Which of the two ways is out: none where the bone it hangs
			// from lies in the flap's own plane.
			lies := linalg.dot(from, out) * near
			c.side = abs(lies) < 0.1 * linalg.length(from) * linalg.length(out) * abs(near) ? 0 : lies > 0 ? 1 : -1
		}
	}
	if out == from {
		return
	}
	// A flap that faces between the body's own ways has a hinge of its own.
	c.out = linalg.dot(from, wide_way) < 0 ? -wide_way : wide_way
	line := linalg.cross(along, c.out)
	for axis in ([2]Sway_Axis{.Side, .Front}) {
		if abs(linalg.dot(line, sway_joint_line(rig, {joint = .Revolute, axis = axis}, along, along))) >= SWAY_NEAR_AXIS {
			return
		}
	}
	c.face, c.side = .Width, abs(c.side)
}

// A chain made by hand: bone and the bones in a line below it, up to a fork
// or a bone a chain already has. A root has no anchor. Never include
// controls in the physics chain, even on a hand-picked branch.
sway_chain_from :: proc(skeleton: Skeleton, meshes: []Mesh, chains: []Sway_Chain, bone: int, height: f32, allocator := context.allocator) -> (chain: Sway_Chain, ok: bool) {
	context.allocator = allocator
	n := len(skeleton.bones)
	if bone < 0 || bone >= n || skeleton.bones[bone].parent < 0 || sway_is_helper(skeleton.bones[bone].name) {
		return
	}
	taken := make([]bool, n, context.temp_allocator)
	for c in chains {
		for b in c.bones {
			taken[b] = true
		}
	}
	if taken[bone] {
		return
	}
	position := sway_rest_positions(skeleton)
	next := make([]int, n, context.temp_allocator)
	for b, i in skeleton.bones {
		next[i] = -1
		if p := b.parent; p >= bone && !sway_is_helper(b.name) {
			next[p] = next[p] == -1 && !taken[i] ? i : -2
		}
	}
	bones := make([dynamic]int)
	for at := bone; at >= 0; at = next[at] {
		append(&bones, at)
	}
	chain = {
		name   = skeleton.bones[bone].name,
		bones  = bones[:],
		attach = skeleton.bones[bone].parent,
		edited = true,
		reason = "added by hand",
	}
	rig := analyze(skeleton, context.temp_allocator)
	skin := sway_skin(skeleton, meshes, position)
	chain.radii = make([]f32, len(bones))
	if skin.carries[bones[len(bones) - 1]] {
		sway_set_tip(&chain, skin, position, rig.up, height)
	} else {
		// Without skin it runs on the way the chain came, as long as the bone
		// before it (its own bone, for a lone one).
		end := bones[len(bones) - 1]
		way := position[end] - position[len(bones) > 1 ? bones[len(bones) - 2] : chain.attach]
		chain.tip = linalg.length(way)
		if chain.tip < 1e-4 {
			chain.tip, way = 1, {0, 0, -1}
		}
		chain.tip_way = linalg.normalize(way)
	}
	sway_measure(&chain, position)
	sway_fit(slice.from_ptr(&chain, 1), meshes, rig, height)
	return chain, true
}

// Cuts a chain in two before its bone at `at` (1 or more); the new chain
// follows it and starts with the same settings.
sway_split :: proc(chains: ^[dynamic]Sway_Chain, skeleton: Skeleton, index, at: int) -> bool {
	if index < 0 || index >= len(chains) || at < 1 || at >= len(chains[index].bones) {
		return false
	}
	position := sway_rest_positions(skeleton)
	whole := chains[index]
	head, rest := whole, whole
	head.bones, rest.bones = whole.bones[:at], whole.bones[at:]
	head.radii, rest.radii = whole.radii[:at], whole.radii[at:]
	rest.name = skeleton.bones[rest.bones[0]].name
	rest.label = ""
	rest.attach = whole.bones[at - 1]
	// The first part ends where the second starts; the second keeps the tip.
	gap := position[whole.bones[at]] - position[whole.bones[at - 1]]
	head.tip = linalg.length(gap)
	if head.tip > 1e-6 {
		head.tip_way = gap / head.tip
	}
	sway_measure(&head, position)
	sway_measure(&rest, position)
	head.edited, rest.edited = true, true
	head.end = {}
	if sway_same_hold(whole.hold, sway_preset_hold(whole, whole.preset)) {
		head.hold, rest.hold = sway_preset_hold(head, head.preset), sway_preset_hold(rest, rest.preset)
	}
	chains[index] = head
	inject_at(chains, index + 1, rest)
	return true
}

// The chain that continues this one: the one whose first bone hangs from this
// one's last; -1 for none.
sway_continuation :: proc(chains: []Sway_Chain, skeleton: Skeleton, index: int) -> int {
	if index < 0 || index >= len(chains) {
		return -1
	}
	end := chains[index].bones[len(chains[index].bones) - 1]
	for c, other in chains {
		if other != index && skeleton.bones[c.bones[0]].parent == end {
			return other
		}
	}
	return -1
}

// Joins a chain to the one that continues it. The joined chain keeps this
// one's settings.
sway_merge :: proc(chains: ^[dynamic]Sway_Chain, skeleton: Skeleton, index: int, allocator := context.allocator) -> bool {
	other := sway_continuation(chains[:], skeleton, index)
	if other < 0 {
		return false
	}
	head, tail := chains[index], chains[other]
	bones := make([]int, len(head.bones) + len(tail.bones), allocator)
	copy(bones, head.bones)
	copy(bones[len(head.bones):], tail.bones)
	radii := make([]f32, len(bones), allocator)
	copy(radii, head.radii)
	copy(radii[len(head.radii):], tail.radii)
	joined := &chains[index]
	own := sway_same_hold(joined.hold, sway_preset_hold(joined^, joined.preset))
	joined.bones, joined.radii = bones, radii
	joined.tip, joined.tip_way = tail.tip, tail.tip_way
	joined.end = tail.end
	sway_measure(joined, sway_rest_positions(skeleton))
	joined.edited = true
	if own {
		joined.hold = sway_preset_hold(joined^, joined.preset)
	}
	ordered_remove(chains, other)
	return true
}

// Detection's chains again, keeping those set by hand: a fresh chain sharing
// a bone with one of them gives way. The skeleton is the one the kept ones
// were made of, or that model's read again.
sway_redetect :: proc(kept: []Sway_Chain, fresh: [dynamic]Sway_Chain, skeleton: Skeleton) -> [dynamic]Sway_Chain {
	out := fresh
	taken := make([]bool, len(skeleton.bones), context.temp_allocator)
	any := false
	for c in kept {
		if c.edited {
			any = true
			for b in c.bones {
				taken[b] = true
			}
		}
	}
	if !any {
		return out
	}
	for i := len(out) - 1; i >= 0; i -= 1 {
		for b in out[i].bones {
			if taken[b] {
				ordered_remove(&out, i)
				break
			}
		}
	}
	for c in kept {
		if c.edited {
			append(&out, c)
			// The names are the skeleton's own.
			k := &out[len(out) - 1]
			k.name = skeleton.bones[k.bones[0]].name
			if k.end.name != "" {
				k.end.name = skeleton.bones[k.end.bone].name
			}
		}
	}
	return out
}

// Whether two skeletons have the same bones in the same places.
same_bones :: proc(a, b: Skeleton) -> bool {
	if len(a.bones) != len(b.bones) {
		return false
	}
	for bone, i in a.bones {
		if bone.name != b.bones[i].name || bone.parent != b.bones[i].parent {
			return false
		}
	}
	return true
}

@(private)
sway_close :: proc(a, b: f32) -> bool {
	return abs(a - b) <= 0.01 * max(abs(a), abs(b), 1)
}

@(private)
sway_same :: proc(a, b: Sway_Settings) -> bool {
	return a.on == b.on && sway_close(a.stiffness, b.stiffness) && sway_close(a.damping, b.damping)
}

@(private)
sway_same_hold :: proc(a, b: Sway_Hold) -> bool {
	return a.joint == b.joint && a.loose == b.loose && a.axis == b.axis &&
	       sway_close(a.swing, b.swing) && sway_close(a.twist, b.twist) && sway_close(a.low, b.low) && sway_close(a.high, b.high) && linalg.length(a.way - b.way) < 0.05
}

// What was typed, out of what a model's six decimals make of it.
@(private = "file")
sway_rounded :: proc(v: f32) -> f32 {
	return math.round(v * 1000) / 1000
}

// Whether an older Toolgun wrote a chain: its welds hold the bones by a spring
// that never lets them rest, and swing them slower than they say.
@(private = "file")
sway_older :: proc(g: vmdl.Sway_Group) -> bool {
	for j in g.joints {
		if j.class == .Weld && j.linear_frequency > 1000 {
			return true
		}
	}
	return false
}

// Whether a chain's strongest spring is the strongest there is, as it is where
// more was asked for.
@(private = "file")
sway_at_firmest :: proc(g: vmdl.Sway_Group) -> bool {
	most: f32
	for j in g.joints {
		most = max(most, j.angular_frequency)
	}
	return sway_close(most, SWAY_FIRMEST)
}

// Whether an older Toolgun wrote any of a model's sway.
sway_outdated :: proc(sway: vmdl.Sway) -> bool {
	for g in sway.groups {
		if sway_older(g) {
			return true
		}
	}
	return false
}

// How much softer the bone at place of count is than the chain's first.
@(private)
sway_taper :: proc(place, count: int) -> f32 {
	return count > 1 ? 1 - SWAY_TAPER * f32(place) / f32(count - 1) : 1
}

// Cuts a chain so that its bone at `place` is a chain of its own, and says
// where that chain is in the list: what a single bone is switched off by.
sway_isolate :: proc(chains: ^[dynamic]Sway_Chain, skeleton: Skeleton, index, place: int) -> int {
	if index < 0 || index >= len(chains) || place < 0 || place >= len(chains[index].bones) {
		return -1
	}
	at := index
	if place > 0 && sway_split(chains, skeleton, index, place) {
		at = index + 1
	}
	if len(chains[at].bones) > 1 {
		sway_split(chains, skeleton, at, 1)
	}
	return at
}

// What a chain is called on screen: the user's name for it, else its bone's.
sway_title :: proc(c: Sway_Chain) -> string {
	return c.label != "" ? c.label : c.name
}

// The note of a chain's folder in the model: its title, and its colour when
// the user gave it one ("Left ear [#E0943A]").
sway_folder_name :: proc(c: Sway_Chain, allocator := context.allocator) -> string {
	if c.tinted {
		return fmt.aprintf("%s [#%02X%02X%02X]", sway_title(c), c.tint.r, c.tint.g, c.tint.b, allocator = allocator)
	}
	return strings.clone(sway_title(c), allocator)
}

// A folder's note taken apart again.
sway_folder_parse :: proc(name: string) -> (title: string, tint: [3]u8, tinted: bool) {
	title = name
	open := strings.last_index(name, " [#")
	if open < 0 || !strings.has_suffix(name, "]") || len(name) - open != 10 {
		return
	}
	value, ok := strconv.parse_u64_of_base(name[open + 3:len(name) - 1], 16)
	if !ok {
		return
	}
	return name[:open], {u8(value >> 16), u8(value >> 8), u8(value)}, true
}

// The model's own folders, not detection, determine the enabled chains.
// This preserves a hand-made chain even when it crosses a detection
// boundary (e.g. a whole wing joined to its tip). Only the gaps are off.
sway_apply_existing :: proc(chains: ^[dynamic]Sway_Chain, sway: vmdl.Sway, skeleton: Skeleton, meshes: []Mesh, height, node_scale: f32, allocator := context.allocator) {
	context.allocator = allocator
	n := len(skeleton.bones)
	scale := node_scale > 0 ? node_scale : 1
	names := sway_bone_index(skeleton)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	position := make([][3]f32, n, context.temp_allocator)
	for w, i in world {
		position[i] = w.translation
	}
	rig := analyze(skeleton, context.temp_allocator)
	covered := make([]bool, n, context.temp_allocator)
	radius := make([]f32, n, context.temp_allocator)
	tip := make([][3]f32, n, context.temp_allocator)
	// The bones some joint holds, whichever folder it is in.
	jointed := make(map[string]bool, context.temp_allocator)
	for g in sway.groups {
		for j in g.joints {
			jointed[strings.to_lower(j.child, context.temp_allocator)] = true
		}
	}
	out := make([dynamic]Sway_Chain, 0, len(sway.groups))
	stated := make([dynamic]f32, 0, len(sway.groups), context.temp_allocator)
	springs_of := make([dynamic]bool, 0, len(sway.groups), context.temp_allocator)
	older := make([dynamic]bool, 0, len(sway.groups), context.temp_allocator)
	presets := make([dynamic]string, 0, len(sway.groups), context.temp_allocator)
	for group in sway.groups {
		g := group
		for s in g.shapes {
			if i, ok := names[strings.to_lower(s.bone, context.temp_allocator)]; ok {
				radius[i] = s.radius * scale
				tip[i] = model.rotate(world[i].rotation, s.point1 * scale)
			}
		}
		bones := make([dynamic]int, 0, len(g.shapes))
		c := Sway_Chain{edited = true, reason = "the model's loose-bone folder"}
		// A joint that holds a bone to another than the one it hangs from
		// fastens the chain's end there.
		for j, at in g.joints {
			i, known := names[strings.to_lower(j.child, context.temp_allocator)]
			to, held := names[strings.to_lower(j.parent, context.temp_allocator)]
			if known && held && j.class == .Spherical && skeleton.bones[i].parent != to {
				c.end = {to, skeleton.bones[to].name}
				rest := make([dynamic]vmdl.Physics_Joint, 0, len(g.joints), context.temp_allocator)
				append(&rest, ..g.joints[:at])
				append(&rest, ..g.joints[at + 1:])
				g.joints = rest[:]
				break
			}
		}
		// Bodies no joint holds are a chain set to Null. A bone's own joints
		// stand together: the one that limits it, then its weld.
		first := g.joints
		take :: proc(c: ^Sway_Chain, bones: ^[dynamic]int, covered: []bool, skeleton: Skeleton, i: int) {
			if len(bones) == 0 {
				c.name = skeleton.bones[i].name
				c.attach = skeleton.bones[i].parent
			}
			covered[i] = true
			append(bones, i)
		}
		held := false
		for s in g.shapes {
			held ||= strings.to_lower(s.bone, context.temp_allocator) in jointed
		}
		if len(g.joints) == 0 && !held {
			c.hold = SWAY_HOLDS[.Null]
			for s in g.shapes {
				if i, ok := names[strings.to_lower(s.bone, context.temp_allocator)]; ok && !covered[i] && skeleton.bones[i].parent >= 0 {
					take(&c, &bones, covered, skeleton, i)
				}
			}
		}
		for j, at in g.joints {
			i, ok := names[strings.to_lower(j.child, context.temp_allocator)]
			if !ok || j.class == .Weld && !j.soft || covered[i] || skeleton.bones[i].parent < 0 {
				continue
			}
			if len(bones) == 0 {
				end := at + 1
				for end < len(g.joints) && g.joints[end].child == j.child {
					end += 1
				}
				first = g.joints[at:end]
			}
			take(&c, &bones, covered, skeleton, i)
		}
		if len(bones) == 0 {
			continue
		}
		c.bones = bones[:]
		end := bones[len(bones) - 1]
		c.tip = linalg.length(tip[end])
		if c.tip > 0 {
			c.tip_way = tip[end] / c.tip
		}
		sway_measure(&c, position)
		c.radii = make([]f32, len(bones))
		for b, k in bones {
			c.radii[k] = radius[b] > 0 ? radius[b] : sway_default_radius(c.length / f32(len(bones)))
		}
		springs := false
		if len(g.joints) > 0 {
			// Its frame is the body's it hangs from.
			body := c.attach
			if i, ok := names[strings.to_lower(first[0].parent, context.temp_allocator)]; ok {
				body = i
			}
			along := sway_along(c, position)
			c.hold, c.settings, springs = sway_read_hold(rig, first, world[body], along, along)
		}
		append(&springs_of, springs)
		append(&presets, g.preset)
		append(&stated, sway_at_firmest(g) ? g.stated : 0)
		// A weld by an older Toolgun has the setting itself as its frequency.
		append(&older, sway_older(g))
		title, tint, tinted := sway_folder_parse(g.name)
		c.label = strings.equal_fold(title, c.name) ? "" : strings.clone(title)
		c.tint, c.tinted = tint, tinted
		append(&out, c)
	}
	sway_fit(out[:], meshes, rig, height, thick = false)
	for &c in out {
		c.settings.on = true
	}
	strength, _, _ := sway_strength(out[:], skeleton, position, height)
	for &c, i in out {
		if s := strength[c.bones[0]]; springs_of[i] && !older[i] && c.hold.joint != .Prismatic {
			c.settings.stiffness, c.settings.damping = sway_rounded(c.settings.stiffness / s), sway_rounded(c.settings.damping / s)
			if stated[i] > 0 {
				c.settings.stiffness = stated[i]
			}
		}
		// Legacy folders have no preset word. Recognise unmodified
		// settings, otherwise use the bone's own suggestion as the base.
		for word, preset in SWAY_PRESET_WORDS {
			if word == presets[i] || presets[i] == "" && sway_same(c.settings, sway_sized((older[i] ? SWAY_OLD_PRESETS : SWAY_PRESETS)[preset], c.length, height)) {
				c.preset = preset
				break
			}
		}
		if c.preset == .Off {
			c.preset = sway_hint(c.name, .None, false).preset
			if c.preset == .Off {
				c.preset = .Hair
			}
		}
		if was := SWAY_OLD_PRESETS[c.preset]; older[i] && springs_of[i] && was.on {
			// An old preset becomes today's; one tuned by hand is as much
			// stiffer or softer than today's as it was than the old one.
			if sway_same(c.settings, sway_sized(was, c.length, height)) {
				c.settings = sway_preset_settings(c.preset, c.length, height)
			} else {
				stiffness := c.settings.stiffness * SWAY_PRESETS[c.preset].stiffness / was.stiffness
				c.settings.stiffness = clamp(math.round(stiffness * 100) / 100, SWAY_STIFFNESS_RANGE[0], SWAY_STIFFNESS_RANGE[1])
			}
		}
		// A loose chain's model says nothing of the stiffness it had, one
		// with no joint nothing of the damping either.
		if base := sway_preset_settings(c.preset, c.length, height); !springs_of[i] {
			c.settings.on, c.settings.stiffness = true, base.stiffness
			if c.settings.damping <= 0 {
				c.settings.damping = base.damping
			}
		}
		c.custom = !sway_same(c.settings, sway_preset_settings(c.preset, c.length, height))
	}
	// Keep each contiguous run omitted from the saved folders available
	// for editing. An off bone between two enabled runs remains their anchor.
	for c in chains {
		for i := 0; i < len(c.bones); {
			if covered[c.bones[i]] {
				i += 1
				continue
			}
			first := i
			for i < len(c.bones) && !covered[c.bones[i]] {
				i += 1
			}
			off := c
			off.bones, off.radii = c.bones[first:i], c.radii[first:i]
			off.name = skeleton.bones[off.bones[0]].name
			off.attach = skeleton.bones[off.bones[0]].parent
			if i < len(c.bones) {
				gap := position[c.bones[i]] - position[c.bones[i - 1]]
				off.tip = linalg.length(gap)
				if off.tip > 0 {
					off.tip_way = gap / off.tip
				}
			}
			sway_measure(&off, position)
			off.settings, off.custom, off.edited = {}, false, true
			off.hold = sway_preset_hold(off, off.preset)
			append(&out, off)
		}
	}
	chains^ = out
}

// The chains as ModelDoc's nodes, in the mesh file's units (model units
// divided by node_scale): a capsule on each bone of a swayed chain and what
// holds it to the body before it, a soft weld softer towards the chain's end
// with the chain's joint beside it, in a folder under the chain's name. A
// chain's first bone is held to the bone it hangs from; bodies names the bones with a body besides (a ragdoll's). A bone it
// hangs from without one gets a small body of the tool's own: it follows the
// animation, and a stiff weld to the nearest body above it (the stiffest
// spring s&box's own hair uses) has a ragdoll carry it. A bone switched off
// inside a chain is held that way too. parts are the body's own, for
// the chains beside them to lie on (sway_part_radius).
sway_modeldoc :: proc(chains: []Sway_Chain, skeleton: Skeleton, height, node_scale: f32, bodies: []string, allocator := context.allocator, parts: []Sway_Part = nil, unit_meters: f32 = 0) -> (out: vmdl.Sway) {
	context.allocator = allocator
	n := len(skeleton.bones)
	world := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	k := node_scale > 0 ? 1 / node_scale : 1
	rig := analyze(skeleton, context.temp_allocator)
	has_body := make([]bool, n, context.temp_allocator)
	if len(bodies) > 0 {
		names := sway_bone_index(skeleton)
		for name in bodies {
			if i, ok := names[strings.to_lower(name, context.temp_allocator)]; ok {
				has_body[i] = true
			}
		}
	}
	model_has := slice.clone(has_body, context.temp_allocator)
	// A swayed bone has a body too: a chain cut in two hangs its second part
	// from the first's last bone.
	swayed := make([]bool, n, context.temp_allocator)
	for c in chains {
		if c.settings.on && c.attach >= 0 {
			for b in c.bones {
				has_body[b], swayed[b] = true, true
			}
		}
	}
	strength, mass, scale := sway_strength(chains, skeleton, rig.position, height)
	if meters := height * unit_meters; meters > 0 && len(bodies) > 0 {
		// A ragdoll weighs what a body of its size does, by the cube of it: so
		// do the chains on it, or a small one's throw it about.
		real := math.pow(meters / SWAY_PERSON, 3)
		for &m in mass {
			m *= real
		}
	}
	anchors := make([dynamic]vmdl.Physics_Shape)
	anchor_joints := make([dynamic]vmdl.Physics_Joint)
	part_markups := make([dynamic]vmdl.Body_Markup)
	groups := make([dynamic]vmdl.Sway_Group)
	// The first of the tool's own bodies with none above it: the others such
	// are held to it, or a ragdoll would let them fall.
	base := -1
	// What the tool's own bodies fill.
	solid := make([dynamic]Sway_Part, context.temp_allocator)
	// The body each of them moves with: the model's or a chain's it is held
	// to, -1 for none.
	rides := make([]int, n, context.temp_allocator)
	slice.fill(rides, -1)
	// The nearest body above a bone, else the model's first below it.
	nearest :: proc(skeleton: Skeleton, has_body, model_has: []bool, bone: int) -> int {
		for p := skeleton.bones[bone].parent; p >= 0; p = skeleton.bones[p].parent {
			if has_body[p] {
				return p
			}
		}
		for has, i in model_has {
			for p := skeleton.bones[i].parent; has && p >= 0; p = skeleton.bones[p].parent {
				if p == bone {
					return i
				}
			}
		}
		return -1
	}
	// A stiff hold of one body to another, at the bone it is for.
	hold :: proc(skeleton: Skeleton, world: []Transform, held, bone: int, k: f32) -> vmdl.Physics_Joint {
		return {
			class  = .Weld,
			parent = vmdl.bone_name(skeleton.bones[held].name),
			child  = vmdl.bone_name(skeleton.bones[bone].name),
			origin = bone_local(world[held], world[bone].translation) * k,
		}
	}
	for c, ci in chains {
		if !c.settings.on || c.attach < 0 {
			continue
		}
		shapes := make([dynamic]vmdl.Physics_Shape, 0, len(c.bones))
		markups := make([dynamic]vmdl.Body_Markup, 0, len(c.bones))
		joints := make([dynamic]vmdl.Physics_Joint, 0, len(c.bones) * (c.hold.joint == .Weld ? 1 : 2) + 1)
		along := sway_along(c, rig.position)
		count := len(c.bones)
		fastened := sway_end_name(c) != ""
		for above, end in ([2]int{c.attach, fastened ? c.end.bone : c.attach}) {
			if has_body[above] {
				continue
			}
			held := nearest(skeleton, has_body, model_has, above)
			has_body[above] = true
			if held < 0 {
				held = base
				base = base < 0 ? above : base
			}
			if held >= 0 {
				rides[above] = model_has[held] || swayed[held] ? held : rides[held]
			}
			radius := height * (end == 0 ? 0.03 : 0.01)
			if held >= 0 && swayed[held] {
				// A bone switched off inside a chain is as thick as the chain.
				radius = min(radius, c.radii[0])
			}
			append(&anchors, vmdl.Physics_Shape{class = .Sphere, bone = vmdl.bone_name(skeleton.bones[above].name), radius = radius * k})
			append(&solid, Sway_Part{bone = above, from = rig.position[above], to = rig.position[above], radius = radius})
			if held >= 0 {
				append(&anchor_joints, hold(skeleton, world, held, above, k))
			}
		}
		above := c.attach
		for b, i in c.bones {
			frame := world[b]
			from, to := sway_body(c, i, rig.position, height)
			name := vmdl.bone_name(skeleton.bones[b].name)
			shape := vmdl.Physics_Shape {
				class  = .Capsule,
				bone   = name,
				radius = c.radii[i] * k,
				point0 = bone_local(frame, from) * k,
				point1 = bone_local(frame, to) * k,
			}
			if linalg.length(to - from) * k < 1e-4 {
				shape.class = .Sphere
			}
			append(&shapes, shape)
			append(&markups, vmdl.Body_Markup{body = name, mass = max(mass[b], SWAY_LEAST_MASS), drag = c.settings.damping * SWAY_DRAG})
			base := vmdl.Physics_Joint {
				parent = vmdl.bone_name(skeleton.bones[above].name),
				child  = name,
				origin = bone_local(world[above], frame.translation) * k,
			}
			way := to - from
			sway_bone_joints(&joints, rig, c, base, world[above], along, linalg.length(way) > 1e-6 ? linalg.normalize(way) : along, sway_taper(i, count), strength[b], scale[ci])
			above = b
		}
		if fastened {
			_, tip := sway_body(c, count - 1, rig.position, height)
			append(&joints, vmdl.Physics_Joint {
				class  = .Spherical,
				parent = vmdl.bone_name(c.end.name),
				child  = vmdl.bone_name(skeleton.bones[c.bones[count - 1]].name),
				origin = bone_local(world[c.end.bone], tip) * k,
			})
		}
		springs := !c.hold.loose && c.hold.joint != .Prismatic
		append(&groups, vmdl.Sway_Group{sway_folder_name(c), SWAY_PRESET_WORDS[c.preset], shapes[:], joints[:], markups[:], springs && scale[ci] < 1 ? c.settings.stiffness : 0})
	}
	// What of the body loose chains lie on, where the model has no body there; a
	// torso with one on its spine has all it needs.
	own_torso := false
	for part in parts {
		own_torso ||= part.torso && model_has[part.bone]
	}
	for part in parts {
		if model_has[part.bone] || swayed[part.bone] || part.torso && own_torso {
			continue
		}
		radius := sway_part_radius(part, parts, chains, skeleton, rig.position, height)
		if radius <= 0 {
			continue
		}
		name := vmdl.bone_name(skeleton.bones[part.bone].name)
		append(&anchors, vmdl.Physics_Shape {
			class  = .Capsule,
			bone   = name,
			radius = radius * k,
			point0 = bone_local(world[part.bone], part.from) * k,
			point1 = bone_local(world[part.bone], part.to) * k,
		})
		append(&solid, Sway_Part{part.bone, part.from, part.to, radius, part.torso})
		if has_body[part.bone] {
			// A chain hangs from it: it is held already.
			continue
		}
		held := nearest(skeleton, has_body, model_has, part.bone)
		if held < 0 {
			held = base
		}
		if held >= 0 {
			rides[part.bone] = model_has[held] || swayed[held] ? held : rides[held]
			append(&anchor_joints, hold(skeleton, world, held, part.bone, k))
		}
		has_body[part.bone] = true
	}
	// Only bodies that share a joint do not push each other away. Two that
	// overlap are held to each other as well where they move together; two that
	// ride on different bodies are made thin enough not to touch, as a hold
	// would lock the joint between those.
	for &a, i in solid {
		others: for &b, o in solid[i + 1:] {
			apart := sway_apart(a.from, a.to, b.from, b.to)
			if a.bone == b.bone || apart >= a.radius + b.radius {
				continue
			}
			if rides[a.bone] != rides[b.bone] {
				less := max(0.95 * apart / (a.radius + b.radius), 0.01)
				a.radius, b.radius = a.radius * less, b.radius * less
				anchors[i].radius, anchors[i + 1 + o].radius = a.radius * k, b.radius * k
				continue
			}
			joint := hold(skeleton, world, a.bone, b.bone, k)
			for j in anchor_joints {
				if j.parent == joint.parent && j.child == joint.child || j.parent == joint.child && j.child == joint.parent {
					continue others
				}
			}
			append(&anchor_joints, joint)
		}
	}
	// Beside a ragdoll one of these weighs what hangs from it, and one a chain
	// only lies on nothing to speak of. With none, these bodies are all of the model there is to fall: together they
	// outweigh its chains, or those throw them about.
	whole: f32
	for m in mass {
		whole += m
	}
	hanging := make([]f32, n, context.temp_allocator)
	for c in chains {
		if c.settings.on && c.attach >= 0 {
			for b in c.bones {
				hanging[c.attach] += mass[b]
				if sway_end_name(c) != "" {
					hanging[c.end.bone] += mass[b]
				}
			}
		}
	}
	// In two figures: the chains' weights come back from a file a hair off.
	rough :: proc(mass: f32) -> f32 {
		step := math.pow(10, math.floor(math.log10(mass)) - 1)
		return math.ceil(mass / step) * step
	}
	alone := make([dynamic]string, context.temp_allocator)
	beside := make([dynamic]string, context.temp_allocator)
	for part, i in solid {
		name := anchors[i].bone
		switch {
		case rides[part.bone] < 0:
			if !slice.contains(alone[:], name) {
				append(&alone, name)
			}
		case !slice.contains(beside[:], name) && !swayed[rides[part.bone]]:
			append(&beside, name)
			append(&part_markups, vmdl.Body_Markup{body = name, mass = hanging[part.bone] > 0 ? rough(max(hanging[part.bone], SWAY_LEAST_MASS)) : SWAY_WEIGHTLESS})
		}
	}
	if each := whole * SWAY_OUTWEIGHS / f32(max(len(alone), 1)); each > 0 {
		for name in alone {
			append(&part_markups, vmdl.Body_Markup{body = name, mass = rough(each)})
		}
	}
	return {anchors = anchors[:], anchor_joints = anchor_joints[:], groups = groups[:], anchor_markups = part_markups[:]}
}

// How many chains sway, and how many bones that is.
sway_counts :: proc(chains: []Sway_Chain) -> (swayed, bones: int) {
	for c in chains {
		if c.settings.on {
			swayed += 1
			bones += len(c.bones)
		}
	}
	return
}
