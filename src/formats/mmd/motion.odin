package mmd

import "core:slice"
import "core:strconv"
import "core:strings"

// MMD's frame rate: a motion's keys are on this grid.
FPS :: 30

// One name's keys, keys[first:][:count], frames ascending and distinct.
Track :: struct {
	name:  string,
	first: int,
	count: int,
}

Bone_Key :: struct {
	frame:       int,
	// Moved from the rest, right-handed.
	translation: [3]f32,
	rotation:    quaternion128,
	// Bezier handles toward this key, 0..127: x1, y1, x2, y2 per channel X,
	// Y, Z and rotation, as interpolation[channel + 4*k].
	curve:       [16]u8,
	// A pose's key interpolates linearly.
	linear:      bool,
}

Morph_Key :: struct {
	frame:  int,
	weight: f32,
}

Ik_Key :: struct {
	frame:   int,
	enabled: bool,
}

// A VMD motion or VPD pose: keys by bone, morph and IK name.
Motion :: struct {
	bone_tracks:  []Track,
	bone_keys:    []Bone_Key,
	morph_tracks: []Track,
	morph_keys:   []Morph_Key,
	ik_tracks:    []Track,
	ik_keys:      []Ik_Key,
}

// Reads a VMD motion or VPD pose.
read_motion :: proc(data: []byte, allocator := context.allocator) -> (motion: Motion, error: string) {
	context.allocator = allocator
	switch detect(data) {
	case .VMD:
		return read_vmd(data)
	case .VPD:
		return read_vpd(data)
	case .PMX, .PMD:
		return {}, "MMD: a model is not a motion; pick a VMD or VPD"
	case .None:
	}
	return {}, "MMD: not a VMD or VPD file"
}

// The frames a motion spans, from 0 to its last key.
motion_frames :: proc(motion: Motion) -> int {
	last := 0
	for t in motion.bone_tracks {
		last = max(last, motion.bone_keys[t.first + t.count - 1].frame)
	}
	for t in motion.morph_tracks {
		last = max(last, motion.morph_keys[t.first + t.count - 1].frame)
	}
	return last + 1
}

@(private)
MAX_FRAME :: 108_000

@(private)
Names :: struct {
	ids:   map[string]int,
	names: [dynamic]string,
}

@(private)
intern :: proc(n: ^Names, name: string) -> int {
	if id, ok := n.ids[name]; ok {
		return id
	}
	id := len(n.names)
	append(&n.names, name)
	n.ids[name] = id
	return id
}

@(private)
read_vmd :: proc(data: []byte) -> (motion: Motion, error: string) {
	r := Reader {
		data = data,
	}
	signature := take(&r, 30)
	take(&r, strings.has_prefix(string(signature), "Vocaloid Motion Data 0002") ? 20 : 10)

	bone_names := Names {
		ids = make(map[string]int, 256, context.temp_allocator),
	}
	bone_ids := make([dynamic]int, context.temp_allocator)
	bone_keys := make([dynamic]Bone_Key, context.temp_allocator)
	count := read_count(&r, 111, 1_000_000)
	reserve(&bone_ids, count)
	reserve(&bone_keys, count)
	for _ in 0 ..< count {
		name := read_sjis(&r, 15)
		key := Bone_Key {
			frame       = read_i32(&r),
			translation = to_right(read_vec3(&r)),
			rotation    = rotation_to_right(read_quat(&r)),
		}
		curve := take(&r, 64)
		if r.bad {
			break
		}
		copy(key.curve[:], curve[:16])
		for c in key.curve {
			if c > 127 {
				return {}, "MMD: a VMD key has a corrupt interpolation curve"
			}
		}
		if key.frame < 0 || key.frame > MAX_FRAME {
			return {}, "MMD: a VMD key lies outside MMD's one-hour timeline"
		}
		append(&bone_ids, intern(&bone_names, name))
		append(&bone_keys, key)
	}

	// Older exporters end after any of the sections that follow.
	morph_names := Names {
		ids = make(map[string]int, 64, context.temp_allocator),
	}
	morph_ids := make([dynamic]int, context.temp_allocator)
	morph_keys := make([dynamic]Morph_Key, context.temp_allocator)
	if remaining(&r) > 0 {
		count = read_count(&r, 23)
		for _ in 0 ..< count {
			name := read_sjis(&r, 15)
			key := Morph_Key{read_i32(&r), read_f32(&r)}
			if key.frame < 0 || key.frame > MAX_FRAME {
				return {}, "MMD: a VMD morph key lies outside MMD's one-hour timeline"
			}
			append(&morph_ids, intern(&morph_names, name))
			append(&morph_keys, key)
		}
	}
	// Camera, light and self-shadow keys move no bone.
	for size in ([?]int{61, 28, 9}) {
		if remaining(&r) == 0 {
			break
		}
		take(&r, read_count(&r, size) * size)
	}
	ik_names := Names {
		ids = make(map[string]int, 16, context.temp_allocator),
	}
	ik_ids := make([dynamic]int, context.temp_allocator)
	ik_keys := make([dynamic]Ik_Key, context.temp_allocator)
	if remaining(&r) > 0 {
		states := read_count(&r, 9)
		for _ in 0 ..< states {
			frame := read_i32(&r)
			read_u8(&r) // model shown
			iks := read_count(&r, 21)
			for _ in 0 ..< iks {
				name := read_sjis(&r, 20)
				append(&ik_ids, intern(&ik_names, name))
				append(&ik_keys, Ik_Key{frame, read_u8(&r) != 0})
			}
		}
	}
	if r.bad {
		return {}, "MMD: the motion ends early or holds a corrupt count"
	}
	motion.bone_tracks, motion.bone_keys = group(bone_ids[:], bone_keys[:], bone_names.names[:])
	motion.morph_tracks, motion.morph_keys = group(morph_ids[:], morph_keys[:], morph_names.names[:])
	motion.ik_tracks, motion.ik_keys = group(ik_ids[:], ik_keys[:], ik_names.names[:])
	return motion, ""
}

