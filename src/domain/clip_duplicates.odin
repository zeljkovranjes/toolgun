package domain

import "core:hash"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../formats/model"

// Duplicate animations: two clips holding the same motion, so a user doesn't
// port or keep both.
//
//   Exact     the same decoded pose tracks: bones matched by name, each
//             translation and rotation quantized, then hashed, whatever the
//             clips' names or files.
//   Near      the same motion within a tolerance once both are stretched over
//             one normalized time (length and frame rate aligned): every
//             shared bone's rotation, and its translation (root motion
//             included), at a dozen samples.
//   Mirrored  near once one of them is mirrored left for right (clips with a
//             skeleton whose bones pair by side).
//
// The hash runs over every clip; the near checks only between clips of the
// same kind (additive or not) whose lengths fall in the same bucket.

// A clip to check: its tracks name the bones they move.
Dup_Clip :: struct {
	name:     string,
	// Where it comes from (a file, a graph), for the report.
	origin:   string,
	// One per track, in the clip's track order.
	bones:    []string,
	clip:     Clip,
	additive: bool,
	// The skeleton the tracks are on (its bones in track order, rest and
	// parents), for the mirrored check; nil skips it.
	skeleton: ^Skeleton,
	// Its exact hash when clip is a reduced copy (dup_reduce); 0 hashes clip.
	hash:     u64,
}

Dup_Kind :: enum u8 {
	Exact,
	Near,
	Mirrored,
}

DUP_KIND_TEXT := [Dup_Kind]string {
	.Exact    = "duplicate",
	.Near     = "near duplicate",
	.Mirrored = "mirrored copy",
}

// b holds the same motion as a (a < b).
Duplicate :: struct {
	a, b:    int,
	kind:    Dup_Kind,
	// The largest turn of a shared bone between them (degrees) and the
	// largest gap between a shared bone's translations (units).
	degrees: f32,
	units:   f32,
}

Dup_Options :: struct {
	// Near: every shared bone within these at every sample.
	degrees: f32,
	units:   f32,
	// Seconds per length bucket.
	bucket:  f32,
	samples: int,
}

DUP_DEFAULTS :: Dup_Options {
	degrees = 4,
	units   = 0.5,
	bucket  = 0.1,
	samples = 12,
}

// Quantization of the exact hash: a ten-thousandth of a quaternion component
// and a hundredth of a unit.
@(private = "file")
DUP_ROTATION_STEP :: 1e4
@(private = "file")
DUP_TRANSLATION_STEP :: 100

// The exact hash of a clip: its frame count, kind, and each track's bone
// name and quantized poses, the tracks in bone name order.
clip_hash :: proc(c: Dup_Clip) -> u64 {
	n := c.clip.bone_count
	order := make([]int, n, context.temp_allocator)
	for &o, i in order {
		o = i
	}
	names := c.bones
	// Sorted by name (a closure-free insertion sort: tracks are few).
	for i in 1 ..< n {
		for k := i; k > 0 && dup_name_less(names, order[k], order[k - 1]); k -= 1 {
			order[k], order[k - 1] = order[k - 1], order[k]
		}
	}
	h: u64 = 0xcbf29ce484222325
	mix :: proc(h: ^u64, data: []byte) {
		h^ = hash.fnv64a(data, h^)
	}
	head := [2]i64{i64(c.clip.frames), c.additive ? 1 : 0}
	mix(&h, slice.to_bytes(head[:]))
	for track in order {
		name := track < len(names) ? names[track] : ""
		mix(&h, transmute([]byte)strings.to_lower(name, context.temp_allocator))
		for f in 0 ..< c.clip.frames {
			o := f * n + track
			q := c.clip.rotations[o]
			if real(q) < 0 {
				q = -q
			}
			t := c.clip.translations[o]
			values := [7]i64 {
				i64(math.round(imag(q) * DUP_ROTATION_STEP)),
				i64(math.round(jmag(q) * DUP_ROTATION_STEP)),
				i64(math.round(kmag(q) * DUP_ROTATION_STEP)),
				i64(math.round(real(q) * DUP_ROTATION_STEP)),
				i64(math.round(t.x * DUP_TRANSLATION_STEP)),
				i64(math.round(t.y * DUP_TRANSLATION_STEP)),
				i64(math.round(t.z * DUP_TRANSLATION_STEP)),
			}
			mix(&h, slice.to_bytes(values[:]))
		}
	}
	return h
}

@(private = "file")
dup_name_less :: proc(names: []string, a, b: int) -> bool {
	x := a < len(names) ? names[a] : ""
	y := b < len(names) ? names[b] : ""
	return strings.compare(x, y) < 0
}

