package unity

import "core:math"
import "core:strings"

// An AnimationClip as Unity writes it in YAML (.anim, and AssetRipper's
// export of a built game's clips, whose muscle clips it turns back into
// editor curves): transform curves by path (quaternion, Euler, position,
// scale) and float curves (a humanoid clip's muscles and root on the
// Animator, classID 95). Keys are Hermite with in and out slopes.

Key :: struct {
	time:      f32,
	value:     f32,
	in_slope:  f32,
	out_slope: f32,
}

Float_Curve :: struct {
	keys: []Key,
}

Curve_Kind :: enum u8 {
	Position,
	Rotation,
	Euler,
	Scale,
	Float,
}

Clip_Curve :: struct {
	path:      string,
	// A float curve's property ("m_LocalPosition.x", "Spine Front-Back").
	attribute: string,
	class_id:  int,
	kind:      Curve_Kind,
	// x, y, z, w; a float curve uses the first.
	parts:     [4]Float_Curve,
}

Anim_Clip :: struct {
	name:        string,
	sample_rate: f32,
	start:       f32,
	stop:        f32,
	loop:        bool,
	curves:      []Clip_Curve,
	// Has muscle curves on the Animator: a humanoid clip.
	humanoid:    bool,
	legacy:      bool,
}

read_anim_clip :: proc(body: ^Node, allocator := context.allocator) -> (clip: Anim_Clip) {
	context.allocator = allocator
	clip.name = text_of(body, "m_Name")
	clip.sample_rate = f32_of(body, "m_SampleRate", 30)
	clip.legacy = bool_of(body, "m_Legacy")
	settings := get(body, "m_AnimationClipSettings")
	clip.start = f32_of(settings, "m_StartTime")
	clip.stop = f32_of(settings, "m_StopTime")
	clip.loop = bool_of(settings, "m_LoopTime")
	curves := make([dynamic]Clip_Curve)
	vector :: proc(curves: ^[dynamic]Clip_Curve, list: []^Node, kind: Curve_Kind) {
		for item in list {
			c := Clip_Curve {
				path = text_of(item, "path"),
				kind = kind,
				class_id = CLASS_TRANSFORM,
			}
			keys := items_of(get(item, "curve"), "m_Curve")
			n := kind == .Rotation ? 4 : 3
			for k in 0 ..< n {
				c.parts[k].keys = make([]Key, len(keys))
			}
			names := [4]string{"x", "y", "z", "w"}
			for key, i in keys {
				t := f32_of(key, "time")
				value, in_s, out_s := get(key, "value"), get(key, "inSlope"), get(key, "outSlope")
				for k in 0 ..< n {
					c.parts[k].keys[i] = {t, f32_of(value, names[k]), f32_of(in_s, names[k]), f32_of(out_s, names[k])}
				}
			}
			append(curves, c)
		}
	}
	vector(&curves, items_of(body, "m_RotationCurves"), .Rotation)
	vector(&curves, items_of(body, "m_EulerCurves"), .Euler)
	vector(&curves, items_of(body, "m_PositionCurves"), .Position)
	vector(&curves, items_of(body, "m_ScaleCurves"), .Scale)
	transform_curves := len(curves)
	for item in items_of(body, "m_FloatCurves") {
		c := read_float_curve(item)
		if c.class_id == CLASS_ANIMATOR {
			clip.humanoid = true
		}
		append(&curves, c)
	}
	// A clip with only editor curves (an editor-made .anim): transform
	// properties gathered per path.
	if transform_curves == 0 {
		gathered := make(map[string]int, 16, context.temp_allocator)
		for item in items_of(body, "m_EditorCurves") {
			c := read_float_curve(item)
			kind: Curve_Kind
			component := -1
			attribute := c.attribute
			switch {
			case strings.has_prefix(attribute, "m_LocalPosition."):
				kind = .Position
			case strings.has_prefix(attribute, "m_LocalRotation."):
				kind = .Rotation
			case strings.has_prefix(attribute, "localEulerAnglesRaw."), strings.has_prefix(attribute, "localEulerAngles."), strings.has_prefix(attribute, "localEulerAnglesBaked."):
				kind = .Euler
			case strings.has_prefix(attribute, "m_LocalScale."):
				kind = .Scale
			}
			if c.class_id == CLASS_TRANSFORM && len(attribute) > 2 {
				switch attribute[len(attribute) - 2:] {
				case ".x":
					component = 0
				case ".y":
					component = 1
				case ".z":
					component = 2
				case ".w":
					component = 3
				}
			}
			if component < 0 || c.class_id != CLASS_TRANSFORM {
				continue
			}
			key := strings.concatenate({c.path, "\x00", KIND_NAMES[kind]}, context.temp_allocator)
			at, found := gathered[key]
			if !found {
				at = len(curves)
				gathered[key] = at
				append(&curves, Clip_Curve{path = c.path, kind = kind, class_id = CLASS_TRANSFORM})
			}
			curves[at].parts[component] = c.parts[0]
		}
	}
	clip.curves = curves[:]
	if clip.stop <= clip.start {
		for c in clip.curves {
			for p in c.parts {
				if len(p.keys) > 0 {
					clip.stop = max(clip.stop, p.keys[len(p.keys) - 1].time)
				}
			}
		}
	}
	return
}

