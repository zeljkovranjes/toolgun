package domain

import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// ---- rig analysis -------------------------------------------------------------

// What every rule below reads off a skeleton once: rest positions, the tree,
// the frame the rig stands in and what each bone's name says.
Rig :: struct {
	skeleton: Skeleton,
	world:    []Transform,
	position: [][3]f32,
	children: [][]int,
	// Bones in each bone's subtree, itself included, and the subtree's lowest
	// height. A chain's last joint is where its last bone starts, so its tip is
	// taken one parent-length further on (a hoof below the last leg joint).
	count:    []int,
	lowest:   []f32,
	// Each subtree's mean position: across the body near zero for the trunk,
	// far out for a limb even where it starts near the middle (a clavicle).
	subtree_center: [][3]f32,
	// The least and the most each subtree reaches across the body: a chest
	// with arms of unlike lengths reaches to both sides.
	subtree_span: [][2]f32,
	up:       [3]f32,
	// Unit vector across the body; left decides its sign once it is known.
	lateral:  [3]f32,
	left:     [3]f32,
	forward:  [3]f32,
	ground:   f32,
	height:   f32,
	// Where the body's middle is across it.
	center:   f32,
	// A limb has its twin on the other side: the middle is not a guess.
	paired:   bool,
	names:    []Name,
}

// What a bone's name says: the role it names (Role_Kind), the side, and the
// numbers in it, read after prefixes, separators and case are stripped.
Name :: struct {
	kind:    Role_Kind,
	side:    Side,
	// The first number in the name: a spine or finger segment.
	number:  int,
	// Twist, roll, helper, IK or end bones, which no role takes.
	helper:  bool,
	// The name's words run together, lower case: "upperarm", "toebase".
	words:   string,
}

Side :: enum u8 {
	None,
	Left,
	Right,
}

Role_Kind :: enum u8 {
	None,
	Hips,
	Spine,
	Neck,
	Head,
	Clavicle,
	Upper_Arm,
	Forearm,
	Hand,
	Thigh,
	Calf,
	Foot,
	Toe,
	Thumb,
	Index,
	Middle,
	Ring,
	Pinky,
	Tail,
	Wing,
	Antenna,
	Ear,
	Jaw,
	// Hair, a mane, a skirt or a cape: no body part, though it hangs like one.
	Hair,
}

up_vector :: proc(axis: Up_Axis) -> [3]f32 {
	switch axis {
	case .Z:
		return {0, 0, 1}
	case .X:
		return {1, 0, 0}
	case .Y:
	}
	return {0, 1, 0}
}

// Reads a skeleton's shape. up overrides the file's axis when not zero, and
// left the body's left, read otherwise from its pairs of limbs.
// Allocates in allocator; the result lives as long as it and the skeleton do.
analyze :: proc(skeleton: Skeleton, allocator := context.allocator, up: [3]f32 = {}, left: [3]f32 = {}) -> (rig: Rig) {
	context.allocator = allocator
	n := len(skeleton.bones)
	rig.skeleton = skeleton
	rig.world = make([]Transform, n)
	model.rest_world(skeleton, rig.world)
	rig.position = make([][3]f32, n)
	for w, i in rig.world {
		rig.position[i] = w.translation
	}
	// Children as slices of one array, in bone order.
	offsets := make([]int, n + 1, context.temp_allocator)
	for b in skeleton.bones {
		if b.parent >= 0 {
			offsets[b.parent + 1] += 1
		}
	}
	for i in 1 ..= n {
		offsets[i] += offsets[i - 1]
	}
	storage := make([]int, max(n, 1))
	fill := make([]int, n, context.temp_allocator)
	copy(fill, offsets[:n])
	for b, i in skeleton.bones {
		if b.parent >= 0 {
			storage[fill[b.parent]] = i
			fill[b.parent] += 1
		}
	}
	rig.children = make([][]int, n)
	for i in 0 ..< n {
		rig.children[i] = storage[offsets[i]:offsets[i + 1]]
	}
	// Subtree sizes and lowest heights, children first: parents come before them.
	rig.up = linalg.length(up) > 0 ? linalg.normalize(up) : up_vector(skeleton.up_axis)
	rig.count = make([]int, n)
	rig.lowest = make([]f32, n)
	rig.ground = max(f32)
	top := min(f32)
	for i in 0 ..< n {
		h := linalg.dot(rig.position[i], rig.up)
		rig.ground = min(rig.ground, h)
		top = max(top, h)
		rig.count[i] = 1
		rig.lowest[i] = h
	}
	for i in 0 ..< n {
		if p := skeleton.bones[i].parent; p >= 0 && child_count_of(offsets, i) == 0 {
			tip := 2 * rig.lowest[i] - linalg.dot(rig.position[p], rig.up)
			rig.lowest[i] = min(rig.lowest[i], tip)
		}
	}
	for i := n - 1; i >= 0; i -= 1 {
		if p := skeleton.bones[i].parent; p >= 0 {
			rig.count[p] += rig.count[i]
			rig.lowest[p] = min(rig.lowest[p], rig.lowest[i])
		}
	}
	rig.height = max(top - rig.ground, 1e-6)
	rig.names = make([]Name, n)
	for b, i in skeleton.bones {
		rig.names[i] = read_name(b.name)
		if rig.names[i].helper && len(rig.children[i]) > 0 && is_elbow_knee_only_helper(b.name) {
			rig.names[i].helper = false
		}
	}
	// "leg_joint_L_1 -> leg_joint_L_2 -> leg_joint_L_3" numbers
	// segments of one limb, not three calves. Sibling leg_01_L and
	// leg_02_L, by contrast, really are distinct legs on a spider.
	for b, i in skeleton.bones {
		p := b.parent
		if p < 0 || rig.names[i].side != rig.names[p].side {
			continue
		}
		stem :: proc(s: string) -> string {
			n := len(s)
			for n > 0 && is_digit(s[n-1]) {
				n -= 1
			}
			return s[:n]
		}
		part := stem(rig.names[i].words)
		if (part == "leg" || part == "arm") && part == stem(rig.names[p].words) {
			rig.names[i].kind, rig.names[p].kind = .None, .None
		}
	}
	// A Rigify rig deforms with its DEF- bones: the original (ORG-), mechanism
	// (MCH-) and control bones beside them only drive them, unless deform
	// bones hang below them.
	deform := make([]bool, n, context.temp_allocator)
	for b, i in skeleton.bones {
		deform[i] = strings.has_prefix(b.name, "DEF-")
	}
	if slice.contains(deform, true) {
		for i := n - 1; i >= 0; i -= 1 {
			if p := skeleton.bones[i].parent; p >= 0 && deform[i] {
				deform[p] = true
			}
		}
		for i in 0 ..< n {
			rig.names[i].helper ||= !deform[i]
		}
	}
	find_frame(&rig, left)
	for i in 0 ..< n {
		if rig.count[i] > 1 && has_mirror(rig, i) {
			rig.paired = true
			break
		}
	}
	rig.subtree_center = make([][3]f32, n)
	copy(rig.subtree_center, rig.position)
	for i := n - 1; i >= 0; i -= 1 {
		if p := skeleton.bones[i].parent; p >= 0 {
			rig.subtree_center[p] += rig.subtree_center[i]
		}
	}
	for i in 0 ..< n {
		rig.subtree_center[i] /= f32(rig.count[i])
	}
	rig.subtree_span = make([][2]f32, n)
	for i in 0 ..< n {
		a := across(rig, i)
		rig.subtree_span[i] = {a, a}
	}
	for i := n - 1; i >= 0; i -= 1 {
		if p := skeleton.bones[i].parent; p >= 0 {
			rig.subtree_span[p] = {min(rig.subtree_span[p][0], rig.subtree_span[i][0]), max(rig.subtree_span[p][1], rig.subtree_span[i][1])}
		}
	}
	return
}


height_of :: proc(rig: Rig, bone: int) -> f32 {
	return linalg.dot(rig.position[bone], rig.up) - rig.ground
}

across :: proc(rig: Rig, bone: int) -> f32 {
	return linalg.dot(rig.position[bone], rig.lateral) - rig.center
}

// Whether a bone and what hangs from it sit on the body's middle line: what
// hangs from it reaches to both sides, or lies about the middle, or the body
// goes on through it: a chest that lacks a leg hangs to one side. A bone with
// a mirror twin among its siblings is off it however near it starts (slim
// legs a few centimetres either side of the middle).
is_central :: proc(rig: Rig, bone: int) -> bool {
	limit := CENTRAL * rig.height
	if abs(across(rig, bone)) >= limit || has_mirror(rig, bone) {
		return false
	}
	if rig.subtree_center == nil {
		return true
	}
	span := rig.subtree_span[bone]
	return (span[0] < -limit && span[1] > limit) || abs(linalg.dot(rig.subtree_center[bone], rig.lateral) - rig.center) < limit || goes_on(rig, bone)
}

@(private = "file")
CENTRAL :: f32(0.06)

// Whether a bone in the very middle has one under it that is on the middle
// line too and leads to the head, or to more than itself: a neck beside the one
// leg a chest has left.
@(private = "file")
goes_on :: proc(rig: Rig, bone: int) -> bool {
	if !rig.paired || abs(across(rig, bone)) >= 0.02 * rig.height {
		return false
	}
	for c in rig.children[bone] {
		if !rig.names[c].helper && (rig.count[c] > 1 || rig.names[c].kind == .Head || rig.names[c].kind == .Neck) && is_central(rig, c) {
			return true
		}
	}
	return false
}

// Whether a sibling with as many bones below it stands where the bone's
// reflection across the middle line does.
@(private)
has_mirror :: proc(rig: Rig, bone: int) -> bool {
	parent := rig.skeleton.bones[bone].parent
	a := across(rig, bone)
	if parent < 0 || abs(a) < 0.02 * rig.height {
		return false
	}
	reflected := rig.position[bone] - 2 * a * rig.lateral
	for c in rig.children[parent] {
		if c != bone && rig.count[c] == rig.count[bone] && linalg.length(rig.position[c] - reflected) < 0.25 * abs(a) {
			return true
		}
	}
	return false
}

