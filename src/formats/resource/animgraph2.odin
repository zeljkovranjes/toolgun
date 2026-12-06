package resource

// AnimGraph2's compiled skeletons (.skel_c) and clips (.anim_c), decoded
// outside the engine: what humanoid-retargeter's Smart Port samples through
// Sandbox.Animation.Clip inside the editor. A clip is a compressed pose
// stream, one track per skeleton bone (the synthetic root too); each frame's
// tracks start at m_compressedPoseOffsets[frame] + the track's
// m_nTrackReadOffset. An animated rotation is three u16: 15 bits each of
// the three smallest components in -1/sqrt2..1/sqrt2, the largest one's
// index in the top bits of the first two (it is positive and made from the
// others); an animated translation is three u16 in the track's ranges, an
// animated scale one. Static parts take the constant rotation, the range
// starts. Values are local to the parent bone, in engine units.

import "core:math"

import "../kv3"

// A compiled AnimGraph2 skeleton.
Skeleton2 :: struct {
	// Every bone, the synthetic root (first) included.
	bones:          []Bone,
	synthetic_root: bool,
	global_scale:   f32,
	// The decoded data: m_maskDefinitions and the rest.
	data:           kv3.Node,
}

read_skeleton2 :: proc(data: []byte, allocator := context.allocator) -> (s: Skeleton2, error: string) {
	context.allocator = allocator
	r, read_error := read(data)
	if read_error != "" {
		return {}, read_error
	}
	doc, decode_error := decode_block(r, block_index(r, "DATA"))
	if decode_error != "" {
		return {}, decode_error
	}
	s.data = doc.root
	root := &s.data
	names := kv3.items_of(root, "m_boneIDs")
	parents := kv3.items_of(root, "m_parentIndices")
	poses := kv3.items_of(root, "m_parentSpaceReferencePose")
	if len(names) == 0 || len(parents) != len(names) || len(poses) != len(names) {
		return {}, "the compiled AnimGraph2 skeleton has no bones"
	}
	bones := make([]Bone, len(names))
	for &n, i in names {
		p := poses[i].items[:]
		if len(p) < 8 {
			return {}, "the compiled AnimGraph2 skeleton's reference pose is short"
		}
		bones[i] = {
			name     = n.text,
			parent   = int(kv3.integer(&parents[i])),
			position = {f32(kv3.number(&p[0])), f32(kv3.number(&p[1])), f32(kv3.number(&p[2]))},
			rotation = quaternion(x = f32(kv3.number(&p[4])), y = f32(kv3.number(&p[5])), z = f32(kv3.number(&p[6])), w = f32(kv3.number(&p[7]))),
		}
	}
	s.bones = bones
	s.synthetic_root = kv3.bool_of(root, "m_bSyntheticRootBone")
	s.global_scale = f32(kv3.number_of(root, "m_flGlobalScale", 1))
	return s, ""
}

// A root motion sample: where the root is relative to the clip's start.
Root_Motion :: struct {
	position: [3]f32,
	rotation: quaternion128,
}

// A compiled AnimGraph2 clip, decoded.
Clip2 :: struct {
	// The skeleton (.skel) it plays on.
	skeleton:     string,
	frames:       int,
	duration:     f32,
	additive:     bool,
	tracks:       int,
	// Local transforms (deltas when additive) at frame * tracks + track.
	translations: [][3]f32,
	rotations:    []quaternion128,
	// One per frame, or empty.
	root_motion:  []Root_Motion,
	// The decoded data: m_events, m_syncTrack and the rest.
	data:         kv3.Node,
}

// A clip's frame rate: zero for one frame, as the engine reports it.
clip2_fps :: proc(c: Clip2) -> f32 {
	return c.frames > 1 && c.duration > 0 ? f32(c.frames - 1) / c.duration : 0
}

