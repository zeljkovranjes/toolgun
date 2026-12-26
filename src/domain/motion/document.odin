// The MotionBricks editor's model of a motion: a Smart Primitive document, as
// MotionBricks' authoring session gives it (docs in the sbox-motionbricks
// repository, SessionTools.cs). MotionBricks owns the document, checks every
// change and keeps its undo history; toolgun reads it and asks for changes.
package motion

import "core:fmt"
import "core:math"
import "core:strconv"
import "core:strings"

import "../../domain"
import "../../jsondoc"

// Where a node is in the scene: inches, and degrees about the up axis.
Place :: struct {
	position: [3]f32,
	yaw:      f32,
}

// A key pose: a moment of a clip the character reaches at the node.
Pose :: struct {
	// The clip's file, as the document names it; "" before one is chosen.
	clip:       string,
	// The moment, in seconds from the clip's start.
	at:         f32,
	// How long the way to it may take, in the model's tokens.
	min_tokens: int,
	max_tokens: int,
	// How many frames before the pose the next motion may take over.
	early:      int,
	// How many of the pose's four samples count.
	samples:    int,
	hips:       bool,
	pins:       bit_set[Pin],
	contacts:   []Contact,
	// The parts of the body moved away from where the clip has them.
	moved:      bit_set[Part],
}

// A part of the body kept on a point of the object.
Contact :: struct {
	part:    Part,
	// The node with the contact point.
	point:   int,
	hold:    Hold,
	// The pose it is held until, with .Until_Pose.
	until:   int,
	weight:  f32,
	fingers: Fingers,
}

Part :: enum {
	Left_Hand,
	Right_Hand,
	Left_Foot,
	Right_Foot,
	Hips,
}

Hold :: enum {
	At_Pose,
	Until_Next,
	Until_Pose,
}

Fingers :: enum {
	Open,
	Flat,
	Grip,
	Point,
}

// As the document writes them.
PART_KEYS := [Part]string{.Left_Hand = "left_hand", .Right_Hand = "right_hand", .Left_Foot = "left_foot", .Right_Foot = "right_foot", .Hips = "hips"}
HOLD_KEYS := [Hold]string{.At_Pose = "at_pose", .Until_Next = "until_next", .Until_Pose = "until_pose"}
FINGERS_KEYS := [Fingers]string{.Open = "open", .Flat = "flat", .Grip = "grip", .Point = "point"}

// A hand or foot held where the clip's pose has it, in the order of the
// document's mask.
Pin :: enum {
	Left_Hand,
	Right_Hand,
	Left_Foot,
	Right_Foot,
}

Node :: struct {
	id:       int,
	// 0 for the root.
	parent:   int,
	depth:    int,
	name:     string,
	visible:  bool,
	// In the object's own frame, whatever the node is under: metres, +X
	// forward, +Y left, +Z up. A session takes places in this frame too, as
	// its space "object".
	position: [3]f32,
	yaw:      f32,
	// In the scene, when the motion belongs to an object there.
	world:    Maybe(Place),
	pose:     Maybe(Pose),
	// How far the pose's figure looks away from its node's +X, in degrees.
	facing:   f32,
	// Where the pose has the parts of the body, on MotionBricks' own skeleton:
	// metres from the node. A part is moved to a place in this space.
	parts:    [Part]Maybe([3]f32),
	// An interaction box's width, depth and height in metres.
	box:      Maybe([3]f32),
	pivot:    bool,
	// A point on the object a hand or foot can be kept on, and how thick what a
	// hand grips there is: its radius in metres.
	contact:  bool,
	grip:     f32,
	// The way the surface looks there, within the node; {} if it is not known
	// in the object's frame, as under a node that leans.
	normal:   [3]f32,
}

// A handle's radius where the document says none.
GRIP_RADIUS :: f32(0.01)

// Poses in the order the character reaches them.
Sequence :: struct {
	id:    int,
	name:  string,
	steps: []int,
	// The node that turns the sequence toward the approach, 0 for none.
	pivot: int,
	// Its steps are marks of one clip, which plays as it was recorded.
	recorded: bool,
}

Document :: struct {
	name:      string,
	// Every parent before its children.
	nodes:     []Node,
	sequences: []Sequence,
	// The object as it is seen, its lowest and highest corner, and the ground
	// in front of it, in its own frame. Known for an object in the scene.
	bounds:    Maybe([2][3]f32),
	floor:     Maybe(f32),
}

