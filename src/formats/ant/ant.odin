// EA ANT animation packages (.cba, Fight Night Champion): big-endian chunks
// of clips whose channels address joints by index. The joints' names and
// parents live in a companion joint table (JSON: [{"name", "parent"}, ...] in
// joint order, or {"joints": [...]}); ANT keeps no bind pose, so a joint's
// rest is its first key and joints no clip moves rest at identity. Keys are
// in ticks, 30 a second, resampled at 30 fps.
package ant

import "base:intrinsics"
import "core:encoding/json"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:slice"

import "../model"

FPS :: 30
TICKS_PER_SECOND :: 30

@(private)
CHUNK_HEADER :: 16

is_ant :: proc(data: []byte) -> bool {
	return len(data) >= CHUNK_HEADER && string(data[:8]) == "ANTSTM3b"
}

// A package's clips on its joint table (joints_json); without one the joints
// are named joint_<index>, every one a root.
read :: proc(data: []byte, joints_json: []byte = nil, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	clips: []Clip_Data
	joint_of: []int
	if scene.skeleton, clips, joint_of, error = load(data, joints_json); error != "" {
		return
	}
	infos := make([]model.Clip_Info, len(clips))
	for c, i in clips {
		infos[i] = {
			name   = clip_name(i, len(clips)),
			frames = frame_count(c.duration),
			fps    = FPS,
		}
	}
	scene.clips = infos
	return scene, ""
}

read_clip :: proc(data: []byte, joints_json: []byte, index: int, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	context.allocator = allocator
	clips: []Clip_Data
	bone_of: []int
	if skeleton, clips, bone_of, error = load(data, joints_json); error != "" {
		return
	}
	if index < 0 || index >= len(clips) {
		return {}, {}, "ANT: no such clip"
	}
	c := clips[index]
	n := len(skeleton.bones)
	frames := frame_count(c.duration)
	clip = {
		name         = clip_name(index, len(clips)),
		fps          = FPS,
		frames       = frames,
		bone_count   = n,
		translations = make([][3]f32, frames * n),
		rotations    = make([]quaternion128, frames * n),
		scales       = make([][3]f32, frames * n),
	}
	for f in 0 ..< frames {
		base := f * n
		for b, i in skeleton.bones {
			clip.translations[base + i] = b.rest.translation
			clip.rotations[base + i] = b.rest.rotation
			clip.scales[base + i] = {1, 1, 1}
		}
		tick := f32(f) / FPS * TICKS_PER_SECOND
		for ch in c.channels {
			t := sample(ch, tick)
			b := bone_of[ch.joint]
			clip.translations[base + b] = t.translation
			clip.rotations[base + b] = t.rotation
		}
	}
	return clip, skeleton, ""
}

// Whether bytes are a joint table an ANT package can use.
is_joint_table :: proc(data: []byte) -> bool {
	joints, error := parse_joints(data, context.temp_allocator)
	return error == "" && len(joints) > 0
}

@(private)
clip_name :: proc(i, count: int) -> string {
	return count == 1 ? "clip" : fmt.aprintf("clip_%d", i + 1)
}

@(private)
frame_count :: proc(ticks: int) -> int {
	return max(1, int(math.round(f32(max(ticks, 0)) / TICKS_PER_SECOND * FPS)) + 1)
}

@(private)
Joint :: struct {
	name:   string,
	parent: int,
}

@(private)
Channel :: struct {
	joint: int,
	times: []f32,
	keys:  []model.Transform,
}

@(private)
Clip_Data :: struct {
	duration: int,
	channels: []Channel,
}

