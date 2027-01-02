package domain

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// The rules of writing a model and its clips for s&box without retargeting:
// clip names ModelDoc takes, names that never replace one already there,
// trimming and cutting frames, bones without scale, and units.

// A clip name as ModelDoc takes it ([A-Za-z0-9_]): runs of anything else
// become one underscore, the ends lose theirs; "clip" when nothing is left
// (a take named mixamo.com otherwise fails the compile).
sanitize_clip_name :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(0, len(name), context.temp_allocator)
	underscore := false
	for i in 0 ..< len(name) {
		c := name[i]
		if (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || (c >= '0' && c <= '9') || c == '_' {
			strings.write_byte(&b, c)
			underscore = c == '_'
		} else if !underscore {
			strings.write_byte(&b, '_')
			underscore = true
		}
	}
	out := strings.trim(strings.to_string(b), "_")
	return strings.clone(out != "" ? out : "clip", allocator)
}

// name, or with _2, _3 ... after it, whichever is not taken (ignoring case,
// as names become file names too); renamed says it had to change.
unique_name :: proc(name: string, taken: []string, allocator := context.allocator) -> (final: string, renamed: bool) {
	is_taken :: proc(name: string, taken: []string) -> bool {
		for t in taken {
			if strings.equal_fold(t, name) {
				return true
			}
		}
		return false
	}
	if !is_taken(name, taken) {
		return strings.clone(name, allocator), false
	}
	for n := 2; ; n += 1 {
		candidate := fmt.tprintf("%s_%d", name, n)
		if !is_taken(candidate, taken) {
			return strings.clone(candidate, allocator), true
		}
	}
}

// Frames first to last (inclusive, from 0): kept, or cut out with the rest
// joined.
Frame_Range :: struct {
	first, last: int,
	cut:         bool,
}

// The surviving frame count when planning a trim or a cut. Zero means
// the range does not intersect the take or would leave no frames.
trimmed_frames :: proc(frames: int, range: Frame_Range) -> int {
	first, last := max(range.first, 0), min(range.last, frames - 1)
	if first > last {
		return 0
	}
	return range.cut ? frames - (last - first + 1) : last - first + 1
}

// The clip with a range kept or cut; ok false when no frame would be left
// or the range lies outside the clip.
trim_clip :: proc(clip: Clip, range: Frame_Range, allocator := context.allocator) -> (out: Clip, ok: bool) {
	kept := trimmed_frames(clip.frames, range)
	if kept <= 0 {
		return {}, false
	}
	first, last := max(range.first, 0), min(range.last, clip.frames - 1)
	n := clip.bone_count
	out = clip
	out.frames = kept
	out.translations = make([][3]f32, kept * n, allocator)
	out.rotations = make([]quaternion128, kept * n, allocator)
	out.scales = make([][3]f32, kept * n, allocator)
	at := 0
	copy_frames :: proc(out: ^Clip, clip: Clip, from, count, at: int) {
		n := clip.bone_count
		copy(out.translations[at * n:], clip.translations[from * n:][:count * n])
		copy(out.rotations[at * n:], clip.rotations[from * n:][:count * n])
		copy(out.scales[at * n:], clip.scales[from * n:][:count * n])
	}
	if range.cut {
		copy_frames(&out, clip, 0, first, 0)
		at = first
		copy_frames(&out, clip, last + 1, clip.frames - last - 1, at)
	} else {
		copy_frames(&out, clip, first, kept, 0)
	}
	return out, true
}

// Whether any bone's rest is scaled.
skeleton_scaled :: proc(skeleton: Skeleton) -> bool {
	for b in skeleton.bones {
		if linalg.length(b.rest.scale - 1) > 1e-4 {
			return true
		}
	}
	return false
}

// The skeleton with its scales carried into where its bones are: the same
// joints in model space, each with scale 1, as DMX joints and s&box bones
// have no scale.
rigid_skeleton :: proc(skeleton: Skeleton, allocator := context.allocator) -> Skeleton {
	out := skeleton
	out.bones = make([]Bone, len(skeleton.bones), allocator)
	world := make([]Transform, len(skeleton.bones), context.temp_allocator)
	model.rest_world(skeleton, world)
	for b, i in skeleton.bones {
		out.bones[i] = b
		out.bones[i].rest = rigid_local(world, b.parent, world[i])
	}
	return out
}