// The way clips look on a node that is not turned: along -Y.
CLIP_FACING :: -90

// A clip a pose can take, by its path under the project's Assets.
Clip :: struct {
	path:    string,
	seconds: f32,
	// Why it cannot be read, or "".
	problem: string,
}

clips_read :: proc(object: jsondoc.Object, allocator := context.allocator) -> []Clip {
	clips := make([dynamic]Clip, allocator)
	for item in array(object, "clips") {
		c, is_object := item.(jsondoc.Object)
		if is_object {
			append(&clips, Clip{strings.clone(domain.string_member(c, "path"), allocator), number(c, "duration"), strings.clone(domain.string_member(c, "problem"), allocator)})
		}
	}
	return clips[:]
}

// Reads the document of a session's answer.
document_read :: proc(value: jsondoc.Value, allocator := context.allocator) -> (document: Document, error: string) {
	context.allocator = allocator
	object, is_object := value.(jsondoc.Object)
	if !is_object {
		return {}, "MotionBricks gave no document."
	}
	if version := int(number(object, "schema_version")); version < 1 || version > 2 {
		return {}, fmt.aprintf("This motion is of version %d, which this Toolgun does not know. Update Toolgun.", version)
	}
	document.name = strings.clone(domain.string_member(object, "name"))
	root, has_root := jsondoc.get(object, "root")
	if _, is_node := root.(jsondoc.Object); !has_root || !is_node {
		return {}, "The motion has no root."
	}
	nodes := make([dynamic]Node)
	node_read(&nodes, root.(jsondoc.Object), 0, 0)
	document.nodes = nodes[:]
	sequences := make([dynamic]Sequence)
	for item in array(object, "sequences") {
		s, is_sequence := item.(jsondoc.Object)
		if !is_sequence {
			continue
		}
		ids := array(s, "node_ids")
		steps := make([]int, len(ids))
		for id, i in ids {
			steps[i] = int(as_number(id))
		}
		append(&sequences, Sequence{id = int(number(s, "id")), name = strings.clone(domain.string_member(s, "name")), steps = steps, pivot = int(number(s, "pivot_node_id")), recorded = flag(s, "play_recording", false)})
	}
	document.sequences = sequences[:]
	return document, ""
}

// What a session says about its motion beside the document: which way each
// pose's figure looks, and the object's size.
session_read :: proc(document: ^Document, session: jsondoc.Object) {
	for item in array(session, "ghosts") {
		ghost, is_ghost := item.(jsondoc.Object)
		node := is_ghost ? node_find(document^, int(number(ghost, "node"))) : nil
		if node == nil {
			continue
		}
		// A pose may name its moment by a frame; the session has it in seconds.
		if pose, has := &node.pose.?; has {
			if _, given := jsondoc.get(ghost, "seconds"); given {
				pose.at = number(ghost, "seconds")
			}
		}
		// From the right side of the body to its left, by hands and feet.
		left: [2]f32
		for part in array(ghost, "parts") {
			p, is_part := part.(jsondoc.Object)
			if !is_part {
				continue
			}
			at := vector(p, "position").xy
			of, known := part_of(domain.string_member(p, "effector"))
			if !known {
				continue
			}
			node.parts[of] = vector(p, "position")
			#partial switch of {
			case .Left_Hand, .Left_Foot:
				left += at
			case .Right_Hand, .Right_Foot:
				left -= at
			}
		}
		if abs(left.x) + abs(left.y) > 0.05 {
			node.facing = math.to_degrees(math.atan2(-left.x, left.y))
		}
	}
	if found, _ := jsondoc.get(session, "objectBounds"); found != nil {
		if bounds, is_object := found.(jsondoc.Object); is_object {
			document.bounds = [2][3]f32{vector(bounds, "min"), vector(bounds, "max")}
		}
	}
	if found, _ := jsondoc.get(session, "floor"); found != nil {
		if _, is_number := found.(jsondoc.Number); is_number {
			document.floor = number(session, "floor")
		}
	}
}

// Where the first pose of a motion goes: on the ground in front of the object,
// looking at it, with room for an arm to reach it.
first_place :: proc(document: Document) -> (position: [3]f32, yaw: f32) {
	ARM :: 0.5
	yaw = 180 - CLIP_FACING
	bounds, known := document.bounds.?
	if !known {
		return {0.6, 0, document.floor.? or_else 0}, math.remainder(yaw, 360)
	}
	return {bounds[1].x + ARM, (bounds[0].y + bounds[1].y) / 2, document.floor.? or_else bounds[0].z}, math.remainder(yaw, 360)
}

