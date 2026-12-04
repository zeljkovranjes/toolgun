// RenderWare 3 character files: a model's (.dff) HAnim skeleton, and the
// animations (.anm one clip, FreeStyle 2's .an5 a bank of takes) that play on
// it. An animation names no bones, so it needs its model's skeleton. Geometry
// is not read; keys are resampled at 30 fps.
package renderware

import "base:intrinsics"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"
import "core:strings"

import "../model"

FPS :: 30

Kind :: enum u8 {
	None,
	// A model: a Clump.
	Model,
	// An animation or bank of takes.
	Animation,
}

@(private)
CHUNK_STRUCT :: 0x01
@(private)
CHUNK_EXTENSION :: 0x03
@(private)
CHUNK_FRAME_LIST :: 0x0e
@(private)
CHUNK_CLUMP :: 0x10
@(private)
CHUNK_ANIMATION :: 0x1b
@(private)
CHUNK_HANIM :: 0x11e
@(private)
CHUNK_USER_DATA :: 0x11f
@(private)
CHUNK_FRAME_NAME :: 0x253f2fe
// A FreeStyle 2 take: nested animations, then a marker table.
@(private)
TAKE_STAMP :: 0x600
@(private)
ANIMATION_VERSION :: 0x100
// Keyframes: time, quaternion, translation, previous key's offset.
@(private)
INTERP_TRS :: 1
// Keyframes: time, quaternion, previous key's offset.
@(private)
INTERP_ROTATION :: 0x100

detect :: proc(data: []byte) -> Kind {
	if len(data) < 16 {
		return .None
	}
	size := int(u32_at(data, 4))
	switch u32_at(data, 0) {
	case CHUNK_CLUMP:
		if 12 + size <= len(data) {
			return .Model
		}
	case CHUNK_ANIMATION:
		stamp := u32_at(data, 12)
		if 12 + size <= len(data) && (stamp == ANIMATION_VERSION || stamp == TAKE_STAMP) {
			return .Animation
		}
	}
	return .None
}

// A model's skeleton, or an animation's takes on its model's skeleton
// (skeleton_data, a .dff).
read :: proc(data: []byte, skeleton_data: []byte = nil, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	switch detect(data) {
	case .Model:
		scene.skeleton, _, error = read_skeleton(data)
		return
	case .Animation:
		if skeleton_data == nil {
			return {}, "RenderWare: an animation carries no skeleton; put its model's .dff beside it"
		}
		takes: []Take
		if takes, error = parse_takes(data); error != "" {
			return
		}
		nodes: []Node
		if scene.skeleton, nodes, error = read_skeleton(skeleton_data); error != "" {
			return
		}
		if error = check_fits(takes, len(nodes)); error != "" {
			return
		}
		clips := make([]model.Clip_Info, len(takes))
		for t, i in takes {
			clips[i] = {
				name   = take_name(i, len(takes)),
				frames = frame_count(t.duration),
				fps    = FPS,
			}
		}
		scene.clips = clips
		return scene, ""
	case .None:
	}
	return {}, "RenderWare: not a .dff model or .anm/.an5 animation"
}

// One take of an animation on its model's skeleton.
read_clip :: proc(data: []byte, skeleton_data: []byte, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	context.allocator = allocator
	if skeleton_data == nil {
		return {}, {}, "RenderWare: an animation carries no skeleton; put its model's .dff beside it"
	}
	takes: []Take
	if takes, error = parse_takes(data); error != "" {
		return
	}
	nodes: []Node
	if skeleton, nodes, error = read_skeleton(skeleton_data); error != "" {
		return
	}
	if error = check_fits(takes, len(nodes)); error != "" {
		return
	}
	if index < 0 || index >= len(takes) {
		return {}, {}, "RenderWare: no such take"
	}
	clip = resample(takes[index], skeleton, nodes)
	clip.name = take_name(index, len(takes))
	return clip, skeleton, ""
}

// The most nodes any of an animation's takes moves: its model has as many;
// 0 when the bytes are no animation.
animation_nodes :: proc(data: []byte) -> int {
	takes, error := parse_takes(data, context.temp_allocator)
	if error != "" {
		return 0
	}
	n := 0
	for t in takes {
		for a in t.animations {
			n = max(n, len(a.tracks))
		}
	}
	return n
}

// A model's HAnim node count, 0 when it has no skeleton.
model_nodes :: proc(data: []byte) -> int {
	_, nodes, error := read_skeleton(data, context.temp_allocator)
	return error == "" ? len(nodes) : 0
}

