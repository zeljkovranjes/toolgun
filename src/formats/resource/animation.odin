package resource

// A compiled model's embedded animations: descriptions, frame blocks and the
// compressed segments their channels are decoded from (ValveResourceFormat's
// Animation, AnimationDataChannel, AnimationSegmentDecoder and the
// CCompressed* decoders), root movement, events and activities.

import "core:math"

import "../kv3"

Decoder :: enum u8 {
	Unknown,
	Static_Full_Vector3,
	Static_Vector3,
	Static_Quaternion,
	Static_Float,
	Full_Vector3,
	Delta_Vector3,
	Anim_Vector3,
	Anim_Quaternion,
	Full_Quaternion,
	Full_Float,
}

@(private)
DECODER_NAMES := [Decoder]string {
	.Unknown             = "",
	.Static_Full_Vector3 = "CCompressedStaticFullVector3",
	.Static_Vector3      = "CCompressedStaticVector3",
	.Static_Quaternion   = "CCompressedStaticQuaternion",
	.Static_Float        = "CCompressedStaticFloat",
	.Full_Vector3        = "CCompressedFullVector3",
	.Delta_Vector3       = "CCompressedDeltaVector3",
	.Anim_Vector3        = "CCompressedAnimVector3",
	.Anim_Quaternion     = "CCompressedAnimQuaternion",
	.Full_Quaternion     = "CCompressedFullQuaternion",
	.Full_Float          = "CCompressedFullFloat",
}

Channel_Attribute :: enum u8 {
	Position,
	Angle,
	Scale,
	Data,
	Unknown,
}

Segment :: struct {
	decoder:   Decoder,
	attribute: Channel_Attribute,
	// After the element list.
	data:      []byte,
	// Element positions in the segment, and the bone (or flex controller)
	// each one sets.
	wanted:    []int,
	remap:     []int,
	elements:  int,
}

Frame_Block :: struct {
	start, end: int,
	segments:   []int,
}

Movement :: struct {
	end_frame:    int,
	motion_flags: u32,
	angle:        f32,
	position:     [3]f32,
}

// The motion flags of a movement (ValveResourceFormat's ModelAnimationMotionFlags).
MOTION_TX :: 64
MOTION_TY :: 128
MOTION_TZ :: 256
MOTION_RZ :: 2048
MOTION_LINEAR :: 4096

Event :: struct {
	name:    string,
	frame:   int,
	cycle:   f32,
	// m_EventData, or nil.
	data:    ^kv3.Node,
	options: string,
}

Activity :: struct {
	name:     string,
	activity: int,
	flags:    int,
	weight:   int,
}

Animation :: struct {
	name:        string,
	fps:         f32,
	frames:      int,
	looping:     bool,
	hidden:      bool,
	delta:       bool,
	worldspace:  bool,
	blocks:      []Frame_Block,
	// Shared by every animation of the model.
	segments:    []Segment,
	movements:   []Movement,
	events:      []Event,
	activities:  []Activity,
	fade_in:     f32,
	fade_out:    f32,
}

@(private)
bytes_of :: proc(n: ^kv3.Node) -> []byte {
	if n == nil {
		return nil
	}
	if n.kind == .Blob {
		return n.blob
	}
	if n.kind == .Array {
		out := make([]byte, len(n.items))
		for &item, i in n.items {
			out[i] = byte(kv3.integer(&item))
		}
		return out
	}
	return nil
}