// c with its exact hash taken and its clip cut down to the samples the near
// checks read (the same results, a fraction of the memory): for sets too
// large to hold whole.
dup_reduce :: proc(c: Dup_Clip, options := DUP_DEFAULTS, allocator := context.allocator) -> Dup_Clip {
	out := c
	out.hash = clip_hash(c)
	samples := max(options.samples, 2)
	n := c.clip.bone_count
	if c.clip.frames <= samples {
		out.clip.translations = slice.clone(c.clip.translations, allocator)
		out.clip.rotations = slice.clone(c.clip.rotations, allocator)
		out.clip.scales = nil
		return out
	}
	out.clip.frames = samples
	out.clip.fps = f32(samples - 1) / max(clip_seconds(c.clip), 1e-6)
	out.clip.translations = make([][3]f32, samples * n, allocator)
	out.clip.rotations = make([]quaternion128, samples * n, allocator)
	out.clip.scales = nil
	for k in 0 ..< samples {
		t := f32(k) / f32(samples - 1)
		for track in 0 ..< n {
			out.clip.rotations[k * n + track], out.clip.translations[k * n + track] = dup_sample(c.clip, track, t)
		}
	}
	return out
}

// A clip's length in seconds: 0 for one frame.
clip_seconds :: proc(c: Clip) -> f32 {
	return c.frames > 1 && c.fps > 0 ? f32(c.frames - 1) / c.fps : 0
}

// Every duplicate among clips, each later clip against the earlier ones.
find_duplicates :: proc(clips: []Dup_Clip, options := DUP_DEFAULTS, allocator := context.allocator) -> []Duplicate {
	found := make([dynamic]Duplicate, allocator)
	n := len(clips)
	if n < 2 {
		return found[:]
	}
	// Exact: the hash.
	hashes := make([]u64, n, context.temp_allocator)
	first := make(map[u64]int, n, context.temp_allocator)
	exact := make([]bool, n, context.temp_allocator)
	for c, i in clips {
		hashes[i] = c.hash != 0 ? c.hash : clip_hash(c)
		if k, seen := first[hashes[i]]; seen {
			append(&found, Duplicate{a = k, b = i, kind = .Exact})
			exact[i] = true
		} else {
			first[hashes[i]] = i
		}
	}
	// Near and mirrored: within a length bucket of the same kind.
	Bucket :: struct {
		length:   i64,
		additive: bool,
	}
	buckets := make(map[Bucket][dynamic]int, 64, context.temp_allocator)
	for c, i in clips {
		if exact[i] || c.clip.frames == 0 {
			continue
		}
		key := Bucket{i64(math.round(clip_seconds(c.clip) / max(options.bucket, 1e-3))), c.additive}
		list := buckets[key] or_else make([dynamic]int, context.temp_allocator)
		append(&list, i)
		buckets[key] = list
	}
	mirrors := make(map[int]Clip, 16, context.temp_allocator)
	for _, list in buckets {
		for x in 1 ..< len(list) {
			b := list[x]
			for y in 0 ..< x {
				a := list[y]
				if degrees, units, ok := dup_compare(clips[a], clips[b], options); ok {
					append(&found, Duplicate{a = a, b = b, kind = .Near, degrees = degrees, units = units})
					break
				}
				mirrored, has := dup_mirror(clips[b], &mirrors, b)
				if !has {
					continue
				}
				if degrees, units, ok := dup_compare(clips[a], Dup_Clip{bones = clips[b].bones, clip = mirrored}, options); ok {
					append(&found, Duplicate{a = a, b = b, kind = .Mirrored, degrees = degrees, units = units})
					break
				}
			}
		}
	}
	slice.sort_by(found[:], proc(x, y: Duplicate) -> bool {return x.b < y.b || x.b == y.b && x.a < y.a})
	return found[:]
}

// For each clip, the clip it duplicates and is kept in its place (following
// chains to the first), or -1: what keeping one of each leaves out.
duplicate_of :: proc(count: int, duplicates: []Duplicate, allocator := context.allocator) -> []int {
	of := make([]int, count, allocator)
	slice.fill(of, -1)
	for d in duplicates {
		if of[d.b] < 0 {
			of[d.b] = d.a
		}
	}
	for &o in of {
		for o >= 0 && of[o] >= 0 {
			o = of[o]
		}
	}
	return of
}

// The largest bone turn and translation gap between a and b over normalized
// time; ok when both are within options and they share half their bones.
@(private = "file")
dup_compare :: proc(a, b: Dup_Clip, options: Dup_Options) -> (degrees, units: f32, ok: bool) {
	a_clip := a.clip
	bc := b.clip
	pairs := make([dynamic][2]int, context.temp_allocator)
	for name, i in a.bones[:min(len(a.bones), a_clip.bone_count)] {
		for other, j in b.bones[:min(len(b.bones), bc.bone_count)] {
			if strings.equal_fold(name, other) {
				append(&pairs, [2]int{i, j})
				break
			}
		}
	}
	if len(pairs) == 0 || len(pairs) * 2 < min(a_clip.bone_count, bc.bone_count) {
		return 0, 0, false
	}
	samples := max(options.samples, 2)
	limit := math.cos(options.degrees * math.RAD_PER_DEG * 0.5)
	worst_dot: f32 = 1
	for k in 0 ..< samples {
		t := f32(k) / f32(samples - 1)
		for p in pairs {
			qa, ta := dup_sample(a_clip, p[0], t)
			qb, tb := dup_sample(bc, p[1], t)
			d := abs(real(qa) * real(qb) + imag(qa) * imag(qb) + jmag(qa) * jmag(qb) + kmag(qa) * kmag(qb))
			gap := linalg.length(ta - tb)
			worst_dot = min(worst_dot, d)
			units = max(units, gap)
			if d < limit || gap > options.units {
				return 0, 0, false
			}
		}
	}
	return 2 * math.acos(min(worst_dot, 1)) * math.DEG_PER_RAD, units, true
}