@(private)
child_count_of :: proc(offsets: []int, bone: int) -> int {
	return offsets[bone + 1] - offsets[bone]
}

side_of :: proc(rig: Rig, bone: int) -> Side {
	a := linalg.dot(rig.position[bone] - rig.lateral * rig.center, rig.left)
	if abs(a) < 0.04 * rig.height {
		return .None
	}
	return a > 0 ? .Left : .Right
}

// In a running pose the left and right legs may be a stride apart along
// the spine. Their attachment points on the trunk still define forward.
@(private)
leg_pair_axis :: proc(rig: ^Rig) -> (lateral: [3]f32, center: f32) {
	front,back := -1,-1
	for list,parent in rig.children {
		if len(list) < 2 {continue}
		sides: [Creature_Tier]bit_set[Side]
		for child in list {
			if rig.names[child].helper || rig.count[child] < 2 {continue}
			name := creature_read_name(rig.skeleton.bones[child].name)
			if name.part == .Leg && name.side != .None {sides[name.tier] += {name.side}}
		}
		if .Left in sides[.Front] && .Right in sides[.Front] {front = parent}
		if .Left in sides[.Back] && .Right in sides[.Back] {back = parent}
	}
	if front < 0 || back < 0 || front == back {return}
	d := linalg.cross(rig.up,rig.position[front]-rig.position[back])
	if linalg.length(d) < .2*rig.height {return}
	lateral = linalg.normalize(d)
	center = linalg.dot(rig.position[back],lateral)
	return
}

// The rig's left, forward and middle line: across the body is the direction
// between the largest mirrored pair of limbs; which way is left comes from
// names, else from the toes pointing forward, else from the file's convention.
// A known left (from a mapping's sides) settles both.
@(private)
find_frame :: proc(rig: ^Rig, known_left: [3]f32 = {}) {
	// Every pair of sibling chains of equal size that reach about as far is a
	// candidate mirror pair (a wing beside a leg is none). The axis across the
	// body is the one most of them (by bones, and pairs named left and right
	// ten times over) line up with; IK targets or one odd pair cannot outvote
	// the legs and arms.
	Pair :: struct {
		d:      [3]f32,
		mid:    [3]f32,
		weight: f32,
	}
	reach := make([]f32, len(rig.position), context.temp_allocator)
	for i in 0 ..< len(rig.position) {
		for p := rig.skeleton.bones[i].parent; p >= 0; p = rig.skeleton.bones[p].parent {
			reach[p] = max(reach[p], linalg.length(rig.position[i] - rig.position[p]))
		}
	}
	pairs := make([dynamic]Pair, context.temp_allocator)
	for list in rig.children {
		// A dense fan of independent anchors provides no paired limb
		// chains. Comparing every pair with every pair is quartic here.
		if len(list) >= 64 {
			branches := 0
			for child in list {
				if rig.count[child] > 1 {branches += 1}
			}
			if branches == 0 {continue}
		}
		for a in 0 ..< len(list) {
			for b in a + 1 ..< len(list) {
				ca, cb := list[a], list[b]
				if rig.count[ca] != rig.count[cb] || max(reach[ca], reach[cb]) > 2 * min(reach[ca], reach[cb]) + 0.01 * rig.height {
					continue
				}
				d := rig.position[ca] - rig.position[cb]
				d -= rig.up * linalg.dot(d, rig.up)
				if linalg.length(d) < 0.02 * rig.height {
					continue
				}
				na, nb := rig.names[ca], rig.names[cb]
				named := na.side != .None && nb.side != .None && na.side != nb.side && na.words == nb.words
				weight := f32(rig.count[ca]) * (named ? 10 : 1)
				append(&pairs, Pair{linalg.normalize(d), 0.5 * (rig.position[ca] + rig.position[cb]), weight})
			}
		}
	}
	known := known_left - rig.up * linalg.dot(known_left, rig.up)
	best: [3]f32
	if linalg.length(known) > 1e-6 {
		best = linalg.normalize(known)
	} else {
		best_score: f32
		for candidate in pairs {
			score: f32
			for p in pairs {
				if abs(linalg.dot(p.d, candidate.d)) > 0.9 {
					score += p.weight
				}
			}
			if score > best_score {
				best_score, best = score, candidate.d
			}
		}
		if best_score == 0 {
			// No pair: the file's own sideways axis.
			best = rig.skeleton.up_axis == .Y ? {1, 0, 0} : {0, 1, 0}
		}
		// The agreeing pairs' mean direction: one pair alone may lean a little.
		sum: [3]f32
		for p in pairs {
			if c := linalg.dot(p.d, best); abs(c) > 0.9 {
				sum += p.d * (c > 0 ? p.weight : -p.weight)
			}
		}
		if linalg.length(sum) > 0 {
			best = sum
		}
	}
	rig.lateral = linalg.normalize(best)
	// The middle: where the agreeing pairs' midpoints lie across the body.
	mid_sum, mid_weight: f32
	for p in pairs {
		if abs(linalg.dot(p.d, rig.lateral)) > 0.9 {
			mid_sum += p.weight * linalg.dot(p.mid, rig.lateral)
			mid_weight += p.weight
		}
	}
	rig.center = mid_weight > 0 ? mid_sum / mid_weight : (len(rig.position) > 0 ? linalg.dot(rig.position[0], rig.lateral) : 0)
	if known == {} && len(pairs) >= 2 {
		if axis, center := leg_pair_axis(rig); axis != {} {
			rig.lateral, rig.center = axis, center
		}
	}

	// Which way along it is left: the known side, else names first.
	is_known := linalg.length(known) > 1e-6
	votes: f32 = is_known ? 1 : 0
	for name, i in rig.names {
		a := across(rig^, i)
		if is_known || abs(a) < 0.04 * rig.height {
			continue
		}
		switch name.side {
		case .Left:
			votes += a > 0 ? 1 : -1
		case .Right:
			votes += a > 0 ? -1 : 1
		case .None:
		}
	}
	if votes == 0 {
		// Toes point forward: forward = left x up gives the sign.
		toward: [3]f32
		for name, i in rig.names {
			p := rig.skeleton.bones[i].parent
			if (name.kind == .Toe || (len(rig.children[i]) == 0 && p >= 0 && rig.names[p].kind == .Foot)) && p >= 0 {
				toward += rig.position[i] - rig.position[p]
			}
		}
		toward -= rig.up * linalg.dot(toward, rig.up)
		if linalg.length(toward) < 1e-6 {
			toward = head_direction(rig^)
		}
		if linalg.length(toward) > 1e-6 {
			votes = linalg.dot(linalg.cross(rig.up, toward), rig.lateral)
		} else {
			// The file's convention: Y-up files face +Z (left +X), Z-up ones +X (left +Y).
			convention := rig.skeleton.up_axis == .Y ? [3]f32{1, 0, 0} : [3]f32{0, 1, 0}
			votes = linalg.dot(convention, rig.lateral)
		}
	}
	rig.left = votes >= 0 ? rig.lateral : -rig.lateral
	rig.forward = linalg.normalize(linalg.cross(rig.left, rig.up))
}

// For a body lying along the ground, which way its head is: from a bone with
// several children, towards the middle chain with the most bones (the spine,
// with the front legs and head) rather than the tail. Zero for a standing body.
@(private)
head_direction :: proc(rig: Rig) -> [3]f32 {
	n := len(rig.position)
	sum := make([][3]f32, n, context.temp_allocator)
	copy(sum, rig.position)
	for i := n - 1; i >= 0; i -= 1 {
		if p := rig.skeleton.bones[i].parent; p >= 0 {
			sum[p] += sum[i]
		}
	}
	for list, b in rig.children {
		if len(list) < 3 {
			continue
		}
		best, best_count := -1, 0
		for c in list {
			centroid := sum[c] / f32(rig.count[c])
			if abs(linalg.dot(centroid, rig.lateral) - rig.center) < 0.04 * rig.height && rig.count[c] > best_count {
				best, best_count = c, rig.count[c]
			}
		}
		if best < 0 {
			continue
		}
		d := sum[best] / f32(rig.count[best]) - rig.position[b]
		d -= rig.up * linalg.dot(d, rig.up)
		d -= rig.lateral * linalg.dot(d, rig.lateral)
		if linalg.length(d) > 0.1 * rig.height {
			return d
		}
	}
	return {}
}

// ---- names --------------------------------------------------------------------

// Words the name carries that say nothing about the bone.
@(private)
NOISE :: [?]string {
	"mixamorig",
	"valve",
	"biped",
	"bip",
	"catrig",
	"character",
	"char",
	"skel",
	"skeleton",
	"armature",
	"def",
	"j",
	"cc",
	"base",
	"jnt",
	"sk",
	"avg",
	"rig",
	"org",
	"mch",
	"drv",
	"bone",
	"joint",
	"c",
	"x",
}

@(private)
HELPER :: [?]string{"twist", "roll", "helper", "ik", "target", "pole", "nub", "end", "tip", "top", "attach", "hold", "ikrule", "aim", "matrix", "corrective", "jiggle", "dyn", "prop", "weapon", "ulna", "bicep", "elbow", "knee", "glute", "ctrl", "control"}