// A clip of skeleton carried onto rigid_skeleton(skeleton) frame by frame.
rigid_clip :: proc(skeleton: Skeleton, clip: Clip, allocator := context.allocator) -> Clip {
	n := clip.bone_count
	out := clip
	out.translations = make([][3]f32, len(clip.translations), allocator)
	out.rotations = make([]quaternion128, len(clip.rotations), allocator)
	out.scales = make([][3]f32, len(clip.scales), allocator)
	world := make([]Transform, n, context.temp_allocator)
	for f in 0 ..< clip.frames {
		for b, i in skeleton.bones[:n] {
			o := f * n + i
			local := Transform{clip.translations[o], clip.rotations[o], clip.scales[o]}
			world[i] = b.parent >= 0 ? model.transform_mul(world[b.parent], local) : local
		}
		for b, i in skeleton.bones[:n] {
			o := f * n + i
			rigid := rigid_local(world, b.parent, world[i])
			out.translations[o], out.rotations[o], out.scales[o] = rigid.translation, rigid.rotation, 1
		}
	}
	return out
}

// world as a pose without scale under its parent's world pose without scale.
@(private = "file")
rigid_local :: proc(world: []Transform, parent: int, w: Transform) -> Transform {
	if parent < 0 {
		return {w.translation, w.rotation, 1}
	}
	p := world[parent]
	inverse := linalg.quaternion_inverse(p.rotation)
	return {model.rotate(inverse, w.translation - p.translation), linalg.normalize(inverse * w.rotation), 1}
}

// How many s&box units (inches) one unit of a file is.
INCH_METERS :: 0.0254

inch_scale :: proc(unit_meters: f32) -> f32 {
	return unit_meters > 0 ? unit_meters / INCH_METERS : 1
}

// Sizes past which a file's unit is taken to lie, in metres: what is larger than
// any creature, and smaller than an ant. A dragon of 20 m and a mouse of 8 cm are
// what their file says: to guess there is wrong as often as it is right.
MAX_BODY_METERS :: 50
MIN_BODY_METERS :: 0.003
// The least a person has, and what has no unit of its own to go by.
MIN_PERSON_METERS :: 0.1
// What one too small is brought up to at most.
USUAL_BODY_METERS :: 3

// What a user says the units of files are that do not state theirs: nothing,
// what the format has them in, or so many metres.
Unit_Said :: struct {
	keep:   bool,
	meters: f32,
}

UNIT_WORDS :: "keep, m, dm, cm, mm or in"

unit_said :: proc(word: string) -> (said: Unit_Said, ok: bool) {
	switch word {
	case "keep":
		return {keep = true}, true
	case "m":
		return {meters = 1}, true
	case "dm":
		return {meters = .1}, true
	case "cm":
		return {meters = .01}, true
	case "mm":
		return {meters = .001}, true
	case "in":
		return {meters = INCH_METERS}, true
	}
	return
}

// A model's extent along each axis in its file's units, as it stands: its
// meshes', or its bones' at rest when it has none.
model_extent :: proc(skeleton: Skeleton, meshes: []Mesh) -> [3]f32 {
	low, high := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for m in meshes {
		for p in m.positions {
			low = linalg.min(low, p)
			high = linalg.max(high, p)
		}
	}
	if low.x > high.x {
		world := make([]Transform, len(skeleton.bones), context.temp_allocator)
		model.rest_world(skeleton, world)
		for w in world {
			low = linalg.min(low, w.translation)
			high = linalg.max(high, w.translation)
		}
	}
	return low.x > high.x ? 0 : high - low
}

// A model's height in metres: its extent along its up axis.
model_height :: proc(skeleton: Skeleton, meshes: []Mesh) -> f32 {
	extent := model_extent(skeleton, meshes)
	axis := 1
	switch skeleton.up_axis {
	case .Y:
	case .Z:
		axis = 2
	case .X:
		axis = 0
	}
	return extent[axis] * max(skeleton.unit_meters, 0)
}

// The unit (metres per unit) a body size units across is read in: the file's own
// when it states one, else what the user says. Otherwise its convention (glTF's
// metres), or for a file that has none (BVH) metres under 5 units and centimetres
// over, as motion capture is written; only where that gives a size no such body
// has, the power of ten that brings it back. person is whether it is known for one.
body_unit :: proc(skeleton: Skeleton, size: f32, said := Unit_Said{}, person := false) -> f32 {
	if skeleton.unit_stated && skeleton.unit_meters > 0 {
		return skeleton.unit_meters
	}
	if said.meters > 0 {
		return said.meters
	}
	missing := skeleton.unit_meters <= 0
	unit := f64(skeleton.unit_meters)
	if missing {
		unit = size < 5 ? 1 : 0.01
	}
	if size <= 0 || said.keep {
		return f32(unit)
	}
	meters := f64(size) * unit
	if meters > MAX_BODY_METERS {
		// Centimetres read as metres, most of all.
		unit, meters = unit / 100, meters / 100
		for meters > MAX_BODY_METERS {
			unit, meters = unit / 10, meters / 10
		}
		return f32(unit)
	}
	least := f64(MIN_BODY_METERS)
	if meters < MIN_PERSON_METERS {
		mapping, _ := detect_mapping(skeleton, nil)
		if missing || person || named_humanoid(mapping) {
			least = MIN_PERSON_METERS
		}
	}
	if meters < least {
		for meters * 10 <= USUAL_BODY_METERS {
			unit, meters = unit * 10, meters * 10
		}
	}
	return f32(unit)
}

