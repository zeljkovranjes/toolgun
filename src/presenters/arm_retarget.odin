package presenters

// The Arm Retargeter's words and shapes: the JSON the library's API answers
// with (rigs, inspections, conversions, errors, jobs, Describe) and the rows
// the CLI and the window show.

import "core:fmt"
import "core:strings"

import "../domain"
import "../jsondoc"
import "../usecases"

@(private = "file")
num :: proc(v: f32) -> jsondoc.Number {
	return jsondoc.Number(fmt.aprintf("%v", v))
}

@(private = "file")
int_value :: proc(v: int) -> jsondoc.Number {
	return jsondoc.Number(fmt.aprintf("%d", v))
}

@(private = "file")
vector :: proc(v: [3]f32) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "X", num(v.x))
	jsondoc.set(&o, "Y", num(v.y))
	jsondoc.set(&o, "Z", num(v.z))
	return o
}

@(private = "file")
names :: proc(list: []string) -> jsondoc.Array {
	a := make(jsondoc.Array)
	for s in list {
		append(&a, s)
	}
	return a
}

@(private = "file")
side_value :: proc(s: Maybe(domain.Hand_Side)) -> jsondoc.Value {
	if v, ok := s.?; ok {
		return domain.HAND_SIDE_NAMES[v]
	}
	return nil
}

@(private = "file")
nullable :: proc(s: string) -> jsondoc.Value {
	return s == "" ? nil : jsondoc.Value(s)
}

// A mapping as the API's reusable array of hands named by bones.
arm_mapping_json :: proc(rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping) -> jsondoc.Array {
	return named_mapping_json(usecases.arm_mapping_names(rig, mapping))
}

// Hands named by bones as the API's mapping array.
named_mapping_json :: proc(hands: []usecases.Arm_Named_Hand) -> jsondoc.Array {
	out := make(jsondoc.Array)
	for h in hands {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "side", domain.HAND_SIDE_NAMES[h.side])
		jsondoc.set(&o, "wrist", h.wrist)
		jsondoc.set(&o, "upperArm", nullable(h.upper_arm))
		jsondoc.set(&o, "forearm", nullable(h.forearm))
		jsondoc.set(&o, "clavicle", nullable(h.clavicle))
		jsondoc.set(&o, "helpers", names(h.helpers))
		digits := make(jsondoc.Array)
		for d in h.digits {
			dd := make(jsondoc.Object)
			jsondoc.set(&dd, "role", domain.DIGIT_ROLE_NAMES[d.role])
			jsondoc.set(&dd, "segments", names(d.segments))
			jsondoc.set(&dd, "metacarpal", nullable(d.metacarpal))
			jsondoc.set(&dd, "tip", nullable(d.tip))
			jsondoc.set(&dd, "extraSlot", d.extra_slot)
			append(&digits, dd)
		}
		jsondoc.set(&o, "digits", digits)
		append(&out, o)
	}
	return out
}

// A rig as the API describes it: its bones, detection's candidates and
// issues, whether it needs review, and its mapping by bone names.
arm_rig_json :: proc(rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "boneCount", int_value(len(rig.bones)))
	jsondoc.set(&o, "needsReview", mapping.needs_review)
	issues := make(jsondoc.Array)
	for issue in mapping.issues {
		i := make(jsondoc.Object)
		jsondoc.set(&i, "code", issue.code)
		jsondoc.set(&i, "message", issue.message)
		jsondoc.set(&i, "side", side_value(issue.side))
		jsondoc.set(&i, "bone", issue.bone >= 0 ? jsondoc.Value(int_value(issue.bone)) : nil)
		append(&issues, i)
	}
	jsondoc.set(&o, "issues", issues)
	candidates := make(jsondoc.Array)
	for c in mapping.candidates {
		cc := make(jsondoc.Object)
		jsondoc.set(&cc, "side", side_value(c.side))
		jsondoc.set(&cc, "role", c.role)
		bones := make(jsondoc.Array)
		for b in c.bones {
			append(&bones, int_value(b))
		}
		jsondoc.set(&cc, "bones", bones)
		jsondoc.set(&cc, "confidence", num(c.confidence))
		jsondoc.set(&cc, "reason", c.reason)
		jsondoc.set(&cc, "selected", c.selected)
		append(&candidates, cc)
	}
	jsondoc.set(&o, "candidates", candidates)
	bones := make(jsondoc.Array)
	for b, i in rig.bones {
		bo := make(jsondoc.Object)
		jsondoc.set(&bo, "index", int_value(i))
		jsondoc.set(&bo, "name", b.name)
		jsondoc.set(&bo, "parentIndex", int_value(b.parent))
		jsondoc.set(&bo, "restPosition", vector(rig.rest_world[i].pos))
		append(&bones, bo)
	}
	jsondoc.set(&o, "bones", bones)
	jsondoc.set(&o, "mapping", arm_mapping_json(rig, mapping))
	return o
}

