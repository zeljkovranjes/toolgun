// Walk: opens a model, makes it walk at a speed, and writes that as a clip in
// its VMDL or a file, or as NAME.walk with the component that makes the same
// steps in the game on the ground that is really there.
package usecases

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain"
import "../formats/dmx"
import "../formats/model"
import "../formats/vmdl"
import "../jsondoc"

WALK_COMPONENT :: #load("../../library/walk/ToolgunWalk.cs")
@(private = "file")
WALK_COMPONENT_FILE :: "Code/Toolgun/ToolgunWalk.cs"

WALK_FILE :: ".walk"

Walk_Form :: enum u8 {
	Clip,
	Live,
}

Walk_Request :: struct {
	settings:    domain.Walk_Settings,
	forms:       bit_set[Walk_Form],
	// A new .vmdl or a clip file; "" writes into the model.
	to:          string,
	name:        string,
	// Auto walks in place, and along a curve when it turns.
	root_motion: domain.Root_Motion,
	dry_run:     bool,
}

Walk_Result :: struct {
	legs:     int,
	gait:     domain.Walk_Gait,
	// Metres a second, and the fastest its legs go.
	speed:    f32,
	fastest:  f32,
	// Seconds, metres, and the share of a cycle each foot stands.
	cycle:    f32,
	stride:   f32,
	duty:     f32,
	ranges:   []domain.Walk_Range,
	// Metres in a unit of the ranges.
	meters:   f32,
	measure:  domain.Walk_Measure,
	// What the animation check says of the clip.
	found:    []domain.Anim_Finding,
	fps:      f32,
	files:    []Output_File,
	clip:     string,
	notes:    []string,
	written:  bool,
	seconds:  f64,
}

// Makes a model walk and writes what the request asks for.
walk_run :: proc(s: Services, path: string, request: Walk_Request, engine_path: string, allocator := context.allocator) -> (result: Walk_Result, error: string) {
	start := time.tick_now()
	created := make([dynamic]string, context.temp_allocator)
	result, error = walk_files(s, path, request, engine_path, &created, allocator)
	// Half a model would be in the way of the next run.
	if out := request.to; error != "" && strings.equal_fold(filepath.ext(out), ".vmdl") && !request.dry_run {
		walk_undo(s, s.files.absolute_path(out, context.temp_allocator), created[:])
	}
	result.seconds = time.duration_seconds(time.tick_since(start))
	return
}