@(private)
take_name :: proc(i, count: int) -> string {
	return count == 1 ? "motion" : fmt.aprintf("motion_%d", i + 1)
}

@(private)
frame_count :: proc(duration: f32) -> int {
	return max(1, int(math.round(duration * FPS)) + 1)
}

@(private)
check_fits :: proc(takes: []Take, nodes: int) -> string {
	for t in takes {
		for a in t.animations {
			if len(a.tracks) > nodes {
				return fmt.aprintf("RenderWare: the animation moves %d nodes but the model's skeleton has %d; it is not this model's", len(a.tracks), nodes)
			}
		}
	}
	return ""
}

@(private)
u32_at :: #force_inline proc(data: []byte, at: int) -> u32 {
	return u32(intrinsics.unaligned_load((^u32le)(&data[at])))
}

@(private)
f32_at :: #force_inline proc(data: []byte, at: int) -> f32 {
	return f32(intrinsics.unaligned_load((^f32le)(&data[at])))
}

@(private)
Chunk :: struct {
	type:  u32,
	start: int,
	end:   int,
}

// The chunk at offset, its payload inside end; ok false when it does not fit.
@(private)
chunk_at :: proc(data: []byte, offset, end: int) -> (c: Chunk, ok: bool) {
	if offset < 0 || offset + 12 > end || end > len(data) {
		return
	}
	size := int(u32_at(data, offset + 4))
	if size > end - offset - 12 {
		return
	}
	return {u32_at(data, offset), offset + 12, offset + 12 + size}, true
}

// ---- skeleton -----------------------------------------------------------------

// An HAnim node: keyframes address nodes in this order.
@(private)
Node :: struct {
	id: int,
}

@(private)
Frame :: struct {
	local:  model.Transform,
	parent: int,
	node:   int,
	name:   string,
}

@(private)
read_skeleton :: proc(data: []byte, allocator := context.allocator) -> (skeleton: model.Skeleton, nodes: []Node, error: string) {
	context.allocator = allocator
	clump, ok := chunk_at(data, 0, len(data))
	if !ok || clump.type != CHUNK_CLUMP {
		return {}, nil, "RenderWare: not a model (.dff): no Clump"
	}
	for offset := clump.start; offset < clump.end; {
		c, c_ok := chunk_at(data, offset, clump.end)
		if !c_ok {
			break
		}
		if c.type == CHUNK_FRAME_LIST {
			return read_frames(data, c)
		}
		offset = c.end
	}
	return {}, nil, "RenderWare: the model has no frame list"
}

@(private)
Node_Entry :: struct {
	id:    int,
	index: int,
}

