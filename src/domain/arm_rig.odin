package domain

// The Arm Retargeter's rigs: a port of sbox-humanoid-hand-retargeter's core
// (Code/Core: Skeleton, Mapping, Validation). Hands are found by name along
// the wrist's ancestry, with hints from 20 reference rig conventions; each
// digit keeps every joint it has, its metacarpal and its tip, and digits the
// names do not place are extras for review, never guessed. Positions are
// centimetres; a transform is a rotation then a translation, no scale.

import "core:math"
import "core:slice"
import "core:strings"
import "core:unicode"
import "core:unicode/utf8"

Hand_Side :: enum u8 {
	Left,
	Right,
}

HAND_SIDE_NAMES := [Hand_Side]string {
	.Left  = "Left",
	.Right = "Right",
}

Digit_Role :: enum u8 {
	Thumb,
	Index,
	Middle,
	Ring,
	Pinky,
	Extra,
}

DIGIT_ROLE_NAMES := [Digit_Role]string {
	.Thumb  = "Thumb",
	.Index  = "Index",
	.Middle = "Middle",
	.Ring   = "Ring",
	.Pinky  = "Pinky",
	.Extra  = "Extra",
}

// A rigid transform: p' = rotate(rot, p) + pos.
Arm_XForm :: struct {
	pos: [3]f32,
	rot: quaternion128,
}

ARM_IDENTITY :: Arm_XForm {
	rot = 1,
}

Arm_Bone :: struct {
	name:   string,
	// Before the bone in the skeleton; -1 for a root.
	parent: int,
	rest:   Arm_XForm,
}

// Bones with parents before children, their rest in model space and their
// children in skeleton order.
Arm_Skeleton :: struct {
	bones:      []Arm_Bone,
	rest_world: []Arm_XForm,
	children:   [][]int,
}

// One digit: its bending joints in order, and the optional metacarpal before
// them and tip after them (-1 for none). An extra digit names its slot.
Digit_Chain :: struct {
	role:       Digit_Role,
	extra_slot: string,
	segments:   []int,
	metacarpal: int,
	tip:        int,
}

// One hand and its arm; -1 for an arm joint the rig does not have.
Hand_Rig :: struct {
	side:      Hand_Side,
	wrist:     int,
	clavicle:  int,
	upper_arm: int,
	forearm:   int,
	digits:    []Digit_Chain,
	helpers:   []int,
}

// What detection proposed for a role and why; unselected ones stay visible.
Mapping_Candidate :: struct {
	side:       Maybe(Hand_Side),
	role:       string,
	bones:      []int,
	confidence: f32,
	reason:     string,
	selected:   bool,
}

Rig_Issue :: struct {
	code:    string,
	message: string,
	side:    Maybe(Hand_Side),
	// -1 when the issue is not about one bone.
	bone:    int,
}

Hand_Mapping :: struct {
	hands:        []Hand_Rig,
	candidates:   []Mapping_Candidate,
	issues:       []Rig_Issue,
	needs_review: bool,
}

// ---- math, as System.Numerics does it ------------------------------------------

arm_q :: proc(x, y, z, w: f32) -> quaternion128 {
	return quaternion(w = w, x = x, y = y, z = z)
}

// A unit rotation, or identity for a zero or non-finite one.
arm_normalize_q :: proc(q: quaternion128) -> quaternion128 {
	l := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
	if !arm_finite(l) || l < 1e-12 {
		return 1
	}
	s := 1 / math.sqrt(l)
	return arm_q(q.x * s, q.y * s, q.z * s, q.w * s)
}

arm_conj :: proc(q: quaternion128) -> quaternion128 {
	return arm_q(-q.x, -q.y, -q.z, q.w)
}

arm_finite :: proc(v: f32) -> bool {
	return !math.is_nan(v) && !math.is_inf(v)
}

arm_finite3 :: proc(v: [3]f32) -> bool {
	return arm_finite(v.x) && arm_finite(v.y) && arm_finite(v.z)
}

arm_rotate :: proc(q: quaternion128, v: [3]f32) -> [3]f32 {
	x2 := q.x + q.x
	y2 := q.y + q.y
	z2 := q.z + q.z
	wx2 := q.w * x2
	wy2 := q.w * y2
	wz2 := q.w * z2
	xx2 := q.x * x2
	xy2 := q.x * y2
	xz2 := q.x * z2
	yy2 := q.y * y2
	yz2 := q.y * z2
	zz2 := q.z * z2
	return {
		v.x * (1 - yy2 - zz2) + v.y * (xy2 - wz2) + v.z * (xz2 + wy2),
		v.x * (xy2 + wz2) + v.y * (1 - xx2 - zz2) + v.z * (yz2 - wx2),
		v.x * (xz2 - wy2) + v.y * (yz2 + wx2) + v.z * (1 - xx2 - yy2),
	}
}

arm_dot :: proc(a, b: [3]f32) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z
}

arm_cross :: proc(a, b: [3]f32) -> [3]f32 {
	return {a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x}
}

arm_length2 :: proc(v: [3]f32) -> f32 {
	return arm_dot(v, v)
}

arm_length :: proc(v: [3]f32) -> f32 {
	return math.sqrt(arm_dot(v, v))
}

arm_distance :: proc(a, b: [3]f32) -> f32 {
	return arm_length(a - b)
}

arm_normalize :: proc(v: [3]f32) -> [3]f32 {
	return v / arm_length(v)
}

arm_compose :: proc(parent, local: Arm_XForm) -> Arm_XForm {
	return {parent.pos + arm_rotate(parent.rot, local.pos), arm_normalize_q(parent.rot * local.rot)}
}

arm_inverse :: proc(x: Arm_XForm) -> Arm_XForm {
	r := arm_conj(arm_normalize_q(x.rot))
	return {-arm_rotate(r, x.pos), r}
}

arm_to_local :: proc(parent_world, world: Arm_XForm) -> Arm_XForm {
	return arm_compose(arm_inverse(parent_world), world)
}

arm_axis_angle :: proc(axis: [3]f32, angle: f32) -> quaternion128 {
	s := math.sin(angle * 0.5)
	return arm_q(axis.x * s, axis.y * s, axis.z * s, math.cos(angle * 0.5))
}

// System.Numerics' Quaternion.CreateFromRotationMatrix on a row-vector basis:
// the rows are the images of X, Y and Z.
arm_from_rows :: proc(x, y, z: [3]f32) -> quaternion128 {
	m11, m12, m13 := x.x, x.y, x.z
	m21, m22, m23 := y.x, y.y, y.z
	m31, m32, m33 := z.x, z.y, z.z
	trace := m11 + m22 + m33
	if trace > 0 {
		s := math.sqrt(trace + 1)
		w := s * 0.5
		s = 0.5 / s
		return arm_q((m23 - m32) * s, (m31 - m13) * s, (m12 - m21) * s, w)
	}
	if m11 >= m22 && m11 >= m33 {
		s := math.sqrt(1 + m11 - m22 - m33)
		inv := 0.5 / s
		return arm_q(0.5 * s, (m12 + m21) * inv, (m13 + m31) * inv, (m23 - m32) * inv)
	}
	if m22 > m33 {
		s := math.sqrt(1 + m22 - m11 - m33)
		inv := 0.5 / s
		return arm_q((m21 + m12) * inv, 0.5 * s, (m32 + m23) * inv, (m31 - m13) * inv)
	}
	s := math.sqrt(1 + m33 - m11 - m22)
	inv := 0.5 / s
	return arm_q((m31 + m13) * inv, (m32 + m23) * inv, 0.5 * s, (m12 - m21) * inv)
}