arm_source_json :: proc(source: usecases.Arm_Source) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "path", source.path)
	jsondoc.set(&o, "modelPath", source.is_model ? jsondoc.Value(source.asset) : nil)
	jsondoc.set(&o, "animGraph", source.is_model ? jsondoc.Value(usecases.arm_graph_text(source.graph)) : nil)
	jsondoc.set(&o, "graph", nullable(source.graph_file))
	jsondoc.set(&o, "rig", arm_rig_json(source.rig, source.mapping))
	jsondoc.set(&o, "notes", names(source.notes))
	clips := make(jsondoc.Array)
	for c in source.clips {
		cc := make(jsondoc.Object)
		jsondoc.set(&cc, "name", c.name)
		jsondoc.set(&cc, "fps", num(c.fps))
		jsondoc.set(&cc, "frameCount", int_value(c.frames))
		jsondoc.set(&cc, "duration", num(c.frames > 1 && c.fps > 0 ? f32(c.frames - 1) / c.fps : 0))
		jsondoc.set(&cc, "looping", c.looping)
		append(&clips, cc)
	}
	jsondoc.set(&o, "clips", clips)
	return o
}

arm_target_json :: proc(target: usecases.Arm_Target) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "modelPath", target.kind == .Model ? target.asset : target.path)
	jsondoc.set(&o, "animGraph", usecases.arm_graph_text(target.graph))
	jsondoc.set(&o, "importNotes", names(target.notes))
	jsondoc.set(&o, "rig", arm_rig_json(target.rig, target.mapping))
	return o
}

@(private = "file")
clips_json :: proc(clips: []usecases.Arm_Result_Clip) -> jsondoc.Array {
	out := make(jsondoc.Array)
	for c in clips {
		o := make(jsondoc.Object)
		jsondoc.set(&o, "source", c.source)
		jsondoc.set(&o, "name", c.name)
		jsondoc.set(&o, "frameCount", int_value(c.frames))
		jsondoc.set(&o, "fps", num(c.fps))
		if c.sequence != "" {
			jsondoc.set(&o, "sequence", c.sequence)
		}
		jsondoc.set(&o, "notes", names(c.notes))
		append(&out, o)
	}
	return out
}

arm_convert_json :: proc(r: usecases.Arm_Convert_Result) -> jsondoc.Object {
	o := make(jsondoc.Object)
	if r.dry_run {
		jsondoc.set(&o, "dryRun", true)
		jsondoc.set(&o, "modelPath", r.target_model)
		jsondoc.set(&o, "outputModel", r.output_model)
		jsondoc.set(&o, "clipCount", int_value(len(r.clips)))
		jsondoc.set(&o, "clips", clips_json(r.clips))
		return o
	}
	output := make(jsondoc.Object)
	jsondoc.set(&output, "modelPath", r.output_model)
	jsondoc.set(&output, "changes", names(r.changes))
	jsondoc.set(&output, "backupPath", nullable(r.backup))
	prefabs := make(jsondoc.Array)
	bundles := make(jsondoc.Array)
	for b in r.bundles {
		append(&prefabs, b.prefab)
		bo := make(jsondoc.Object)
		jsondoc.set(&bo, "kind", string(b.kind == .Copied_Graph ? "copiedGraph" : "generatedGraph"))
		jsondoc.set(&bo, "source", b.source)
		jsondoc.set(&bo, "model", b.model)
		jsondoc.set(&bo, "graph", b.graph)
		jsondoc.set(&bo, "animGraph", string(b.graph2 ? "Using AnimGraph2" : "AnimGraph1 (legacy)"))
		jsondoc.set(&bo, "prefab", b.prefab)
		jsondoc.set(&bo, "actions", names(b.actions))
		jsondoc.set(&bo, "bakedClips", int_value(b.sequences))
		jsondoc.set(&bo, "viewOrigin", vector(b.view_origin))
		jsondoc.set(&bo, "notes", names(b.notes))
		jsondoc.set(&bo, "warnings", names(b.warnings))
		append(&bundles, bo)
	}
	jsondoc.set(&output, "weaponPrefabs", prefabs)
	jsondoc.set(&output, "weapons", bundles)
	jsondoc.set(&output, "files", names(r.files))
	jsondoc.set(&o, "output", output)
	jsondoc.set(&o, "importNotes", names(r.import_notes))
	jsondoc.set(&o, "clips", clips_json(r.clips))
	return o
}