@(private = "file")
walk_files :: proc(s: Services, path: string, request: Walk_Request, engine_path: string, created: ^[dynamic]string, allocator := context.allocator) -> (result: Walk_Result, error: string) {
	context.allocator = allocator
	source := s.files.absolute_path(path, allocator)
	out := request.to != "" ? s.files.absolute_path(request.to, allocator) : source
	is_model := strings.equal_fold(filepath.ext(out), ".vmdl")
	_, known := domain.convert_format_of(out)
	is_dmx := strings.equal_fold(filepath.ext(out), ".dmx")
	switch {
	case s.files.kind(source) != .File:
		return {}, fmt.aprintf("there is no file %s", source)
	case request.to == "" && !is_model:
		return {}, fmt.aprintf("%s is no s&box model: name the model to make of it, as toolgun walk \"%s\" --to \"%s.vmdl\", or a clip file", filepath.base(source), path, path[:len(path) - len(filepath.ext(path))])
	case !is_model && !known && !is_dmx:
		return {}, fmt.aprintf("%s: the file to write is a .vmdl, .fbx, .glb, .gltf, .bvh or .dmx", filepath.base(out))
	case !is_model && .Live in request.forms:
		return {}, "a live walk goes beside a .vmdl: name one with --to"
	case out != source && s.files.kind(out) != .Missing:
		return {}, fmt.aprintf("%s exists: choose a new name", out)
	}
	if is_model {
		if reason := retarget_write_problem(s, out, engine_path); reason != "" {
			return {}, reason
		}
	}
	session, open_error := anim_open(s, source, nil, "", engine_path)
	if open_error != "" {
		return {}, open_error
	}
	notes := make([dynamic]string)
	append(&notes, ..session.notes)
	maker: Walk_Maker
	if error = walk_make(session, request, &result, &maker); error != "" {
		return
	}
	files := make([dynamic]Output_File)

	// Another file's skeleton has other units and axes once it is a model: the
	// walk is made again on the model as written.
	made := is_model && out != source
	if made && request.dry_run {
		append(&files, Output_File{path = out, kind = .Model, note = "the new model"})
	} else if made {
		error = walk_new_model(s, session, source, out, engine_path, &files)
		for f in files {
			append(created, f.path)
		}
		if error != "" {
			return
		}
		contract := session.found ? session.contract : ""
		if session, open_error = anim_open(s, out, nil, contract, engine_path); open_error != "" {
			if strings.equal_fold(filepath.ext(source), ".vmdl") {
				return result, fmt.aprintf("%s. A copy of a model uses the files of the model it is of, so it has to be in the same project", open_error)
			}
			return result, open_error
		}
		if error = walk_make(session, request, &result, &maker); error != "" {
			return
		}
	}

	if .Clip in request.forms {
		switch {
		case !is_model:
			if !request.dry_run {
				error = walk_write_clip(s, session, maker, out, is_dmx, &notes)
				if error != "" {
					return
				}
			}
			append(&files, Output_File{path = out, kind = .Clip, note = request.name})
			result.clip = request.name
		case request.dry_run && made:
			result.clip = request.name
		case:
			parity: i32
			for origin in session.source.mesh_origins {
				if data, ok := s.files.read_file(origin.file, context.temp_allocator); ok && strings.equal_fold(filepath.ext(origin.file), ".dmx") {
					parity = dmx.forward_parity(data)
					break
				}
			}
			written, append_error := retarget_append(s, out, {
				file = out, clips = {{as_name = request.name}}, made = true, note = anim_made_note("walk"), dry_run = request.dry_run,
				maker = {data = &maker, make = walk_maker_make, finish = walk_maker_finish},
				no_backup = made, graph_of = made && session.source.kind == .VMDL ? source : "", forward_parity = max(parity, 0),
			}, engine_path, allocator)
			for f in written.files {
				if made && f.kind == .Model {
					continue
				}
				append(&files, f)
				if made {
					append(created, f.path)
				}
			}
			if append_error != "" {
				return result, append_error
			}
			append(&notes, ..written.notes)
			result.clip = written.clips[0].name
			if written.clips[0].replaced {
				append(&notes, fmt.aprintf("%s, which an earlier run made, is %s", result.clip, request.dry_run ? "to be replaced" : "replaced"))
			}
			if written.clips[0].renamed {
				append(&notes, fmt.aprintf("the model has a clip named %s already, which stays: this one is %s", request.name, result.clip))
			}
		}
	}

	if .Live in request.forms {
		file := strings.concatenate({out[:len(out) - len(filepath.ext(out))], WALK_FILE})
		append(&files, Output_File{path = file, kind = .Model, note = "for the Walk component"})
		if made && s.files.kind(file) == .Missing {
			append(created, file)
		}
		if !request.dry_run && !write_bytes(s, file, transmute([]byte)walk_text(session, maker, result)) {
			return result, fmt.aprintf("cannot write %s", file)
		}
		component := project_code_path(s, output_layout(out), WALK_COMPONENT_FILE)
		if component == "" {
			append(&notes, "the model is in no s&box project, so the Walk component is not added to one: write into a project's Assets folder")
		} else if now, ok := s.files.read_file(component, context.temp_allocator); !ok || string(now) != string(WALK_COMPONENT) {
			append(&files, Output_File{path = component, kind = .Model, note = "the Walk component"})
			if made && s.files.kind(component) == .Missing {
				append(created, component)
			}
			if !request.dry_run && !write_bytes(s, component, WALK_COMPONENT) {
				return result, fmt.aprintf("cannot write %s", component)
			}
		}
	}
	result.files, result.notes, result.written = files[:], notes[:], !request.dry_run
	return
}

@(private = "file")
Walk_Maker :: struct {
	body:     domain.Walk_Body,
	made:     domain.Walk_Clip,
	// On the model's own bones.
	clip:     domain.Clip,
	settings: domain.Walk_Settings,
	goes:     domain.Root_Motion,
}