// The shortest rotation taking direction a onto b.
arm_from_to :: proc(a, b: [3]f32) -> quaternion128 {
	if arm_length2(a) < 1e-12 || arm_length2(b) < 1e-12 {
		return 1
	}
	an := arm_normalize(a)
	bn := arm_normalize(b)
	d := arm_dot(an, bn)
	if d >= 1 - 1e-8 {
		return 1
	}
	if d <= -1 + 1e-7 {
		return arm_axis_angle(arm_perpendicular(an), math.PI)
	}
	c := arm_cross(an, bn)
	return arm_normalize_q(arm_q(c.x, c.y, c.z, 1 + d))
}

arm_perpendicular :: proc(unit: [3]f32) -> [3]f32 {
	p := arm_cross(unit, {1, 0, 0})
	if arm_length2(p) < 1e-6 {
		p = arm_cross(unit, {0, 1, 0})
	}
	return arm_normalize(p)
}

// q = swing * twist, the twist about axis.
arm_swing_twist :: proc(q: quaternion128, twist_axis: [3]f32) -> (swing, twist: quaternion128) {
	axis := arm_normalize(twist_axis)
	n := arm_normalize_q(q)
	projection := n.x * axis.x + n.y * axis.y + n.z * axis.z
	twist = arm_normalize_q(arm_q(axis.x * projection, axis.y * projection, axis.z * projection, n.w))
	swing = arm_normalize_q(n * arm_conj(twist))
	return
}

// The angle between two rotations, 0 to pi, the same for q and -q.
arm_angle_between_q :: proc(a, b: quaternion128) -> f32 {
	d := arm_conj(arm_normalize_q(a)) * arm_normalize_q(b)
	sin_half := math.sqrt(d.x * d.x + d.y * d.y + d.z * d.z)
	return 2 * math.atan2(sin_half, abs(d.w))
}

arm_angle_between :: proc(a, b: [3]f32) -> f32 {
	if arm_length2(a) < 1e-12 || arm_length2(b) < 1e-12 {
		return 0
	}
	return math.atan2(arm_length(arm_cross(a, b)), arm_dot(a, b))
}

arm_q_dot :: proc(a, b: quaternion128) -> f32 {
	return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w
}

// ---- skeletons ------------------------------------------------------------------

// A skeleton from bones in any order whose parents are named: placed so every
// parent comes first, keeping the given order among bones that are ready.
arm_skeleton_make :: proc(names: []string, parents: []string, rests: []Arm_XForm, allocator := context.allocator) -> (s: Arm_Skeleton, error: string) {
	context.allocator = allocator
	n := len(names)
	index := make(map[string]int, n, context.temp_allocator)
	for name, i in names {
		if name == "" {
			return {}, "a bone has no name"
		}
		if name in index {
			return {}, strings.concatenate({"duplicate bone name '", name, "'"})
		}
		index[name] = i
	}
	for p, i in parents {
		if p != "" && !(p in index) {
			return {}, strings.concatenate({"bone '", names[i], "' names an unknown parent '", p, "'"})
		}
		if p == names[i] {
			return {}, strings.concatenate({"bone '", names[i], "' is its own parent"})
		}
	}
	placed := make([]int, n, context.temp_allocator)
	slice.fill(placed, -1)
	order := make([dynamic]int, 0, n, context.temp_allocator)
	for len(order) < n {
		progressed := false
		for i in 0 ..< n {
			if placed[i] >= 0 {
				continue
			}
			if parents[i] != "" && placed[index[parents[i]]] < 0 {
				continue
			}
			placed[i] = len(order)
			append(&order, i)
			progressed = true
		}
		if !progressed {
			return {}, "the bone hierarchy has a cycle"
		}
	}
	bones := make([]Arm_Bone, n)
	for k, at in order {
		parent := parents[k] == "" ? -1 : placed[index[parents[k]]]
		bones[at] = {names[k], parent, rests[k]}
	}
	return arm_skeleton_from(bones), ""
}

// A skeleton from bones already ordered parents first.
arm_skeleton_from :: proc(bones: []Arm_Bone, allocator := context.allocator) -> Arm_Skeleton {
	context.allocator = allocator
	n := len(bones)
	world := make([]Arm_XForm, n)
	counts := make([]int, n, context.temp_allocator)
	for b, i in bones {
		world[i] = b.parent < 0 ? b.rest : arm_compose(world[b.parent], b.rest)
		if b.parent >= 0 {
			counts[b.parent] += 1
		}
	}
	children := make([][]int, n)
	for &c, i in children {
		c = make([]int, counts[i])
		counts[i] = 0
	}
	for b, i in bones {
		if b.parent >= 0 {
			children[b.parent][counts[b.parent]] = i
			counts[b.parent] += 1
		}
	}
	return {bones = bones, rest_world = world, children = children}
}

arm_bone_index :: proc(s: Arm_Skeleton, name: string) -> int {
	for b, i in s.bones {
		if b.name == name {
			return i
		}
	}
	return -1
}

// Whether child is strictly below ancestor.
arm_descends :: proc(s: Arm_Skeleton, child, ancestor: int) -> bool {
	for p := s.bones[child].parent; p >= 0; p = s.bones[p].parent {
		if p == ancestor {
			return true
		}
	}
	return false
}

// Model-space transforms of a pose given as locals.
arm_to_world :: proc(s: Arm_Skeleton, locals: []Arm_XForm, out: []Arm_XForm) {
	for b, i in s.bones {
		out[i] = b.parent < 0 ? locals[i] : arm_compose(out[b.parent], locals[i])
	}
}

arm_rest_locals :: proc(s: Arm_Skeleton, allocator := context.allocator) -> []Arm_XForm {
	out := make([]Arm_XForm, len(s.bones), allocator)
	for b, i in s.bones {
		out[i] = b.rest
	}
	return out
}

// Every bone of a digit: metacarpal, segments, tip.
digit_bones :: proc(d: Digit_Chain, allocator := context.temp_allocator) -> []int {
	out := make([dynamic]int, 0, len(d.segments) + 2, allocator)
	if d.metacarpal >= 0 {
		append(&out, d.metacarpal)
	}
	append(&out, ..d.segments)
	if d.tip >= 0 {
		append(&out, d.tip)
	}
	return out[:]
}

// A digit's role key: its role's name, or Extra:<slot>.
digit_key :: proc(d: Digit_Chain, allocator := context.temp_allocator) -> string {
	if d.role == .Extra {
		return strings.concatenate({"Extra:", d.extra_slot}, allocator)
	}
	return DIGIT_ROLE_NAMES[d.role]
}

hand_of :: proc(m: Hand_Mapping, side: Hand_Side) -> (hand: Hand_Rig, ok: bool) {
	for h in m.hands {
		if h.side == side {
			return h, true
		}
	}
	return {}, false
}

// ---- names ----------------------------------------------------------------------

// A bone name's words: split at anything not a letter or digit, between
// digits and letters, at a lower-to-upper change and before the last capital
// of an acronym (LThumb is L, Thumb), lower case.
arm_tokenize :: proc(name: string, allocator := context.temp_allocator) -> []string {
	context.allocator = allocator
	tokens := make([dynamic]string)
	runes := utf8.string_to_runes(name, context.temp_allocator)
	current := strings.builder_make(context.temp_allocator)
	previous: rune = 0
	flush :: proc(tokens: ^[dynamic]string, current: ^strings.Builder) {
		if strings.builder_len(current^) > 0 {
			append(tokens, strings.clone(strings.to_string(current^)))
			strings.builder_reset(current)
		}
	}
	for c, i in runes {
		if !unicode.is_letter(c) && !unicode.is_digit(c) {
			flush(&tokens, &current)
			previous = 0
			continue
		}
		if strings.builder_len(current) > 0 {
			boundary :=
				unicode.is_digit(c) != unicode.is_digit(previous) ||
				(unicode.is_upper(c) && unicode.is_lower(previous)) ||
				(unicode.is_upper(c) && unicode.is_upper(previous) && i + 1 < len(runes) && unicode.is_lower(runes[i + 1]))
			if boundary {
				flush(&tokens, &current)
			}
		}
		strings.write_rune(&current, unicode.to_lower(c))
		previous = c
	}
	flush(&tokens, &current)
	return tokens[:]
}