// What is said of a file size units across whose unit, was metres by its
// format, was taken for another.
unit_note :: proc(file: string, size, was, unit: f32, said := Unit_Said{}, allocator := context.allocator) -> string {
	if said.meters > 0 {
		return fmt.aprintf("%s is read in %s, as --unit says: %.3g m across", file, unit_name(unit, context.temp_allocator), size * unit, allocator = allocator)
	}
	if was <= 0 {
		return fmt.aprintf("%s does not say its units: taken as %s, %.3g m across. If that is wrong, say --unit m, cm or in", file, unit_name(unit, context.temp_allocator), size * unit, allocator = allocator)
	}
	return fmt.aprintf("%s would be %.3g m across in %s: taken as %s, %.3g m. --unit keep leaves it, and --unit m, cm or in says what it is", file, size * was, unit_name(was, context.temp_allocator), unit_name(unit, context.temp_allocator), size * unit, allocator = allocator)
}

// A body larger than this is one to ask about.
@(private)
LARGE_BODY_METERS :: 4

// What is said of a body that few are as large or as small as, in a file that does
// not state its units; "" for any other.
unit_size_note :: proc(file: string, size, unit: f32, allocator := context.allocator) -> string {
	meters := size * unit
	if meters <= 0 || meters >= MIN_PERSON_METERS && meters <= LARGE_BODY_METERS {
		return ""
	}
	return fmt.aprintf("%s is %.3g m across in %s, which it is taken to be in. If that is not meant, say --unit m, dm, cm or in", file, meters, unit_name(unit, context.temp_allocator), allocator = allocator)
}

// What is said where --unit was given for a file that states its units itself.
unit_stated_note :: proc(file: string, unit: f32, allocator := context.allocator) -> string {
	return fmt.aprintf("%s states its units itself, %s: --unit is for files that do not", file, unit_name(unit, context.temp_allocator), allocator = allocator)
}

// A unit's name for notes: metres, centimetres, or so many metres.
unit_name :: proc(unit_meters: f32, allocator := context.allocator) -> string {
	switch unit_meters {
	case 1:
		return "metres"
	case 0.1:
		return "decimetres"
	case 0.01:
		return "centimetres"
	case 0.001:
		return "millimetres"
	case 0.0254:
		return "inches"
	}
	return fmt.aprintf("units of %g m", unit_meters, allocator = allocator)
}

// The name a clip goes by: its take's name, or the file's when the take's is
// an exporter's placeholder (Mixamo's mixamo.com, Unreal Take, Take 001) and
// the file holds that one clip.
clip_name_for :: proc(take, file_stem: string, clips_in_file: int) -> string {
	lower := strings.to_lower(strings.trim_space(take), context.temp_allocator)
	placeholder := lower == "" || lower == "mixamo.com" || strings.has_prefix(lower, "unreal take") || strings.has_prefix(lower, "unreal_take") || strings.has_prefix(lower, "take 0") || lower == "take_001" || lower == "default take" || lower == "anim" || lower == "scene"
	if placeholder && clips_in_file <= 1 && file_stem != "" {
		return file_stem
	}
	return take
}

// Whether a clip ends in the pose it starts with, so it plays as a loop: every
// bone's turn within LOOP_DEGREES and the root's place within LOOP_DISTANCE of
// the body's size. Clips that travel do not loop in place, and one that plays
// once does not loop.
LOOP_DEGREES :: 4
LOOP_DISTANCE :: 0.02