// Reads what a bone name says, ignoring namespaces (mixamorig:), case,
// separators, camel case and the usual rig prefixes.
read_name :: proc(full: string) -> (name: Name) {
	text := full
	if i := strings.last_index_any(text, ":|\\/"); i >= 0 {
		text = text[i + 1:]
	}
	words: [20]string
	count := split_words(text, words[:])
	ctx_buf: [192]byte
	ctx := parse_creature_name(full, ctx_buf[:])

	buffer: [64]byte
	used := 0
	kind_buf: [64]byte
	kind_used := 0
	append_word :: proc(buf: []byte, used: ^int, w: string) {
		for c in transmute([]byte)w {
			if used^ < len(buf) {
				buf[used^] = c >= 'A' && c <= 'Z' ? c + 32 : c
				used^ += 1
			}
		}
	}
	append_both :: proc(buf: []byte, used: ^int, kbuf: []byte, kused: ^int, w: string) {
		append_word(buf, used, w)
		append_word(kbuf, kused, w)
	}

	has_foot_or_toe := false
	for w in words[:count] {
		if equal_fold(w, "foot") || equal_fold(w, "toe") || equal_fold(w, "toes") {
			has_foot_or_toe = true
			break
		}
	}

	after_noise := false
	number_found := false
	seen_body := false
	for idx := 0; idx < count; idx += 1 {
		w := words[idx]
		if is_number(w) {
			// Bip01's number belongs to the prefix.
			if after_noise {
				continue
			}
			if !number_found {
				name.number = parse_small(w)
				number_found = true
			}
			append_both(buffer[:], &used, kind_buf[:], &kind_used, w)
			continue
		}
		after_noise = false
		if idx + 1 < count && equal_fold(w, "fore") && equal_fold(words[idx + 1], "arm") {
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "forearm")
			idx += 1
			continue
		}
		if !has_foot_or_toe && idx + 1 < count && equal_fold(w, "ball") && equal_fold(words[idx + 1], "joint") {
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "balljoint")
			idx += 1
			seen_body = true
			continue
		}
		switch {
		case equal_fold(w, "l") || equal_fold(w, "left") || equal_fold(w, "lf") || equal_fold(w, "lft") || equal_fold(w, "lt"):
			name.side = .Left
			continue
		case equal_fold(w, "r") || equal_fold(w, "right") || equal_fold(w, "rt") || equal_fold(w, "rgt"):
			name.side = .Right
			continue
		case equal_fold(w, "fl"):
			name.side = .Left
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "front")
			continue
		case equal_fold(w, "fr") || equal_fold(w, "rf"):
			name.side = .Right
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "front")
			continue
		case equal_fold(w, "bl") || equal_fold(w, "hl") || equal_fold(w, "rl") || equal_fold(w, "lb") || equal_fold(w, "lh"):
			name.side = .Left
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "back")
			continue
		case equal_fold(w, "br") || equal_fold(w, "hr") || equal_fold(w, "rr") || equal_fold(w, "rb") || equal_fold(w, "rh"):
			name.side = .Right
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "back")
			continue
		case equal_fold(w, "ml"):
			name.side = .Left
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "mid")
			continue
		case equal_fold(w, "mr"):
			name.side = .Right
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "mid")
			continue
		}

		if equal_fold(w, "f") {
			if !ctx.has_avg && ctx.has_limb_noun {
				append_both(buffer[:], &used, kind_buf[:], &kind_used, "front")
			} else {
				after_noise = true
			}
			continue
		}
		if equal_fold(w, "b") {
			leading_bone_pfx := idx == 0 && idx + 1 < count && (equal_fold(words[idx + 1], "l") || equal_fold(words[idx + 1], "r")) &&
			                    !has_any_tok(ctx.tokens[:ctx.token_count], {"paw", "hoof", "hock", "pastern", "fetlock", "cannon", "wing", "flipper"})
			if !ctx.has_avg && ctx.has_quad_noun && !leading_bone_pfx {
				append_both(buffer[:], &used, kind_buf[:], &kind_used, "back")
			} else {
				after_noise = true
			}
			continue
		}
		if equal_fold(w, "h") && !ctx.has_avg && ctx.has_quad_noun {
			append_both(buffer[:], &used, kind_buf[:], &kind_used, "hind")
			continue
		}
		if equal_fold(w, "m") {
			if !ctx.has_avg && ctx.has_quad_noun && idx < count - 1 {
				append_both(buffer[:], &used, kind_buf[:], &kind_used, "mid")
			} else {
				after_noise = true
			}
			continue
		}

		noise := false
		for n in NOISE {
			noise ||= equal_fold(w, n)
		}
		if noise {
			after_noise = !seen_body
			continue
		}
		helper_word := false
		if equal_fold(w, "elbow") || equal_fold(w, "knee") {
			if !ctx.has_creature_qual && ctx.leg_pair == 0 {
				name.helper = true
			}
		} else if equal_fold(w, "ulna") || equal_fold(w, "bicep") {
			if !ctx.has_creature_qual {
				name.helper = true
			}
		} else if equal_fold(w, "tip") {
			if !ctx.has_tip_anatomy {
				name.helper = true
				helper_word = true
			}
		} else {
			for h in HELPER {
				if equal_fold(w, h) {
					name.helper = true
					helper_word = true
					break
				}
			}
		}
		append_word(buffer[:], &used, w)
		if !helper_word {
			append_word(kind_buf[:], &kind_used, w)
		}
		seen_body = true
	}
	name.words = strings.clone(string(buffer[:used]))
	// MMD writes IK in full-width letters (左足ＩＫ).
	name.helper ||= ctx.is_mmd_ik
	// MMD names a side with a leading 左 (left) or 右 (right).
	if name.side == .None {
		switch {
		case strings.has_prefix(text, "左"):
			name.side = .Left
		case strings.has_prefix(text, "右"):
			name.side = .Right
		}
	}
	name.kind = kind_of_words(string(kind_buf[:kind_used]), name.side, name.number)
	return
}

// Splits on separators, between lower and upper case, between single-letter
// L/R prefixes and CamelCase words, and between letters and digits.
@(private)
split_words :: proc(text: string, out: []string) -> int {
	count := 0
	start := -1
	for i := 0; i <= len(text); i += 1 {
		boundary := i == len(text)
		separator := false
		if !boundary {
			c := text[i]
			separator = !is_alnum(c)
			if !separator && start >= 0 {
				p := text[i - 1]
				boundary = (is_lower(p) && is_upper(c)) || (is_digit(p) != is_digit(c))
				// "HTMLParser" or "LHand"/"RArm": a capital before a lower one starts a word.
				if !boundary && is_upper(p) && is_upper(c) && i + 1 < len(text) && is_lower(text[i + 1]) &&
				   (i - start > 1 || (i - start == 1 && (text[start] == 'L' || text[start] == 'R'))) {
					boundary = true
				}
			}
		}
		if (boundary || separator) && start >= 0 {
			if count < len(out) {
				out[count] = text[start:i]
				count += 1
			}
			start = -1
		}
		if !separator && i < len(text) && start < 0 {
			start = i
		}
	}
	return count
}

