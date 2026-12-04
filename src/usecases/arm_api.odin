// The Arm Retargeter's JSON API (the library's HandRetargetApi, version 1):
// inspectSource, inspectTarget and convert requests, read strictly (unknown
// or repeated fields, unnormalised quaternions and out-of-range values are
// refused), run, and answered as the library answers them.
package usecases

import "core:strconv"
import "core:strings"

import "../domain"
import "../jsondoc"

ARM_API_VERSION :: 1
ARM_API_MAX_CHARACTERS :: 1000000

Arm_Api_Operation :: enum u8 {
	Inspect_Source,
	Inspect_Target,
	Convert,
}

ARM_API_OPERATIONS := [Arm_Api_Operation]string {
	.Inspect_Source = "inspectSource",
	.Inspect_Target = "inspectTarget",
	.Convert        = "convert",
}

Arm_Api_Request :: struct {
	operation: Arm_Api_Operation,
	// inspectSource and inspectTarget.
	path:      string,
	graph:     string,
	project:   string,
	convert:   Arm_Convert_Request,
}

// What a run gives: a source or target inspected, a conversion, or why not.
Arm_Api_Outcome :: struct {
	operation: Arm_Api_Operation,
	source:    Arm_Source,
	target:    Arm_Target,
	convert:   Arm_Convert_Result,
	failure:   Arm_Failure,
	failed:    bool,
}

// Refuses a member not in allowed or given twice (names without regard to
// case, as the library's reader takes them).
@(private = "file")
check_fields :: proc(o: jsondoc.Object, allowed: ..string) -> string {
	seen := make([dynamic]string, context.temp_allocator)
	for m in o {
		known := false
		for a in allowed {
			known ||= strings.equal_fold(a, m.key)
		}
		repeated := false
		for s in seen {
			repeated ||= strings.equal_fold(s, m.key)
		}
		if !known || repeated {
			return strings.concatenate({"Unknown or repeated request property: ", m.key})
		}
		append(&seen, m.key)
	}
	return ""
}

@(private = "file")
api_number :: proc(v: jsondoc.Value) -> (f64, bool) {
	n, ok := v.(jsondoc.Number)
	if !ok {
		return 0, false
	}
	return strconv.parse_f64(string(n))
}

@(private = "file")
api_string :: proc(v: jsondoc.Value, name: string) -> (string, string) {
	#partial switch x in v {
	case string:
		return x, ""
	case nil:
		return "", ""
	}
	return "", strings.concatenate({name, " must be a string."})
}

@(private = "file")
api_bool :: proc(v: jsondoc.Value, name: string) -> (bool, string) {
	b, ok := v.(bool)
	if !ok {
		return false, strings.concatenate({name, " must be true or false."})
	}
	return b, ""
}

@(private = "file")
api_quaternion :: proc(v: jsondoc.Value) -> (q: quaternion128, error: string) {
	o, ok := v.(jsondoc.Object)
	if !ok {
		return 1, "A quaternion is an object with X, Y, Z and W."
	}
	if e := check_fields(o, "X", "Y", "Z", "W"); e != "" {
		return 1, e
	}
	values: [4]f32
	for k, i in ([4]string{"X", "Y", "Z", "W"}) {
		value, _ := jsondoc.get(o, k)
		n, _ := api_number(value)
		values[i] = f32(n)
	}
	q = domain.arm_q(values[0], values[1], values[2], values[3])
	l := q.x * q.x + q.y * q.y + q.z * q.z + q.w * q.w
	if !domain.arm_finite(l) || abs(l - 1) > 0.01 {
		return 1, "Quaternion values must be finite and normalized."
	}
	return q, ""
}

@(private = "file")
api_vector :: proc(v: jsondoc.Value) -> (out: [3]f32, error: string) {
	o, ok := v.(jsondoc.Object)
	if !ok {
		return {}, "A vector is an object with X, Y and Z."
	}
	if e := check_fields(o, "X", "Y", "Z"); e != "" {
		return {}, e
	}
	for k, i in ([3]string{"X", "Y", "Z"}) {
		value, _ := jsondoc.get(o, k)
		n, _ := api_number(value)
		out[i] = f32(n)
	}
	return
}