@(private = "file")
KIND_NAMES := [Curve_Kind]string {
	.Position = "p",
	.Rotation = "r",
	.Euler    = "e",
	.Scale    = "s",
	.Float    = "f",
}

@(private = "file")
read_float_curve :: proc(item: ^Node) -> Clip_Curve {
	c := Clip_Curve {
		path      = text_of(item, "path"),
		attribute = text_of(item, "attribute"),
		class_id  = int_of(item, "classID"),
		kind      = .Float,
	}
	keys := items_of(get(item, "curve"), "m_Curve")
	c.parts[0].keys = make([]Key, len(keys))
	for key, i in keys {
		c.parts[0].keys[i] = {f32_of(key, "time"), f32_of(key, "value"), slope(get(key, "inSlope")), slope(get(key, "outSlope"))}
	}
	return c
}

// Unity writes stepped tangents as Infinity.
@(private = "file")
slope :: proc(n: ^Node) -> f32 {
	if n != nil && n.kind == .Scalar && (n.text == "Infinity" || n.text == "-Infinity") {
		return math.inf_f32(1)
	}
	return as_f32(n)
}

// A curve's value at time t: Hermite between the keys around it, held
// past its ends. A curve without keys gives fallback.
evaluate :: proc(c: Float_Curve, t: f32, fallback: f32 = 0) -> f32 {
	keys := c.keys
	if len(keys) == 0 {
		return fallback
	}
	if t <= keys[0].time || len(keys) == 1 {
		return keys[0].value
	}
	last := keys[len(keys) - 1]
	if t >= last.time {
		return last.value
	}
	lo, hi := 0, len(keys) - 1
	for hi - lo > 1 {
		mid := (lo + hi) / 2
		if keys[mid].time <= t {
			lo = mid
		} else {
			hi = mid
		}
	}
	a, b := keys[lo], keys[hi]
	dt := b.time - a.time
	if dt <= 0 {
		return b.value
	}
	if math.is_inf(a.out_slope) || math.is_inf(b.in_slope) {
		return a.value
	}
	s := (t - a.time) / dt
	s2 := s * s
	s3 := s2 * s
	h00 := 2 * s3 - 3 * s2 + 1
	h10 := s3 - 2 * s2 + s
	h01 := -2 * s3 + 3 * s2
	h11 := s3 - s2
	return h00 * a.value + h10 * dt * a.out_slope + h01 * b.value + h11 * dt * b.in_slope
}

// The clip's key times' end, for clips whose settings give no stop.
curve_end :: proc(c: Clip_Curve) -> f32 {
	end: f32 = 0
	for p in c.parts {
		if len(p.keys) > 0 {
			end = max(end, p.keys[len(p.keys) - 1].time)
		}
	}
	return end
}
