package domain

import "core:fmt"
import "core:math"
import "core:strings"

// Explicit assignments win even when the clip would otherwise fill a different
// role. Prefer an exact exported name over an original take or normalized alias;
// a normalized collision must not silently select the wrong take.
@(private = "file")
pg_override :: proc(name: string, clips: []Preset_Graph_Clip, keys: [][2]string) -> (clip: ^Preset_Graph_Clip, error: string) {
	key := arm_key(name)
	best, ambiguous := 0, false
	for &c, i in clips {
		rank := 0
		switch {
		case c.name == name: rank = 3
		case c.from == name: rank = 2
		case key != "" && (key == keys[i][0] || key == keys[i][1]): rank = 1
		}
		if rank > best {
			clip, best, ambiguous = &c, rank, false
		} else if rank == best && rank != 0 {
			ambiguous = true
		}
	}
	if ambiguous {
		return nil, fmt.aprintf("Ambiguous graph clip '%s'; use its exported name.", name)
	}
	if clip == nil {
		return nil, fmt.aprintf("Unknown graph clip '%s'.", name)
	}
	return
}

@(private = "file")
pg_override_slot :: proc(slots: []PG_Slot, name: string) -> ^PG_Slot {
	key := arm_key(name)
	alias: ^PG_Slot
	ambiguous := false
	for &s in slots {
		if key == s.keys[0] {
			return &s
		}
		for k in s.keys[1:] {
			if key == k {
				ambiguous ||= alias != nil && alias != &s
				alias = &s
			}
		}
	}
	return ambiguous ? nil : alias
}

// Blender actions often share a rig and model prefix, e.g.
// "Armature|Bird_Fly" and "Armature|Bird_Idle". Only remove whole
// shared words, never a per-clip suffix (Sit_Idle isn't ground idle).
@(private = "file")
pg_take_prefix :: proc(clips: []Preset_Graph_Clip, original: bool) -> int {
	if len(clips) < 2 {
		return 0
	}
	common := arm_strip_name(original ? clips[0].from : clips[0].name)
	for c in clips[1:] {
		name := arm_strip_name(original ? c.from : c.name)
		n := 0
		for n < len(name) && n < len(common) && name[n] == common[n] {
			n += 1
		}
		if n == 0 {
			return 0
		}
		common = common[:n]
	}
	return strings.last_index_any(common, "|_-. /") + 1
}