clip_loops :: proc(skeleton: Skeleton, clip: Clip) -> bool {
	if clip.frames < 3 {
		return false
	}
	n := clip.bone_count
	last := (clip.frames - 1) * n
	size: f32 = 0
	for b in skeleton.bones {
		size += linalg.length(b.rest.translation)
	}
	limit := math.cos(f32(LOOP_DEGREES) * math.RAD_PER_DEG * 0.5)
	for b, i in skeleton.bones[:min(n, len(skeleton.bones))] {
		a, z := clip.rotations[i], clip.rotations[last + i]
		dot := abs(real(a) * real(z) + imag(a) * imag(z) + jmag(a) * jmag(z) + kmag(a) * kmag(z))
		if dot < limit {
			return false
		}
		if b.parent < 0 && linalg.length(clip.translations[last + i] - clip.translations[i]) > LOOP_DISTANCE * max(size, 1e-6) {
			return false
		}
	}
	return !clip_plays_once(clip)
}

// Words in the names of clips that go round, anywhere in them.
@(private = "file")
ROUND_WORDS :: []string{"loop", "idle", "walk", "run", "jog", "sprint"}
// Those that go round unless the name has one of a single move as well, and
// begin a word of it: "eat" is in death too.
@(private = "file")
ROUND_BEGINNINGS :: []string{"danc", "eat", "swim", "fly", "flap", "glid", "hover", "float", "crawl", "climb", "march", "strafe", "sneak", "graz", "breath", "sleep"}
@(private = "file")
ONCE_BEGINNINGS :: []string{"attack", "kick", "punch", "knee", "bite", "hit", "shoot", "slash", "strike", "jump", "start", "stop", "begin", "end", "land", "take", "death", "die", "dying"}

// Whether a name says its clip goes round.
@(private = "file")
named_round :: proc(name: string) -> bool {
	small := make([]byte, len(name), context.temp_allocator)
	for &c, i in small {
		c = name[i] >= 'A' && name[i] <= 'Z' ? name[i] + 32 : name[i]
	}
	lower := string(small)
	for word in ROUND_WORDS {
		if strings.contains(lower, word) {
			return true
		}
	}
	round := false
	letter :: proc(c: byte) -> bool {
		return c >= 'a' && c <= 'z'
	}
	for i in 0 ..< len(lower) {
		// A word begins behind what is no letter, and at a capital behind a small one.
		if !letter(lower[i]) || i > 0 && letter(lower[i - 1]) && !(name[i] != lower[i] && name[i - 1] == lower[i - 1]) {
			continue
		}
		for word in ONCE_BEGINNINGS {
			if strings.has_prefix(lower[i:], word) {
				return false
			}
		}
		for word in ROUND_BEGINNINGS {
			round ||= strings.has_prefix(lower[i:], word)
		}
	}
	// A dance goes by its name however it is written: sambadancing.
	return round || strings.contains(lower, "danc")
}

// How many times faster than it mostly moves, and how fast at least (a bone's
// turn in degrees a second, over all bones), a clip is at its fastest when it
// is one short move: a punch or a shot from a stance and back into it.
@(private = "file")
ONCE_TIMES :: 4.5
@(private = "file")
ONCE_SPEED :: 100

// The share of its usual speed a clip has left at both ends, and how fast it is
// at least in between, when it comes out of a rest and goes back into it: what
// goes round is as quick there as anywhere.
@(private = "file")
ONCE_RESTS :: .3
@(private = "file")
ONCE_MOVES :: 75
// The same of one end alone, where the clip is in full swing at the other: it
// breaks out of a rest, or ends in one. Each end is the mean of this many steps:
// a file may have its last pose twice.
@(private = "file")
ONCE_STOPS :: .1
@(private = "file")
ONCE_STEPS :: 3

// Whether a clip is one move, played once, though it may end in the pose it
// starts in. Its name says so where it can.
clip_plays_once :: proc(clip: Clip) -> bool {
	n := clip.bone_count
	if clip.frames < 3 || n == 0 {
		return false
	}
	if named_round(clip.name) {
		return false
	}
	speeds := make([]f32, clip.frames - 1, context.temp_allocator)
	for &speed, f in speeds {
		for b in f * n ..< (f + 1) * n {
			turn := rotation_degrees(clip.rotations[b], clip.rotations[b + n])
			speed += turn * turn
		}
		speed = math.sqrt(speed / f32(n)) * clip.fps
	}
	ends := max(speeds[0], speeds[len(speeds) - 1])
	steps := min(ONCE_STEPS, len(speeds))
	first, last := math.sum(speeds[:steps]) / f32(steps), math.sum(speeds[len(speeds) - steps:]) / f32(steps)
	slice.sort(speeds)
	fastest, usual := speeds[len(speeds) - 1], speeds[len(speeds) / 2]
	if fastest <= ONCE_MOVES {
		return false
	}
	return fastest > ONCE_SPEED && fastest > ONCE_TIMES * usual || ends < ONCE_RESTS * usual || min(first, last) < ONCE_STOPS * usual && max(first, last) > usual
}