@(private = "file")
api_side :: proc(v: jsondoc.Value) -> (side: domain.Hand_Side, error: string) {
	#partial switch x in v {
	case string:
		for s in domain.Hand_Side {
			if strings.equal_fold(domain.HAND_SIDE_NAMES[s], x) {
				return s, ""
			}
		}
	case jsondoc.Number:
		if n, ok := strconv.parse_int(string(x)); ok && n >= 0 && n <= 1 {
			return domain.Hand_Side(n), ""
		}
	}
	return .Left, "side must be Left or Right."
}

@(private = "file")
api_palms :: proc(v: jsondoc.Value) -> (palms: domain.Palm_Frames, error: string) {
	if v == nil {
		return
	}
	o, ok := v.(jsondoc.Object)
	if !ok {
		return {}, "Palm frames are an object keyed by Left and Right."
	}
	if e := check_fields(o, "Left", "Right"); e != "" {
		return {}, e
	}
	for m in o {
		side, side_error := api_side(m.key)
		if side_error != "" {
			return {}, side_error
		}
		q, q_error := api_quaternion(m.value)
		if q_error != "" {
			return {}, q_error
		}
		palms[side] = q
	}
	return
}

@(private = "file")
api_strings :: proc(v: jsondoc.Value, name: string) -> (out: []string, error: string) {
	if v == nil {
		return {}, ""
	}
	a, ok := v.(jsondoc.Array)
	if !ok {
		return nil, strings.concatenate({name, " must be an array."})
	}
	list := make([]string, len(a))
	for item, i in a {
		s, is_text := item.(string)
		if !is_text {
			return nil, strings.concatenate({name, " must hold strings."})
		}
		list[i] = s
	}
	return list, ""
}

// A mapping as the library's request names bones: an array of hands, nil
// when absent or null (detection then).
@(private = "file")
api_mapping :: proc(v: jsondoc.Value) -> (hands: []Arm_Named_Hand, error: string) {
	if v == nil {
		return nil, ""
	}
	list, ok := v.(jsondoc.Array)
	if !ok {
		return nil, "Mapping must be an array."
	}
	out := make([]Arm_Named_Hand, len(list))
	for item, i in list {
		o, is_object := item.(jsondoc.Object)
		if !is_object {
			return nil, "Mapping hands, digits, segments and helpers cannot be null."
		}
		if e := check_fields(o, "side", "wrist", "upperArm", "forearm", "clavicle", "helpers", "digits"); e != "" {
			return nil, e
		}
		side_value, has_side := jsondoc.get(o, "side")
		if !has_side {
			return nil, "Each mapping hand requires an explicit side."
		}
		h: Arm_Named_Hand
		e: string
		if h.side, e = api_side(side_value); e != "" {
			return nil, e
		}
		get :: proc(o: jsondoc.Object, key: string) -> jsondoc.Value {v, _ := jsondoc.get(o, key); return v}
		if h.wrist, e = api_string(get(o, "wrist"), "wrist"); e != "" {return nil, e}
		if h.upper_arm, e = api_string(get(o, "upperArm"), "upperArm"); e != "" {return nil, e}
		if h.forearm, e = api_string(get(o, "forearm"), "forearm"); e != "" {return nil, e}
		if h.clavicle, e = api_string(get(o, "clavicle"), "clavicle"); e != "" {return nil, e}
		if h.helpers, e = api_strings(get(o, "helpers"), "helpers"); e != "" {return nil, e}
		digits_value := get(o, "digits")
		if digits_value != nil {
			digits, is_list := digits_value.(jsondoc.Array)
			if !is_list {
				return nil, "digits must be an array."
			}
			h.digits = make([]Arm_Named_Digit, len(digits))
			for d, k in digits {
				dd, is_digit := d.(jsondoc.Object)
				if !is_digit {
					return nil, "Mapping hands, digits, segments and helpers cannot be null."
				}
				if e = check_fields(dd, "role", "segments", "metacarpal", "tip", "extraSlot"); e != "" {
					return nil, e
				}
				role_value, has_role := jsondoc.get(dd, "role")
				if !has_role {
					return nil, "Each digit requires an explicit role."
				}
				role, role_ok := role_value.(string)
				found := false
				for r in domain.Digit_Role {
					if role_ok && strings.equal_fold(domain.DIGIT_ROLE_NAMES[r], role) {
						h.digits[k].role = r
						found = true
					}
				}
				if n, is_number := role_value.(jsondoc.Number); is_number {
					if index, parsed := strconv.parse_int(string(n)); parsed && index >= 0 && index <= 5 {
						h.digits[k].role = domain.Digit_Role(index)
						found = true
					}
				}
				if !found {
					return nil, "role must be Thumb, Index, Middle, Ring, Pinky or Extra."
				}
				if h.digits[k].segments, e = api_strings(get(dd, "segments"), "segments"); e != "" {return nil, e}
				if h.digits[k].metacarpal, e = api_string(get(dd, "metacarpal"), "metacarpal"); e != "" {return nil, e}
				if h.digits[k].tip, e = api_string(get(dd, "tip"), "tip"); e != "" {return nil, e}
				if h.digits[k].extra_slot, e = api_string(get(dd, "extraSlot"), "extraSlot"); e != "" {return nil, e}
			}
		}
		out[i] = h
	}
	return out, ""
}