@(private)
pg_bind :: proc(p: ^PG_Preset, clips: []Preset_Graph_Clip, overrides: []string) -> (additives: []string, error: string) {
	keys := make([][2]string, len(clips))
	for c, i in clips {
		if strings.trim_space(c.name) == "" || !strings.has_suffix(strings.to_lower(c.path), ".anim") {
			return nil, fmt.aprintf("Expected a named .anim clip, got '%s' at '%s'.", c.name, c.path)
		}
		if !(c.speed >= 0) || math.is_inf(c.speed) {
			return nil, fmt.aprintf("Clip '%s' has an invalid speed.", c.name)
		}
		keys[i] = {arm_key(arm_strip_name(c.from)), arm_key(arm_strip_name(c.name))}
	}
	claimed := make(map[^Preset_Graph_Clip]bool)
	for pair in overrides {
		i := strings.index_byte(pair, '=')
		if i <= 0 || strings.trim_space(pair[i+1:]) == "" {
			return nil, fmt.aprintf("Expected NAME=CLIP for graph slot '%s'.", pair)
		}
		name := strings.trim_space(pair[:i])
		s := pg_override_slot(p.slots, name)
		if s == nil {
			return nil, fmt.aprintf("Unknown graph slot '%s'.", name)
		}
		if s.clip != nil {
			return nil, fmt.aprintf("Graph slot '%s' was assigned twice.", s.name)
		}
		if s.clip, error = pg_override(strings.trim_space(pair[i+1:]), clips, keys); error != "" {
			return nil, error
		}
		claimed[s.clip] = true
	}

	// Reserve named takes before motion classification. Original names outrank
	// derived names: an exported "Idle" may actually be the sit_idle take.
	named := make([]bool, len(clips))
	for source in 0 ..< 2 {
		for aliases in 0 ..< 2 {
			for &s in p.slots {
				choices := aliases == 0 ? s.keys[:1] : s.keys[1:]
				for key in choices {
					for &c, i in clips {
						if keys[i][source] == key && (source == 0 || !named[i]) {
							named[i] = true
							if s.clip == nil && !claimed[&c] {
								s.clip = &c
								claimed[&c] = true
							}
						}
					}
				}
			}
		}
	}
	// Keep unqualified names and explicit overrides ahead of prefix matches.
	for source in 0 ..< 2 {
		prefix := pg_take_prefix(clips, source == 0)
		if prefix == 0 {
			continue
		}
		for &c, i in clips {
			if named[i] || claimed[&c] {
				continue
			}
			name := arm_strip_name(source == 0 ? c.from : c.name)
			key := arm_key(name[prefix:])
			if key == "" {
				continue
			}
			if slot := pg_override_slot(p.slots, key); slot != nil {
				named[i] = true
				if slot.clip == nil {
					slot.clip = &c
					claimed[&c] = true
				}
			}
		}
	}
	seen := make(map[string]bool)
	paths := make([dynamic]string)
	for &s in p.slots {
		if s.clip == nil && s.kind != .Other {
			for &c, i in clips {
				if !named[i] && c.kind == s.kind && !claimed[&c] {
					s.clip = &c
					claimed[&c] = true
					break
				}
			}
		}
		if s.clip == nil {
			if s.required {
				return nil, fmt.aprintf("Missing required graph slot '%s'; assign it with --slot %s=CLIP.", s.name, s.name)
			}
			continue
		}
		key := strings.to_lower(s.clip.path)
		if additive, exists := seen[key]; exists {
			if additive != s.additive {
				return nil, fmt.aprintf("Clip '%s' cannot be used for both regular and additive poses.", s.clip.name)
			}
		} else {
			seen[key] = s.additive
			if s.additive {
				append(&paths, s.clip.path)
			}
		}
		append(&p.notes, fmt.aprintf("%s = %s", s.name, s.clip.name))
	}
	return paths[:], ""
}

@(private)
pg_available :: proc(s: ^PG_Slot) -> bool {
	return s != nil && s.clip != nil
}

// Missing optional samples can reduce a plane to a line or a single clip.
// Only authored, non-degenerate coordinates reach the engine's triangulator.
@(private)
pg_resolve_pose :: proc(p: ^PG_Preset, pose: ^PG_Pose) {
	count := 0
	for point in pose.points {
		if pg_available(point.slot) {
			pose.points[count] = point
			count += 1
		}
	}
	pose.points = pose.points[:count]
	if count < 2 {
		return
	}
	if pose.y != nil && !pg_area(pose.points) {
		vertical := pose.points[0].x == pose.points[1].x
		if vertical {
			pose.x = pose.y
		}
		pose.y = nil
		for &point in pose.points {
			if vertical {
				point.x, point.measured = point.y, false
			}
			point.y = 0
		}
	}
	// Preserve custom positions. If two measurements coincide, use the
	// nominal set rather than emit duplicate points or drop either clip.
	measured := false
	for point in pose.points {
		measured ||= point.measured && point.slot.clip.speed > 0
	}
	if !measured {
		return
	}
	points := make([]PG_Point, count)
	for point, i in pose.points {
		points[i] = point
		if point.measured && point.slot.clip.speed > 0 {
			points[i].x = point.slot.clip.speed
		}
		for prev in points[:i] {
			if points[i].x == prev.x && points[i].y == prev.y {
				append(&p.notes, fmt.aprintf("%s: measured speeds coincide; using preset positions.", pose.x.name))
				return
			}
		}
	}
	if pose.y != nil && !pg_area(points) {
		append(&p.notes, fmt.aprintf("%s: measured speeds collapse the blend plane; using preset positions.", pose.x.name))
		return
	}
	pose.points = points
}
