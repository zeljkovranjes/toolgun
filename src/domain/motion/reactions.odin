package motion

import "core:fmt"
import "core:strings"

import "../../domain"
import "../../jsondoc"

// How a character takes a hit: a MotionBricks reaction set (*.reactions.json),
// as its session gives it. Of the reactions that fit where a blow lands, where
// it comes from and how strong it is, the game plays one of the closest.

Reaction :: struct {
	name:      string,
	clip:      string,
	// A hard hit takes the whole body and a step; a light one plays on top of
	// what the character does.
	hard:      bool,
	// Several of one name are varieties of it.
	variant:   int,
	// Where it lands; none is anywhere. others are parts this window does not
	// know, which a game names itself.
	regions:   bit_set[Region],
	others:    []string,
	// The side it comes from; nil is any.
	side:      Maybe(Side),
	// How strong a blow it is for, 0 to 1, and how often it is taken among
	// those that fit as well.
	from, to:  f32,
	weight:    f32,
	// Seconds of the clip: the blow, where a character on the move walks on,
	// and where the clip is left.
	hit:       f32,
	walk_on:   Maybe(f32),
	end:       Maybe(f32),
	bend_knees: bool,
}

Region :: enum {
	Head,
	Chest,
	Stomach,
	Back,
	Left_Shoulder,
	Right_Shoulder,
	Left_Leg,
	Right_Leg,
}

Side :: enum {
	Front,
	Back,
	Left,
	Right,
}

REGION_KEYS := [Region]string {
	.Head           = "head",
	.Chest          = "chest",
	.Stomach        = "stomach",
	.Back           = "back",
	.Left_Shoulder  = "left shoulder",
	.Right_Shoulder = "right shoulder",
	.Left_Leg       = "left leg",
	.Right_Leg      = "right leg",
}

REGION_NAMES := [Region]string {
	.Head           = "Head",
	.Chest          = "Chest",
	.Stomach        = "Stomach",
	.Back           = "Back",
	.Left_Shoulder  = "Left shoulder",
	.Right_Shoulder = "Right shoulder",
	.Left_Leg       = "Left leg",
	.Right_Leg      = "Right leg",
}

SIDE_KEYS := [Side]string{.Front = "front", .Back = "back", .Left = "left", .Right = "right"}
SIDE_NAMES_LIST := [len(Side)]string{"Front", "Back", "Left", "Right"}

REACTIONS_ENDING :: ".reactions.json"
// The set that comes with MotionBricks.
SHIPPED_REACTIONS :: "motionbricks/hits.reactions.json"

// Where a new set of this name is saved, under the project's Assets.
reactions_path :: proc(name: string, allocator := context.allocator) -> string {
	return strings.concatenate({MOTIONS_FOLDER, plain_name(name, "hits"), REACTIONS_ENDING}, allocator)
}

// From this strength on a blow is a hard one.
HARD_HIT :: f32(0.5)

reactions_read :: proc(session: jsondoc.Object, allocator := context.allocator) -> []Reaction {
	context.allocator = allocator
	list := make([dynamic]Reaction)
	for item in array(session, "entries") {
		e, is_object := item.(jsondoc.Object)
		if !is_object {
			continue
		}
		r := Reaction {
			name       = strings.clone(domain.string_member(e, "name")),
			clip       = strings.clone(domain.string_member(e, "clip")),
			hard       = domain.string_member(e, "mode") == "hard",
			variant    = int(number(e, "variant")),
			from       = number(e, "minStrength"),
			to         = number_or(e, "maxStrength", 1),
			weight     = number_or(e, "weight", 1),
			hit        = number(e, "hitMoment"),
			bend_knees = flag(e, "bendKnees", false),
		}
		if v, given := jsondoc.get(e, "end"); given && v != nil {
			r.end = as_number(v)
		}
		if v, given := jsondoc.get(e, "movingExit"); given && v != nil {
			r.walk_on = as_number(v)
		}
		for key, side in SIDE_KEYS {
			if domain.string_member(e, "direction") == key {
				r.side = side
			}
		}
		others := make([dynamic]string)
		names: for value in array(e, "regions") {
			name, is_text := value.(string)
			if !is_text {
				continue
			}
			for key, region in REGION_KEYS {
				if strings.equal_fold(name, key) {
					r.regions += {region}
					continue names
				}
			}
			append(&others, strings.clone(name))
		}
		r.others = others[:]
		append(&list, r)
	}
	return list[:]
}

@(private)
number_or :: proc(object: jsondoc.Object, key: string, otherwise: f32) -> f32 {
	v, given := jsondoc.get(object, key)
	return given && v != nil ? as_number(v) : otherwise
}

// The parts of the body as the set writes them; nil, for anywhere, clears the
// field.
regions_write :: proc(reaction: Reaction, allocator := context.allocator) -> jsondoc.Value {
	list := make(jsondoc.Array, allocator)
	for region in reaction.regions {
		append(&list, REGION_KEYS[region])
	}
	for other in reaction.others {
		append(&list, other)
	}
	return len(list) > 0 ? list : nil
}

// Whether a reaction can play for a blow. It is the game's own rule.
reaction_fits :: proc(reaction: Reaction, region: Region, side: Side, strength: f32) -> bool {
	from, sided := reaction.side.?
	return reaction_at(reaction, region) && (!sided || from == side) && strength >= reaction.from && strength <= reaction.to && reaction.hard == (strength >= HARD_HIT)
}

// Whether a blow there can be taken by it.
reaction_at :: proc(reaction: Reaction, region: Region) -> bool {
	return region in reaction.regions || reaction.regions == {} && len(reaction.others) == 0
}