// Reads a version-1 request. project names the s&box project the output
// goes in (the library takes the editor's open project); engine the install.
arm_api_parse :: proc(text: string, project, engine: string, allocator := context.allocator) -> (request: Arm_Api_Request, error: string) {
	context.allocator = allocator
	if strings.trim_space(text) == "" || len(text) > ARM_API_MAX_CHARACTERS {
		return {}, "Request must contain 1 to 1000000 characters."
	}
	value, parse_error, ok := jsondoc.parse(text)
	if !ok {
		return {}, parse_error
	}
	o, is_object := value.(jsondoc.Object)
	if !is_object {
		return {}, "Request must be a JSON object."
	}
	if e := check_fields(o, "version", "operation", "path", "fps", "target", "sources", "targetMapping", "targetPalmFrames", "dryRun", "outputModel", "autoConfigureAnimGraph", "backup", "weaponCompatible", "preserveSourceTracks", "motion", "graphSystem", "sourceGraph"); e != "" {
		return {}, e
	}
	get :: proc(o: jsondoc.Object, key: string) -> (jsondoc.Value, bool) {return jsondoc.get(o, key)}
	r := arm_default_request()
	r.engine_path = engine
	if project != "" {
		r.assets = join({project, "Assets"})
	}
	if v, has := get(o, "version"); has {
		n, _ := api_number(v)
		if n != ARM_API_VERSION {
			return {}, "Unsupported API version. Expected 1."
		}
	}
	operation, _ := get(o, "operation")
	op, _ := operation.(string)
	found := false
	for name, k in ARM_API_OPERATIONS {
		if name == op {
			request.operation = k
			found = true
		}
	}
	if !found {
		return {}, "Unknown operation. Call Describe."
	}
	e: string
	if v, has := get(o, "fps"); has {
		n, _ := api_number(v)
		r.fps = f32(n)
	}
	if !(r.fps >= 1 && r.fps <= 240) {
		return {}, "fps must be between 1 and 240."
	}
	if v, has := get(o, "path"); has {
		if request.path, e = api_string(v, "path"); e != "" {return {}, e}
	}
	if v, has := get(o, "sourceGraph"); has {
		if request.graph, e = api_string(v, "sourceGraph"); e != "" {return {}, e}
	}
	if v, has := get(o, "target"); has {
		if r.target, e = api_string(v, "target"); e != "" {return {}, e}
	}
	if v, has := get(o, "outputModel"); has {
		if r.output_model, e = api_string(v, "outputModel"); e != "" {return {}, e}
	}
	flags := [?]struct {
		key: string,
		to:  ^bool,
	}{{"dryRun", &r.dry_run}, {"autoConfigureAnimGraph", &r.auto_configure_anim_graph}, {"backup", &r.backup}, {"weaponCompatible", &r.weapon_compatible}, {"preserveSourceTracks", &r.preserve_source_tracks}}
	for f in flags {
		if v, has := get(o, f.key); has {
			if f.to^, e = api_bool(v, f.key); e != "" {return {}, e}
		}
	}
	if v, has := get(o, "graphSystem"); has {
		g, _ := v.(string)
		switch strings.to_lower(g, context.temp_allocator) {
		case "", "auto":
		case "animgraph1":
			r.graph_system = .Anim_Graph_1
		case "animgraph2":
			r.graph_system = .Anim_Graph_2
		case:
			return {}, "graphSystem must be auto, AnimGraph1 or AnimGraph2."
		}
	}
	if v, has := get(o, "targetMapping"); has {
		if r.target_mapping, e = api_mapping(v); e != "" {return {}, e}
		if v != nil && len(r.target_mapping) == 0 {
			return {}, "Omit mapping to use detection, or supply at least one hand."
		}
	}
	if v, has := get(o, "targetPalmFrames"); has {
		if r.target_palms, e = api_palms(v); e != "" {return {}, e}
	}
	if v, has := get(o, "motion"); has {
		m, is_motion := v.(jsondoc.Object)
		if !is_motion {
			return {}, "motion cannot be null."
		}
		if e = check_fields(m, "transferWristPosition", "scaleWristTravel", "wristTravelBasis", "solveArmIk", "preserveWeaponGrip", "weaponSpaceOffset"); e != "" {
			return {}, e
		}
		motion_flags := [?]struct {
			key: string,
			to:  ^bool,
		}{{"transferWristPosition", &r.motion.transfer_wrist_position}, {"scaleWristTravel", &r.motion.scale_wrist_travel}, {"solveArmIk", &r.motion.solve_arm_ik}, {"preserveWeaponGrip", &r.motion.preserve_weapon_grip}}
		for f in motion_flags {
			if x, given := jsondoc.get(m, f.key); given {
				if f.to^, e = api_bool(x, f.key); e != "" {return {}, e}
			}
		}
		if x, given := jsondoc.get(m, "wristTravelBasis"); given && x != nil {
			q, q_error := api_quaternion(x)
			if q_error != "" {return {}, q_error}
			r.motion.wrist_travel_basis = q
		}
		if x, given := jsondoc.get(m, "weaponSpaceOffset"); given && x != nil {
			offset, v_error := api_vector(x)
			if v_error != "" {return {}, v_error}
			if !domain.arm_finite3(offset) {
				return {}, "weaponSpaceOffset must contain finite coordinates."
			}
			r.motion.weapon_space_offset = offset
		}
	}
	if v, has := get(o, "sources"); has {
		list, is_list := v.(jsondoc.Array)
		if !is_list {
			return {}, "sources must be an array."
		}
		sources := make([]Arm_Source_Request, len(list))
		for item, i in list {
			src, is_source := item.(jsondoc.Object)
			if !is_source {
				return {}, "Source cannot be null."
			}
			if e = check_fields(src, "path", "clips", "mapping", "palmFrames", "graph"); e != "" {
				return {}, e
			}
			path, _ := jsondoc.get(src, "path")
			if sources[i].path, e = api_string(path, "source.path"); e != "" {return {}, e}
			clips, _ := jsondoc.get(src, "clips")
			if sources[i].clips, e = api_strings(clips, "clips"); e != "" {return {}, e}
			mapping, _ := jsondoc.get(src, "mapping")
			if sources[i].mapping, e = api_mapping(mapping); e != "" {return {}, e}
			if mapping != nil && len(sources[i].mapping) == 0 {
				return {}, "Omit mapping to use detection, or supply at least one hand."
			}
			palms, _ := jsondoc.get(src, "palmFrames")
			if sources[i].palms, e = api_palms(palms); e != "" {return {}, e}
			graph, _ := jsondoc.get(src, "graph")
			if sources[i].graph, e = api_string(graph, "graph"); e != "" {return {}, e}
		}
		r.sources = sources
	}
	if request.operation != .Convert {
		if strings.trim_space(request.path) == "" {
			return {}, "path is required."
		}
	} else if e = arm_check_request(r); e != "" {
		return {}, e
	}
	request.project = project
	request.convert = r
	return request, ""
}