// Letters and digits only, lower case: how names are matched to profiles.
arm_key :: proc(name: string, allocator := context.temp_allocator) -> string {
	b := strings.builder_make(allocator)
	for c in name {
		if unicode.is_letter(c) || unicode.is_digit(c) {
			strings.write_rune(&b, unicode.to_lower(c))
		}
	}
	return strings.to_string(b)
}

@(private)
all_digit_runes :: proc(s: string) -> bool {
	for c in s {
		if !unicode.is_digit(c) {
			return false
		}
	}
	return true
}

// The name after an FBX namespace, without a #n duplicate suffix.
@(private)
arm_strip_name :: proc(name: string) -> string {
	stripped := name[strings.last_index_byte(name, ':') + 1:]
	if hash := strings.last_index_byte(stripped, '#'); hash >= 0 && all_digit_runes(stripped[hash + 1:]) {
		stripped = stripped[:hash]
	}
	return stripped
}

@(private)
has_fold_prefix :: proc(s, prefix: string) -> bool {
	return len(s) >= len(prefix) && strings.equal_fold(s[:len(prefix)], prefix)
}

// What a hint from a profile says of a bone.
Arm_Hint :: struct {
	role:    string,
	side:    Hand_Side,
	profile: string,
	ok:      bool,
}

@(private)
Arm_Name :: struct {
	core:            string,
	side:            Maybe(Hand_Side),
	conflicting:     bool,
	digit:           Maybe(Digit_Role),
	is_wrist:        bool,
	is_helper:       bool,
	is_non_hand:     bool,
	is_meta:         bool,
	is_tip:          bool,
	profile:         string,
	profile_role:    string,
	is_deform:       bool,
	family_key:      string,
}

@(private)
has_word :: proc(tokens: []string, words: ..string) -> bool {
	for t in tokens {
		for w in words {
			if t == w {
				return true
			}
		}
	}
	return false
}

@(private)
arm_name_info :: proc(name: string, hint: Arm_Hint) -> (info: Arm_Name) {
	context.allocator = context.temp_allocator
	stripped := arm_strip_name(name)
	info.is_deform = has_fold_prefix(stripped, "DEF-")
	layered := info.is_deform || has_fold_prefix(stripped, "ORG-") || has_fold_prefix(stripped, "MCH-")
	info.family_key = arm_key(layered ? stripped[4:] : stripped)
	if hint.ok {
		info.profile, info.profile_role = hint.profile, hint.role
	}
	tokens := arm_tokenize(stripped)
	left := has_word(tokens, "l", "left", "lft")
	right := has_word(tokens, "r", "right", "rgt")
	compact_b := strings.builder_make()
	for t in tokens {
		if !all_digit_runes(t) {
			strings.write_string(&compact_b, t)
		}
	}
	compact := strings.to_string(compact_b)
	for joint in ([?]string{"hand", "wrist"}) {
		left ||=
			strings.has_suffix(compact, strings.concatenate({"left", joint})) ||
			strings.has_suffix(compact, strings.concatenate({joint, "left"})) ||
			strings.has_suffix(compact, strings.concatenate({joint, "l"})) ||
			compact == strings.concatenate({"l", joint})
		right ||=
			strings.has_suffix(compact, strings.concatenate({"right", joint})) ||
			strings.has_suffix(compact, strings.concatenate({joint, "right"})) ||
			strings.has_suffix(compact, strings.concatenate({joint, "r"})) ||
			compact == strings.concatenate({"r", joint})
	}
	info.conflicting = left && right
	if left == right {
		if !left && hint.ok {
			info.side = hint.side
		}
	} else {
		info.side = left ? Hand_Side.Left : Hand_Side.Right
	}
	core_b := strings.builder_make()
	for t in tokens {
		switch t {
		case "l", "left", "lft", "r", "right", "rgt", "def", "org", "mch", "stretch":
			continue
		}
		if !all_digit_runes(t) {
			strings.write_string(&core_b, t)
		}
	}
	info.core = strings.to_string(core_b)
	info.is_helper = has_word(tokens, "twist", "twistctrl", "roll", "share", "sharebone", "helper", "hlp", "corrective", "control", "ctrl")
	info.is_non_hand =
		has_word(tokens, "weapon", "camera", "ik", "ikrule", "hold", "socket", "attachment", "magazine", "bolt", "slide", "trigger", "item", "prop") ||
		strings.has_prefix(compact, "weapon") ||
		strings.has_prefix(compact, "camera")
	info.is_meta = has_word(tokens, "meta", "metacarpal", "carpal", "palm") || (hint.ok && strings.has_suffix(hint.role, "Meta"))
	info.is_tip = has_word(tokens, "tip", "end", "nub", "endmarker") || (hint.ok && strings.has_suffix(hint.role, "Tip"))
	digit_name :: proc(tokens: []string, core: string, aliases: ..string) -> bool {
		if has_word(tokens, ..aliases) {
			return true
		}
		for a in aliases {
			if strings.has_suffix(core, a) || strings.has_suffix(core, strings.concatenate({a, "finger"}, context.temp_allocator)) {
				return true
			}
		}
		return false
	}
	switch {
	case digit_name(tokens, info.core, "thumb"):
		info.digit = .Thumb
	case digit_name(tokens, info.core, "index", "forefinger", "point", "pointer", "pointing"):
		info.digit = .Index
	case digit_name(tokens, info.core, "middle", "mid"), has_word(tokens, "fingers"):
		// Fanix's PSX arms: one mitten for the four fingers ("fingers" > "tips").
		info.digit = .Middle
	case digit_name(tokens, info.core, "ring"):
		info.digit = .Ring
	case digit_name(tokens, info.core, "pinky", "pinkie", "pink", "little"):
		info.digit = .Pinky
	}
	if hint.ok && profile_role_is_digit(hint.role) {
		for d in Digit_Role {
			if strings.has_prefix(hint.role, DIGIT_ROLE_NAMES[d]) {
				info.digit = d
				break
			}
		}
	}
	_, has_digit := info.digit.?
	if !info.is_helper && !info.is_non_hand && !info.is_tip && !has_digit {
		for suffix in ([?]string{"hand", "wrist", "handl", "handr", "wristl", "wristr", "handleft", "handright", "wristleft", "wristright"}) {
			if strings.has_suffix(info.core, suffix) {
				info.is_wrist = true
				break
			}
		}
	}
	if hint.ok && hint.role == "Hand" && !info.is_helper && !info.is_non_hand && !info.is_tip {
		info.is_wrist = true
	} else if hint.ok {
		info.is_wrist = false
	}
	return
}

// ---- profiles ---------------------------------------------------------------------

Arm_Alias :: struct {
	role, name: string,
}

Arm_Profile_Data :: struct {
	name:     string,
	prefixes: []string,
	aliases:  []Arm_Alias,
}

@(private)
CINEMA_PROFILE := Arm_Profile_Data {
	name     = "cinema4d_base_human",
	prefixes = []string{`^Base[-_]Human`},
}