@(private)
kind_of_words :: proc(w: string, side: Side, number: int) -> Role_Kind {
	has :: strings.contains
	bare := w
	for len(bare) > 0 && is_digit(bare[0]) {
		bare = bare[1:]
	}
	for len(bare) > 0 && is_digit(bare[len(bare) - 1]) {
		bare = bare[:len(bare) - 1]
	}
	switch {
	case has(w, "detail") || has(w, "retail") || has(w, "cocktail") ||
	     has(w, "eyeball") || has(w, "balljoint") || has(w, "meatball") || has(w, "cannonball") ||
	     has(w, "earring") || has(w, "earplug") || has(w, "earphone") || has(w, "earmuff") ||
	     has(w, "keyring") || has(w, "ringmail") || has(w, "middleman") ||
	     has(w, "headset") || has(w, "headphone") || has(w, "headband") || has(w, "forehead") ||
	     has(w, "necklace") || has(w, "choker") ||
	     has(w, "eyebrow") || has(w, "eyelid") || has(w, "eyelash") || has(w, "cheek") || has(w, "nostril") ||
	     has(w, "upperlip") || has(w, "lowerlip") || has(w, "tooth") || has(w, "teeth") ||
	     has(w, "pauldron") || has(w, "breastplate") || has(w, "chestplate") || has(w, "shoulderpad") ||
	     has(w, "kneepad") || has(w, "elbowpad") || has(w, "gauntlet") || has(w, "bracer") ||
	     has(w, "greave") || has(w, "helmet") || has(w, "visor") || has(w, "glasses") ||
	     w == "eye" || w == "lip" || w == "lips" || w == "nose" || w == "chin":
		return .None
	case has(w, "hair") || has(w, "mane") || has(w, "braid") || has(w, "ponytail") || has(w, "twintail") ||
	     has(w, "pigtail") || has(w, "ahoge") || has(w, "fringe") || has(w, "whisker") ||
	     has(w, "skirt") || has(w, "dress") || has(w, "cape") || has(w, "cloak") || has(w, "robe") ||
	     has(w, "cloth") || has(w, "ribbon") || has(w, "scarf") || has(w, "tassel"):
		// Hair tails, sides and fringes are no body part.
		return .Hair
	case has(w, "wing") || has(w, "pinion") || has(w, "elytra") || has(w, "elytron"):
		return .Wing
	case has(w, "antenna") || has(w, "feeler"):
		return .Antenna
	case w == "ear" || strings.has_prefix(w, "ear") || has(w, "earl") || has(w, "earr") || has(w, "pinna"):
		return .Ear
	case has(w, "jaw") || has(w, "mandible") || has(w, "maxilla") || has(w, "mouth") ||
	     has(w, "tongue") || has(w, "snout") || has(w, "muzzle") || has(w, "beak") ||
	     has(w, "bill") || has(w, "rostrum") || has(w, "chelicera") || has(w, "fang") || has(w, "pedipalp"):
		return .Jaw
	case has(w, "tail") || has(w, "coccyx") || has(w, "caudalfin"):
		return .Tail
	case has(w, "toe") || has(w, "dewclaw") || has(w, "talon") || has(w, "claw") || has(w, "hindthumb") ||
	     w == "ball" || strings.has_prefix(w, "ball") || has(w, "toeball") || has(w, "football"):
		return .Toe
	case has(w, "spine") || has(w, "chest") || has(w, "torso") || has(w, "abdomen") ||
	     has(w, "waist") || has(w, "thorax") || has(w, "lumbar") || has(w, "backbone") ||
	     has(w, "breastbone") || has(w, "ribcage") || has(w, "sternum") || has(w, "belly") ||
	     has(w, "lowerback") || has(w, "upperback"):
		return .Spine
	case has(w, "neck") || has(w, "cervical"):
		return .Neck
	case has(w, "head") || has(w, "cranium") || has(w, "skull"):
		return .Head
	case has(w, "thumb") || has(w, "pollex"):
		return .Thumb
	case has(w, "index") || has(w, "pointer"):
		return .Index
	case has(w, "middle") && !has(w, "leg") && !has(w, "wing") && !has(w, "antenna") && !has(w, "ear"):
		return .Middle
	case has(w, "ring"):
		return .Ring
	case has(w, "pinky") || has(w, "pinkie") || has(w, "little"):
		return .Pinky
	case has(w, "finger"):
		// Valve's Finger0, Finger1, ... number the fingers from the thumb.
		switch number / (number >= 10 ? 10 : 1) {
		case 0:
			return .Thumb
		case 1:
			return .Index
		case 2:
			return .Middle
		case 3:
			return .Ring
		case 4:
			return .Pinky
		}
		return .None
	case has(w, "clavicle") || has(w, "collar") || has(w, "shoulder") || has(w, "shldr") || has(w, "scapula") || has(w, "wishbone"):
		return .Clavicle
	case has(w, "hand") || has(w, "wrist") || has(w, "palm"):
		return .Hand
	case has(w, "forearm") || has(w, "lowerarm") || has(w, "armlower") || has(w, "forarm") || has(w, "elbow"):
		return .Forearm
	case has(w, "upperarm") || has(w, "armupper") || has(w, "humerus") || has(w, "uparm") ||
	     has(w, "armstretch") || has(w, "frontarm") || has(w, "hindarm") || has(w, "backarm") ||
	     bare == "arm":
		return .Upper_Arm
	case has(w, "thigh") || has(w, "upleg") || has(w, "upperleg") || has(w, "legupper") ||
	     has(w, "femur") || has(w, "hindquarter") || has(w, "coxa") || has(w, "trochanter"):
		return .Thigh
	case has(w, "foot") || has(w, "feet") || has(w, "ankle") || has(w, "paw") || has(w, "hoof"):
		return .Foot
	case has(w, "calf") || has(w, "lowerleg") || has(w, "leglower") || has(w, "lowleg") || has(w, "downleg") ||
	     has(w, "shin") || has(w, "tibia") || has(w, "fibula") || has(w, "knee") || has(w, "stifle") ||
	     has(w, "patella") || has(w, "hock") || has(w, "tarsus") || has(w, "metatarsus") ||
	     has(w, "carpus") || has(w, "metacarpus") || has(w, "cannon") || has(w, "fetlock") ||
	     has(w, "pastern") || has(w, "foreleg") || has(w, "hindleg") || has(w, "frontleg") ||
	     has(w, "backleg") || has(w, "rearleg") || has(w, "midleg") || has(w, "middleleg") ||
	     has(w, "legstretch") || has(w, "frontulna") || has(w, "frontradius") ||
	     has(w, "hindulna") || has(w, "hindradius") || bare == "leg" ||
	     has(w, "leg0") || has(w, "leg1") || has(w, "leg2") || has(w, "leg3") || has(w, "leg4"):
		return .Calf
	case has(w, "pelvis") || has(w, "hips") || bare == "hip" || has(w, "sacrum"):
		return side == .None ? .Hips : .Thigh
	}
	return .None
}

@(private)
equal_fold :: proc(a, b: string) -> bool {
	return strings.equal_fold(a, b)
}

@(private)
is_alnum :: proc(c: byte) -> bool {
	return is_digit(c) || is_lower(c) || is_upper(c)
}

@(private)
is_digit :: proc(c: byte) -> bool {
	return c >= '0' && c <= '9'
}

@(private)
is_lower :: proc(c: byte) -> bool {
	return c >= 'a' && c <= 'z'
}

@(private)
is_upper :: proc(c: byte) -> bool {
	return c >= 'A' && c <= 'Z'
}

@(private)
is_number :: proc(w: string) -> bool {
	return len(w) > 0 && is_digit(w[0])
}

@(private)
all_digits :: proc(w: string) -> bool {
	for c in transmute([]byte)w {
		if !is_digit(c) {
			return false
		}
	}
	return len(w) > 0
}

@(private)
parse_small :: proc(w: string) -> int {
	n := 0
	for c in transmute([]byte)w {
		if n < 100_000 {
			n = n * 10 + int(c - '0')
		}
	}
	return n
}

// ---- presets ------------------------------------------------------------------

// Whether a bone name, after one of the preset's prefixes, is the given name.
// In a prefix, # stands for any digits and * for any letters and digits.
preset_name_matches :: proc(preset: Preset, bone, name: string) -> bool {
	base := bone
	if i := strings.last_index_any(base, ":|"); i >= 0 && !strings.contains_any(name, ":|") {
		base = base[i + 1:]
	}
	if strings.equal_fold(base, name) {
		return true
	}
	for prefix in preset.prefixes {
		if rest, ok := strip_prefix(bone, prefix); ok && strings.equal_fold(rest, name) {
			return true
		}
		if rest, ok := strip_prefix(base, prefix); ok && strings.equal_fold(rest, name) {
			return true
		}
	}
	return false
}

@(private)
strip_prefix :: proc(text, pattern: string) -> (rest: string, ok: bool) {
	t := 0
	for p := 0; p < len(pattern); p += 1 {
		switch pattern[p] {
		case '#':
			for t < len(text) && is_digit(text[t]) {
				t += 1
			}
		case '*':
			if t >= len(text) || !is_alnum(text[t]) {
				return "", false
			}
			// Letters and digits up to the pattern's next literal.
			next: byte = 0
			if p + 1 < len(pattern) {
				next = pattern[p + 1]
			}
			for t < len(text) && is_alnum(text[t]) && text[t] != next {
				t += 1
			}
		case:
			if t >= len(text) || to_lower(text[t]) != to_lower(pattern[p]) {
				return "", false
			}
			t += 1
		}
	}
	return text[t:], true
}

@(private)
to_lower :: proc(c: byte) -> byte {
	return is_upper(c) ? c + 32 : c
}

// The mapping a preset gives a skeleton: for each role, the first of its names
// that a bone has. A bone given to several roles keeps the later one, so a
// short spine's top bone stays the chest. When nearly every bone ends in
// _<number>, as converters number nodes (pelvis_78), the numbers are ignored.
preset_mapping :: proc(preset: Preset, skeleton: Skeleton) -> (mapping: Bone_Mapping) {
	names := make([]string, len(skeleton.bones), context.temp_allocator)
	stripped := make([]string, len(skeleton.bones), context.temp_allocator)
	numbered := 0
	for bone, i in skeleton.bones {
		names[i] = bone.name
		stripped[i] = bone.name
		cut := strings.last_index_byte(bone.name, '_')
		if cut > 0 && all_digits(bone.name[cut + 1:]) {
			stripped[i] = bone.name[:cut]
			numbered += 1
		}
	}
	if numbered * 10 >= len(skeleton.bones) * 9 {
		names = stripped
	}
	// Clothing can bring its own partial copy of the body skeleton. Resolve
	// each waist separately: mixing the first arms with another rig's head
	// breaks the hierarchy even when every name was found.
	hips := make([dynamic]int, context.temp_allocator)
	for entry in preset.bones {
		if entry.role != .Hips {
			continue
		}
		for name, i in names {
			if preset_name_matches(preset, name, entry.name) {
				append(&hips, i)
			}
		}
		if len(hips) > 0 {
			break
		}
	}
	if len(hips) < 2 {
		return match_preset_names(preset, names)
	}
	branch := make([]int, len(names), context.temp_allocator)
	slice.fill(branch, -1)
	for hip, i in hips {
		branch[hip] = i
	}
	groups := make([][dynamic]int, len(hips), context.temp_allocator)
	for _, i in names {
		for b := i; b >= 0; b = skeleton.bones[b].parent {
			if k := branch[b]; k >= 0 {
				branch[i] = k
				append(&groups[k], i)
				break
			}
		}
	}
	best := -1
	for group in groups {
		candidate := match_preset_names(preset, names, group[:])
		score := core_mapped(candidate) * len(Role)
		for b in candidate.bones {
			score += int(b >= 0)
		}
		if mapping_violations(candidate, skeleton) == 0 {
			score += len(Role) * len(Role)
		}
		if score > best {
			mapping, best = candidate, score
		}
	}
	return
}

@(private = "file")
match_preset_names :: proc(preset: Preset, names: []string, group: []int = nil) -> (mapping: Bone_Mapping) {
	mapping = mapping_empty()
	for entry in preset.bones {
		if mapping.bones[entry.role] >= 0 {
			continue
		}
		for j in 0 ..< (group == nil ? len(names) : len(group)) {
			i := group == nil ? j : group[j]
			if preset_name_matches(preset, names[i], entry.name) {
				mapping.bones[entry.role] = i
				mapping.confidence[entry.role] = 1
				break
			}
		}
	}
	for role in Role {
		b := mapping.bones[role]
		if b < 0 {
			continue
		}
		for later in Role {
			if later > role && mapping.bones[later] == b {
				mapping.bones[role] = -1
				mapping.confidence[role] = 0
				break
			}
		}
	}
	return
}