node_find :: proc(document: Document, id: int) -> ^Node {
	for &node in document.nodes {
		if node.id == id {
			return &node
		}
	}
	return nil
}

@(private)
node_read :: proc(nodes: ^[dynamic]Node, object: jsondoc.Object, parent, depth: int) {
	node := Node {
		id      = int(number(object, "id")),
		parent  = parent,
		depth   = depth,
		name    = strings.clone(domain.string_member(object, "name")),
		visible = flag(object, "visible", true),
		facing  = CLIP_FACING,
	}
	local := domain.object_member(object, "local_transform")
	node.position = vector(local, "translation")
	if euler := array(object, "euler_degrees"); len(euler) == 3 {
		node.yaw = as_number(euler[2])
	} else if q := array(local, "rotation_xyzw"); len(q) == 4 {
		// A node placed in the scene has its turn in the rotation alone.
		x, y, z, w := as_number(q[0]), as_number(q[1]), as_number(q[2]), as_number(q[3])
		node.yaw = math.to_degrees(math.atan2(2 * (w * z + x * y), 1 - 2 * (y * y + z * z)))
	}
	// The document has a node's place within its parent. The root is the object.
	if parent == 0 {
		node.position, node.yaw = 0, 0
	} else {
		for above in nodes {
			if above.id == parent {
				turn := math.to_radians(above.yaw)
				c, s := math.cos(turn), math.sin(turn)
				p := node.position
				node.position = above.position + {p.x * c - p.y * s, p.x * s + p.y * c, p.z}
				node.yaw += above.yaw
			}
		}
		node.yaw = math.remainder(node.yaw, 360)
	}
	if world, found := jsondoc.get(object, "worldTransform"); found {
		if w, is_object := world.(jsondoc.Object); is_object {
			node.world = Place{vector(w, "position"), number(w, "yaw")}
		}
	}
	for item in array(object, "components") {
		c, is_object := item.(jsondoc.Object)
		if !is_object {
			continue
		}
		switch domain.string_member(c, "type") {
		case "target_pose":
			pose := Pose {
				clip       = strings.clone(domain.string_member(c, "clip")),
				at         = number(c, "sample_time_seconds"),
				min_tokens = int(number(c, "min_tokens")),
				max_tokens = int(number(c, "max_tokens")),
				early      = int(number(c, "transition_early_by_frames")),
				samples    = int(number(c, "num_poses_to_use")),
				hips       = flag(c, "hips_constrained", false),
			}
			mask := int(number(c, "ik_pin_mask"))
			for pin in Pin {
				if mask & (1 << uint(pin)) != 0 {
					pose.pins += {pin}
				}
			}
			contacts := make([dynamic]Contact)
			for held in array(c, "contacts") {
				if k, is_contact := held.(jsondoc.Object); is_contact {
					append(&contacts, contact_read(k))
				}
			}
			pose.contacts = contacts[:]
			for moved in array(c, "overrides") {
				if m, is_moved := moved.(jsondoc.Object); is_moved {
					if part, known := part_of(domain.string_member(m, "effector")); known {
						pose.moved += {part}
					}
				}
			}
			node.pose = pose
		case "interaction_box":
			node.box = [3]f32{number(c, "width"), number(c, "depth"), number(c, "height")}
		case "pivot":
			node.pivot = true
		case "contact_point":
			node.contact = true
			node.grip = GRIP_RADIUS
			q := array(local, "rotation_xyzw")
			if len(q) != 4 || abs(as_number(q[0])) + abs(as_number(q[1])) < 1e-3 {
				node.normal = vector(c, "normal")
			}
			if _, given := jsondoc.get(c, "grip_radius"); given {
				node.grip = number(c, "grip_radius")
			}
		}
	}
	append(nodes, node)
	for child in array(object, "children") {
		if c, is_object := child.(jsondoc.Object); is_object {
			node_read(nodes, c, node.id, depth + 1)
		}
	}
}

// The part of the body MotionBricks names so.
part_of :: proc(key: string) -> (part: Part, known: bool) {
	for name, of in PART_KEYS {
		if name == key {
			return of, true
		}
	}
	return
}