@(private)
read_frames :: proc(data: []byte, list: Chunk) -> (skeleton: model.Skeleton, nodes: []Node, error: string) {
	s, ok := chunk_at(data, list.start, list.end)
	if !ok || s.type != CHUNK_STRUCT || s.end - s.start < 4 {
		return {}, nil, "RenderWare: corrupt frame list"
	}
	count := int(i32(u32_at(data, s.start)))
	if count <= 0 || s.end - s.start < 4 + count * 56 {
		return {}, nil, "RenderWare: corrupt frame count"
	}
	frames := make([]Frame, count, context.temp_allocator)
	for &f, i in frames {
		p := s.start + 4 + i * 56
		// Rows are the frame's basis (row vectors): columns of the matrix.
		m: matrix[4, 4]f32 = 1
		for row in 0 ..< 3 {
			for column in 0 ..< 3 {
				m[column, row] = f32_at(data, p + (row * 3 + column) * 4)
			}
			m[row, 3] = f32_at(data, p + 36 + row * 4)
		}
		f.local = model.transform_from_matrix(m)
		f.parent = int(i32(u32_at(data, p + 48)))
		f.node = -1
		if f.parent >= i || f.parent < -1 {
			return {}, nil, "RenderWare: a frame's parent comes after it"
		}
	}
	// One extension per frame: its HAnim node id and name.
	table: []Node_Entry
	offset := s.end
	for &f in frames {
		ext, ext_ok := chunk_at(data, offset, list.end)
		if !ext_ok || ext.type != CHUNK_EXTENSION {
			return {}, nil, "RenderWare: a frame has no extension"
		}
		for at := ext.start; at < ext.end; {
			c, c_ok := chunk_at(data, at, ext.end)
			if !c_ok {
				return {}, nil, "RenderWare: corrupt frame extension"
			}
			switch c.type {
			case CHUNK_HANIM:
				if c.end - c.start < 12 {
					return {}, nil, "RenderWare: corrupt HAnim data"
				}
				f.node = int(i32(u32_at(data, c.start + 4)))
				n := int(i32(u32_at(data, c.start + 8)))
				if n > 0 {
					if c.end - c.start < 20 + n * 12 {
						return {}, nil, "RenderWare: the HAnim node table ends early"
					}
					if table != nil {
						return {}, nil, "RenderWare: the model has two HAnim node tables"
					}
					table = make([]Node_Entry, n, context.temp_allocator)
					for &e, k in table {
						q := c.start + 20 + k * 12
						e = {int(i32(u32_at(data, q))), int(i32(u32_at(data, q + 4)))}
					}
				}
			case CHUNK_USER_DATA:
				if name := user_data_name(data, c); name != "" {
					f.name = name
				}
			case CHUNK_FRAME_NAME:
				if f.name == "" {
					f.name = c_string(data[c.start:c.end])
				}
			}
			at = c.end
		}
		offset = ext.end
	}
	if table == nil {
		return {}, nil, "RenderWare: the model has no HAnim skeleton"
	}

	// Nodes in table order; a node's parent is its nearest ancestor frame
	// that is a node, plain frames between composed into its rest.
	frame_of_id := make(map[int]int, count, context.temp_allocator)
	for f, i in frames {
		if f.node >= 0 {
			if f.node in frame_of_id {
				return {}, nil, "RenderWare: two frames share an HAnim node id"
			}
			frame_of_id[f.node] = i
		}
	}
	n := len(table)
	ordered := make([]int, n, context.temp_allocator)
	slice.fill(ordered, -1)
	for e in table {
		if e.index < 0 || e.index >= n || ordered[e.index] >= 0 {
			return {}, nil, "RenderWare: the HAnim node table repeats or skips an index"
		}
		ordered[e.index] = e.id
	}
	node_of_frame := make([]int, count, context.temp_allocator)
	slice.fill(node_of_frame, -1)
	for id, k in ordered {
		frame, found := frame_of_id[id]
		if !found {
			return {}, nil, "RenderWare: an HAnim node has no frame"
		}
		node_of_frame[frame] = k
	}
	bones := make([]model.Bone, n)
	nodes = make([]Node, n)
	used := make(map[string]bool, n, context.temp_allocator)
	for id, k in ordered {
		frame := frame_of_id[id]
		local := frames[frame].local
		parent := -1
		for p := frames[frame].parent; p >= 0; p = frames[p].parent {
			if node_of_frame[p] >= 0 {
				parent = node_of_frame[p]
				break
			}
			local = model.transform_mul(frames[p].local, local)
		}
		if parent >= k {
			return {}, nil, "RenderWare: the HAnim nodes do not list parents first"
		}
		name := frames[frame].name
		if name == "" {
			name = fmt.aprintf("rw_node_%d", id)
		} else {
			name = strings.clone(name)
		}
		for suffix := 2; used[name]; suffix += 1 {
			name = fmt.aprintf("%s#%d", frames[frame].name, suffix)
		}
		used[name] = true
		bones[k] = {
			name   = name,
			parent = parent,
			rest   = local,
		}
		nodes[k] = {id}
	}
	skeleton = {
		bones       = bones,
		up_axis     = .Y,
		unit_meters = 0.01,
	}
	// Centimetres, as FreeStyle 2's; a skeleton under 10 units tall is metres.
	world := make([]model.Transform, n, context.temp_allocator)
	model.rest_world(skeleton, world)
	low, high: f32 = math.F32_MAX, -math.F32_MAX
	for w in world {
		low, high = min(low, w.translation.y), max(high, w.translation.y)
	}
	if high - low > 0 && high - low < 10 {
		skeleton.unit_meters = 1
	}
	return skeleton, nodes, ""
}

@(private)
c_string :: proc(b: []byte) -> string {
	for c, i in b {
		if c == 0 {
			return string(b[:i])
		}
	}
	return string(b)
}