// Keys gathered by track, in frame order; of keys on one frame the file's
// last wins.
@(private)
group :: proc(ids: []int, keys: []$K, names: []string) -> (tracks: []Track, out: []K) {
	n := len(names)
	starts := make([]int, n + 1, context.temp_allocator)
	for id in ids {
		starts[id + 1] += 1
	}
	for i in 0 ..< n {
		starts[i + 1] += starts[i]
	}
	sorted := make([]K, len(keys))
	fill := slice.clone(starts[:n], context.temp_allocator)
	for id, i in ids {
		sorted[fill[id]] = keys[i]
		fill[id] += 1
	}
	tracks = make([]Track, n)
	write := 0
	for i in 0 ..< n {
		run := sorted[starts[i]:starts[i + 1]]
		slice.stable_sort_by(run, proc(a, b: K) -> bool {return a.frame < b.frame})
		first := write
		for k, j in run {
			if j + 1 < len(run) && run[j + 1].frame == k.frame {
				continue
			}
			sorted[write] = k
			write += 1
		}
		tracks[i] = {
			name  = names[i],
			first = first,
			count = write - first,
		}
	}
	return tracks, sorted[:write]
}

@(private)
read_vpd :: proc(data: []byte) -> (motion: Motion, error: string) {
	text: string
	if len(data) >= 3 && data[0] == 0xef && data[1] == 0xbb && data[2] == 0xbf {
		text = string(data[3:])
	} else {
		text = sjis_to_utf8(data)
	}
	lines := make([dynamic]string, context.temp_allocator)
	for line in strings.split_lines_iterator(&text) {
		l := line
		if i := strings.index(l, "//"); i >= 0 {
			l = l[:i]
		}
		l = strings.trim_space(l)
		if l != "" {
			append(&lines, l)
		}
	}
	bad :: "MMD: corrupt VPD pose"
	if len(lines) < 3 || lines[0] != "Vocaloid Pose Data file" {
		return {}, bad
	}
	count, count_ok := strconv.parse_int(strings.trim_right(lines[2], ";"))
	if !count_ok || count < 0 || count > 4096 {
		return {}, bad
	}
	bone_tracks := make([dynamic]Track)
	bone_keys := make([dynamic]Bone_Key)
	morph_tracks := make([dynamic]Track)
	morph_keys := make([dynamic]Morph_Key)
	for i := 3; i < len(lines); {
		header := lines[i]
		i += 1
		brace := strings.index_byte(header, '{')
		if brace < 0 {
			return {}, bad
		}
		name := strings.clone(strings.trim_space(header[brace + 1:]))
		if strings.has_prefix(header, "Morph") {
			if i + 1 >= len(lines) || lines[i + 1] != "}" {
				return {}, bad
			}
			weight, ok := numbers(lines[i], 1)
			if !ok {
				return {}, bad
			}
			append(&morph_tracks, Track{name, len(morph_keys), 1})
			append(&morph_keys, Morph_Key{0, weight[0]})
			i += 2
			continue
		}
		if !strings.has_prefix(header, "Bone") || name == "" || i + 2 >= len(lines) || lines[i + 2] != "}" {
			return {}, bad
		}
		p, p_ok := numbers(lines[i], 3)
		q, q_ok := numbers(lines[i + 1], 4)
		if !p_ok || !q_ok {
			return {}, bad
		}
		i += 3
		r := Reader {
			data = slice.to_bytes(q[:4]),
		}
		append(&bone_tracks, Track{name, len(bone_keys), 1})
		append(&bone_keys, Bone_Key{translation = to_right(p.xyz), rotation = rotation_to_right(read_quat(&r)), linear = true})
	}
	if len(bone_tracks) != count {
		return {}, "MMD: the VPD's bone count does not match its bones"
	}
	motion.bone_tracks, motion.bone_keys = bone_tracks[:], bone_keys[:]
	motion.morph_tracks, motion.morph_keys = morph_tracks[:], morph_keys[:]
	return motion, ""
}

@(private)
numbers :: proc(line: string, count: int) -> (values: [4]f32, ok: bool) {
	text := strings.trim_right(line, ";")
	n := 0
	for part in strings.split_iterator(&text, ",") {
		if n == count {
			return {}, false
		}
		v, v_ok := strconv.parse_f32(strings.trim_space(part))
		if !v_ok {
			return {}, false
		}
		values[n] = v
		n += 1
	}
	return values, n == count
}