@(private)
contact_read :: proc(object: jsondoc.Object) -> (contact: Contact) {
	contact.point = int(number(object, "point"))
	contact.until = int(number(object, "pose"))
	contact.weight = 1
	if _, given := jsondoc.get(object, "weight"); given {
		contact.weight = number(object, "weight")
	}
	contact.part, _ = part_of(domain.string_member(object, "effector"))
	for key, hold in HOLD_KEYS {
		if domain.string_member(object, "hold") == key {
			contact.hold = hold
		}
	}
	for key, fingers in FINGERS_KEYS {
		if domain.string_member(object, "fingers") == key {
			contact.fingers = fingers
		}
	}
	return
}

// A pose's contacts as the document writes them.
contacts_write :: proc(contacts: []Contact, allocator := context.allocator) -> jsondoc.Value {
	context.allocator = allocator
	list: jsondoc.Array
	for contact in contacts {
		object: jsondoc.Object
		jsondoc.set(&object, "effector", PART_KEYS[contact.part])
		jsondoc.set(&object, "point", jsondoc.Number(fmt.aprint(contact.point)))
		jsondoc.set(&object, "hold", HOLD_KEYS[contact.hold])
		if contact.hold == .Until_Pose {
			jsondoc.set(&object, "pose", jsondoc.Number(fmt.aprint(contact.until)))
		}
		jsondoc.set(&object, "weight", jsondoc.Number(fmt.aprint(contact.weight)))
		jsondoc.set(&object, "fingers", FINGERS_KEYS[contact.fingers])
		append(&list, object)
	}
	return list
}

// The size of a new start area in metres. A character may start from another
// metre and a half around it.
START_AREA :: [3]f32{1.2, 1.2, 1.8}

has_start_area :: proc(document: Document) -> bool {
	for node in document.nodes {
		if node.box != nil {
			return true
		}
	}
	return false
}

// ---- timing -------------------------------------------------------------------------------------

MIN_TOKENS :: 6
MAX_TOKENS :: 16
MAX_EARLY :: 20

@(private)
RATE :: 30

// How long the motion to a pose plays, in seconds: a token is four frames, the
// generation's overlap with its neighbours takes six, and the frames between
// the first and the last count. The next motion taking over early ends it sooner.
token_seconds :: proc(tokens: int, early := 0) -> f32 {
	return f32(max(0, tokens * 4 - 7 - early)) / RATE
}

// The tokens whose motion plays closest to seconds long.
seconds_tokens :: proc(seconds: f32, early := 0) -> int {
	return clamp(int((seconds * RATE + 7 + f32(early)) / 4 + 0.5), MIN_TOKENS, MAX_TOKENS)
}

// ---- JSON ---------------------------------------------------------------------------------------

@(private)
as_number :: proc(value: jsondoc.Value) -> f32 {
	n, _ := value.(jsondoc.Number)
	v, _ := strconv.parse_f32(string(n))
	return v
}

@(private)
number :: proc(object: jsondoc.Object, key: string) -> f32 {
	value, _ := jsondoc.get(object, key)
	return as_number(value)
}

@(private)
flag :: proc(object: jsondoc.Object, key: string, otherwise: bool) -> bool {
	value, _ := jsondoc.get(object, key)
	if b, is_bool := value.(bool); is_bool {
		return b
	}
	return otherwise
}

@(private)
array :: proc(object: jsondoc.Object, key: string) -> jsondoc.Array {
	value, _ := jsondoc.get(object, key)
	a, _ := value.(jsondoc.Array)
	return a
}

@(private)
vector :: proc(object: jsondoc.Object, key: string) -> (v: [3]f32) {
	for item, i in array(object, key) {
		if i < 3 {
			v[i] = as_number(item)
		}
	}
	return
}

// ---- names --------------------------------------------------------------------------------------

PART_NAMES := [Part]string {
	.Left_Hand  = "Left hand",
	.Right_Hand = "Right hand",
	.Left_Foot  = "Left foot",
	.Right_Foot = "Right foot",
	.Hips       = "Hips",
}

PIN_NAMES := [Pin]string {
	.Left_Hand  = "Left hand",
	.Right_Hand = "Right hand",
	.Left_Foot  = "Left foot",
	.Right_Foot = "Right foot",
}