// The API's error object: code, message and for mapping_required the rig.
arm_failure_json :: proc(f: usecases.Arm_Failure) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "code", f.code)
	jsondoc.set(&o, "message", f.message)
	if f.code == "mapping_required" {
		jsondoc.set(&o, "details", arm_rig_json(f.rig, f.mapping))
	}
	return o
}

// A job's snapshot as GetJob answers: its status, stage, result or error.
arm_job_json :: proc(id, status, stage, created: string, outcome: ^usecases.Arm_Api_Outcome, cancel_requested: bool) -> jsondoc.Object {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "version", jsondoc.Number("1"))
	jsondoc.set(&o, "jobId", id)
	jsondoc.set(&o, "status", status)
	jsondoc.set(&o, "stage", stage)
	jsondoc.set(&o, "createdUtc", created)
	result: jsondoc.Value
	error: jsondoc.Value
	if outcome != nil && status == "succeeded" {
		switch outcome.operation {
		case .Inspect_Source:
			result = arm_source_json(outcome.source)
		case .Inspect_Target:
			result = arm_target_json(outcome.target)
		case .Convert:
			result = arm_convert_json(outcome.convert)
		}
	}
	if outcome != nil && status == "failed" {
		error = arm_failure_json(outcome.failure)
	}
	jsondoc.set(&o, "result", result)
	jsondoc.set(&o, "error", error)
	jsondoc.set(&o, "cancellationRequested", cancel_requested)
	return o
}

// An answer that is only an error (a refused request, an unknown job).
arm_error_json :: proc(code, message: string) -> string {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "version", jsondoc.Number("1"))
	e := make(jsondoc.Object)
	jsondoc.set(&e, "code", code)
	jsondoc.set(&e, "message", message)
	jsondoc.set(&o, "error", e)
	return jsondoc.to_string(o)
}