read_clip2 :: proc(data: []byte, allocator := context.allocator) -> (c: Clip2, error: string) {
	context.allocator = allocator
	r, read_error := read(data)
	if read_error != "" {
		return {}, read_error
	}
	doc, decode_error := decode_block(r, block_index(r, "DATA"))
	if decode_error != "" {
		return {}, decode_error
	}
	c.data = doc.root
	root := &c.data
	c.skeleton = kv3.text_of(kv3.member(root, "m_skeleton"), "Path")
	if c.skeleton == "" {
		c.skeleton = kv3.text_of(root, "m_skeleton")
	}
	c.frames = max(int(kv3.integer_of(root, "m_nNumFrames")), 1)
	c.duration = f32(kv3.number_of(root, "m_flDuration"))
	c.additive = kv3.bool_of(root, "m_bIsAdditive")
	tracks := kv3.items_of(root, "m_trackCompressionSettings")
	values := kv3.items_of(root, "m_compressedPoseData")
	offsets := kv3.items_of(root, "m_compressedPoseOffsets")
	c.tracks = len(tracks)
	c.translations = make([][3]f32, c.frames * c.tracks)
	c.rotations = make([]quaternion128, c.frames * c.tracks)
	value :: proc(values: []kv3.Node, at: int) -> (v: u16, ok: bool) {
		if at < 0 || at >= len(values) {
			return 0, false
		}
		return u16(kv3.integer(&values[at])), true
	}
	ranged :: proc(range: ^kv3.Node, v: u16) -> f32 {
		return f32(kv3.number_of(range, "m_flRangeStart")) + f32(v) / 65535 * f32(kv3.number_of(range, "m_flRangeLength"))
	}
	for f in 0 ..< c.frames {
		start := f < len(offsets) ? int(kv3.integer(&offsets[f])) : 0
		for &track, t in tracks {
			at := start + int(kv3.integer_of(&track, "m_nTrackReadOffset"))
			rotation: quaternion128
			if kv3.bool_of(&track, "m_bIsRotationStatic") {
				q := kv3.items_of(&track, "m_constantRotation")
				if len(q) < 4 {
					return {}, "a compiled AnimGraph2 clip's constant rotation is short"
				}
				rotation = quaternion(x = f32(kv3.number(&q[0])), y = f32(kv3.number(&q[1])), z = f32(kv3.number(&q[2])), w = f32(kv3.number(&q[3])))
			} else {
				d: [3]u16
				for k in 0 ..< 3 {
					ok: bool
					if d[k], ok = value(values, at + k); !ok {
						return {}, "a compiled AnimGraph2 clip's pose data is short"
					}
				}
				rotation = encoded_rotation(d)
				at += 3
			}
			translation: [3]f32
			ranges := [3]string{"m_translationRangeX", "m_translationRangeY", "m_translationRangeZ"}
			if kv3.bool_of(&track, "m_bIsTranslationStatic") {
				for k in 0 ..< 3 {
					translation[k] = f32(kv3.number_of(kv3.member(&track, ranges[k]), "m_flRangeStart"))
				}
			} else {
				for k in 0 ..< 3 {
					v, ok := value(values, at + k)
					if !ok {
						return {}, "a compiled AnimGraph2 clip's pose data is short"
					}
					translation[k] = ranged(kv3.member(&track, ranges[k]), v)
				}
			}
			c.translations[f * c.tracks + t] = translation
			c.rotations[f * c.tracks + t] = rotation
		}
	}
	samples := kv3.items_of(kv3.member(root, "m_rootMotion"), "m_transforms")
	if len(samples) > 0 {
		c.root_motion = make([]Root_Motion, c.frames)
		for f in 0 ..< c.frames {
			p := samples[min(f, len(samples) - 1)].items[:]
			if len(p) < 8 {
				return {}, "a compiled AnimGraph2 clip's root motion is short"
			}
			c.root_motion[f] = {
				position = {f32(kv3.number(&p[0])), f32(kv3.number(&p[1])), f32(kv3.number(&p[2]))},
				rotation = quaternion(x = f32(kv3.number(&p[4])), y = f32(kv3.number(&p[5])), z = f32(kv3.number(&p[6])), w = f32(kv3.number(&p[7]))),
			}
		}
	}
	return c, ""
}

// Three u16 of an animated rotation as the quaternion they encode.
encoded_rotation :: proc(d: [3]u16) -> quaternion128 {
	MIN :: -math.SQRT_TWO / 2
	LENGTH :: math.SQRT_TWO
	largest := int((d[0] >> 15) << 1 | d[1] >> 15)
	small: [3]f32
	for k in 0 ..< 3 {
		small[k] = MIN + f32(d[k] & 0x7fff) / 32767 * LENGTH
	}
	q: [4]f32
	q[largest] = math.sqrt(max(1 - small[0] * small[0] - small[1] * small[1] - small[2] * small[2], 0))
	k := 0
	for i in 0 ..< 4 {
		if i != largest {
			q[i] = small[k]
			k += 1
		}
	}
	return quaternion(x = q[0], y = q[1], z = q[2], w = q[3])
}