// The first variant of a name that no other reaction than the one at except has.
variant_free :: proc(reactions: []Reaction, name: string, except := -1) -> int {
	next: for v in 0 ..= 255 {
		for r, i in reactions {
			if i != except && r.name == name && r.variant == v {
				continue next
			}
		}
		return v
	}
	return 0
}

// What a reaction's row in the list says beside its name.
reaction_text :: proc(r: Reaction, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	first := true
	for region in r.regions {
		if !first {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, REGION_NAMES[region])
		first = false
	}
	for other in r.others {
		if !first {
			strings.write_string(&b, ", ")
		}
		strings.write_string(&b, other)
		first = false
	}
	if first {
		strings.write_string(&b, "Anywhere")
	}
	if side, sided := r.side.?; sided {
		fmt.sbprintf(&b, " · from %s", side == .Front ? "the front" : side == .Back ? "behind" : side == .Left ? "the left" : "the right")
	}
	return strings.to_string(b)
}

// Where the parts of a body are, for one that stands in the box from lo to hi:
// it looks along +X, with its left at +Y. A body whose joints are known has
// them where it has its own: a character may be all head.
region_places :: proc(lo, hi: [3]f32, joints: map[domain.Role][3]f32 = nil) -> (at: [Region][3]f32) {
	foot := [3]f32{(lo.x + hi.x) / 2, (lo.y + hi.y) / 2, lo.z}
	height := hi.z - lo.z
	// Ahead, to the left and up, in parts of the height.
	offsets := [Region][3]f32 {
		.Head           = {0.05, 0, 0.93},
		.Chest          = {0.07, 0, 0.74},
		.Stomach        = {0.07, 0, 0.61},
		.Back           = {-0.07, 0, 0.72},
		.Left_Shoulder  = {0.02, 0.12, 0.8},
		.Right_Shoulder = {0.02, -0.12, 0.8},
		.Left_Leg       = {0.04, 0.06, 0.28},
		.Right_Leg      = {0.04, -0.06, 0.28},
	}
	for offset, region in offsets {
		at[region] = foot + offset * height
	}
	ahead := [3]f32{offsets[.Chest].x * height, 0, 0}
	if head, known := joints[.Head]; known {
		at[.Head] = {head.x + ahead.x, head.y, (head.z + hi.z) / 2}
	}
	for role in ([3]domain.Role{.Spine_3, .Spine_2, .Neck}) {
		if chest, known := joints[role]; known {
			at[.Chest], at[.Back] = chest + ahead, chest - ahead
			break
		}
	}
	for role in ([2]domain.Role{.Spine_1, .Hips}) {
		if belly, known := joints[role]; known {
			at[.Stomach] = belly + ahead
			break
		}
	}
	pairs := [2]struct {
		roles:   [2]domain.Role,
		regions: [2]Region,
	}{{{.Upper_Arm_L, .Upper_Arm_R}, {.Left_Shoulder, .Right_Shoulder}}, {{.Calf_L, .Calf_R}, {.Left_Leg, .Right_Leg}}}
	for pair in pairs {
		for region, i in pair.regions {
			if joint, known := joints[pair.roles[i]]; known {
				at[region] = joint
			} else if other, mirrored := joints[pair.roles[1 - i]]; mirrored {
				at[region] = {other.x, 2 * foot.y - other.y, other.z}
			}
		}
	}
	return
}

// Whether a part of the body faces somewhere: the chest is not seen from
// behind.
region_seen :: proc(region: Region, place, eye: [3]f32) -> bool {
	#partial switch region {
	case .Chest, .Stomach:
		return eye.x > place.x
	case .Back:
		return eye.x < place.x
	}
	return true
}

// The way a blow from a side goes.
side_direction :: proc(side: Side) -> [3]f32 {
	switch side {
	case .Front:
		return {-1, 0, 0}
	case .Back:
		return {1, 0, 0}
	case .Left:
		return {0, -1, 0}
	case .Right:
		return {0, 1, 0}
	}
	return {}
}

// Where a reaction is after a step back or forth: at its place still, or at
// another; nil once it is gone. count is how many there were.
reaction_again :: proc(reactions: []Reaction, before: Reaction, at, count: int) -> Maybe(int) {
	same :: proc(a, b: Reaction) -> bool {
		return a.name == b.name && a.variant == b.variant
	}
	if at < len(reactions) && same(reactions[at], before) {
		return at
	}
	for r, i in reactions {
		if same(r, before) {
			return i
		}
	}
	// The step may have given it its old name: then none came or went, and it
	// has its clip still.
	if len(reactions) == count && at < count && reactions[at].clip == before.clip {
		return at
	}
	return nil
}

// The moments of a reaction in order, each kept from passing the next: the
// blow, walking on and the end.
Moment :: enum {
	Hit,
	Walk_On,
	End,
}

reaction_moment :: proc(r: Reaction, moment: Moment, length: f32) -> f32 {
	switch moment {
	case .Hit:
		return r.hit
	case .Walk_On:
		return r.walk_on.? or_else reaction_moment(r, .End, length)
	case .End:
		return r.end.? or_else length
	}
	return 0
}

moment_range :: proc(r: Reaction, moment: Moment, length: f32) -> (lo, hi: f32) {
	hit, end := r.hit, reaction_moment(r, .End, length)
	switch moment {
	case .Hit:
		return 0, max(0, (r.walk_on.? or_else end) - MARK_GAP)
	case .Walk_On:
		return min(hit + MARK_GAP, end), end
	case .End:
		return min((r.walk_on.? or_else hit) + MARK_GAP, length), length
	}
	return
}