@(private)
read_animations :: proc(data, decode_key: ^kv3.Node, bones: []Bone, flex: []string) -> []Animation {
	list := kv3.items_of(data, "m_animArray")
	if len(list) == 0 {
		return nil
	}
	decoder_items := kv3.items_of(data, "m_decoderArray")
	decoders := make([]Decoder, len(decoder_items))
	for &d, i in decoder_items {
		name := kv3.text_of(&d, "m_szName")
		for text, kind in DECODER_NAMES {
			if text != "" && text == name {
				decoders[i] = kind
			}
		}
	}

	// Each channel's element index for every bone (or flex controller), -1
	// where it has none.
	Channel :: struct {
		attribute: Channel_Attribute,
		remap:     []int,
	}
	channel_items := kv3.items_of(decode_key, "m_dataChannelArray")
	channels := make([]Channel, len(channel_items))
	for &item, c in channel_items {
		variable := kv3.text_of(&item, "m_szVariableName")
		attribute := Channel_Attribute.Unknown
		switch variable {
		case "Position":
			attribute = .Position
		case "Angle":
			attribute = .Angle
		case "Scale":
			attribute = .Scale
		case "data":
			attribute = .Data
		}
		count := attribute == .Data ? len(flex) : len(bones)
		remap := make([]int, count)
		for &r in remap {
			r = -1
		}
		names := kv3.items_of(&item, "m_szElementNameArray")
		indices := kv3.items_of(&item, "m_nElementIndexArray")
		for i in 0 ..< min(len(names), len(indices)) {
			id := -1
			if attribute == .Data {
				for f, k in flex {
					if equal_fold(f, names[i].text) {
						id = k
						break
					}
				}
			} else {
				id = find_bone(bones, names[i].text)
			}
			if id >= 0 {
				remap[id] = int(kv3.integer(&indices[i]))
			}
		}
		channels[c] = {attribute, remap}
	}

	segment_items := kv3.items_of(data, "m_segmentArray")
	segments := make([]Segment, len(segment_items))
	for &item, i in segment_items {
		container := bytes_of(kv3.member(&item, "m_container"))
		local := int(kv3.integer_of(&item, "m_nLocalChannel", -1))
		if len(container) < 8 || local < 0 || local >= len(channels) {
			continue
		}
		decoder_index := int(i16(u16(container[0]) | u16(container[1]) << 8))
		elements := int(i16(u16(container[4]) | u16(container[5]) << 8))
		end := 8 + elements * 2
		if decoder_index < 0 || decoder_index >= len(decoders) || end > len(container) {
			continue
		}
		element_ids := make([]i16, elements, context.temp_allocator)
		for k in 0 ..< elements {
			element_ids[k] = i16(u16(container[8 + 2 * k]) | u16(container[9 + 2 * k]) << 8)
		}
		channel := channels[local]
		if channel.attribute == .Unknown {
			continue
		}
		wanted := make([dynamic]int)
		remap := make([dynamic]int)
		for target, j in channel.remap {
			found := -1
			if target >= 0 {
				for e, k in element_ids {
					if int(e) == target {
						found = k
						break
					}
				}
			}
			if found >= 0 {
				append(&wanted, found)
				append(&remap, j)
			}
		}
		segments[i] = {
			decoder   = decoders[decoder_index],
			attribute = channel.attribute,
			data      = container[end:],
			wanted    = wanted[:],
			remap     = remap[:],
			elements  = elements,
		}
	}

	animations := make([]Animation, len(list))
	for &desc, i in list {
		a := &animations[i]
		a.name = kv3.text_of(&desc, "m_name")
		a.fps = f32(kv3.number_of(&desc, "fps"))
		a.segments = segments
		flags := kv3.member(&desc, "m_flags")
		a.looping = kv3.bool_of(flags, "m_bLooping")
		a.hidden = kv3.bool_of(flags, "m_bHidden")
		a.delta = kv3.bool_of(flags, "m_bDelta")
		a.worldspace = kv3.bool_of(flags, "m_bLegacyWorldspace")
		p := kv3.member(&desc, "m_pData")
		a.frames = int(kv3.integer_of(p, "m_nFrames"))
		block_items := kv3.items_of(p, "m_frameblockArray")
		a.blocks = make([]Frame_Block, len(block_items))
		for &b, k in block_items {
			indices := kv3.items_of(&b, "m_segmentIndexArray")
			ids := make([]int, len(indices))
			for &v, m in indices {
				ids[m] = int(kv3.integer(&v))
			}
			a.blocks[k] = {int(kv3.integer_of(&b, "m_nStartFrame")), int(kv3.integer_of(&b, "m_nEndFrame")), ids}
		}
		movement_items := kv3.items_of(&desc, "m_movementArray")
		a.movements = make([]Movement, len(movement_items))
		for &m, k in movement_items {
			a.movements[k] = {
				end_frame    = int(kv3.integer_of(&m, "endframe")),
				motion_flags = u32(kv3.integer_of(&m, "motionflags")),
				angle        = f32(kv3.number_of(&m, "angle")),
				position     = vector_of(kv3.member(&m, "position")),
			}
		}
		event_items := kv3.items_of(&desc, "m_eventArray")
		a.events = make([]Event, len(event_items))
		for &e, k in event_items {
			a.events[k] = {
				name    = kv3.text_of(&e, "m_sEventName"),
				frame   = int(kv3.integer_of(&e, "m_nFrame")),
				cycle   = f32(kv3.number_of(&e, "m_flCycle")),
				data    = kv3.member(&e, "m_EventData"),
				options = kv3.text_of(&e, "m_sOptions"),
			}
			if a.events[k].data != nil && a.events[k].data.kind != .Object {
				a.events[k].data = nil
			}
		}
		activity_items := kv3.items_of(&desc, "m_activityArray")
		a.activities = make([]Activity, len(activity_items))
		for &x, k in activity_items {
			a.activities[k] = {
				name     = kv3.text_of(&x, "m_name"),
				activity = int(kv3.integer_of(&x, "m_nActivity")),
				flags    = int(kv3.integer_of(&x, "m_nFlags")),
				weight   = int(kv3.integer_of(&x, "m_nWeight")),
			}
		}
		params := kv3.member(&desc, "m_sequenceParams")
		a.fade_in = f32(kv3.number_of(params, "m_flFadeInTime"))
		a.fade_out = f32(kv3.number_of(params, "m_flFadeOutTime"))
	}
	return animations
}