// The cinema4d_base_human aliases: Palm, Forearm1, Upperarm and DigitNM.
@(private)
cinema_aliases :: proc(allocator := context.temp_allocator) -> []Arm_Alias {
	context.allocator = allocator
	out := make([dynamic]Arm_Alias)
	for side in ([?]string{"L", "R"}) {
		append(&out, Arm_Alias{strings.concatenate({"UpperArm", side}), strings.concatenate({side, "Upperarm"})})
		append(&out, Arm_Alias{strings.concatenate({"LowerArm", side}), strings.concatenate({side, "Forearm1"})})
		append(&out, Arm_Alias{strings.concatenate({"Hand", side}), strings.concatenate({side, "Palm"})})
		digits := [?]string{"Thumb", "Index", "Middle", "Ring", "Pinky"}
		joints := [?]string{"Prox", "Mid", "Dist"}
		numbers := [?]string{"1", "2", "3", "4", "5"}
		for d in 0 ..< 5 {
			for j in 0 ..< 3 {
				append(&out, Arm_Alias{strings.concatenate({digits[d], joints[j], side}), strings.concatenate({side, "Digit", numbers[d], numbers[j]})})
			}
		}
	}
	return out[:]
}

profile_role_is_digit :: proc(role: string) -> bool {
	for d in ([?]string{"Thumb", "Index", "Middle", "Ring", "Pinky"}) {
		if strings.has_prefix(role, d) {
			return true
		}
	}
	return false
}

@(private)
profile_role_is_arm :: proc(role: string) -> bool {
	return strings.has_prefix(role, "Clavicle") || strings.has_prefix(role, "UpperArm") || strings.has_prefix(role, "LowerArm")
}

// How far an anchored pattern (^literal, [classes], + and *, \. escapes)
// matches the start of s without regard to case; -1 when it does not.
@(private)
prefix_match :: proc(pattern, s: string) -> int {
	p := pattern
	if strings.has_prefix(p, "^") {
		p = p[1:]
	}
	return match_here(p, s, 0)
}

@(private)
match_here :: proc(p, s: string, at: int) -> int {
	if p == "" {
		return at
	}
	// One atom: a class, an escaped or a literal character.
	class := ""
	literal: byte
	size := 1
	switch p[0] {
	case '[':
		close := strings.index_byte(p, ']')
		class = p[1:close]
		size = close + 1
	case '\\':
		literal = p[1]
		size = 2
	case:
		literal = p[0]
	}
	matches :: proc(class: string, literal: byte, c: byte) -> bool {
		lower := c >= 'A' && c <= 'Z' ? c + 32 : c
		upper := c >= 'a' && c <= 'z' ? c - 32 : c
		if class == "" {
			l := literal >= 'A' && literal <= 'Z' ? literal + 32 : literal
			return lower == l
		}
		for ch in ([3]byte{c, lower, upper}) {
			for i := 0; i < len(class); i += 1 {
				if i + 2 < len(class) && class[i + 1] == '-' {
					if ch >= class[i] && ch <= class[i + 2] {
						return true
					}
					i += 2
				} else if ch == class[i] {
					return true
				}
			}
		}
		return false
	}
	rest := p[size:]
	if rest != "" && (rest[0] == '+' || rest[0] == '*') {
		least := rest[0] == '+' ? 1 : 0
		rest = rest[1:]
		count := 0
		for at + count < len(s) && matches(class, literal, s[at + count]) {
			count += 1
		}
		for k := count; k >= least; k -= 1 {
			if end := match_here(rest, s, at + k); end >= 0 {
				return end
			}
		}
		return -1
	}
	if at < len(s) && matches(class, literal, s[at]) {
		return match_here(rest, s, at + 1)
	}
	return -1
}

@(private)
profile_strip :: proc(prefixes: []string, name: string) -> string {
	out := arm_strip_name(name)
	for p in prefixes {
		if end := prefix_match(p, out); end >= 0 {
			out = out[end:]
		}
	}
	return out
}

@(private)
Profile_Match :: struct {
	bone: int,
	role: string,
}

@(private)
Proposal :: struct {
	score: int,
	hint:  Arm_Hint,
}

// Each bone's hint: the role the best-scoring profile gives it, when every
// profile scoring best agrees; then the numbered FPS hands and split arms
// placed by their geometry.
arm_profile_hints :: proc(rig: Arm_Skeleton, allocator := context.temp_allocator) -> []Arm_Hint {
	context.allocator = context.temp_allocator
	n := len(rig.bones)
	proposals := make([][dynamic]Proposal, n)
	profiles := make([dynamic]Arm_Profile_Data, 0, len(ARM_PROFILE_DATA) + 1)
	append(&profiles, ..ARM_PROFILE_DATA[:])
	cinema := CINEMA_PROFILE
	cinema.aliases = cinema_aliases()
	append(&profiles, cinema)
	for profile in profiles {
		roles := make(map[string][dynamic]string, len(profile.aliases))
		role_names := make(map[string]bool, len(profile.aliases))
		for a in profile.aliases {
			k := arm_key(a.name)
			list := roles[k]
			if !slice.contains(list[:], a.role) {
				append(&list, a.role)
			}
			roles[k] = list
			role_names[a.role] = true
		}
		role_count := len(role_names)
		matches := make([dynamic]Profile_Match)
		stripped := make([]string, n)
		for b, i in rig.bones {
			stripped[i] = profile_strip(profile.prefixes, b.name)
			if list, ok := roles[arm_key(stripped[i])]; ok && len(list) == 1 {
				append(&matches, Profile_Match{i, list[0]})
			}
		}
		for wrist in matches {
			if wrist.role != "HandL" && wrist.role != "HandR" {
				continue
			}
			side := wrist.role[len(wrist.role) - 1]
			relevant := make([dynamic]int)
			for m, k in matches {
				if m.role[len(m.role) - 1] != side {
					continue
				}
				if m.bone == wrist.bone ||
				   (profile_role_is_digit(m.role) && arm_descends(rig, m.bone, wrist.bone)) ||
				   (profile_role_is_arm(m.role) && arm_descends(rig, wrist.bone, m.bone)) {
					append(&relevant, k)
				}
			}
			seen_roles := make(map[string]bool, len(relevant))
			prefixed := 0
			for k in relevant {
				seen_roles[matches[k].role] = true
				if stripped[matches[k].bone] != rig.bones[matches[k].bone].name {
					prefixed += 1
				}
			}
			score := len(relevant) * 1000 + len(seen_roles) * 100 / max(1, role_count / 2) + prefixed * 2
			for k in relevant {
				m := matches[k]
				append(&proposals[m.bone], Proposal{score, {strings.clone(m.role[:len(m.role) - 1], allocator), side == 'L' ? .Left : .Right, profile.name, true}})
			}
		}
	}
	hints := make([]Arm_Hint, n, allocator)
	for list, bone in proposals {
		if len(list) == 0 {
			continue
		}
		best := min(int)
		for p in list {
			best = max(best, p.score)
		}
		first: Arm_Hint
		agree := true
		for p in list {
			if p.score != best {
				continue
			}
			if !first.ok {
				first = p.hint
			} else if p.hint.role != first.role || p.hint.side != first.side {
				agree = false
			}
		}
		if agree {
			hints[bone] = first
		}
	}
	resolve_numbered_fps_hands(rig, hints, allocator)
	resolve_split_arms(rig, hints, allocator)
	return hints
}