// Track's pose at normalized time t (0 the first frame, 1 the last).
@(private = "file")
dup_sample :: proc(c: Clip, track: int, t: f32) -> (rotation: quaternion128, translation: [3]f32) {
	n := c.bone_count
	if c.frames <= 1 {
		return c.rotations[track], c.translations[track]
	}
	at := t * f32(c.frames - 1)
	f0 := min(int(at), c.frames - 1)
	f1 := min(f0 + 1, c.frames - 1)
	w := at - f32(f0)
	q0, q1 := c.rotations[f0 * n + track], c.rotations[f1 * n + track]
	rotation = linalg.quaternion_slerp(q0, q1, w)
	translation = linalg.lerp(c.translations[f0 * n + track], c.translations[f1 * n + track], w)
	return
}

// Clip c mirrored left for right on its skeleton (cached by index), when it
// has one whose bones pair by side.
@(private = "file")
dup_mirror :: proc(c: Dup_Clip, cache: ^map[int]Clip, index: int) -> (mirrored: Clip, ok: bool) {
	if c.skeleton == nil || len(c.skeleton.bones) < c.clip.bone_count || c.clip.bone_count == 0 {
		return {}, false
	}
	if m, has := cache[index]; has {
		return m, true
	}
	twins, plane, paired := side_twins(c.skeleton^, context.temp_allocator)
	if !paired {
		return {}, false
	}
	clip := c.clip
	if len(clip.scales) != len(clip.rotations) {
		clip.scales = make([][3]f32, len(clip.rotations), context.temp_allocator)
		slice.fill(clip.scales, 1)
	}
	mirrored = mirror_clip(c.skeleton^, clip, twins, plane, context.temp_allocator)
	cache[index] = mirrored
	return mirrored, true
}

// Each bone's twin by name (hand_L with hand_R, LeftArm with RightArm; itself
// when it has none) and the plane between the twins' rest positions; paired
// false when no bones pair.
side_twins :: proc(skeleton: Skeleton, allocator := context.allocator) -> (twins: []int, plane: Mirror_Plane, paired: bool) {
	n := len(skeleton.bones)
	twins = make([]int, n, allocator)
	for &t, i in twins {
		t = i
	}
	rest := make([]Transform, n, context.temp_allocator)
	model.rest_world(skeleton, rest)
	across: [3]f32
	middle: [dynamic][3]f32
	middle.allocator = context.temp_allocator
	for b, i in skeleton.bones {
		other, side := side_swap(b.name, context.temp_allocator)
		if side <= 0 {
			continue
		}
		j := find_bone(skeleton, other)
		if j < 0 || j == i {
			continue
		}
		twins[i], twins[j] = j, i
		across += rest[i].translation - rest[j].translation
		append(&middle, (rest[i].translation + rest[j].translation) * 0.5)
		paired = true
	}
	if !paired || linalg.length(across) < 1e-6 {
		return twins, {}, false
	}
	plane.normal = linalg.normalize(across)
	for m in middle {
		plane.offset += linalg.dot(m, plane.normal)
	}
	plane.offset /= f32(len(middle))
	return twins, plane, true
}

// A bone name with its side swapped: side 1 when name is on the left (the
// right twin's name returned), -1 on the right, 0 when it names no side.
@(private = "file")
side_swap :: proc(name: string, allocator := context.allocator) -> (other: string, side: int) {
	Pair :: struct {
		left, right: string,
		suffix:      bool,
	}
	pairs := [?]Pair{{"_L", "_R", true}, {"_l", "_r", true}, {".L", ".R", true}, {"Left", "Right", false}, {"left", "right", false}, {"L_", "R_", false}}
	for p in pairs {
		if p.suffix {
			if strings.has_suffix(name, p.left) {
				return strings.concatenate({name[:len(name) - len(p.left)], p.right}, allocator), 1
			}
			if strings.has_suffix(name, p.right) {
				return strings.concatenate({name[:len(name) - len(p.right)], p.left}, allocator), -1
			}
		} else {
			if k := strings.index(name, p.left); k >= 0 {
				return strings.concatenate({name[:k], p.right, name[k + len(p.left):]}, allocator), 1
			}
			if k := strings.index(name, p.right); k >= 0 {
				return strings.concatenate({name[:k], p.left, name[k + len(p.right):]}, allocator), -1
			}
		}
	}
	return name, 0
}