// RpUserData's string attribute "name": where FreeStyle 2 keeps bone names.
@(private)
user_data_name :: proc(data: []byte, c: Chunk) -> string {
	at, end := c.start, c.end
	if end - at < 4 {
		return ""
	}
	attributes := int(i32(u32_at(data, at)))
	at += 4
	for _ in 0 ..< attributes {
		if at + 4 > end {
			return ""
		}
		length := int(i32(u32_at(data, at)))
		at += 4
		if length < 0 || at + length + 8 > end {
			return ""
		}
		name := c_string(data[at:][:length])
		at += length
		format := i32(u32_at(data, at))
		elements := int(i32(u32_at(data, at + 4)))
		at += 8
		for _ in 0 ..< elements {
			switch format {
			case 1, 2:
				at += 4
			case 3:
				if at + 4 > end {
					return ""
				}
				n := int(i32(u32_at(data, at)))
				at += 4
				if n < 0 || at + n > end {
					return ""
				}
				if name == "name" {
					return c_string(data[at:][:n])
				}
				at += n
			case:
				return ""
			}
		}
	}
	return ""
}

// ---- animations ---------------------------------------------------------------

@(private)
Key :: struct {
	time:        f32,
	rotation:    quaternion128,
	translation: [3]f32,
}

@(private)
Animation :: struct {
	translates: bool,
	duration:   f32,
	// Per node its keys, by time.
	tracks:     [][]Key,
}

@(private)
Take :: struct {
	animations: []Animation,
	duration:   f32,
}

@(private)
parse_takes :: proc(data: []byte, allocator := context.allocator) -> (takes: []Take, error: string) {
	context.allocator = allocator
	list := make([dynamic]Take)
	for offset := 0; offset < len(data); {
		c, ok := chunk_at(data, offset, len(data))
		if !ok || c.type != CHUNK_ANIMATION || c.end - c.start < 4 {
			return nil, fmt.aprintf("RenderWare: unexpected chunk at byte %d of the animation", offset)
		}
		take: Take
		if u32_at(data, c.start) == TAKE_STAMP {
			take, error = parse_take(data, c.start + 4, c.end)
		} else {
			a: Animation
			a, error = parse_animation(data, c.start, c.end)
			animations := make([]Animation, 1)
			animations[0] = a
			take = {animations, a.duration}
		}
		if error != "" {
			return
		}
		append(&list, take)
		offset = c.end
	}
	if len(list) == 0 {
		return nil, "RenderWare: the animation holds no takes"
	}
	return list[:], ""
}

@(private)
parse_take :: proc(data: []byte, start, end: int) -> (take: Take, error: string) {
	animations := make([dynamic]Animation)
	at := start
	for at + 12 <= end && u32_at(data, at) == CHUNK_ANIMATION {
		c, ok := chunk_at(data, at, end)
		if !ok {
			return {}, "RenderWare: a take's animation ends early"
		}
		a: Animation
		if a, error = parse_animation(data, c.start, c.end); error != "" {
			return
		}
		append(&animations, a)
		take.duration = max(take.duration, a.duration)
		at = c.end
	}
	if len(animations) == 0 {
		return {}, "RenderWare: a take holds no animation"
	}
	// Gameplay markers: count, then 32-byte name and time each, then 0.
	if at < end {
		count := int(i32(u32_at(data, at)))
		if count < 0 || at + 4 + count * 36 + 4 != end {
			return {}, "RenderWare: a take ends in data that is no marker table"
		}
	}
	take.animations = animations[:]
	return take, ""
}