// FPS hands numbered finger0102_l: rays from thumb to pinky or the reverse,
// four-joint fingers and a three-joint thumb, accepted only with the thumb
// beside the index in the rest pose.
@(private)
resolve_numbered_fps_hands :: proc(rig: Arm_Skeleton, hints: []Arm_Hint, allocator := context.allocator) {
	context.allocator = context.temp_allocator
	bone_key :: proc(name: string) -> string {
		k := arm_key(name[strings.last_index_byte(name, ':') + 1:])
		k, _ = strings.replace_all(k, "left", "l")
		k, _ = strings.replace_all(k, "right", "r")
		return k
	}
	// ^finger0*{finger}0*{joint}{suffix}$
	numbered :: proc(key: string, finger, joint: int, suffix: string) -> bool {
		if !strings.has_prefix(key, "finger") {
			return false
		}
		s := key[6:]
		for len(s) > 0 && s[0] == '0' {
			s = s[1:]
		}
		if len(s) == 0 || int(s[0]) - '0' != finger {
			return false
		}
		s = s[1:]
		for len(s) > 0 && s[0] == '0' {
			s = s[1:]
		}
		if len(s) == 0 || int(s[0]) - '0' != joint {
			return false
		}
		return s[1:] == suffix
	}
	keys := make([]string, len(rig.bones))
	for b, i in rig.bones {
		keys[i] = bone_key(b.name)
	}
	for side in Hand_Side {
		suffix := side == .Left ? "l" : "r"
		wrist := -1
		count := 0
		for k, i in keys {
			if k == strings.concatenate({"hand", suffix}) {
				wrist = i
				count += 1
			}
		}
		if count != 1 {
			continue
		}
		for thumb_number in ([?]int{1, 5}) {
			chains := make([dynamic][]int)
			for finger in 1 ..= 5 {
				want := finger == thumb_number ? 3 : 4
				chain := make([dynamic]int)
				parent := wrist
				for joint in 1 ..= want {
					found := -1
					hits := 0
					for c in rig.children[parent] {
						if numbered(keys[c], finger, joint, suffix) {
							found = c
							hits += 1
						}
					}
					if hits != 1 {
						break
					}
					parent = found
					append(&chain, parent)
				}
				if len(chain) != want {
					break
				}
				if finger == thumb_number {
					truncated := false
					for c in rig.children[parent] {
						truncated ||= numbered(keys[c], finger, 4, suffix)
					}
					if truncated {
						break
					}
				}
				append(&chains, chain[:])
			}
			if len(chains) != 5 {
				continue
			}
			thumb := rig.rest_world[chains[thumb_number - 1][0]].pos
			radial_chain := thumb_number == 5 ? 3 : 1
			ulnar_chain := thumb_number == 5 ? 0 : 4
			radial := arm_length2(thumb - rig.rest_world[chains[radial_chain][0]].pos)
			ulnar := arm_length2(thumb - rig.rest_world[chains[ulnar_chain][0]].pos)
			if !arm_finite(radial) || !arm_finite(ulnar) || radial >= ulnar * 0.8 {
				continue
			}
			roles := thumb_number == 5 ? [5]string{"Pinky", "Ring", "Middle", "Index", "Thumb"} : [5]string{"Thumb", "Index", "Middle", "Ring", "Pinky"}
			taken := false
			for c in chains {
				for b in c {
					taken ||= hints[b].ok
				}
			}
			if taken {
				continue
			}
			for finger in 0 ..< 5 {
				for bone, joint in chains[finger] {
					role := strings.concatenate({roles[finger], finger != thumb_number - 1 && joint == 0 ? "Meta" : "Prox"}, allocator)
					hints[bone] = {role, side, "numbered_fps_hands", true}
				}
			}
		}
	}
}

// Unlabelled split arms: bisep, bisep, forearm, forearm, wrist, hand with five
// rays, a three-joint thumb and four four-joint fingers. The side comes from
// the thumb's bend out of the palm; both arms must be found.
@(private)
resolve_split_arms :: proc(rig: Arm_Skeleton, hints: []Arm_Hint, allocator := context.allocator) {
	context.allocator = context.temp_allocator
	n := len(rig.bones)
	names := make([]string, n)
	for b, i in rig.bones {
		name := b.name[strings.last_index_byte(b.name, ':') + 1:]
		if hash := strings.index_byte(name, '#'); hash >= 0 {
			name = name[:hash]
		}
		// Replace "_duplicate" without regard to case.
		lower := strings.to_lower(name)
		for {
			at := strings.index(lower, "_duplicate")
			if at < 0 {
				break
			}
			name = strings.concatenate({name[:at], name[at + 10:]})
			lower = strings.concatenate({lower[:at], lower[at + 10:]})
		}
		names[i] = strings.trim_right(arm_key(name), "0123456789")
	}
	only_child :: proc(rig: Arm_Skeleton, names: []string, i: int, name: string) -> int {
		c := rig.children[i]
		return len(c) == 1 && names[c[0]] == name ? c[0] : -1
	}
	Split :: struct {
		side:  Hand_Side,
		roles: map[int]string,
		order: [dynamic]int,
	}
	proposals := make([dynamic]Split)
	for upper in 0 ..< n {
		if names[upper] != "bisep" && names[upper] != "bicep" && names[upper] != "biceps" {
			continue
		}
		upper_split := only_child(rig, names, upper, names[upper])
		if upper_split < 0 {continue}
		lower := only_child(rig, names, upper_split, "forearm")
		if lower < 0 {continue}
		lower_split := only_child(rig, names, lower, "forearm")
		if lower_split < 0 {continue}
		wrist := only_child(rig, names, lower_split, "wrist")
		if wrist < 0 {continue}
		palm := only_child(rig, names, wrist, "hand")
		if palm < 0 || len(rig.children[palm]) != 5 {continue}
		rays := make([dynamic][]int)
		for root in rig.children[palm] {
			ray := make([dynamic]int)
			append(&ray, root)
			current := root
			for len(rig.children[current]) == 1 {
				current = rig.children[current][0]
				append(&ray, current)
			}
			if len(rig.children[current]) != 0 {
				clear(&rays)
				break
			}
			if strings.contains(names[ray[len(ray) - 1]], "end") {
				pop(&ray)
			}
			append(&rays, ray[:])
		}
		if len(rays) != 5 {continue}
		thumbs := make([dynamic][]int)
		fingers := make([dynamic][]int)
		for r in rays {
			if len(r) == 3 && (names[r[0]] == "thum" || names[r[0]] == "thumb") {
				append(&thumbs, r)
			}
			if len(r) == 4 && names[r[0]] == "finger" {
				append(&fingers, r)
			}
		}
		if len(thumbs) != 1 || len(fingers) != 4 {continue}
		thumb := thumbs[0]
		pos :: proc(rig: Arm_Skeleton, i: int) -> [3]f32 {return rig.rest_world[i].pos}
		ordered := slice.clone(fingers[:])
		// OrderBy is stable.
		Keyed :: struct {
			d:   f32,
			ray: []int,
		}
		keyed := make([]Keyed, 4)
		for r, k in ordered {
			keyed[k] = {arm_length2(pos(rig, r[1]) - pos(rig, thumb[1])), r}
		}
		slice.stable_sort_by(keyed, proc(a, b: Keyed) -> bool {return a.d < b.d})
		for k in 0 ..< 4 {
			ordered[k] = keyed[k].ray
		}
		radial := pos(rig, ordered[0][1]) - pos(rig, ordered[3][1])
		if arm_length2(radial) < 1e-8 {continue}
		radial = arm_normalize(radial)
		spacing: [4]f32
		for r, k in ordered {
			spacing[k] = arm_dot(pos(rig, r[1]) - pos(rig, ordered[3][1]), radial)
		}
		spaced := true
		for i in 0 ..< 3 {
			if spacing[i] - spacing[i + 1] < spacing[0] * 0.1 {
				spaced = false
			}
		}
		if !spaced {continue}
		forward: [3]f32
		for r in ordered {
			forward += pos(rig, r[3]) - pos(rig, r[1])
		}
		normal := arm_cross(forward, radial)
		thumb_bend := pos(rig, thumb[2]) - pos(rig, thumb[1])
		if arm_length2(normal) < 1e-8 || arm_length2(thumb_bend) < 1e-8 {continue}
		chirality := arm_dot(arm_normalize(normal), arm_normalize(thumb_bend))
		if abs(chirality) < 0.25 {continue}
		split := Split {
			side  = chirality > 0 ? .Left : .Right,
			roles = make(map[int]string),
			order = make([dynamic]int),
		}
		put :: proc(s: ^Split, bone: int, role: string) {
			if !(bone in s.roles) {
				append(&s.order, bone)
			}
			s.roles[bone] = role
		}
		put(&split, upper, "UpperArm")
		put(&split, lower, "LowerArm")
		put(&split, wrist, "Hand")
		put(&split, palm, "PalmMeta")
		digit_names := [4]string{"Index", "Middle", "Ring", "Pinky"}
		for digit in 0 ..< 4 {
			for joint in 0 ..< 4 {
				put(&split, ordered[digit][joint], strings.concatenate({digit_names[digit], joint == 0 ? "Meta" : "Prox"}))
			}
		}
		for b in thumb {
			put(&split, b, "ThumbProx")
		}
		taken := false
		for b in split.order {
			taken ||= hints[b].ok
		}
		if taken {continue}
		append(&proposals, split)
	}
	if len(proposals) != 2 || proposals[0].side == proposals[1].side {
		return
	}
	for b in proposals[0].order {
		if b in proposals[1].roles {
			return
		}
	}
	for p in proposals {
		for b in p.order {
			hints[b] = {strings.clone(p.roles[b], allocator), p.side, "split_arm_palm_rays", true}
		}
	}
}