@(private)
equal_fold :: proc(a, b: string) -> bool {
	if len(a) != len(b) {
		return false
	}
	for i in 0 ..< len(a) {
		x, y := a[i], b[i]
		if x >= 'A' && x <= 'Z' {
			x += 32
		}
		if y >= 'A' && y <= 'Z' {
			y += 32
		}
		if x != y {
			return false
		}
	}
	return true
}

// One decoded frame on the model's skeleton: local poses, scales and flex
// controller values. Bones and controllers no segment sets keep the bind
// pose (scale 1) and 0.
Frame :: struct {
	positions: [][3]f32,
	rotations: []quaternion128,
	scales:    []f32,
	datas:     []f32,
}

frame_make :: proc(bones: []Bone, flex: int, allocator := context.allocator) -> Frame {
	f := Frame {
		positions = make([][3]f32, len(bones), allocator),
		rotations = make([]quaternion128, len(bones), allocator),
		scales    = make([]f32, len(bones), allocator),
		datas     = make([]f32, flex, allocator),
	}
	frame_clear(&f, bones)
	return f
}

frame_clear :: proc(f: ^Frame, bones: []Bone) {
	for b, i in bones {
		f.positions[i] = b.position
		f.rotations[i] = b.rotation
		f.scales[i] = 1
	}
	for &d in f.datas {
		d = 0
	}
}

// Decodes frame index into f (which starts as frame_make or frame_clear left
// it): the animation's segments over it, in its frame blocks' order.
decode_frame :: proc(a: Animation, index: int, f: ^Frame) {
	for block in a.blocks {
		if index < block.start || index > block.end {
			continue
		}
		for s in block.segments {
			if s < 0 || s >= len(a.segments) {
				continue
			}
			read_segment(a.segments[s], index - block.start, f)
		}
	}
}

@(private)
f32_at :: proc(b: []byte, at: int) -> f32 {
	if at + 4 > len(b) {
		return 0
	}
	return transmute(f32)le32(b, at)
}

@(private)
half_at :: proc(b: []byte, at: int) -> f32 {
	if at + 2 > len(b) {
		return 0
	}
	return f32(transmute(f16)le16(b, at))
}

@(private)
vector_at :: proc(b: []byte, at: int) -> [3]f32 {
	return {f32_at(b, at), f32_at(b, at + 4), f32_at(b, at + 8)}
}

@(private)
half3_at :: proc(b: []byte, at: int) -> [3]f32 {
	return {half_at(b, at), half_at(b, at + 2), half_at(b, at + 4)}
}