// The skeleton (parents first), the clips, and each joint's bone.
@(private)
load :: proc(data: []byte, joints_json: []byte) -> (skeleton: model.Skeleton, clips: []Clip_Data, bone_of: []int, error: string) {
	if !is_ant(data) {
		return {}, nil, nil, "ANT: not an EA ANT package (no ANTSTM3b)"
	}
	clips = parse_clips(data)
	if len(clips) == 0 {
		return {}, nil, nil, "ANT: the package holds no animation clips"
	}
	joints: []Joint
	if joints_json != nil {
		if joints, error = parse_joints(joints_json); error != "" {
			return
		}
	} else {
		highest := -1
		for c in clips {
			for ch in c.channels {
				highest = max(highest, ch.joint)
			}
		}
		joints = make([]Joint, highest + 1)
		for &j, i in joints {
			j = {fmt.aprintf("joint_%d", i), -1}
		}
	}
	for c in clips {
		for ch in c.channels {
			if ch.joint >= len(joints) {
				return {}, nil, nil, fmt.aprintf("ANT: a clip moves joint %d but the joint table has %d; it is another rig's", ch.joint, len(joints))
			}
		}
	}
	// A joint rests at the first key any clip gives it.
	rest := make([]model.Transform, len(joints), context.temp_allocator)
	slice.fill(rest, model.TRANSFORM_IDENTITY)
	seeded := make([]bool, len(joints), context.temp_allocator)
	for c in clips {
		for ch in c.channels {
			if len(ch.keys) > 0 && !seeded[ch.joint] {
				rest[ch.joint] = ch.keys[0]
				seeded[ch.joint] = true
			}
		}
	}
	// Parents first: depth-first from the roots in table order.
	n := len(joints)
	children := make([][dynamic]int, n, context.temp_allocator)
	stack := make([dynamic]int, context.temp_allocator)
	for j, i in joints {
		if j.parent < 0 {
			continue
		}
		children[j.parent].allocator = context.temp_allocator
		append(&children[j.parent], i)
	}
	#reverse for j, i in joints {
		if j.parent < 0 {
			append(&stack, i)
		}
	}
	bone_of = make([]int, n)
	bones := make([]model.Bone, n)
	count := 0
	for len(stack) > 0 {
		j := pop(&stack)
		bone_of[j] = count
		parent := joints[j].parent
		bones[count] = {
			name   = joints[j].name,
			parent = parent < 0 ? -1 : bone_of[parent],
			rest   = rest[j],
		}
		count += 1
		#reverse for c in children[j] {
			append(&stack, c)
		}
	}
	if count != n {
		return {}, nil, nil, "ANT: the joint table's parents form a cycle"
	}
	skeleton = {
		bones   = bones,
		up_axis = .Y,
	}
	return skeleton, clips, bone_of, ""
}

@(private)
parse_joints :: proc(data: []byte, allocator := context.allocator) -> (joints: []Joint, error: string) {
	context.allocator = allocator
	value, json_error := json.parse(data, .JSON, true, context.temp_allocator)
	if json_error != nil {
		return nil, "ANT: the joint table is not JSON"
	}
	list, is_list := value.(json.Array)
	if object, is_object := value.(json.Object); is_object {
		list, is_list = object["joints"].(json.Array)
	}
	if !is_list || len(list) == 0 {
		return nil, `ANT: the joint table is not a list of {"name", "parent"}`
	}
	joints = make([]Joint, len(list))
	for entry, i in list {
		object, ok := entry.(json.Object)
		name, has_name := object["name"].(json.String)
		if !ok || !has_name || name == "" {
			return nil, fmt.aprintf("ANT: joint %d of the joint table has no name", i)
		}
		parent := -1
		#partial switch p in object["parent"] {
		case json.Integer:
			parent = int(p)
		case json.Float:
			parent = int(p)
		}
		if parent >= len(list) || parent == i {
			return nil, fmt.aprintf("ANT: joint %d of the joint table has a bad parent", i)
		}
		joints[i] = {fmt.aprintf("%s", name), parent}
	}
	return joints, ""
}

@(private)
be_u32 :: #force_inline proc(d: []byte, at: int) -> int {
	return int(u32(intrinsics.unaligned_load((^u32be)(&d[at]))))
}

@(private)
be_f32 :: #force_inline proc(d: []byte, at: int) -> f32 {
	return f32(intrinsics.unaligned_load((^f32be)(&d[at])))
}

// Every chunk that decodes as a clip; others (schema, assets) are skipped.
@(private)
parse_clips :: proc(data: []byte) -> []Clip_Data {
	clips := make([dynamic]Clip_Data)
	for offset := CHUNK_HEADER; offset + CHUNK_HEADER <= len(data); {
		tag := string(data[offset:][:8])
		if tag[:3] != "ANT" {
			break
		}
		size := be_u32(data, offset + 8)
		if size < CHUNK_HEADER || offset + size > len(data) {
			break
		}
		if tag == "ANTDAT4b" {
			if c, ok := parse_clip(data[offset + CHUNK_HEADER:offset + size]); ok {
				append(&clips, c)
			}
		}
		offset += size
	}
	return clips[:]
}