// Pairs of roles where the second's bone must sit below the first's.
@(private)
CHAINS :: [?][2]Role {
	{.Hips, .Spine_1},
	{.Spine_1, .Spine_3},
	{.Spine_3, .Neck},
	{.Neck, .Head},
	{.Hips, .Thigh_L},
	{.Thigh_L, .Calf_L},
	{.Calf_L, .Foot_L},
	{.Foot_L, .Toe_L},
	{.Hips, .Thigh_R},
	{.Thigh_R, .Calf_R},
	{.Calf_R, .Foot_R},
	{.Foot_R, .Toe_R},
	{.Spine_1, .Upper_Arm_L},
	{.Upper_Arm_L, .Forearm_L},
	{.Forearm_L, .Hand_L},
	{.Spine_1, .Upper_Arm_R},
	{.Upper_Arm_R, .Forearm_R},
	{.Forearm_R, .Hand_R},
}

is_ancestor :: proc(skeleton: Skeleton, ancestor, bone: int) -> bool {
	for b := skeleton.bones[bone].parent; b >= 0; b = skeleton.bones[b].parent {
		if b == ancestor {
			return true
		}
	}
	return false
}

// How many mapped role pairs break the hierarchy (a forearm not below its upper arm).
mapping_violations :: proc(mapping: Bone_Mapping, skeleton: Skeleton) -> int {
	bad := 0
	for pair in CHAINS {
		a, b := mapping.bones[pair[0]], mapping.bones[pair[1]]
		// MMD splits the body at its centre: the lower body (hips) and the
		// upper body (spine) are siblings, not parent and child.
		siblings := pair == {.Hips, .Spine_1} && a >= 0 && b >= 0 && skeleton.bones[a].parent == skeleton.bones[b].parent
		if a >= 0 && b >= 0 && !siblings && !is_ancestor(skeleton, a, b) {
			bad += 1
		}
	}
	return bad
}

core_mapped :: proc(mapping: Bone_Mapping) -> int {
	n := 0
	for role in Role.Hips ..= LAST_CORE_ROLE {
		if mapping.bones[role] >= 0 {
			n += 1
		}
	}
	return n
}

// How many core roles a preset must name, out of 22, to be taken for the rig.
PRESET_MIN_CORE :: 18

// ---- detection ----------------------------------------------------------------

// Maps a skeleton to the canonical humanoid: the best preset when one names
// most of its core roles without breaking the hierarchy, completed by the
// structure; otherwise by structure and names alone. preset is "" for the latter.
detect_mapping :: proc(skeleton: Skeleton, presets: []Preset) -> (mapping: Bone_Mapping, preset: string) {
	if model.deformation_cloud(skeleton) {
		return mapping_empty(), ""
	}
	context.allocator = context.temp_allocator
	rig := analyze(skeleton)
	auto := structural_mapping(rig)

	best_score, best_prefixed := -1, false
	for p in presets {
		m := preset_mapping(p, skeleton)
		core := core_mapped(m)
		if core < PRESET_MIN_CORE || mapping_violations(m, skeleton) > 0 {
			continue
		}
		// The most specific preset knows the most of the rig's bones: its
		// roles, then its twist bones (the s&box Human's over the generic
		// s&box preset's); among equals, the one whose roles the rig has most
		// of (the Citizen, without pinkies, over the Human), then the one
		// whose prefix the rig's hips carry (Mixamo's mixamorig: over HumanIK's
		// bare names, HumanIK's Character1_ over Mixamo's).
		total := 0
		for b in m.bones {
			total += int(b >= 0)
		}
		for twist in p.twist_bones {
			for bone in skeleton.bones {
				if preset_name_matches(p, bone.name, twist.name) {
					total += 1
					break
				}
			}
		}
		named := make(map[Role]bool, len(Role), context.temp_allocator)
		for b in p.bones {
			named[b.role] = true
		}
		score := core * 1_000_000 + total * 1000 + min(total, len(named)) * 999 / max(len(named), 1)
		prefixed := carries_prefix(p, skeleton, m.bones[.Hips])
		if score > best_score || (score == best_score && prefixed && !best_prefixed) {
			best_score, best_prefixed = score, prefixed
			mapping = m
			preset = p.name
		}
	}
	if best_score < 0 {
		settle_mapping(&auto, rig)
		return auto, ""
	}
	complete_mapping(&mapping, auto, rig)
	spread_spine(&mapping, skeleton, rig.position)
	return mapping, preset
}

// A spine role whose joint sits on that of the role below it (ValveBiped's Spine1
// on its Spine in some rigs, a bone of no length) moves to a free joint of
// the trunk between it and the role above, the one nearest halfway. The
// character then bends where its own skeleton does, and the joint left
// behind turns with the one it sits on.
spread_spine :: proc(mapping: ^Bone_Mapping, skeleton: Skeleton, position: [][3]f32) {
	hips, head := mapping.bones[.Hips], mapping.bones[.Head]
	if hips < 0 || head < 0 || len(position) != len(skeleton.bones) {
		return
	}
	close := linalg.length(position[head] - position[hips]) * 0.005
	used := make([]bool, len(skeleton.bones), context.temp_allocator)
	for b in mapping.bones {
		if b >= 0 {
			used[b] = true
		}
	}
	for step in ([2][3]Role{{.Hips, .Spine_1, .Spine_2}, {.Spine_1, .Spine_2, .Spine_3}}) {
		below, at, above := mapping.bones[step[0]], mapping.bones[step[1]], mapping.bones[step[2]]
		if below < 0 || at < 0 || above < 0 || linalg.length(position[at] - position[below]) > close {
			continue
		}
		middle := (position[below] + position[above]) / 2
		best, best_d := -1, max(f32)
		for b := skeleton.bones[above].parent; b >= 0 && b != at; b = skeleton.bones[b].parent {
			if used[b] || linalg.length(position[b] - position[below]) <= close || linalg.length(position[b] - position[above]) <= close {
				continue
			}
			if d := linalg.length(position[b] - middle); d < best_d {
				best, best_d = b, d
			}
		}
		if best >= 0 {
			used[at], used[best] = false, true
			mapping.bones[step[1]] = best
		}
	}
}

// The mapping one preset gives a skeleton, completed by its structure and
// settled as a detected preset's is (the spine spread over unused bones,
// roles the rig has no bone for marked absent).
apply_preset :: proc(skeleton: Skeleton, preset: Preset) -> Bone_Mapping {
	context.allocator = context.temp_allocator
	rig := analyze(skeleton)
	mapping := preset_mapping(preset, skeleton)
	complete_mapping(&mapping, structural_mapping(rig), rig)
	spread_spine(&mapping, skeleton, rig.position)
	return mapping
}

// Fills what a preset does not name from the structure, unless that bone
// already plays another role, then settles the trunk and the limbs' ends.
@(private)
complete_mapping :: proc(mapping: ^Bone_Mapping, auto: Bone_Mapping, rig: Rig) {
	for role in Role {
		if mapping.bones[role] >= 0 || auto.bones[role] < 0 {
			continue
		}
		taken := false
		for b in mapping.bones {
			taken ||= b == auto.bones[role]
		}
		if !taken {
			mapping.bones[role] = auto.bones[role]
			mapping.confidence[role] = auto.confidence[role]
		}
	}
	settle_mapping(mapping, rig)
}

// Whether a bone's name, or its part after a namespace, starts with one of the
// preset's prefixes.
@(private)
carries_prefix :: proc(preset: Preset, skeleton: Skeleton, bone: int) -> bool {
	if bone < 0 {
		return false
	}
	name := skeleton.bones[bone].name
	base := name
	if i := strings.last_index_any(base, ":|"); i >= 0 {
		base = base[i + 1:]
	}
	for prefix in preset.prefixes {
		if _, ok := strip_prefix(name, prefix); ok {
			return true
		}
		if _, ok := strip_prefix(base, prefix); ok {
			return true
		}
	}
	return false
}

// Maps by structure, checked against names: hips are the root-most bone with a
// mirrored pair of legs and a spine; the spine runs up the middle to the head;
// the arms hang off the spine bone with the other mirrored pair.
structural_mapping :: proc(rig: Rig) -> (mapping: Bone_Mapping) {
	mapping = mapping_empty()
	hips := find_hips(rig)
	if hips < 0 {
		return name_mapping(rig)
	}
	set(&mapping, rig, .Hips, hips)

	trunk := trunk_path(rig, hips)
	// The chest: the first trunk bone an arm hangs from, below one named for
	// the neck (a mech's shoulders on its neck).
	chest, head_at := -1, len(trunk) - 1
	for b, k in trunk[1:] {
		for c in rig.children[b] {
			if !on_path(trunk, c) && !is_central(rig, c) && rig.count[c] >= 3 && height_of(rig, c) > height_of(rig, hips) {
				chest = k + 1
				break
			}
		}
		if chest >= 0 {
			break
		}
	}
	for chest > 1 && rig.names[trunk[chest]].kind == .Neck {
		chest -= 1
	}
	for k in 1 ..< len(trunk) {
		if rig.names[trunk[k]].kind == .Head {
			head_at = k
			break
		}
	}
	if chest < 0 {
		// No arms: the spine ends below the neck, the bone before the head's two.
		chest = max(head_at - 2, 1)
	}
	if chest >= len(trunk) {
		chest = len(trunk) - 1
	}
	spine := trunk[1:chest + 1]
	if len(spine) > 0 {
		set(&mapping, rig, .Spine_1, spine[0])
		set(&mapping, rig, .Spine_3, spine[len(spine) - 1])
		if len(spine) >= 3 {
			set(&mapping, rig, .Spine_2, spine[len(spine) / 2])
		}
	}
	// Neck and head: after the chest; the head is named, or the first branch
	// point, or the last bone with children.
	above := trunk[chest + 1:]
	if len(above) > 0 {
		head := -1
		for b in above {
			if rig.names[b].kind == .Head {
				head = b
				break
			}
		}
		if head < 0 {
			for b in above[1:] {
				if len(rig.children[b]) >= 2 {
					head = b
					break
				}
			}
		}
		if head < 0 {
			// The last bone up the middle, short of a marker for the head's top.
			for b in above {
				if !is_end(rig, b) {
					head = b
				}
			}
		}
		if head < 0 {
			head = above[len(above) - 1]
		}
		if head != above[0] {
			set(&mapping, rig, .Neck, above[0])
		}
		set(&mapping, rig, .Head, head)
	}

	// Legs: the mirrored pair off the hips that reaches the ground; failing
	// that, the side chains off the hips the profile takes for legs (feet
	// within its ground touch, on a body whose shins come in short).
	for reach in ([2]f32{0.15, GROUND_TOUCH}) {
		for c in rig.children[hips] {
			if on_path(trunk, c) || is_central(rig, c) || rig.names[c].helper || rig.lowest[c] - rig.ground > reach * rig.height {
				continue
			}
			map_leg(&mapping, rig, c)
		}
	}
	// Arms: off the chest's side, or any trunk bone above the hips.
	if chest > 0 {
		for b in trunk[1:] {
			for c in rig.children[b] {
				if on_path(trunk, c) || is_central(rig, c) || rig.count[c] < 3 {
					continue
				}
				if rig.lowest[c] - rig.ground < 0.15 * rig.height && height_of(rig, b) < 0.75 * rig.height {
					continue
				}
				map_arm(&mapping, rig, c)
			}
		}
	}
	settle_standing(&mapping, rig, trunk)
	return
}