// A 48-bit compressed quaternion (ValveResourceFormat's SegmentHelpers).
compressed_quaternion :: proc(b: []byte) -> quaternion128 {
	if len(b) < 6 {
		return 1
	}
	i1 := int(b[0]) + (int(b[1] & 63) << 8)
	i2 := int(b[2]) + (int(b[3] & 63) << 8)
	i3 := int(b[4]) + (int(b[5] & 63) << 8)
	s1 := b[1] & 128
	s2 := b[3] & 128
	s3 := b[5] & 128
	c := math.sin(f32(math.PI) / 4) / 16384
	x := b[1] & 64 == 0 ? c * f32(i1 - 16384) : c * f32(i1)
	y := b[3] & 64 == 0 ? c * f32(i2 - 16384) : c * f32(i2)
	z := b[5] & 64 == 0 ? c * f32(i3 - 16384) : c * f32(i3)
	w := math.sqrt(max(1 - x * x - y * y - z * z, 0))
	if s3 == 128 {
		w = -w
	}
	if s1 == 128 {
		return s2 == 128 ? quaternion(x = y, y = z, z = w, w = x) : quaternion(x = z, y = w, z = x, w = y)
	}
	return s2 == 128 ? quaternion(x = w, y = x, z = y, w = z) : quaternion(x = x, y = y, z = z, w = w)
}

@(private)
set_vector :: proc(f: ^Frame, attribute: Channel_Attribute, bone: int, v: [3]f32) {
	if attribute == .Position && bone < len(f.positions) {
		f.positions[bone] = v
	}
}

@(private)
set_quaternion :: proc(f: ^Frame, attribute: Channel_Attribute, bone: int, q: quaternion128) {
	if attribute == .Angle && bone < len(f.rotations) {
		f.rotations[bone] = q
	}
}

@(private)
set_float :: proc(f: ^Frame, attribute: Channel_Attribute, index: int, v: f32) {
	if attribute == .Scale && index < len(f.scales) {
		f.scales[index] = v
	} else if attribute == .Data && index < len(f.datas) {
		f.datas[index] = v
	}
}

@(private)
read_segment :: proc(s: Segment, frame: int, f: ^Frame) {
	offset := frame * s.elements
	d := s.data
	for i in 0 ..< len(s.remap) {
		e := s.wanted[i]
		target := s.remap[i]
		switch s.decoder {
		case .Unknown:
			return
		case .Static_Full_Vector3:
			set_vector(f, s.attribute, target, vector_at(d, e * 12))
		case .Static_Vector3:
			set_vector(f, s.attribute, target, half3_at(d, e * 6))
		case .Static_Quaternion:
			at := e * 6
			if at + 6 <= len(d) {
				set_quaternion(f, s.attribute, target, compressed_quaternion(d[at:][:6]))
			}
		case .Static_Float:
			set_float(f, s.attribute, target, f32_at(d, e * 4))
		case .Full_Vector3:
			set_vector(f, s.attribute, target, vector_at(d, (offset + e) * 12))
		case .Delta_Vector3:
			base := vector_at(d, e * 12)
			delta := half3_at(d, s.elements * 12 + (offset + e) * 6)
			set_vector(f, s.attribute, target, base + delta)
		case .Anim_Vector3:
			set_vector(f, s.attribute, target, half3_at(d, (offset + e) * 6))
		case .Anim_Quaternion:
			at := (offset + e) * 6
			if at + 6 <= len(d) {
				set_quaternion(f, s.attribute, target, compressed_quaternion(d[at:][:6]))
			}
		case .Full_Quaternion:
			at := (offset + e) * 16
			q := quaternion(x = f32_at(d, at), y = f32_at(d, at + 4), z = f32_at(d, at + 8), w = f32_at(d, at + 12))
			set_quaternion(f, s.attribute, target, q)
		case .Full_Float:
			set_float(f, s.attribute, target, f32_at(d, (offset + e) * 4))
		}
	}
}

// The root movement (position, yaw in degrees) at a time in seconds, as
// ValveResourceFormat's GetMovementOffsetData(float) gives it to its DMX
// writer.
movement_at :: proc(a: Animation, time: f32) -> (position: [3]f32, angle: f32) {
	if len(a.movements) == 0 {
		return
	}
	t := time
	if a.frames > 0 && a.fps > 0 {
		t = math.mod(t, f32(a.frames) / a.fps)
	}
	frame := int(math.floor(t * a.fps))
	next := len(a.movements) - 1
	for m, i in a.movements {
		if m.end_frame > frame {
			next = i
			break
		}
	}
	// The lerp factor is the time itself, as the library's copy of VRF has it.
	from_position: [3]f32
	from_angle: f32
	if next > 0 {
		from_position = a.movements[next - 1].position
		from_angle = a.movements[next - 1].angle
	}
	to := a.movements[next]
	position = from_position + (to.position - from_position) * time
	angle = from_angle + (to.angle - from_angle) * time
	return
}