// What is said of a model without legs: the limbs it has, each with its last
// bone, and how to say which of them it stands on.
@(private = "file")
walk_no_legs :: proc(session: Anim_Session) -> string {
	bones := session.source.skeleton.bones
	b := strings.builder_make()
	fmt.sbprintf(&b, "%s has no legs to walk on.", filepath.base(session.source.path))
	limbs, _ := body_limbs_said(session.source, session.mapping, session.said, context.temp_allocator)
	ends := make([dynamic]string, context.temp_allocator)
	for limb in limbs {
		if limb.kind == .Head {
			continue
		}
		end := bones[limb.chain[len(limb.chain) - 1]].name
		if len(ends) == 0 {
			strings.write_string(&b, " Its limbs, each with its last bone:")
		}
		fmt.sbprintf(&b, "\n  %s: %s", limb.name, end)
		append(&ends, fmt.tprintf("%q", end))
	}
	if len(ends) == 0 {
		fmt.sbprintf(&b, " If it has, name the bones it stands on under feet in %s: {{\"feet\": [\"BONE\", \"BONE\"]}}", filepath.base(session.contract))
	} else {
		fmt.sbprintf(&b, "\nKeep those it stands on in %s: {{\"feet\": [%s]}}", filepath.base(session.contract), strings.join(ends[:], ", ", context.temp_allocator))
	}
	return strings.to_string(b)
}

// Chooses gait and steps for the speed and makes the clip.
@(private = "file")
walk_make :: proc(session: Anim_Session, request: Walk_Request, result: ^Walk_Result, maker: ^Walk_Maker) -> (error: string) {
	on, join, apart := anim_joined(session)
	body, walks := domain.walk_body(on.body)
	if !walks {
		return walk_no_legs(session)
	}
	settings := request.settings
	if problem := domain.walk_gait_problem(body, settings.gait); problem != "" {
		return strings.clone(problem)
	}
	meters := session.body.meters
	legs := len(body.legs)
	result.legs, result.meters = legs, meters
	result.ranges = domain.walk_ranges(body, settings)
	if len(result.ranges) == 0 {
		return "its legs do not reach the ground in any gait: try a smaller --stride"
	}
	last := result.ranges[len(result.ranges) - 1]
	result.fastest = last.to * meters
	speed := settings.speed / meters
	if settings.speed <= 0 {
		// Within what the gait asked for does well.
		speed = min(domain.walk_own_speed(body), last.to * .8)
		if settings.gait == .Auto && body.rows <= 2 && legs > 1 {
			// At a walk, if it can.
			speed = min(speed, result.ranges[0].to * .75)
		}
		if settings.gait == .Alternate || settings.gait == .Gallop || settings.gait == .Pace {
			speed = last.to * .5
		}
	}
	if speed > last.to {
		name := domain.walk_gait_name(last.gait, legs)
		if settings.gait != .Auto {
			every := domain.walk_ranges(body, {step_height = settings.step_height, stride = settings.stride, bob = settings.bob, lean = settings.lean, turn = settings.turn})
			if end := every[len(every) - 1]; end.to >= speed {
				return fmt.aprintf("too fast to %s on these legs: %.2f m/s at most. A %s does it: leave --gait out", name, result.fastest, domain.walk_gait_name(end.gait, legs))
			}
		}
		return fmt.aprintf("too fast for these legs: %.2f m/s at most, in a %s", result.fastest, name)
	}
	gait := last.gait
	for range in result.ranges {
		if speed <= range.to {
			gait = range.gait
			break
		}
	}
	maker.goes = request.root_motion
	if maker.goes == .Auto {
		maker.goes = settings.turn != 0 ? .Extract : .In_Place
	}
	// Legs that run into the body or each other take shorter and quicker steps,
	// as far as that helps. A stride that was asked for stays.
	best := max(f32)
	tries := settings.stride == 1 ? 6 : 1
	for _ in 0 ..< tries {
		pace, fits := domain.walk_pace(body, gait, speed, settings)
		made: domain.Walk_Clip
		if fits {
			made, fits = domain.walk_clip(body, pace, settings, maker.goes != .In_Place, request.name)
		}
		if !fits || (best < max(f32) && made.pace.cycle > maker.made.pace.cycle * .99) {
			break
		}
		clip := apart ? domain.anim_unjoin(join, session.body.skeleton, made.clip) : made.clip
		found := domain.anim_check(session.body, domain.anim_take(session.body, clip, true, context.temp_allocator))
		deep: f32
		for f in found {
			if f.kind == .Through {
				deep = max(deep, f.value)
			}
		}
		if deep < best * .95 {
			best = deep
			maker.body, maker.made, maker.settings, maker.clip, result.found = body, made, settings, clip, found
		}
		if deep == 0 {
			break
		}
		settings.stride *= .88
	}
	if best == max(f32) {
		return fmt.aprintf("its legs do not reach at %.2f m/s: go slower, or try a smaller --stride", speed * meters)
	}
	made, pace := maker.made, maker.made.pace
	result.gait, result.speed = pace.gait, pace.speed * meters
	result.cycle, result.stride, result.duty = pace.cycle, pace.cycle * pace.speed * meters, pace.duty
	result.measure = domain.walk_measure(body, made)
	result.fps = made.clip.fps
	return ""
}