// ---- detection ----------------------------------------------------------------------

@(private)
Detector :: struct {
	rig:          Arm_Skeleton,
	names:        []Arm_Name,
	deform_below: []Maybe(bool),
	digit_wrist:  int,
	candidates:   [dynamic]Mapping_Candidate,
}

@(private)
add_candidate :: proc(d: ^Detector, side: Maybe(Hand_Side), role: string, bones: []int, confidence: f32, reason: string, selected: bool) {
	append(&d.candidates, Mapping_Candidate{side, role, slice.clone(bones), confidence, reason, selected})
}

@(private)
blocked :: proc(d: ^Detector, bone: int) -> bool {
	return d.names[bone].is_non_hand
}

@(private)
side_of_bone :: proc(d: ^Detector, bone: int) -> Maybe(Hand_Side) {
	for b := bone; b >= 0; b = d.rig.bones[b].parent {
		if d.names[b].conflicting {
			return nil
		}
		if s, ok := d.names[b].side.?; ok {
			return s
		}
	}
	return nil
}

@(private)
leads_to_deform :: proc(d: ^Detector, bone: int) -> bool {
	if known, ok := d.deform_below[bone].?; ok {
		return known
	}
	result := d.names[bone].is_deform
	if !result {
		for c in d.rig.children[bone] {
			if leads_to_deform(d, c) {
				result = true
				break
			}
		}
	}
	d.deform_below[bone] = result
	return result
}

// A bone's children that are joints: helpers are walked through, and below a
// deform wrist only the deform layer and what leads to it.
@(private)
joint_children :: proc(d: ^Detector, parent: int, out: ^[dynamic]int) {
	layered := false
	if w := d.digit_wrist; w >= 0 && d.names[w].is_deform && (parent == w || arm_descends(d.rig, parent, w)) {
		for c in d.rig.children[parent] {
			if !blocked(d, c) && leads_to_deform(d, c) {
				layered = true
				break
			}
		}
	}
	for c in d.rig.children[parent] {
		if blocked(d, c) {
			continue
		}
		if layered &&
		   (!leads_to_deform(d, c) ||
				   d.names[c].is_deform && !d.names[c].is_tip && d.names[c].family_key == d.names[parent].family_key) {
			continue
		}
		if d.names[c].is_helper {
			joint_children(d, c, out)
		} else {
			append(out, c)
		}
	}
}

@(private)
joint_children_of :: proc(d: ^Detector, parent: int) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	joint_children(d, parent, &out)
	return out[:]
}

@(private)
digit_roots :: proc(d: ^Detector, wrist: int) -> []int {
	out := make([dynamic]int, context.temp_allocator)
	for child in joint_children_of(d, wrist) {
		branches := make([dynamic]int, context.temp_allocator)
		for i in joint_children_of(d, child) {
			if !d.names[i].is_tip {
				append(&branches, i)
			}
		}
		if d.names[child].is_meta && len(branches) > 1 {
			all_named := true
			seen: bit_set[Digit_Role]
			different := 0
			for i in branches {
				role, ok := d.names[i].digit.?
				if !ok {
					all_named = false
					break
				}
				if role not_in seen {
					seen += {role}
					different += 1
				}
			}
			if all_named && different == len(branches) {
				append(&out, ..branches[:])
				continue
			}
		}
		if !d.names[child].is_tip {
			append(&out, child)
		}
	}
	return out[:]
}