@(private)
parse_animation :: proc(data: []byte, start, end: int) -> (a: Animation, error: string) {
	if end - start < 20 {
		return {}, "RenderWare: an animation chunk is too small"
	}
	if u32_at(data, start) != ANIMATION_VERSION {
		return {}, "RenderWare: an animation has an unknown version"
	}
	interp := u32_at(data, start + 4)
	count := int(i32(u32_at(data, start + 8)))
	a.duration = f32_at(data, start + 16)
	if count < 0 || !(a.duration >= 0) || math.is_inf(a.duration) {
		return {}, "RenderWare: corrupt animation header"
	}
	stride: int
	switch interp {
	case INTERP_TRS:
		stride = 36
		a.translates = true
	case INTERP_ROTATION:
		stride = 24
	case:
		return {}, fmt.aprintf("RenderWare: keyframe scheme %d is not read (only uncompressed and rotation-only)", interp)
	}
	keys_at := start + 20
	if keys_at + count * stride != end {
		return {}, "RenderWare: the animation's keyframes do not fill its chunk"
	}
	// The leading time-0 block gives one key per node in node order; later
	// keys name the same node's previous key by byte offset.
	nodes := 0
	for nodes < count && f32_at(data, keys_at + nodes * stride) == 0 {
		nodes += 1
	}
	if nodes == 0 && count > 0 {
		return {}, "RenderWare: the animation has no time-0 keys"
	}
	node_of := make([]int, count, context.temp_allocator)
	per_node := make([]int, nodes, context.temp_allocator)
	keys := make([]Key, count)
	for i in 0 ..< count {
		p := keys_at + i * stride
		node := i
		if i >= nodes {
			previous := int(i32(u32_at(data, p + stride - 4)))
			if previous < 0 || previous % stride != 0 || previous / stride >= i {
				return {}, "RenderWare: a keyframe names a later key as its previous"
			}
			node = node_of[previous / stride]
		}
		node_of[i] = node
		per_node[node] += 1
		k := Key {
			time     = f32_at(data, p),
			rotation = quaternion(x = f32_at(data, p + 4), y = f32_at(data, p + 8), z = f32_at(data, p + 12), w = f32_at(data, p + 16)),
		}
		if stride == 36 {
			k.translation = {f32_at(data, p + 20), f32_at(data, p + 24), f32_at(data, p + 28)}
		}
		if !(k.time >= 0) || math.is_inf(k.time) || math.is_nan(k.rotation.w) || math.is_nan(k.translation.x) {
			return {}, "RenderWare: a keyframe holds a corrupt number"
		}
		k.rotation = linalg.normalize(k.rotation)
		keys[i] = k
	}
	// Keys grouped by node in one array.
	grouped := make([]Key, count)
	a.tracks = make([][]Key, nodes)
	first := 0
	fill := make([]int, nodes, context.temp_allocator)
	for n in 0 ..< nodes {
		fill[n] = first
		a.tracks[n] = grouped[first:][:per_node[n]]
		first += per_node[n]
	}
	for k, i in keys {
		grouped[fill[node_of[i]]] = k
		fill[node_of[i]] += 1
	}
	for t in a.tracks {
		slice.stable_sort_by(t, proc(x, y: Key) -> bool {return x.time < y.time})
	}
	delete(keys)
	return a, ""
}

// A take on the skeleton at 30 fps: the widest animation's rotations win,
// translations come from full keys only; nodes no animation moves hold rest.
@(private)
resample :: proc(take: Take, skeleton: model.Skeleton, nodes: []Node) -> (clip: model.Clip) {
	n := len(skeleton.bones)
	rotations := make([][]Key, n, context.temp_allocator)
	translations := make([][]Key, n, context.temp_allocator)
	animations := slice.clone(take.animations, context.temp_allocator)
	slice.sort_by(animations, proc(x, y: Animation) -> bool {return len(x.tracks) < len(y.tracks)})
	for a in animations {
		for t, k in a.tracks {
			if len(t) == 0 {
				continue
			}
			rotations[k] = t
			if a.translates {
				translations[k] = t
			}
		}
	}
	frames := frame_count(take.duration)
	clip = {
		fps          = FPS,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	for f in 0 ..< frames {
		time := f32(f) / FPS
		for b, i in skeleton.bones {
			at := f * n + i
			clip.translations[at] = b.rest.translation
			clip.rotations[at] = b.rest.rotation
			clip.scales[at] = {1, 1, 1}
			if keys := rotations[i]; keys != nil {
				lo, hi, t := bracket(keys, time)
				clip.rotations[at] = slerp(keys[lo].rotation, keys[hi].rotation, t)
			}
			if keys := translations[i]; keys != nil {
				lo, hi, t := bracket(keys, time)
				clip.translations[at] = math.lerp(keys[lo].translation, keys[hi].translation, t)
			}
		}
	}
	return clip
}

@(private)
bracket :: proc(keys: []Key, time: f32) -> (lo, hi: int, t: f32) {
	last := len(keys) - 1
	if time <= keys[0].time || last == 0 {
		return 0, 0, 0
	}
	if time >= keys[last].time {
		return last, last, 0
	}
	lo, hi = 0, last
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if keys[mid].time <= time {
			lo = mid
		} else {
			hi = mid
		}
	}
	span := keys[hi].time - keys[lo].time
	return lo, hi, span > 0 ? clamp((time - keys[lo].time) / span, 0, 1) : 0
}

@(private)
slerp :: proc(a, b: quaternion128, t: f32) -> quaternion128 {
	if t <= 0 {
		return a
	}
	b := b
	if a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w < 0 {
		b = -b
	}
	return linalg.normalize(linalg.quaternion_slerp(a, b, t))
}