// A name no node of the motion has: "Pose 1", "Pose 2".
free_name :: proc(document: Document, kind: string, allocator := context.allocator) -> string {
	next: for i := 1;; i += 1 {
		name := fmt.tprintf("%s %d", kind, i)
		for node in document.nodes {
			if node.name == name {
				continue next
			}
		}
		return strings.clone(name, allocator)
	}
}

// Where the project's own motions and clips are, under its Assets. A game is
// published with MotionBricks' folder; motions elsewhere, which only their
// objects name, would be left out of it. MotionBricks' updates replace just the
// files that came with it.
MOTIONS_FOLDER :: "motionbricks/motions/"
CLIPS_FOLDER :: MOTIONS_FOLDER + "clips"

// Whether a motion came with MotionBricks.
shipped :: proc(path: string) -> bool {
	return strings.has_prefix(path, "motionbricks/") && !strings.has_prefix(path, MOTIONS_FOLDER)
}

// Where a new motion of this name is saved, under the project's Assets.
document_path :: proc(name: string, allocator := context.allocator) -> string {
	return strings.concatenate({MOTIONS_FOLDER, plain_name(name, "motion"), ".smart_primitive.json"}, allocator)
}

// The clip file a motion file, or one of its several clips, becomes.
clip_file :: proc(path: string, clip := "", allocator := context.allocator) -> string {
	at := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
	name := path[at + 1:]
	if dot := strings.last_index_byte(name, '.'); dot > 0 {
		name = name[:dot]
	}
	if clip != "" {
		name = strings.concatenate({name, " ", clip}, context.temp_allocator)
	}
	return strings.concatenate({plain_name(name, "clip"), ".clip.json"}, allocator)
}

// A name as a file name: small letters, digits and single underscores.
@(private)
plain_name :: proc(name, otherwise: string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in name {
		switch c {
		case 'a' ..= 'z', '0' ..= '9':
			strings.write_rune(&b, c)
		case 'A' ..= 'Z':
			strings.write_rune(&b, c + 32)
		case:
			if n := len(b.buf); n > 0 && b.buf[n - 1] != '_' {
				strings.write_byte(&b, '_')
			}
		}
	}
	plain := strings.trim_right(strings.to_string(b), "_")
	return plain != "" ? plain : otherwise
}

// A clip's or motion's name without its folders and endings.
clip_name :: proc(path: string) -> string {
	at := max(strings.last_index_byte(path, '/'), strings.last_index_byte(path, '\\'))
	name := path[at + 1:]
	for ending in ([]string{".clip.json", ".smart_primitive.json", ".soma.bvh", ".bvh"}) {
		if strings.has_suffix(name, ending) {
			return name[:len(name) - len(ending)]
		}
	}
	return name
}

// The node a problem is about, if it names one.
problem_node :: proc(problem: string) -> (id: int, about: bool) {
	if !strings.has_prefix(problem, "Node ") {
		return
	}
	for c in problem[5:] {
		if c < '0' || c > '9' {
			return id, about && c == ' '
		}
		id, about = id * 10 + int(c - '0'), true
	}
	return 0, false
}

// MotionBricks' own words for a problem, without the names of its tools.
problem_text :: proc(problem: string, allocator := context.allocator) -> string {
	// The rules MotionBricks adds to a project cover its folder, but an editor
	// that was open then has not read them.
	if strings.has_prefix(problem, "Assets/motionbricks/") && strings.contains(problem, "not covered by publishing rules") {
		return strings.clone("s&box has not read the project's new settings yet. Restart it before you publish.", allocator)
	}
	if strings.has_prefix(problem, "Node ") {
		for part in Part {
			key := PART_KEYS[part]
			name := strings.to_lower(PART_NAMES[part], context.temp_allocator)
			for said in ([2][2]string{{" contact is behind the body", "the spot for the %s is behind the body. Turn the pose toward it."}, {" missed its pose override", "the %s cannot get to where it was dragged."}}) {
				at := strings.index(problem, strings.concatenate({"): ", key, said[0]}, context.temp_allocator))
				open := strings.index_byte(problem, '(')
				if at > open && open > 0 {
					return strings.concatenate({problem[open + 1:at], ": ", fmt.tprintf(said[1], name)}, allocator)
				}
			}
		}
		if open := strings.index_byte(problem, '('); open > 0 {
			if length := strings.index(problem[open:], ") needs a SOMA"); length > 0 {
				return fmt.aprintf("%s needs a clip.", problem[open + 1:open + length], allocator = allocator)
			}
			// Another of its sentences: the pose and the part by their names.
			if end := strings.index(problem[open:], "): "); end > 0 {
				said := problem[open + end + 3:]
				for part in Part {
					said, _ = strings.replace_all(said, PART_KEYS[part], fmt.tprintf("the %s", strings.to_lower(PART_NAMES[part], context.temp_allocator)), context.temp_allocator)
				}
				return strings.concatenate({problem[open + 1:open + end], ": ", said}, allocator)
			}
		}
	}
	EMPTY :: "Add a Target Pose step to sequence '"
	if strings.has_prefix(problem, EMPTY) {
		return fmt.aprintf("%s has no poses yet.", strings.trim_suffix(problem[len(EMPTY):], "'."), allocator = allocator)
	}
	return strings.clone(problem, allocator)
}