// Finds the hands of a skeleton, or takes the given ones (manual) per side.
// Proposals the names leave unsure are candidates for review, never chosen.
detect_hands :: proc(rig: Arm_Skeleton, manual: []Hand_Rig = nil, allocator := context.allocator) -> Hand_Mapping {
	context.allocator = allocator
	n := len(rig.bones)
	hints := arm_profile_hints(rig, context.temp_allocator)
	names := make([]Arm_Name, n, context.temp_allocator)
	for b, i in rig.bones {
		names[i] = arm_name_info(b.name, hints[i])
	}
	d := Detector {
		rig          = rig,
		names        = names,
		deform_below = make([]Maybe(bool), n, context.temp_allocator),
		digit_wrist  = -1,
		candidates   = make([dynamic]Mapping_Candidate),
	}
	hands := make([dynamic]Hand_Rig)
	issues := make([dynamic]Rig_Issue)
	review := false
	for side in Hand_Side {
		has_manual := false
		for h in manual {
			if h.side != side {
				continue
			}
			has_manual = true
			append(&hands, h)
			add_candidate(&d, side, "Wrist", {h.wrist}, 1, "Manual mapping", true)
			arm := [3]struct {
				role: string,
				bone: int,
			}{{"Clavicle", h.clavicle}, {"UpperArm", h.upper_arm}, {"Forearm", h.forearm}}
			for a in arm {
				if a.bone >= 0 {
					add_candidate(&d, side, a.role, {a.bone}, 1, "Manual mapping", true)
				}
			}
			for digit in h.digits {
				add_candidate(&d, side, DIGIT_ROLE_NAMES[digit.role], digit_bones(digit), 1, "Manual mapping", true)
			}
			for helper in h.helpers {
				add_candidate(&d, side, "Helper", {helper}, 1, "Manual mapping", true)
			}
		}
		if has_manual {
			continue
		}
		wrists := make([dynamic]int, context.temp_allocator)
		for i in 0 ..< n {
			if names[i].is_wrist && !blocked(&d, i) {
				if s, ok := side_of_bone(&d, i).?; ok && s == side {
					append(&wrists, i)
				}
			}
		}
		deform_wrists := make([dynamic]int, context.temp_allocator)
		for w in wrists {
			if names[w].is_deform {
				append(&deform_wrists, w)
			}
		}
		if len(deform_wrists) == 1 {
			same_family := true
			for w in wrists {
				same_family &&= names[w].family_key == names[deform_wrists[0]].family_key
			}
			if same_family {
				clear(&wrists)
				append(&wrists, deform_wrists[0])
			}
		}
		if len(wrists) == 0 {
			continue
		}
		if len(wrists) > 1 {
			for w in wrists {
				add_candidate(&d, side, "Wrist", {w}, 0.5, "Multiple wrist candidates on this side; choose one manually", false)
			}
			append(&issues, Rig_Issue{"ambiguous-wrist", strings.concatenate({"Choose the ", HAND_SIDE_NAMES[side], " wrist in Hand Mapping."}), side, -1})
			continue
		}
		selected := wrists[0]
		d.digit_wrist = selected
		reason := names[selected].profile != "" ? strings.concatenate({names[selected].profile, " profile and wrist hierarchy agree"}) : "Wrist name and side agree"
		add_candidate(&d, side, "Wrist", {selected}, 0.95, reason, true)
		digits := make([dynamic]Digit_Chain)
		seen_roles: bit_set[Digit_Role]
		for root in digit_roots(&d, selected) {
			chain := make([dynamic]int)
			meta, tip := -1, -1
			current := root
			chain_review := false
			for {
				info := names[current]
				if info.is_tip {
					tip = current
					if len(rig.children[current]) != 0 {
						chain_review = true
					}
					break
				}
				if info.is_meta && current == root {
					meta = current
				} else {
					append(&chain, current)
				}
				next := joint_children_of(&d, current)
				if len(next) == 0 {
					break
				}
				if len(next) > 1 {
					chain_review = true
					break
				}
				current = next[0]
			}
			role := names[root].digit
			if _, has := role.?; !has && meta >= 0 && len(chain) > 0 {
				role = names[chain[0]].digit
			}
			role_value, has_role := role.?
			side_mismatch, role_mismatch := false, false
			for b in chain {
				if s, ok := names[b].side.?; ok && s != side {
					side_mismatch = true
				}
				if has_role {
					if r, ok := names[b].digit.?; ok && r != role_value {
						role_mismatch = true
					}
				}
			}
			if side_mismatch || role_mismatch || chain_review || len(chain) == 0 {
				add_candidate(&d, side, has_role ? DIGIT_ROLE_NAMES[role_value] : "Digit", chain[:], 0.3, "Branched, empty or side-inconsistent digit chain; correct the mapping", false)
				review = true
				continue
			}
			if has_role {
				if role_value in seen_roles {
					add_candidate(&d, side, DIGIT_ROLE_NAMES[role_value], chain[:], 0.4, "Duplicate anatomical digit candidate; choose the intended chain", false)
					review = true
					continue
				}
				seen_roles += {role_value}
			}
			digit := Digit_Chain {
				role       = has_role ? role_value : .Extra,
				extra_slot = has_role ? "" : rig.bones[root].name,
				segments   = chain[:],
				metacarpal = meta,
				tip        = tip,
			}
			append(&digits, digit)
			confidence: f32 = has_role ? 0.9 : 0.4
			digit_reason: string
			switch {
			case !has_role:
				digit_reason = "Unlabelled digit chain; assign an anatomical role or confirm an extra digit"
			case names[root].profile != "":
				digit_reason = strings.concatenate({names[root].profile, " digit convention follows this wrist's hierarchy"})
			case:
				digit_reason = "Named digit follows this wrist's hierarchy; segment numbering is not used for side"
			}
			add_candidate(&d, side, has_role ? DIGIT_ROLE_NAMES[role_value] : strings.concatenate({"Extra:", rig.bones[root].name}), digit_bones(digit), confidence, digit_reason, true)
			if !has_role {
				review = true
			}
		}

		ancestors := make([dynamic]int, context.temp_allocator)
		for p := rig.bones[selected].parent; p >= 0; p = rig.bones[p].parent {
			append(&ancestors, p)
		}
		find :: proc(d: ^Detector, ancestors: []int, aliases: ..string) -> int {
			for b in ancestors {
				if d.names[b].is_helper || blocked(d, b) {
					continue
				}
				for a in aliases {
					if strings.has_suffix(d.names[b].core, a) {
						return b
					}
				}
			}
			return -1
		}
		profile_joint :: proc(d: ^Detector, ancestors: []int, role: string) -> int {
			for b in ancestors {
				if d.names[b].profile_role == role && !d.names[b].is_helper && !blocked(d, b) {
					return b
				}
			}
			return -1
		}
		forearm := profile_joint(&d, ancestors[:], "LowerArm")
		if forearm < 0 {
			forearm = find(&d, ancestors[:], "forearm", "lowerarm", "armlower", "elbow")
		}
		if forearm < 0 {
			// A hand under an IK control instead of its forearm (para's FPS
			// arms: hand.R under hand.R.control, the arm chain ending at
			// forearm.R): that side's forearm with no wrist below it.
			for b in 0 ..< n {
				if names[b].is_helper || blocked(&d, b) || names[b].is_wrist {
					continue
				}
				if s, ok := side_of_bone(&d, b).?; !ok || s != side {
					continue
				}
				named := false
				for a in ([?]string{"forearm", "lowerarm", "armlower"}) {
					named ||= strings.has_suffix(names[b].core, a)
				}
				holds_wrist := false
				for w in 0 ..< n {
					holds_wrist ||= names[w].is_wrist && arm_descends(rig, w, b)
				}
				if named && !holds_wrist {
					forearm = b
					clear(&ancestors)
					for p := b; p >= 0; p = rig.bones[p].parent {
						append(&ancestors, p)
					}
					break
				}
			}
		}
		upper_arm := profile_joint(&d, ancestors[:], "UpperArm")
		if upper_arm < 0 {
			upper_arm = find(&d, ancestors[:], "upperarm", "armupper", "uparm", "bicep", "biceps", "bisep")
		}
		clavicle := find(&d, ancestors[:], "clavicle", "collar")
		if clavicle < 0 {
			clavicle = profile_joint(&d, ancestors[:], "Clavicle")
		}
		// Prototype calls the upper arm Shoulder, Mixamo the clavicle.
		if upper_arm < 0 && clavicle >= 0 {
			upper_arm = find(&d, ancestors[:], "shoulder")
		}
		if upper_arm < 0 {
			for b in ancestors {
				if strings.has_suffix(names[b].core, "arm") && b != forearm && !names[b].is_helper && !blocked(&d, b) {
					upper_arm = b
					break
				}
			}
		}
		if clavicle < 0 {
			clavicle = find(&d, ancestors[:], "shoulder")
		}
		if forearm >= 0 && upper_arm >= 0 {
			// WRAD's arms: shoulder > bicep > forearm, the profile taking the
			// shoulder for the upper arm. The bicep above the forearm is the
			// upper arm, the shoulder its clavicle.
			above := rig.bones[forearm].parent
			for above >= 0 && names[above].is_helper {
				above = rig.bones[above].parent
			}
			if above >= 0 && above != upper_arm && arm_descends(rig, above, upper_arm) {
				for a in ([?]string{"bicep", "biceps", "bisep", "upperarm"}) {
					if strings.has_suffix(names[above].core, a) {
						if clavicle < 0 || clavicle == upper_arm {
							clavicle = upper_arm
						}
						upper_arm = above
						break
					}
				}
			}
		}
		if clavicle == upper_arm {
			clavicle = -1
		}
		arm := [3]struct {
			role: string,
			bone: int,
		}{{"Clavicle", clavicle}, {"UpperArm", upper_arm}, {"Forearm", forearm}}
		for a in arm {
			if a.bone < 0 {
				continue
			}
			mismatch := names[a.bone].conflicting
			if s, ok := side_of_bone(&d, a.bone).?; ok && s != side {
				mismatch = true
			}
			add_candidate(&d, side, a.role, {a.bone}, mismatch ? 0.3 : 0.9, mismatch ? "Arm name conflicts with the wrist side; correct the mapping" : "Named joint on the wrist ancestor chain", true)
			review ||= mismatch
		}
		arm_root := clavicle >= 0 ? clavicle : upper_arm >= 0 ? upper_arm : forearm >= 0 ? forearm : selected
		helpers := make([dynamic]int)
		for i in 0 ..< n {
			if names[i].is_helper && !blocked(&d, i) && arm_descends(rig, i, arm_root) {
				append(&helpers, i)
			}
		}
		for h in helpers {
			add_candidate(&d, side, "Helper", {h}, 0.9, "Explicit twist/helper name in this arm hierarchy", true)
		}
		append(&hands, Hand_Rig{side, selected, clavicle, upper_arm, forearm, digits[:], helpers[:]})
	}
	for i in 0 ..< n {
		if !names[i].is_wrist || blocked(&d, i) {
			continue
		}
		if _, ok := side_of_bone(&d, i).?; ok {
			continue
		}
		mapped := false
		for h in hands {
			mapped ||= h.wrist == i
		}
		if mapped {
			continue
		}
		add_candidate(&d, nil, "Wrist", {i}, 0.4, "Wrist name found but side is unknown or conflicting", false)
		review = true
	}
	if len(hands) == 0 && len(d.candidates) == 0 {
		for i in 0 ..< n {
			if blocked(&d, i) {
				continue
			}
			branching := 0
			for c in rig.children[i] {
				if !blocked(&d, c) && len(rig.children[c]) > 0 {
					branching += 1
				}
			}
			if branching >= 2 {
				add_candidate(&d, nil, "Wrist", {i}, 0.2, "Branching hierarchy may be a palm; confirm side and wrist manually", false)
			}
		}
		review = true
	}
	append(&issues, ..validate_hands(rig, hands[:]))
	return {hands[:], d.candidates[:], issues[:], review || len(issues) > 0}
}