// Describe(): version, methods, operations, limits, defaults and notes.
arm_describe_json :: proc() -> string {
	o := make(jsondoc.Object)
	jsondoc.set(&o, "version", jsondoc.Number("1"))
	jsondoc.set(&o, "type", string("toolgun arm api"))
	jsondoc.set(&o, "methods", names({"describe", "submit REQUEST.json", "job ID", "cancel ID", "jobs"}))
	operations := make(jsondoc.Array)
	for name in usecases.ARM_API_OPERATIONS {
		append(&operations, name)
	}
	jsondoc.set(&o, "operations", operations)
	l := usecases.ARM_API_LIMITS
	limits := make(jsondoc.Object)
	jsondoc.set(&limits, "maxRequestCharacters", int_value(l.characters))
	jsondoc.set(&limits, "maxPendingJobs", int_value(l.pending))
	jsondoc.set(&limits, "maxRetainedJobs", int_value(l.retained))
	jsondoc.set(&limits, "maxSources", int_value(l.sources))
	jsondoc.set(&limits, "maxClips", int_value(l.clips))
	jsondoc.set(&o, "limits", limits)
	r := usecases.arm_default_request()
	defaults := make(jsondoc.Object)
	jsondoc.set(&defaults, "version", jsondoc.Number("1"))
	jsondoc.set(&defaults, "fps", num(r.fps))
	jsondoc.set(&defaults, "outputModel", r.output_model)
	jsondoc.set(&defaults, "dryRun", r.dry_run)
	jsondoc.set(&defaults, "autoConfigureAnimGraph", r.auto_configure_anim_graph)
	jsondoc.set(&defaults, "backup", r.backup)
	jsondoc.set(&defaults, "weaponCompatible", r.weapon_compatible)
	jsondoc.set(&defaults, "preserveSourceTracks", r.preserve_source_tracks)
	jsondoc.set(&defaults, "graphSystem", string("auto"))
	motion := make(jsondoc.Object)
	jsondoc.set(&motion, "transferWristPosition", r.motion.transfer_wrist_position)
	jsondoc.set(&motion, "scaleWristTravel", r.motion.scale_wrist_travel)
	jsondoc.set(&motion, "wristTravelBasis", nil)
	jsondoc.set(&motion, "solveArmIk", r.motion.solve_arm_ik)
	jsondoc.set(&motion, "preserveWeaponGrip", r.motion.preserve_weapon_grip)
	jsondoc.set(&motion, "weaponSpaceOffset", nil)
	jsondoc.set(&defaults, "motion", motion)
	jsondoc.set(&o, "defaults", defaults)
	presets := make(jsondoc.Object)
	jsondoc.set(&presets, "human", string(usecases.ARM_HUMAN_ARMS))
	jsondoc.set(&presets, "citizen", string(usecases.ARM_CITIZEN_ARMS))
	jsondoc.set(&o, "sourcePresets", presets)
	notes := make(jsondoc.Array)
	for n in usecases.ARM_API_NOTES {
		append(&notes, n)
	}
	jsondoc.set(&o, "notes", notes)
	return jsondoc.to_string(o)
}

// ---- rows for people -------------------------------------------------------------------------

// The mapping as rows: per hand its arm joints, then each digit's joints,
// metacarpal and tip, in the mapping dialog's order.
arm_mapping_rows :: proc(rig: domain.Arm_Skeleton, mapping: domain.Hand_Mapping, allocator := context.allocator) -> [][]string {
	context.allocator = allocator
	rows := make([dynamic][]string)
	row :: proc(a, b: string) -> []string {
		out := make([]string, 2)
		out[0], out[1] = a, b
		return out
	}
	name :: proc(rig: domain.Arm_Skeleton, i: int) -> string {
		return i >= 0 ? rig.bones[i].name : "-"
	}
	for h in mapping.hands {
		side := domain.HAND_SIDE_NAMES[h.side]
		append(&rows, row(fmt.aprintf("%s wrist", side), name(rig, h.wrist)))
		append(&rows, row(fmt.aprintf("%s clavicle", side), name(rig, h.clavicle)))
		append(&rows, row(fmt.aprintf("%s upper arm", side), name(rig, h.upper_arm)))
		append(&rows, row(fmt.aprintf("%s forearm", side), name(rig, h.forearm)))
		for d in h.digits {
			label := d.role == .Extra ? fmt.aprintf("%s extra %s", side, d.extra_slot) : fmt.aprintf("%s %s", side, strings.to_lower(domain.DIGIT_ROLE_NAMES[d.role]))
			joints := make([dynamic]string, context.temp_allocator)
			if d.metacarpal >= 0 {
				append(&joints, fmt.tprintf("(%s)", rig.bones[d.metacarpal].name))
			}
			for b in d.segments {
				append(&joints, rig.bones[b].name)
			}
			if d.tip >= 0 {
				append(&joints, fmt.tprintf("[%s]", rig.bones[d.tip].name))
			}
			append(&rows, row(label, strings.join(joints[:], " > ")))
		}
		if len(h.helpers) > 0 {
			helpers := make([dynamic]string, context.temp_allocator)
			for b in h.helpers {
				append(&helpers, rig.bones[b].name)
			}
			append(&rows, row(fmt.aprintf("%s helpers", side), strings.join(helpers[:], ", ")))
		}
	}
	return rows[:]
}

// The row chip the library's dock shows for a source.
arm_review_text :: proc(mapping: domain.Hand_Mapping) -> string {
	return mapping.needs_review ? "Check its bones" : "Bones found"
}

arm_side_text :: proc(s: Maybe(domain.Hand_Side)) -> string {
	if v, ok := s.?; ok {
		return domain.HAND_SIDE_NAMES[v]
	}
	return "Unknown side"
}