// The maker's clip on the model as retarget_append opened it, which is the one
// the walk was made on.
@(private = "file")
walk_maker_make :: proc(data: rawptr, s: Services, source: Retarget_Source, index: int, onto: Retarget_Source, allocator := context.allocator) -> (clip: domain.Clip, error: string) {
	return domain.clone_clip((^Walk_Maker)(data).clip, allocator), ""
}

@(private = "file")
walk_maker_finish :: proc(data: rawptr, k: int, clip: domain.Clip, onto: Retarget_Source, loops: Maybe(bool), allocator := context.allocator) -> (finished: Finished_Clip) {
	maker := (^Walk_Maker)(data)
	finished = {clip = clip, looping = true, steps = domain.walk_footsteps(maker.body, maker.made)}
	if maker.goes == .Extract {
		finished.extract = {bone = maker.body.body.skeleton.bones[domain.walk_root(maker.body)].name, tx = true, ty = true, rz = maker.made.pace.turn != 0}
	}
	return
}

// A new model: the VMDL copied, or the file exported with its own clips.
@(private = "file")
walk_new_model :: proc(s: Services, session: Anim_Session, source, out, engine_path: string, files: ^[dynamic]Output_File) -> (error: string) {
	if session.source.kind == .VMDL {
		text, ok := s.files.read_file(source, context.temp_allocator)
		if !ok || !write_bytes(s, out, text) {
			return fmt.aprintf("cannot copy %s to %s", source, out)
		}
		append(files, Output_File{path = out, kind = .Model, note = "a copy of the model"})
		return ""
	}
	export, export_error := retarget_export(s, source, out, {}, engine_path)
	append(files, ..export.files)
	return export_error
}

// Removes the files a run made for a new model (never one that was there), and the folders beside it that
// are empty then.
@(private = "file")
walk_undo :: proc(s: Services, out: string, created: []string) {
	for path in created {
		if s.files.kind(path) == .File {
			s.files.remove_all(path)
		}
	}
	beside := filepath.dir(out)
	for path in created {
		for folder := filepath.dir(path); len(folder) > len(beside) && strings.has_prefix(folder, beside); folder = filepath.dir(folder) {
			if inside, ok := s.files.list_directory(folder, context.temp_allocator); !ok || len(inside) > 0 {
				break
			}
			s.files.remove_all(folder)
		}
	}
}

// The clip alone, on its skeleton.
@(private = "file")
walk_write_clip :: proc(s: Services, session: Anim_Session, maker: Walk_Maker, out: string, is_dmx: bool, notes: ^[dynamic]string) -> (error: string) {
	if is_dmx {
		data := dmx.write_animation(session.source.skeleton, maker.clip, maker.clip.name, allocator = context.temp_allocator)
		return write_bytes(s, out, data) ? "" : fmt.aprintf("cannot write %s", out)
	}
	clips := [1]model.Clip{maker.clip}
	conversion := Conversion{source = session.source, clips = clips[:], textures_from = session.source.path}
	written: Conversion_Written
	written, error = convert_write(s, &conversion, {to = out, animation_only = true})
	if written.format == .BVH {
		append(notes, "a BVH has no bone axes: its bones are straight at rest, so it plays on its own skeleton and is retargeted onto the model")
	}
	return
}

// ---- NAME.walk

// How many speeds of a gait the file has: between two the component blends.
@(private = "file")
WALK_PACES :: 4

@(private = "file")
WALK_KEYS :: 33