// ---- validation ----------------------------------------------------------------------

arm_valid_transform :: proc(x: Arm_XForm) -> bool {
	l := x.rot.x * x.rot.x + x.rot.y * x.rot.y + x.rot.z * x.rot.z + x.rot.w * x.rot.w
	return arm_finite3(x.pos) && arm_finite(l) && abs(l - 1) <= 1e-3
}

// What is wrong with a skeleton's rest and a set of hands: every problem the
// retargeter would refuse.
validate_hands :: proc(rig: Arm_Skeleton, hands: []Hand_Rig, allocator := context.allocator) -> []Rig_Issue {
	context.allocator = allocator
	issues := make([dynamic]Rig_Issue)
	claimed := make(map[int]bool, 64, context.temp_allocator)
	sides: bit_set[Hand_Side]
	n := len(rig.bones)
	for b, i in rig.bones {
		if !arm_valid_transform(b.rest) {
			append(&issues, Rig_Issue{"invalid-rest", strings.concatenate({"Bone '", b.name, "' has an invalid rest transform."}), nil, i})
		}
		if !arm_finite3(rig.rest_world[i].pos) {
			append(&issues, Rig_Issue{"invalid-world-rest", strings.concatenate({"Bone '", b.name, "' has an invalid accumulated rest position."}), nil, i})
		}
	}
	valid :: proc(n, bone: int) -> bool {return bone >= 0 && bone < n}
	claim :: proc(issues: ^[dynamic]Rig_Issue, claimed: ^map[int]bool, rig: Arm_Skeleton, bone: int, side: Hand_Side) {
		if bone < 0 || bone >= len(rig.bones) {
			append(issues, Rig_Issue{"invalid-bone", strings.concatenate({HAND_SIDE_NAMES[side], " mapping references a missing bone."}), side, bone})
		} else if bone in claimed {
			append(issues, Rig_Issue{"overlapping-bone", strings.concatenate({"Bone '", rig.bones[bone].name, "' is assigned to multiple roles."}), side, bone})
		} else {
			claimed[bone] = true
		}
	}
	check_chain :: proc(issues: ^[dynamic]Rig_Issue, claimed: ^map[int]bool, rig: Arm_Skeleton, bones: []int, side: Hand_Side, role: string, allow_zero: bool, tip := -1) {
		n := len(rig.bones)
		for b, i in bones {
			claim(issues, claimed, rig, b, side)
			if i == 0 || !valid(n, bones[i - 1]) || !valid(n, b) {
				continue
			}
			// An arm's hand may hang under an IK control rather than its
			// forearm (para's FPS arms); the solve places it on the chain.
			if !arm_descends(rig, b, bones[i - 1]) && !(role == "arm" && i == len(bones) - 1) {
				append(issues, Rig_Issue{"chain-order", strings.concatenate({HAND_SIDE_NAMES[side], " ", role, " joints must follow their hierarchy."}), side, b})
			}
			if !allow_zero && b != tip && arm_length2(rig.rest_world[bones[i - 1]].pos - rig.rest_world[b].pos) < 1e-12 {
				append(issues, Rig_Issue{"zero-length-digit", strings.concatenate({HAND_SIDE_NAMES[side], " ", role, " has coincident joints; correct the chain or classify a helper."}), side, b})
			}
		}
	}
	for hand in hands {
		side_name := HAND_SIDE_NAMES[hand.side]
		if hand.side in sides {
			append(&issues, Rig_Issue{"duplicate-side", strings.concatenate({"More than one ", side_name, " hand is mapped."}), hand.side, -1})
		}
		sides += {hand.side}
		arm := make([dynamic]int, context.temp_allocator)
		for b in ([4]int{hand.clavicle, hand.upper_arm, hand.forearm, hand.wrist}) {
			if b >= 0 || b == hand.wrist {
				append(&arm, b)
			}
		}
		check_chain(&issues, &claimed, rig, arm[:], hand.side, "arm", true)
		roles := make(map[string]bool, 8, context.temp_allocator)
		for digit in hand.digits {
			key := digit_key(digit)
			if digit.role == .Extra && strings.trim_space(digit.extra_slot) == "" {
				append(&issues, Rig_Issue{"invalid-digit-role", "Choose a digit role or name its extra slot.", hand.side, -1})
			}
			if key in roles {
				append(&issues, Rig_Issue{"duplicate-digit-role", strings.concatenate({side_name, " ", key, " is mapped more than once."}), hand.side, -1})
			}
			roles[key] = true
			if len(digit.segments) == 0 {
				append(&issues, Rig_Issue{"empty-digit", strings.concatenate({side_name, " ", key, " needs at least one segment."}), hand.side, -1})
			}
			chain := digit_bones(digit)
			check_chain(&issues, &claimed, rig, chain, hand.side, key, false, digit.tip)
			if len(chain) > 0 && valid(n, chain[0]) && valid(n, hand.wrist) && !arm_descends(rig, chain[0], hand.wrist) {
				append(&issues, Rig_Issue{"wrong-wrist", strings.concatenate({side_name, " ", key, " must descend from its wrist."}), hand.side, chain[0]})
			}
		}
		for helper in hand.helpers {
			claim(&issues, &claimed, rig, helper, hand.side)
			arm_root := arm[0]
			if valid(n, helper) && valid(n, arm_root) && !arm_descends(rig, helper, arm_root) {
				append(&issues, Rig_Issue{"wrong-helper-root", strings.concatenate({side_name, " helper must belong to its mapped arm or hand hierarchy."}), hand.side, helper})
			}
		}
	}
	if len(hands) == 0 {
		append(&issues, Rig_Issue{"no-hands", "Map at least one wrist before retargeting.", nil, -1})
	}
	return issues[:]
}

// What is wrong with a pose: a bone count that differs, a non-finite position
// or a rotation that is not unit.
validate_pose :: proc(rig: Arm_Skeleton, locals: []Arm_XForm, allocator := context.allocator) -> []Rig_Issue {
	context.allocator = allocator
	issues := make([dynamic]Rig_Issue)
	if len(locals) != len(rig.bones) {
		append(&issues, Rig_Issue{"pose-size", "Pose has a different number of bones than the skeleton.", nil, -1})
		return issues[:]
	}
	for x, i in locals {
		if !arm_valid_transform(x) {
			append(&issues, Rig_Issue{"pose-transform", strings.concatenate({"Bone '", rig.bones[i].name, "' has a non-finite position or invalid rotation."}), nil, i})
		}
	}
	return issues[:]
}

issues_text :: proc(issues: []Rig_Issue, allocator := context.allocator) -> string {
	parts := make([]string, len(issues), context.temp_allocator)
	for issue, i in issues {
		parts[i] = issue.message
	}
	return strings.join(parts, "\n", allocator)
}