// On a standing body the structure alone settles the core roles: a bone whose
// name says nothing of its role, or names the part beside it (a torso joint as
// the hips, a pelvis as the first spine bone, the last neck joint as the
// head), is near sure.
@(private)
settle_standing :: proc(mapping: ^Bone_Mapping, rig: Rig, trunk: []int) {
	if len(trunk) < 2 || !is_upright(rig, trunk) {
		return
	}
	for role in Role.Hips ..= LAST_CORE_ROLE {
		bone := mapping.bones[role]
		if bone < 0 || mapping.confidence[role] >= 1 {
			continue
		}
		kind := rig.names[bone].kind
		expected := role_kind(role)
		switch {
		case kind == .None:
			mapping.confidence[role] = 0.9
		case (expected == .Hips && kind == .Spine) || (expected == .Spine && kind == .Hips) || (expected == .Head && kind == .Neck):
			mapping.confidence[role] = 0.85
		}
	}
}

// Completes the trunk and the limbs' ends from the tree, for a preset's
// mapping as for the structure's. The spine roles spread over the bones from
// the hips up to the one the arms hang from when the mapping leaves some
// unused (CMU's LowerBack under Mixamo's Spine and Spine1). Roles the rig has
// no bone for are surely absent (sure, no bone): a middle spine bone on a
// spine of two, a neck when the head sits on the bone the arms hang from, a
// clavicle when the arm hangs straight off the spine, a toe when the foot
// ends the leg.
@(private)
settle_mapping :: proc(mapping: ^Bone_Mapping, rig: Rig) {
	skeleton := rig.skeleton
	if path := mapped_trunk(skeleton, mapping^, mapping.bones[.Hips], context.temp_allocator); len(path) >= 2 {
		between := path[1:len(path) - 1]
		attach := -1
		for pair in ([2][2]Role{{.Clavicle_L, .Upper_Arm_L}, {.Clavicle_R, .Upper_Arm_R}}) {
			arm := mapping.bones[pair[0]] >= 0 ? mapping.bones[pair[0]] : mapping.bones[pair[1]]
			if arm < 0 {
				continue
			}
			if k, found := slice.linear_search(between, skeleton.bones[arm].parent); found {
				attach = max(attach, k)
			}
		}
		top := len(between)
		if k, found := slice.linear_search(between, mapping.bones[.Neck]); found {
			top = k
		} else if attach >= 0 {
			top = attach + 1
		}
		spine := make([dynamic]int, context.temp_allocator)
		for b in between[:top] {
			if !rig.names[b].helper {
				append(&spine, b)
			}
		}
		settle_spine(mapping, rig, spine[:])
		if mapping.bones[.Neck] < 0 && attach >= 0 && attach == len(between) - 1 {
			mapping.confidence[.Neck] = 1
		}
		for pair in ([2][2]Role{{.Clavicle_L, .Upper_Arm_L}, {.Clavicle_R, .Upper_Arm_R}}) {
			upper := mapping.bones[pair[1]]
			if mapping.bones[pair[0]] < 0 && upper >= 0 && on_path(path, skeleton.bones[upper].parent) {
				mapping.confidence[pair[0]] = 1
			}
		}
	}
	for pair in ([2][2]Role{{.Foot_L, .Toe_L}, {.Foot_R, .Toe_R}}) {
		foot := mapping.bones[pair[0]]
		if foot < 0 || mapping.bones[pair[1]] >= 0 {
			continue
		}
		bare := true
		for c in rig.children[foot] {
			bare &&= len(rig.children[c]) == 0 && (is_end(rig, c) || rig.names[c].helper)
		}
		if bare {
			mapping.confidence[pair[1]] = 1
		}
	}
}

// Spreads the spine roles over a spine's bones, hips side first, when the
// mapping leaves bones of it unused while roles go without, and marks the
// roles a short spine has no bone for absent. Leaves a spine alone whose roles
// lie elsewhere (an MMD upper body beside the lower one) or whose bones play
// other roles.
@(private)
settle_spine :: proc(mapping: ^Bone_Mapping, rig: Rig, spine: []int) {
	ROLES :: [3]Role{.Spine_1, .Spine_2, .Spine_3}
	n := len(spine)
	if n == 0 {
		return
	}
	used := 0
	for role in Role {
		bone := mapping.bones[role]
		if bone < 0 {
			continue
		}
		is_spine := role == .Spine_1 || role == .Spine_2 || role == .Spine_3
		switch {
		case is_spine && slice.contains(spine, bone):
			used += 1
		case is_spine || slice.contains(spine, bone):
			return
		}
	}
	if used < min(n, 3) {
		before := mapping^
		picks := [3]int{spine[0], n >= 3 ? spine[n / 2] : -1, n >= 2 ? spine[n - 1] : -1}
		for role, k in ROLES {
			bone := picks[k]
			mapping.bones[role] = bone
			mapping.confidence[role] = 0
			if bone < 0 {
				continue
			}
			// As sure as the bone was in the role it had, else as its name says.
			sure: f32 = -1
			for r in ROLES {
				if before.bones[r] == bone {
					sure = max(sure, before.confidence[r])
				}
			}
			if sure < 0 {
				#partial switch rig.names[bone].kind {
				case .Spine:
					sure = 1
				case .None:
					sure = 0.9
				case .Hips:
					sure = 0.85
				case:
					sure = 0.5
				}
			}
			mapping.confidence[role] = sure
		}
	}
	for role in ROLES {
		if mapping.bones[role] < 0 && (n == 1 || (n == 2 && role == .Spine_2)) {
			mapping.confidence[role] = 1
		}
	}
}

@(private)
on_path :: proc(path: []int, bone: int) -> bool {
	return slice.contains(path, bone)
}

// Gives a role a bone, more sure when the bone's name says the same.
@(private)
set :: proc(mapping: ^Bone_Mapping, rig: Rig, role: Role, bone: int) {
	if bone < 0 {
		return
	}
	mapping.bones[role] = bone
	name := rig.names[bone]
	expected := role_kind(role)
	switch {
	case name.kind == expected:
		mapping.confidence[role] = 1
	case name.kind == .None:
		mapping.confidence[role] = 0.75
	case:
		mapping.confidence[role] = 0.5
	}
}

role_kind :: proc(role: Role) -> Role_Kind {
	switch role {
	case .Hips:
		return .Hips
	case .Spine_1, .Spine_2, .Spine_3:
		return .Spine
	case .Neck:
		return .Neck
	case .Head:
		return .Head
	case .Clavicle_L, .Clavicle_R:
		return .Clavicle
	case .Upper_Arm_L, .Upper_Arm_R:
		return .Upper_Arm
	case .Forearm_L, .Forearm_R:
		return .Forearm
	case .Hand_L, .Hand_R:
		return .Hand
	case .Thigh_L, .Thigh_R:
		return .Thigh
	case .Calf_L, .Calf_R:
		return .Calf
	case .Foot_L, .Foot_R:
		return .Foot
	case .Toe_L, .Toe_R:
		return .Toe
	case .Thumb_1_L ..= .Thumb_3_L, .Thumb_1_R ..= .Thumb_3_R:
		return .Thumb
	case .Index_1_L ..= .Index_3_L, .Index_1_R ..= .Index_3_R:
		return .Index
	case .Middle_1_L ..= .Middle_3_L, .Middle_1_R ..= .Middle_3_R:
		return .Middle
	case .Ring_1_L ..= .Ring_3_L, .Ring_1_R ..= .Ring_3_R:
		return .Ring
	case .Pinky_1_L ..= .Pinky_3_L, .Pinky_1_R ..= .Pinky_3_R:
		return .Pinky
	}
	return .None
}

// The root-most bone with two mirrored children whose subtrees reach the
// ground, moved up the middle to a pair of hind legs whose feet stop a little
// higher (a deer's, folded at the hock), then to the bone that also carries
// the spine.
find_hips :: proc(rig: Rig) -> int {
	best, best_depth := -1, max(int)
	for list, b in rig.children {
		legs := 0
		for c in list {
			if !is_central(rig, c) && !rig.names[c].helper && rig.lowest[c] - rig.ground < 0.15 * rig.height && rig.count[c] >= 2 {
				legs += 1
			}
		}
		if legs < 2 && !(legs == 1 && rig.names[b].kind == .Hips) {
			continue
		}
		depth := 0
		for p := rig.skeleton.bones[b].parent; p >= 0; p = rig.skeleton.bones[p].parent {
			depth += 1
		}
		if depth < best_depth {
			best, best_depth = b, depth
		}
	}
	if best < 0 {
		// One leg or none: a bone named for the hips.
		for name, i in rig.names {
			if name.kind == .Hips {
				return i
			}
		}
		return -1
	}
	for p := rig.skeleton.bones[best].parent; p >= 0 && is_central(rig, p); p = rig.skeleton.bones[p].parent {
		legs := 0
		for c in rig.children[p] {
			if !is_central(rig, c) && !rig.names[c].helper && rig.lowest[c] - rig.ground < GROUND_TOUCH * rig.height && rig.count[c] >= 3 && has_mirror(rig, c) {
				legs += 1
			}
		}
		if legs >= 2 {
			best = p
		}
	}
	// Hips whose spine leaves from the bone above (a pelvis under the hips).
	for {
		has_spine := false
		for c in rig.children[best] {
			if is_central(rig, c) && rig.count[c] >= 3 {
				has_spine = true
			}
		}
		parent := rig.skeleton.bones[best].parent
		if has_spine || parent < 0 || !is_central(rig, parent) {
			break
		}
		best = parent
	}
	return best
}

