// Biovision BVH motion capture: a joint hierarchy in its rest pose and one clip.
// End sites become bones (named after their joint, with _End) so a chain's tip,
// such as the toes', has a position.
package bvh

import "core:math"
import "core:math/linalg"
import "core:strconv"
import "core:strings"

import "../model"

read :: proc(text: string, allocator := context.allocator) -> (scene: model.Scene, error: string) {
	context.allocator = allocator
	b: Bvh
	if error = parse(&b, text, false); error != "" {
		return
	}
	scene.skeleton = b.skeleton
	clips := make([]model.Clip_Info, 1)
	clips[0] = {
		name   = "motion",
		frames = b.frames,
		fps    = b.fps,
	}
	scene.clips = clips
	return scene, ""
}

read_clip :: proc(text: string, allocator := context.allocator) -> (clip: model.Clip, skeleton: model.Skeleton, error: string) {
	context.allocator = allocator
	b: Bvh
	if error = parse(&b, text, true); error != "" {
		return
	}
	return b.clip, b.skeleton, ""
}

@(private)
Channel :: enum u8 {
	X_Position,
	Y_Position,
	Z_Position,
	X_Rotation,
	Y_Rotation,
	Z_Rotation,
}

@(private)
Joint :: struct {
	channels: []Channel,
}

@(private)
Bvh :: struct {
	skeleton: model.Skeleton,
	joints:   [dynamic]Joint,
	frames:   int,
	fps:      f32,
	clip:     model.Clip,
}

@(private)
Words :: struct {
	text: string,
}

@(private)
word :: proc(w: ^Words) -> string {
	text := strings.trim_left_space(w.text)
	end := 0
	for end < len(text) && !strings.is_space(rune(text[end])) {
		end += 1
	}
	w.text = text[end:]
	return text[:end]
}

@(private)
float :: proc(w: ^Words) -> (value: f32, ok: bool) {
	v: f64
	v, ok = strconv.parse_f64(word(w))
	return f32(v), ok
}

@(private)
parse :: proc(b: ^Bvh, text: string, with_motion: bool) -> (error: string) {
	w := Words{text}
	if word(&w) != "HIERARCHY" {
		return "BVH: no HIERARCHY"
	}
	bones := make([dynamic]model.Bone)
	parents := make([dynamic]int, context.temp_allocator)
	current := -1
	for {
		token := word(&w)
		switch token {
		case "ROOT", "JOINT":
			name := word(&w)
			append(&bones, model.Bone{name = name, parent = current, rest = model.TRANSFORM_IDENTITY})
			append(&b.joints, Joint{})
			current = len(bones) - 1
		case "End":
			word(&w) // Site
			name := current >= 0 ? strings.concatenate({bones[current].name, "_End"}) : "End"
			append(&bones, model.Bone{name = name, parent = current, rest = model.TRANSFORM_IDENTITY})
			append(&b.joints, Joint{})
			current = len(bones) - 1
		case "{":
			append(&parents, current)
		case "}":
			if len(parents) == 0 {
				return "BVH: unbalanced braces"
			}
			pop(&parents)
			if current >= 0 {
				current = bones[current].parent
			}
		case "OFFSET":
			if current < 0 {
				return "BVH: OFFSET outside a joint"
			}
			x, _ := float(&w)
			y, _ := float(&w)
			z, _ := float(&w)
			bones[current].rest.translation = {x, y, z}
		case "CHANNELS":
			count, _ := strconv.parse_int(word(&w))
			channels := make([]Channel, count)
			for &c in channels {
				switch strings.to_lower(word(&w), context.temp_allocator) {
				case "xposition":
					c = .X_Position
				case "yposition":
					c = .Y_Position
				case "zposition":
					c = .Z_Position
				case "xrotation":
					c = .X_Rotation
				case "yrotation":
					c = .Y_Rotation
				case "zrotation":
					c = .Z_Rotation
				}
			}
			if current >= 0 {
				b.joints[current].channels = channels
			}
		case "MOTION", "":
			if len(bones) == 0 {
				return "BVH: no joints"
			}
			b.skeleton = {
				bones   = bones[:],
				up_axis = .Y,
			}
			if token == "" {
				return ""
			}
			return read_motion(b, &w, with_motion)
		case:
			return strings.concatenate({"BVH: unexpected '", token, "'"})
		}
	}
}

@(private)
read_motion :: proc(b: ^Bvh, w: ^Words, with_motion: bool) -> (error: string) {
	if word(w) != "Frames:" {
		return "BVH: no frame count"
	}
	frames, _ := strconv.parse_int(word(w))
	if word(w) != "Frame" || word(w) != "Time:" {
		return "BVH: no frame time"
	}
	frame_time, _ := float(w)
	b.frames = max(frames, 0)
	b.fps = frame_time > 0 ? 1 / frame_time : 30
	if !with_motion {
		return ""
	}
	n := len(b.skeleton.bones)
	b.clip = {
		name         = "motion",
		fps          = b.fps,
		frames       = b.frames,
		bone_count   = n,
		translations = make([][3]f32, b.frames * n),
		rotations    = make([]quaternion128, b.frames * n),
		scales       = make([][3]f32, b.frames * n),
	}
	for f in 0 ..< b.frames {
		for bone, i in b.skeleton.bones {
			translation := bone.rest.translation
			rotation: quaternion128 = 1
			for c in b.joints[i].channels {
				value, ok := float(w)
				if !ok {
					return "BVH: the motion ends early"
				}
				switch c {
				case .X_Position:
					translation.x = value
				case .Y_Position:
					translation.y = value
				case .Z_Position:
					translation.z = value
				case .X_Rotation:
					rotation *= linalg.quaternion_angle_axis_f32(math.to_radians(value), {1, 0, 0})
				case .Y_Rotation:
					rotation *= linalg.quaternion_angle_axis_f32(math.to_radians(value), {0, 1, 0})
				case .Z_Rotation:
					rotation *= linalg.quaternion_angle_axis_f32(math.to_radians(value), {0, 0, 1})
				}
			}
			at := f * n + i
			b.clip.translations[at] = translation
			b.clip.rotations[at] = linalg.normalize(rotation)
			b.clip.scales[at] = {1, 1, 1}
		}
	}
	return ""
}