// Runs a request; a failure carries the library's error code.
arm_api_run :: proc(s: Services, request: Arm_Api_Request, progress: ^Arm_Progress = nil, allocator := context.allocator) -> (outcome: Arm_Api_Outcome) {
	context.allocator = allocator
	outcome.operation = request.operation
	engine := request.convert.engine_path
	switch request.operation {
	case .Inspect_Source:
		arm_stage(progress, "loading source")
		source, e := arm_open_source(s, request.path, engine, request.graph, request.project)
		if e != "" {
			outcome.failure, outcome.failed = fail("operation_failed", e), true
			return
		}
		outcome.source = source
	case .Inspect_Target:
		arm_stage(progress, "loading target")
		target, e := arm_open_target(s, request.path, engine, request.project)
		if e != "" {
			outcome.failure, outcome.failed = fail("operation_failed", e), true
			return
		}
		if request.convert.target_mapping != nil {
			m, map_error := arm_mapping_from_names(target.rig, request.convert.target_mapping)
			if map_error != "" {
				outcome.failure, outcome.failed = fail("invalid_request", map_error), true
				return
			}
			target.mapping = m
		}
		for side in domain.Hand_Side {
			if q, given := request.convert.target_palms[side].?; given {
				target.palms[side] = q
			}
		}
		outcome.target = target
	case .Convert:
		result, failure := arm_convert(s, request.convert, progress)
		if failure.code != "" {
			outcome.failure, outcome.failed = failure, true
			return
		}
		outcome.convert = result
	}
	return
}