// What the component walks by. Places are inches ahead, left and up of Origin,
// turns degrees.
@(private = "file")
walk_text :: proc(session: Anim_Session, maker: Walk_Maker, result: Walk_Result) -> string {
	context.allocator = context.temp_allocator
	w := maker.body
	source := session.source
	scale := w.body.meters / domain.INCH_METERS
	bones := w.body.skeleton.bones

	// The model as s&box compiles it: a Y-up file's axes swapped, and turned
	// and moved as its RenderMeshFile says.
	Frame :: struct {
		y_up: bool,
		turn: quaternion128,
		move: [3]f32,
	}
	frame := Frame{y_up = source.skeleton.up_axis == .Y, turn = 1}
	if len(source.mesh_origins) > 0 {
		r := source.mesh_origins[0].render
		if r.rotation != {} {
			frame.turn = domain.qangle_rotation(r.rotation)
		}
		frame.move = r.translation * (source.model_scale > 0 ? source.model_scale : 1)
	}
	engine_way :: proc(frame: Frame, v: [3]f32) -> [3]f32 {
		return model.rotate(frame.turn, frame.y_up ? [3]f32{v.z, v.x, v.y} : v)
	}
	number :: proc(v: f32) -> jsondoc.Value {
		return jsondoc.Number(fmt.tprintf("%.5g", abs(v) < 1e-6 ? 0 : v))
	}
	vector :: proc(v: [3]f32) -> jsondoc.Value {
		clean :: proc(v: f32) -> f32 {
			return abs(v) < 1e-6 ? 0 : v
		}
		return fmt.tprintf("%.5g,%.5g,%.5g", clean(v.x), clean(v.y), clean(v.z))
	}
	name :: proc(bones: []domain.Bone, i: int) -> string {
		return i < 0 ? "" : vmdl.bone_name(bones[i].name)
	}
	wave :: proc(wave: domain.Walk_Wave, scale: f32) -> jsondoc.Array {
		list: jsondoc.Array
		for pair in wave {
			append(&list, vector(pair[0] * scale), vector(pair[1] * scale))
		}
		return list
	}

	doc: jsondoc.Object
	jsondoc.set(&doc, "Speed", number(maker.made.pace.speed * scale))
	jsondoc.set(&doc, "Height", number(w.height * scale))
	jsondoc.set(&doc, "Origin", vector(engine_way(frame, w.axes.z * w.body.ground) * scale + frame.move))
	jsondoc.set(&doc, "Ahead", vector(engine_way(frame, w.axes.x)))
	jsondoc.set(&doc, "Center", vector(w.center * scale))
	jsondoc.set(&doc, "Bank", number((len(w.legs) > 2 ? .35 : .7) * maker.settings.lean))
	neck: jsondoc.Array
	for p in w.neck {
		append(&neck, vector(p * scale))
	}
	jsondoc.set(&doc, "Neck", neck)
	jsondoc.set(&doc, "Back", w.back)
	jsondoc.set(&doc, "Hangs", w.hangs)
	jsondoc.set(&doc, "Hips", name(bones, w.hips))

	trunk: jsondoc.Array
	for t in w.trunk {
		o: jsondoc.Object
		jsondoc.set(&o, "Bone", name(bones, t.bone))
		jsondoc.set(&o, "Along", number(t.along))
		jsondoc.set(&o, "Steady", number(t.steady))
		append(&trunk, o)
	}
	jsondoc.set(&doc, "Trunk", trunk)
	arms: jsondoc.Array
	for a in w.arms {
		o: jsondoc.Object
		jsondoc.set(&o, "Upper", name(bones, a.upper))
		jsondoc.set(&o, "Lower", name(bones, a.lower))
		jsondoc.set(&o, "Left", a.left)
		append(&arms, o)
	}
	jsondoc.set(&doc, "Arms", arms)
	tails: jsondoc.Array
	for tail in w.tails {
		o: jsondoc.Object
		list: jsondoc.Array
		for b in tail {
			append(&list, name(bones, b))
		}
		jsondoc.set(&o, "Bones", list)
		append(&tails, o)
	}
	jsondoc.set(&doc, "Tails", tails)

	// The pose it walks from, where that is not the model's own.
	stand: jsondoc.Array
	rest := make([]domain.Transform, len(bones))
	model.rest_world(w.body.skeleton, rest)
	for bone, i in bones {
		if domain.rotation_degrees(w.base[i].rotation, bone.rest.rotation) < .01 {
			continue
		}
		q := linalg.normalize(w.world[i].rotation * conj(rest[i].rotation))
		v := engine_way(frame, {imag(q), jmag(q), kmag(q)})
		o: jsondoc.Object
		jsondoc.set(&o, "Bone", name(bones, i))
		jsondoc.set(&o, "Turn", fmt.tprintf("%.6g,%.6g,%.6g,%.6g", v.x, v.y, v.z, real(q)))
		append(&stand, o)
	}
	jsondoc.set(&doc, "Stand", stand)

	legs: jsondoc.Array
	for leg in w.legs {
		foot := w.body.feet[leg.foot]
		o: jsondoc.Object
		jsondoc.set(&o, "Name", foot.slot)
		chain: jsondoc.Array
		for b in leg.chain {
			append(&chain, name(bones, b))
		}
		jsondoc.set(&o, "Bones", chain)
		jsondoc.set(&o, "Toe", name(bones, leg.toe))
		jsondoc.set(&o, "Left", leg.left)
		jsondoc.set(&o, "Front", leg.front)
		jsondoc.set(&o, "Roll", number(leg.roll))
		jsondoc.set(&o, "Push", number(leg.push * math.DEG_PER_RAD))
		jsondoc.set(&o, "Strike", number(leg.strike * math.DEG_PER_RAD))
		jsondoc.set(&o, "Length", number(leg.length * scale))
		jsondoc.set(&o, "Home", vector(leg.home * scale))
		jsondoc.set(&o, "Heel", vector(leg.heel * scale))
		jsondoc.set(&o, "Ball", vector(leg.ball * scale))
		jsondoc.set(&o, "Held", vector(leg.held * scale))
		pole := leg.pole
		jsondoc.set(&o, "Pole", vector({linalg.dot(pole, w.axes.x), linalg.dot(pole, w.axes.y), linalg.dot(pole, w.axes.z)}))
		append(&legs, o)
	}
	jsondoc.set(&doc, "Legs", legs)

	// The way of a foot through the air and how it is tipped, in even steps.
	keys: [8]jsondoc.Array
	for i in 0 ..< WALK_KEYS {
		at := f32(i) / (WALK_KEYS - 1)
		along, high := domain.walk_arc(at)
		push, strike, _, _ := domain.walk_tips(at, true)
		air_push, air_strike, air_hang, air_flat := domain.walk_tips(at, false)
		for v, k in ([8]f32{along, high, push, strike, air_push, air_strike, air_hang, air_flat}) {
			append(&keys[k], number(v))
		}
	}
	for name, k in ([8]string{"Along", "High", "StandPush", "StandStrike", "AirPush", "AirStrike", "AirHang", "AirFlat"}) {
		jsondoc.set(&doc, name, keys[k])
	}

	// The same walk at speeds from a crawl to its fastest, straight on: the
	// component turns by what the object does.
	settings := maker.settings
	settings.turn = 0
	paces: jsondoc.Array
	for range in result.ranges {
		for k in 0 ..< WALK_PACES {
			from := max(range.from, .12 * result.ranges[0].to)
			speed := linalg.lerp(from, range.to, f32(k) / (WALK_PACES - 1))
			p, fits := domain.walk_pace(w, range.gait, speed, settings)
			if !fits {
				continue
			}
			o: jsondoc.Object
			jsondoc.set(&o, "Gait", domain.walk_gait_name(p.gait, len(w.legs)))
			jsondoc.set(&o, "Speed", number(p.speed * scale))
			jsondoc.set(&o, "Cycle", number(p.cycle))
			jsondoc.set(&o, "Duty", number(p.duty))
			offsets: jsondoc.Array
			for v in p.offsets {
				append(&offsets, number(v))
			}
			jsondoc.set(&o, "Offsets", offsets)
			jsondoc.set(&o, "Lift", number(p.lift * scale))
			DEG :: math.DEG_PER_RAD
			jsondoc.set(&o, "Strike", number(p.strike * DEG))
			jsondoc.set(&o, "Push", number(p.push * DEG))
			jsondoc.set(&o, "Hang", number(p.hang * DEG))
			jsondoc.set(&o, "Crouch", number(p.crouch * scale))
			jsondoc.set(&o, "Lean", number(p.lean * DEG))
			jsondoc.set(&o, "Swing", number(p.swing * DEG))
			jsondoc.set(&o, "Elbow", number(p.elbow * DEG))
			jsondoc.set(&o, "Tail", number(p.tail * DEG))
			jsondoc.set(&o, "Shift", vector(p.shift * scale))
			jsondoc.set(&o, "Move", wave(p.move, scale))
			jsondoc.set(&o, "HipTurn", wave(p.hips, DEG))
			jsondoc.set(&o, "ChestTurn", wave(p.chest, DEG))
			append(&paces, o)
		}
	}
	jsondoc.set(&doc, "Paces", paces)
	jsondoc.set(&doc, "__references", jsondoc.Array{})
	jsondoc.set(&doc, "__version", jsondoc.Number("0"))
	return jsondoc.to_string(doc)
}