// Whether a part of the body is on a point of the object at a step: put there
// by it, or by one before that holds on until it.
@(private)
kept_at :: proc(document: Document, sequence: Sequence, step: int, part: Part) -> bool {
	at := -1
	for id, i in sequence.steps {
		if id == step {
			at = i
		}
	}
	for id, i in sequence.steps {
		if i > at {
			break
		}
		node := node_find(document, id)
		if node == nil {
			continue
		}
		for contact in (node.pose.? or_else {}).contacts {
			if contact.part != part {
				continue
			}
			until := i
			switch contact.hold {
			case .At_Pose:
			case .Until_Next:
				until = i + 1
			case .Until_Pose:
				for later, k in sequence.steps[i:] {
					if later == contact.until {
						until = i + k
					}
				}
			}
			if until >= at {
				return true
			}
		}
	}
	return false
}

// How far a hand or foot ended from where the pose has it, from one of the
// preview's endpoint errors; "" when it is close enough not to matter, or the
// next motion was allowed to take over before it.
miss_text :: proc(value: jsondoc.Value, document: Document, allocator := context.allocator) -> string {
	CLOSE :: 1.0
	object, _ := value.(jsondoc.Object)
	inches := number(object, "inches")
	if inches < CLOSE || flag(object, "soft", false) {
		return ""
	}
	pose := ""
	part := domain.string_member(object, "effector")
	of: Maybe(Part)
	switch part {
	case "Hips":
		part, of = "the hips", .Hips
	case "LeftHand":
		part, of = "the left hand", .Left_Hand
	case "RightHand":
		part, of = "the right hand", .Right_Hand
	case "LeftFoot":
		part, of = "the left foot", .Left_Foot
	case "RightFoot":
		part, of = "the right foot", .Right_Foot
	}
	if node := node_find(document, int(number(object, "node"))); node != nil {
		pose = node.name
		// In a recording only what is kept on the object has a place to be.
		if sequence, recorded := recording_of(document, node.id); recorded {
			part_kept, known := of.?
			if !known || !kept_at(document, sequence, node.id, part_kept) {
				return ""
			}
		}
	}
	return fmt.aprintf("%s: %s ended %.0f cm away.", pose, part, inches * 2.54, allocator = allocator)
}

// Where a character starts for the first pose of an order when the way
// MotionBricks would take leads through the object: from the open side, facing
// the pose. ok is false when its own way is as good.
//
// It starts a metre behind the pose. A pose with its back to a wall has the
// wall there.
open_start :: proc(document: Document, sequence: Sequence) -> (start: Place, ok: bool) {
	BEHIND :: 39.37
	AWAY :: 70
	if len(sequence.steps) == 0 || len(document.nodes) == 0 {
		return
	}
	first := node_find(document, sequence.steps[0])
	if first == nil {
		return
	}
	pose := first.world.? or_return
	object := document.nodes[0].world.? or_return
	out := pose.position.xy - object.position.xy
	distance := math.sqrt(out.x * out.x + out.y * out.y)
	if distance < 1 {
		return
	}
	turn := math.to_radians(pose.yaw + first.facing)
	behind := pose.position.xy - [2]f32{math.cos(turn), math.sin(turn)} * BEHIND - object.position.xy
	if math.sqrt(behind.x * behind.x + behind.y * behind.y) >= distance {
		return
	}
	at := pose.position.xy + out / distance * AWAY
	return {{at.x, at.y, pose.position.z}, math.to_degrees(math.atan2(-out.y, -out.x))}, true
}