// A clip payload: channel count at 96, duration at 116, the channel table at
// 128 (8 bytes each, offset in the second word).
@(private)
parse_clip :: proc(p: []byte) -> (clip: Clip_Data, ok: bool) {
	end := len(p)
	if end < 136 {
		return
	}
	count := be_u32(p, 96)
	if count <= 0 || count > 4096 || 128 + 8 * count > end {
		return
	}
	offsets := make([]int, count, context.temp_allocator)
	for &o, i in offsets {
		o = be_u32(p, 128 + 8 * i + 4)
		if o <= 0 || o >= end {
			return
		}
	}
	clip.duration = be_u32(p, 116)
	channels := make([]Channel, count)
	for &ch, i in channels {
		stop := i + 1 < count ? offsets[i + 1] : end
		if ch, ok = parse_channel(p, offsets[i], stop); !ok {
			return {}, false
		}
	}
	clip.channels = channels
	return clip, true
}

// A channel: at +32 its descriptor block, 16-byte records (count, capacity,
// 0, offset) whose last three are times, positions (vec4) and rotations
// (w first); the joint index follows them.
@(private)
parse_channel :: proc(p: []byte, start, stop: int) -> (ch: Channel, ok: bool) {
	if start < 0 || stop > len(p) || start + 36 > stop {
		return
	}
	descriptors := start + be_u32(p, start + 32)
	if descriptors <= start || descriptors + 16 > stop {
		return
	}
	Record :: struct {
		count, offset: int,
	}
	records: [3]Record
	found := 0
	r := descriptors
	for ; r + 16 <= stop; r += 16 {
		count, capacity := be_u32(p, r), be_u32(p, r + 4)
		pad, offset := be_u32(p, r + 8), be_u32(p, r + 12)
		if pad != 0 || count != capacity || count <= 0 || count > 65536 || offset <= start || offset > stop {
			break
		}
		records[0], records[1], records[2] = records[1], records[2], {count, offset}
		found += 1
	}
	if found < 3 {
		return
	}
	times, positions, rotations := records[0], records[1], records[2]
	n := times.count
	if positions.count != n || rotations.count != n || times.offset + 4 * n > stop || positions.offset + 16 * n > stop || rotations.offset + 16 * n > stop {
		return
	}
	joint_at := r + 2
	if joint_at + 2 > stop {
		return
	}
	ch.joint = int(u16(intrinsics.unaligned_load((^u16be)(&p[joint_at]))))
	ch.times = make([]f32, n)
	ch.keys = make([]model.Transform, n)
	for k in 0 ..< n {
		ch.times[k] = be_f32(p, times.offset + 4 * k)
		pos := [3]f32{be_f32(p, positions.offset + 16 * k), be_f32(p, positions.offset + 16 * k + 4), be_f32(p, positions.offset + 16 * k + 8)}
		q := quaternion(w = be_f32(p, rotations.offset + 16 * k), x = be_f32(p, rotations.offset + 16 * k + 4), y = be_f32(p, rotations.offset + 16 * k + 8), z = be_f32(p, rotations.offset + 16 * k + 12))
		length2 := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
		if math.is_nan(pos.x + pos.y + pos.z + length2) || math.is_inf(pos.x + pos.y + pos.z + length2) || length2 < 1e-8 {
			return {}, false
		}
		ch.keys[k] = {pos, linalg.normalize(q), {1, 1, 1}}
	}
	return ch, true
}

@(private)
sample :: proc(ch: Channel, tick: f32) -> model.Transform {
	times := ch.times
	last := len(times) - 1
	if last == 0 || tick <= times[0] {
		return ch.keys[0]
	}
	if tick >= times[last] {
		return ch.keys[last]
	}
	hi := 1
	for hi < last && times[hi] < tick {
		hi += 1
	}
	lo := hi - 1
	span := times[hi] - times[lo]
	u := span > 1e-6 ? clamp((tick - times[lo]) / span, 0, 1) : 0
	a, b := ch.keys[lo], ch.keys[hi]
	rb := b.rotation
	if a.rotation.x * rb.x + a.rotation.y * rb.y + a.rotation.z * rb.z + a.rotation.w * rb.w < 0 {
		rb = -rb
	}
	return {math.lerp(a.translation, b.translation, u), linalg.normalize(linalg.quaternion_slerp(a.rotation, rb, u)), {1, 1, 1}}
}