// From the hips up the middle: at each bone, the central child with the most
// bones below it, leaving aside those whose bones lie mostly behind (a tail,
// even one that starts above the hips), until none is left.
trunk_path :: proc(rig: Rig, hips: int, allocator := context.temp_allocator) -> []int {
	path := make([dynamic]int, allocator)
	append(&path, hips)
	at := hips
	for {
		next, best := -1, 0
		for c in rig.children[at] {
			if !is_central(rig, c) {
				continue
			}
			if rig.names[c].kind == .Tail || rig.names[c].kind == .Jaw {
				continue
			}
			behind := linalg.dot(rig.subtree_center[c] - rig.position[at], rig.forward) < -0.1 * rig.height
			if behind && rig.names[c].kind != .Spine && rig.names[c].kind != .Neck && rig.names[c].kind != .Head {
				continue
			}
			if rig.count[c] > best {
				next, best = c, rig.count[c]
			}
		}
		if next < 0 {
			break
		}
		append(&path, next)
		if rig.names[next].kind == .Head {
			break
		}
		at = next
	}
	return path[:]
}

// Follows a limb from its first bone along the child with most bones below it
// (ties to the one farthest away), passing twist and helper bones where no
// other child goes on.
limb_chain :: proc(rig: Rig, first: int, allocator := context.temp_allocator) -> []int {
	chain := make([dynamic]int, allocator)
	at := first
	for {
		append(&chain, at)
		next, best, helper := -1, 0, true
		best_length: f32
		for c in rig.children[at] {
			if rig.names[c].helper && (len(rig.children[c]) == 0 || !helper) {
				continue
			}
			length := linalg.length(rig.position[c] - rig.position[at])
			if (helper && !rig.names[c].helper) || rig.count[c] > best || (rig.count[c] == best && length > best_length) {
				next, best, best_length, helper = c, rig.count[c], length, rig.names[c].helper
			}
		}
		if next < 0 {
			break
		}
		at = next
	}
	return chain[:]
}

@(private)
side_roles :: proc(rig: Rig, bone: int, left, right: Role) -> (Role, bool) {
	side := rig.names[bone].side
	if side == .None {
		side = side_of(rig, bone)
	}
	if side == .None {
		// A clavicle starting at the middle: the side its limb reaches to.
		a := linalg.dot(rig.subtree_center[bone] - rig.lateral * rig.center, rig.left)
		side = a > 0 ? .Left : .Right
	}
	switch side {
	case .Left:
		return left, true
	case .Right:
		return right, true
	case .None:
	}
	return {}, false
}

@(private)
map_leg :: proc(mapping: ^Bone_Mapping, rig: Rig, first: int) {
	thigh_role, ok := side_roles(rig, first, .Thigh_L, .Thigh_R)
	if !ok || mapping.bones[thigh_role] >= 0 {
		return
	}
	left := thigh_role == .Thigh_L
	chain := significant(rig, limb_chain(rig, first))
	if len(chain) < 2 {
		return
	}
	hips_height := height_of(rig, rig.skeleton.bones[first].parent)
	// The foot: the first bone near the ground, or a bone named for it.
	foot := -1
	for b, k in chain {
		if k > 0 && rig.names[b].kind == .Foot {
			foot = k
			break
		}
	}
	if foot < 0 && rig.names[chain[len(chain) - 1]].kind == .Calf {
		// A leg that stops at the shin, its foot a bone hung elsewhere for IK
		// (Quaternius's characters): the bone named for the foot at the shin's tip.
		shin := chain[len(chain) - 1]
		set(mapping, rig, left ? .Thigh_L : .Thigh_R, chain[len(chain) - 2])
		set(mapping, rig, left ? .Calf_L : .Calf_R, shin)
		set(mapping, rig, left ? .Foot_L : .Foot_R, detached_foot(rig, shin, left ? .Left : .Right))
		return
	}
	if foot < 0 {
		for b, k in chain {
			if k >= 2 && height_of(rig, b) < 0.2 * hips_height {
				foot = k
				break
			}
		}
	}
	if foot < 0 {
		foot = min(2, len(chain) - 1)
	}
	// The shin is the bone before the foot, or one named for it; the thigh
	// the bone before the shin, or the last one named for it above (a
	// hip joint before the thigh, a mech's or bird's leg with a third segment).
	calf := foot - 1
	for k in 1 ..< foot {
		if rig.names[chain[k]].kind == .Calf {
			calf = k
			break
		}
	}
	thigh := max(calf - 1, 0)
	for k in 0 ..< calf {
		if rig.names[chain[k]].kind == .Thigh {
			thigh = k
		}
	}
	set(mapping, rig, left ? .Thigh_L : .Thigh_R, chain[thigh])
	if calf > thigh {
		set(mapping, rig, left ? .Calf_L : .Calf_R, chain[calf])
	}
	set(mapping, rig, left ? .Foot_L : .Foot_R, chain[foot])
	if foot + 1 < len(chain) && !is_end(rig, chain[foot + 1]) {
		set(mapping, rig, left ? .Toe_L : .Toe_R, chain[foot + 1])
	}
}

// The bone named for the foot on a side that lies down a shin's line, less
// than twice the shin's length past it, though it hangs elsewhere in the
// tree; -1 when there is none.
@(private)
detached_foot :: proc(rig: Rig, shin: int, side: Side) -> int {
	knee := rig.skeleton.bones[shin].parent
	length := linalg.length(rig.position[shin] - rig.position[knee])
	if length <= 0 {
		return -1
	}
	along_shin := (rig.position[shin] - rig.position[knee]) / length
	best, best_off := -1, 0.6 * length
	for name, i in rig.names {
		if name.kind != .Foot || name.helper || (name.side != side && side_of(rig, i) != side) {
			continue
		}
		d := rig.position[i] - rig.position[shin]
		along := linalg.dot(d, along_shin)
		if off := linalg.length(d - along * along_shin); along > 0 && along < 2 * length && off < best_off {
			best, best_off = i, off
		}
	}
	return best
}

@(private)
map_arm :: proc(mapping: ^Bone_Mapping, rig: Rig, first: int) {
	upper_role, ok := side_roles(rig, first, .Upper_Arm_L, .Upper_Arm_R)
	if !ok || mapping.bones[upper_role] >= 0 {
		return
	}
	left := upper_role == .Upper_Arm_L
	full := limb_chain(rig, first)
	chain := significant(rig, full)
	if len(chain) < 2 {
		return
	}
	// The hand: named, or where three or more fingers branch, or the third bone
	// from the upper arm.
	hand := -1
	for b, k in chain {
		if rig.names[b].kind == .Hand {
			hand = k
			break
		}
	}
	if hand < 0 {
		for b, k in chain {
			if k >= 2 && fingers_of(rig, b) >= 3 {
				hand = k
				break
			}
		}
	}
	if hand < 0 {
		// Clavicle, upper arm, forearm, hand when there are four or more.
		hand = len(chain) >= 4 ? 3 : len(chain) - 1
	}
	if hand < 2 {
		return
	}
	set(mapping, rig, left ? .Hand_L : .Hand_R, chain[hand])
	set(mapping, rig, left ? .Forearm_L : .Forearm_R, chain[hand - 1])
	set(mapping, rig, left ? .Upper_Arm_L : .Upper_Arm_R, chain[hand - 2])
	if hand >= 3 {
		set(mapping, rig, left ? .Clavicle_L : .Clavicle_R, chain[hand - 3])
	}
	map_fingers(mapping, rig, chain[hand], left)
}

// Children of a bone that start chains of two or more bones.
@(private)
fingers_of :: proc(rig: Rig, bone: int) -> int {
	n := 0
	for c in rig.children[bone] {
		if rig.count[c] >= 2 && !rig.names[c].helper {
			n += 1
		}
	}
	return n
}