// What no stock component does, so a conversion cannot bake it.
ARM_NOT_BAKED :: "Not baked, as no stock component does it: RetargetedWeaponController's gameplay (ammo, fire rate, traces, damage, field of view, camera, third-person hold type) and AnimGraph2's auto-reset of triggers; game code sets and clears b_attack, b_reload and b_deploy."

// The notes Describe gives, toolgun's own beside the library's.
ARM_API_NOTES := [?]string {
	"Runs without an s&box editor: toolgun reads sources and compiled models from disk and writes assets for the editor to compile.",
	"inspectTarget of an FBX reads it as its import will compile it; convert imports it into the project.",
	"convert writes every file or none; a replaced output model is backed up first, and written clips are read back and compared with the bake.",
	"An ambiguous mapping returns mapping_required. Supply explicit bone-name mappings after inspection; no auto-confirmation.",
	"autoConfigureAnimGraph copies a source weapon's own graph onto an owner model whose clips carry the retargeted arms (the live solve baked), with IK holding the grip through blends; weapons without a graph get a generated action graph. Both come with a stock prefab bonemerging the hands onto the owner.",
	"Generated graphs are AnimGraph2 (.ag with .skel and .anim sources) when a source weapon or the target uses AnimGraph2, or graphSystem says so.",
	ARM_NOT_BAKED,
	"sourceGraph (and a source's graph) names the graph a weapon plays when a prefab assigns it rather than its model.",
}

// The library's limits: request characters, pending and retained jobs (the
// window's queue keeps them), sources and clips per request.
Arm_Api_Limits :: struct {
	characters, pending, retained, sources, clips: int,
}

ARM_API_LIMITS :: Arm_Api_Limits{1000000, 8, 64, 64, 256}