// A humanoid by its tree alone, for a rig whose pose and names show none (an
// auto-rig of a dancer: one knee raised, one arm overhead, bones numbered):
// the chest is the bone with two chains ending in hands of three fingers or
// more and another child, the neck; the hips are the bone below it with two
// more chains, the legs, whatever they reach; the head ends the neck's chain.
// Sides go by where the limbs lie. ok is false for any other tree.
topology_mapping :: proc(rig: Rig) -> (mapping: Bone_Mapping, ok: bool) {
	mapping = mapping_empty()
	for children, chest in rig.children {
		arms, hands: [2]int
		found, neck := 0, -1
		for c in children {
			if rig.names[c].helper {
				continue
			}
			hand := -1
			for b in limb_chain(rig, c) {
				if fingers_of(rig, b) >= 3 {
					hand = b
					break
				}
			}
			switch {
			case hand >= 0 && found < 2:
				arms[found], hands[found] = c, hand
				found += 1
			case neck < 0 || rig.count[c] > rig.count[neck]:
				neck = c
			}
		}
		if found != 2 || neck < 0 {
			continue
		}
		// Down from the chest through bones that carry nothing else.
		above := chest
		for hips := rig.skeleton.bones[chest].parent; hips >= 0; hips = rig.skeleton.bones[hips].parent {
			legs := make([dynamic]int, context.temp_allocator)
			for c in rig.children[hips] {
				if c != above && !rig.names[c].helper {
					append(&legs, c)
				}
			}
			if len(legs) == 0 {
				above = hips
				continue
			}
			if len(legs) != 2 {
				break
			}
			set_sure :: proc(mapping: ^Bone_Mapping, role: Role, bone: int) {
				mapping.bones[role] = bone
				mapping.confidence[role] = 1
			}
			set_sure(&mapping, .Hips, hips)
			head := limb_chain(rig, neck)
			set_sure(&mapping, .Head, head[len(head) - 1])
			// The left of each pair: the one further along the rig's left.
			l := linalg.dot(rig.position[hands[0]] - rig.position[hands[1]], rig.left) > 0 ? 0 : 1
			for side in 0 ..< 2 {
				hand := hands[side == 0 ? l : 1 - l]
				roles := side == 0 ? [4]Role{.Clavicle_L, .Upper_Arm_L, .Forearm_L, .Hand_L} : [4]Role{.Clavicle_R, .Upper_Arm_R, .Forearm_R, .Hand_R}
				forearm := rig.skeleton.bones[hand].parent
				upper := rig.skeleton.bones[forearm].parent
				set_sure(&mapping, roles[3], hand)
				set_sure(&mapping, roles[2], forearm)
				set_sure(&mapping, roles[1], upper)
				if root := arms[side == 0 ? l : 1 - l]; root != upper && root != forearm && root != hand {
					set_sure(&mapping, roles[0], root)
				}
			}
			l = linalg.dot(rig.position[legs[0]] - rig.position[legs[1]], rig.left) > 0 ? 0 : 1
			for side in 0 ..< 2 {
				chain := limb_chain(rig, legs[side == 0 ? l : 1 - l])
				roles := side == 0 ? [3]Role{.Thigh_L, .Calf_L, .Foot_L} : [3]Role{.Thigh_R, .Calf_R, .Foot_R}
				for b, k in chain[:min(len(chain), 3)] {
					set_sure(&mapping, roles[k], b)
				}
			}
			return mapping, true
		}
	}
	return mapping_empty(), false
}

// A chain without bones that only offset the next (shorter than 1% of the
// height) and without twist bones.
@(private)
significant :: proc(rig: Rig, chain: []int) -> []int {
	kept := make([dynamic]int, context.temp_allocator)
	for b, k in chain {
		if k > 0 && rig.names[b].helper && !is_end(rig, b) {
			continue
		}
		if k > 0 && k + 1 < len(chain) && linalg.length(rig.position[chain[k + 1]] - rig.position[b]) < 0.01 * rig.height {
			continue
		}
		append(&kept, b)
	}
	return kept[:]
}

// A chain's tip that only marks where the last bone ends.
@(private)
is_end :: proc(rig: Rig, bone: int) -> bool {
	if len(rig.children[bone]) > 0 {
		return false
	}
	w := rig.names[bone].words
	return strings.contains(w, "end") || strings.contains(w, "nub") || strings.contains(w, "tip") || strings.contains(w, "top") || strings.has_suffix(rig.skeleton.bones[bone].name, "_End")
}

@(private)
FINGER_ROLES := [5][2]Role {
	{.Thumb_1_L, .Thumb_1_R},
	{.Index_1_L, .Index_1_R},
	{.Middle_1_L, .Middle_1_R},
	{.Ring_1_L, .Ring_1_R},
	{.Pinky_1_L, .Pinky_1_R},
}

// Fingers by name, else the thumb as the finger standing apart and the others
// in order away from it; three segments each, after any metacarpal.
@(private)
map_fingers :: proc(mapping: ^Bone_Mapping, rig: Rig, hand: int, left: bool) {
	starts := make([dynamic]int, context.temp_allocator)
	for c in rig.children[hand] {
		if rig.count[c] >= 2 && !rig.names[c].helper {
			append(&starts, c)
		}
	}
	if len(starts) == 0 {
		return
	}
	finger := make([]int, len(starts), context.temp_allocator)
	named := true
	for s, i in starts {
		#partial switch rig.names[s].kind {
		case .Thumb:
			finger[i] = 0
		case .Index:
			finger[i] = 1
		case .Middle:
			finger[i] = 2
		case .Ring:
			finger[i] = 3
		case .Pinky:
			finger[i] = 4
		case:
			named = false
		}
	}
	if !named {
		// The thumb's root is farthest from the others'; the rest rank by
		// distance from it: index, middle, ring, pinky.
		thumb, farthest := 0, f32(-1)
		for s, i in starts {
			d: f32
			for t in starts {
				d += linalg.length(rig.position[s] - rig.position[t])
			}
			if d > farthest {
				thumb, farthest = i, d
			}
		}
		distance := make([]f32, len(starts), context.temp_allocator)
		for s, i in starts {
			distance[i] = i == thumb ? -1 : linalg.length(rig.position[s] - rig.position[starts[thumb]])
		}
		for i in 0 ..< len(starts) {
			rank := 0
			for j in 0 ..< len(starts) {
				rank += int(distance[j] < distance[i] || (distance[j] == distance[i] && j < i))
			}
			finger[i] = min(rank, 4)
		}
	}
	for s, i in starts {
		chain := limb_chain(rig, s)
		// Drop the tip marker, then a metacarpal when four remain.
		if len(chain) > 0 && is_end(rig, chain[len(chain) - 1]) {
			chain = chain[:len(chain) - 1]
		}
		if len(chain) >= 4 {
			chain = chain[1:]
		}
		base := FINGER_ROLES[finger[i]][left ? 0 : 1]
		for b, k in chain[:min(len(chain), 3)] {
			role := Role(int(base) + k)
			if mapping.bones[role] < 0 {
				set(mapping, rig, role, b)
				if rig.names[b].kind == role_kind(role) {
					mapping.confidence[role] = 1
				}
			}
		}
	}
}

// Without a skeleton shape to go on (no legs): each role from a bone whose
// name says it, at half confidence, near sure where the tree agrees (a hand
// below the forearm named so, a head below the neck); the spine bones named
// so, hips side first, the one the arms hang from the chest.
name_mapping :: proc(rig: Rig) -> (mapping: Bone_Mapping) {
	mapping = mapping_empty()
	spine := make([dynamic]int, context.temp_allocator)
	for name, i in rig.names {
		if name.helper {
			continue
		}
		side := name.side != .None ? name.side : side_of(rig, i)
		role: Role
		ok := true
		#partial switch name.kind {
		case .Hips:
			role = .Hips
		case .Spine:
			append(&spine, i)
			ok = false
		case .Neck:
			role = .Neck
		case .Head:
			role = .Head
		case .Clavicle:
			role = side == .Left ? .Clavicle_L : .Clavicle_R
		case .Upper_Arm:
			role = side == .Left ? .Upper_Arm_L : .Upper_Arm_R
		case .Forearm:
			role = side == .Left ? .Forearm_L : .Forearm_R
		case .Hand:
			role = side == .Left ? .Hand_L : .Hand_R
		case .Thigh:
			role = side == .Left ? .Thigh_L : .Thigh_R
		case .Calf:
			role = side == .Left ? .Calf_L : .Calf_R
		case .Foot:
			role = side == .Left ? .Foot_L : .Foot_R
		case .Toe:
			role = side == .Left ? .Toe_L : .Toe_R
		case:
			ok = false
		}
		if ok && mapping.bones[role] < 0 {
			mapping.bones[role] = i
			mapping.confidence[role] = 0.5
		}
	}
	// Bones come after their parents, so the spine runs hips side first when
	// it is one chain; otherwise its names say too little.
	chained := len(spine) > 0
	for k in 1 ..< len(spine) {
		chained &&= is_ancestor(rig.skeleton, spine[k - 1], spine[k])
	}
	if chained {
		n := len(spine)
		arms := false
		for role in ([]Role{.Clavicle_L, .Clavicle_R, .Upper_Arm_L, .Upper_Arm_R}) {
			arms ||= mapping.bones[role] >= 0 && is_ancestor(rig.skeleton, spine[n - 1], mapping.bones[role])
		}
		picks := [3]int{n > 1 || !arms ? spine[0] : -1, n >= 3 ? spine[n / 2] : -1, n > 1 || arms ? spine[n - 1] : -1}
		for role, k in ([3]Role{.Spine_1, .Spine_2, .Spine_3}) {
			if picks[k] >= 0 {
				mapping.bones[role] = picks[k]
				mapping.confidence[role] = 0.5
			}
		}
	}
	before := mapping
	for link in NAME_LINKS {
		a, b := before.bones[link[0]], before.bones[link[1]]
		if a >= 0 && b >= 0 && is_ancestor(rig.skeleton, a, b) {
			mapping.confidence[link[0]] = 0.9
			mapping.confidence[link[1]] = 0.9
		}
	}
	return
}

// Roles whose bones, each found by name, confirm each other when the second
// hangs below the first.
@(private)
NAME_LINKS :: [?][2]Role {
	{.Hips, .Spine_1},
	{.Spine_1, .Spine_2},
	{.Spine_2, .Spine_3},
	{.Spine_1, .Spine_3},
	{.Spine_3, .Neck},
	{.Neck, .Head},
	{.Spine_3, .Clavicle_L},
	{.Clavicle_L, .Upper_Arm_L},
	{.Upper_Arm_L, .Forearm_L},
	{.Forearm_L, .Hand_L},
	{.Spine_3, .Clavicle_R},
	{.Clavicle_R, .Upper_Arm_R},
	{.Upper_Arm_R, .Forearm_R},
	{.Forearm_R, .Hand_R},
	{.Hips, .Thigh_L},
	{.Thigh_L, .Calf_L},
	{.Calf_L, .Foot_L},
	{.Foot_L, .Toe_L},
	{.Hips, .Thigh_R},
	{.Thigh_R, .Calf_R},
	{.Calf_R, .Foot_R},
	{.Foot_R, .Toe_R},
}
