package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Step 6 in the retargeter's Options tab: when patch matching runs, which of
// the target's clips it rebuilds the motion from, the bone pairs that drive
// it, and its numbers. The Target preview and Convert take them from
// app.retarget.options and patch_choice.

Patch_Number :: enum {
	Frames,
	Stride,
	Iterations,
	Mapped,
	Unmapped,
	Noise,
	Seed,
	Velocity,
	Turn,
	Loop,
}

@(private = "file")
Patch_Field :: struct {
	label:    string,
	help:     string,
	low:      f64,
	high:     f64,
	integral: bool,
}

@(private = "file")
PATCH_FIELDS := [Patch_Number]Patch_Field {
	.Frames     = {"Window", "Frames in each sliding window matched against the examples.", 1, 240, true},
	.Stride     = {"Window step", "Frames between the starts of consecutive windows.", 1, 60, true},
	.Iterations = {"Rounds", "Times the whole clip is rebuilt, each from the last.", 1, 20, true},
	.Mapped     = {"Mapped weight", "Share of a window's distance from the dimensions bone pairs drive.", 0, 1, false},
	.Unmapped   = {"Unmapped weight", "Share from the dimensions no pair drives (filled with noise at first).", 0, 1, false},
	.Noise      = {"Noise", "Spread of the starting noise, as a multiple of each dimension's spread over the examples.", 0, 10, false},
	.Seed       = {"Seed", "The same seed gives the same clip.", 0, 1e9, true},
	.Velocity   = {"Velocity weight", "How much the hips' velocity (body heights per second) counts against the rotations.", 0, 10, false},
	.Turn       = {"Turn weight", "How much the hips' turn rate (radians per second) counts.", 0, 10, false},
	.Loop       = {"Loop tolerance", "A clip whose last pose is within this many average frame steps of its first loops round.", 0, 20, false},
}

@(private = "file")
Pair_Step :: enum {
	None,
	// Adding a pair: its source bone is picked first, then its target bone.
	Source,
	Target,
}

@(private = "file")
Patch_Ui :: struct {
	fields:   [Patch_Number]Field,
	// The values the fields were last filled with, to refill them when the
	// options change elsewhere (a reset).
	shown:    [Patch_Number]f64,
	filled:   bool,
	// The target's clips left out of the examples, by name, and the target
	// they belong to: every clip of the target by default.
	dropped:  [dynamic]string,
	target:   string,
	// Bone pairs the user picked and target bones taken out of the found
	// pairs, by name, for the source and target files in rigs.
	pairs:    [dynamic]usecases.Bone_Pair_Name,
	unpaired: [dynamic]string,
	rigs:     [Retarget_Side]string,
	// A pair being added: the step, the source bone picked, the list's filter.
	step:     Pair_Step,
	pending:  string,
	filter:   Field,
}

@(private = "file")
patch_ui: Patch_Ui

// Step 6's options, live: each change remakes the Target preview.
patch_options :: proc() {
	t := ui.theme
	s := &app.retarget
	p := &s.options.patch_match

	if row() {
		patch_label("Runs")
		mode := s.options.patch ? 1 : 0
		if segmented("retarget-patch-mode", {"Bodies differ", "Always"}, &mode) {
			s.options.patch = mode == 1
			if s.options.patch {
				s.options.passes += {.Patch_Match}
			}
			options_changed()
		}
	}
	patch_help("Patch matching rebuilds the motion from clips of the target itself, in place of steps 3-4. It runs when the source's limbs do not match the target's (a humanoid onto a dog), or always.")

	target := rig_source(&s.rigs[.Target])
	if target != nil && target.path != patch_ui.target {
		clear(&patch_ui.dropped)
		patch_ui.target = strings.clone(target.path, ui.ctx.allocator)
	}
	if row() {
		patch_label("Example clips")
		switch {
		case target == nil:
			label("Choose a target", t.text_muted, SIZE_SMALL)
		case len(target.clips) == 0:
			label("The target has no clips", t.text_muted, SIZE_SMALL)
		case:
			if clay.UI()({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_1)}}) {
				for c, i in target.clips {
					if row() {
						on := !patch_dropped(c.name)
						if checkbox("retarget-patch-example", &on, index = u32(i)) {
							patch_drop(c.name, !on)
							options_changed()
						}
						// Clip names have no spaces to wrap at: cut to the column.
						label(elide(c.name, .Mono, pxu(SIZE_SMALL), px(180)), t.text, SIZE_SMALL, .Mono, .None)
					}
				}
			}
		}
	}
	patch_help("The target's own clips that patch matching takes its motion from; a walk on the target for a walk on the source.")
	pairs_section()

	for n in Patch_Number {
		value := patch_value(p, n)
		if !patch_ui.filled || value != patch_ui.shown[n] {
			text := PATCH_FIELDS[n].integral ? fmt.tprintf("%d", u64(value)) : fmt.tprintf("%g", f32(value))
			field_set(&patch_ui.fields[n], text)
			patch_ui.shown[n] = value
		}
	}
	patch_ui.filled = true
	for n in Patch_Number {
		spec := PATCH_FIELDS[n]
		if row() {
			patch_label(spec.label)
			f := &patch_ui.fields[n]
			parsed, ok := strconv.parse_f64(strings.trim_space(field_text(f)))
			valid := ok && parsed >= spec.low && parsed <= spec.high && (!spec.integral || parsed == f64(i64(parsed)))
			if clay.UI()({layout = {sizing = {fixed(120), fit()}}}) {
				if field(fmt.tprintf("retarget-patch-%d", int(n)), f, "", invalid = !valid) && valid {
					patch_set(p, n, parsed)
					patch_ui.shown[n] = patch_value(p, n)
					options_changed()
				}
			}
		}
		patch_help(spec.help)
	}
	if row() {
		patch_label("Measured from")
		reference := int(p.reference)
		if segmented("retarget-patch-reference", {"Mean pose", "Rest pose"}, &reference) {
			p.reference = domain.Patch_Reference(reference)
			options_changed()
		}
	}
	patch_help("Bone pairs carry how far each source bone turns from its mean pose over the clip (robust to different rest poses), or from its rest.")
}

// What the user chose for patch matching, in the job's memory: the ticked
// example clips as TARGET:CLIP (none for all of the target's own), the
// picked bone pairs and the unpaired target bones.
patch_choice :: proc(job: ^Job) -> (choice: usecases.Patch_Choice) {
	allocator := job_allocator(job)
	if target := rig_source(&app.retarget.rigs[.Target]); target != nil && len(patch_ui.dropped) > 0 {
		specs := make([dynamic]string, allocator)
		for c in target.clips {
			if !patch_dropped(c.name) {
				append(&specs, job_text(job, fmt.tprintf("%s:%s", target.path, c.name)))
			}
		}
		choice.examples = specs[:]
	}
	choice.pairs = make([]usecases.Bone_Pair_Name, len(patch_ui.pairs), allocator)
	for p, i in patch_ui.pairs {
		choice.pairs[i] = {job_text(job, p.source), job_text(job, p.target)}
	}
	choice.unpaired = make([]string, len(patch_ui.unpaired), allocator)
	for name, i in patch_ui.unpaired {
		choice.unpaired[i] = job_text(job, name)
	}
	return
}

// While a pair is being added in the Options tab, a click on a bone in the
// preview of the side being picked picks it; true when it did.
patch_preview_click :: proc(side: Retarget_Side, bone: int) -> bool {
	s := &app.retarget
	if patch_ui.step == .None || s.tab != .Options || side != picking_side() {
		return false
	}
	source := rig_source(&s.rigs[side])
	if source == nil || bone < 0 || bone >= len(source.skeleton.bones) {
		return false
	}
	pair_pick(source.skeleton.bones[bone].name)
	return true
}

// What the preview says while a pair is being added; "" otherwise.
patch_preview_hint :: proc() -> string {
	if patch_ui.step == .None || app.retarget.tab != .Options {
		return ""
	}
	if patch_ui.step == .Source {
		return "Click the source bone of the new pair"
	}
	return fmt.tprintf("Click the target bone %s drives", patch_ui.pending)
}

// The bone pairs: those the user picked and those found from the mapping and
// body profiles, each with Remove, then Add a pair.
@(private = "file")
pairs_section :: proc() {
	t := ui.theme
	s := &app.retarget
	from, onto := rig_source(&s.rigs[.Source]), rig_source(&s.rigs[.Target])
	// Pairs name the bones of the files they were picked on.
	for side in Retarget_Side {
		source := side == .Source ? from : onto
		path := source != nil ? source.path : ""
		if path != patch_ui.rigs[side] {
			clear(&patch_ui.pairs)
			clear(&patch_ui.unpaired)
			patch_ui.step = .None
			patch_ui.rigs[side] = strings.clone(path, ui.ctx.allocator)
		}
	}
	if row() {
		patch_label("Bone pairs")
		if from == nil || onto == nil {
			label("Choose a source and a target", t.text_muted, SIZE_SMALL)
		}
	}
	if from == nil || onto == nil {
		return
	}
	source_rig, target_rig := &s.rigs[.Source], &s.rigs[.Target]
	found := domain.patch_correspondences(from.skeleton, source_rig.profile, source_rig.mapping, onto.skeleton, target_rig.profile, target_rig.mapping, context.temp_allocator)
	resolved := resolved_options(from.skeleton, onto.skeleton)
	rows := presenters.patch_pair_rows(from.skeleton, source_rig.profile, onto.skeleton, target_rig.profile, found, resolved, context.temp_allocator)
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(158)}, layoutDirection = .TopToBottom, childGap = pxu(SPACE_1)}}) {
		for r, i in rows {
			if row() {
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
					label(elide(r.text, .Mono, pxu(SIZE_SMALL), px(160)), r.picked ? t.text : t.text_muted, SIZE_SMALL, .Mono, .None)
				}
				if link("retarget-patch-unpair", "Remove", index = u32(i), size = SIZE_SMALL) {
					if r.picked {
						ordered_remove(&patch_ui.pairs, r.index)
					} else {
						for b in r.targets {
							append(&patch_ui.unpaired, strings.clone(onto.skeleton.bones[b].name, ui.ctx.allocator))
						}
					}
					options_changed()
				}
			}
		}
		if len(rows) == 0 {
			label("No pairs: nothing on the source drives the target.", t.text_muted, SIZE_SMALL)
		}
		if len(patch_ui.unpaired) > 0 {
			if row() {
				label(fmt.tprintf("%d found bones left unpaired", len(patch_ui.unpaired)), t.text_muted, SIZE_SMALL)
				if link("retarget-patch-restore", "Restore", size = SIZE_SMALL) {
					clear(&patch_ui.unpaired)
					options_changed()
				}
			}
		}
		switch patch_ui.step {
		case .None:
			if button("retarget-patch-add", "Add a pair") {
				patch_ui.step = .Source
				s.side, s.selected_role, s.picker_role = .Source, -1, -1
				field_set(&patch_ui.filter, "")
			}
		case .Source, .Target:
			pair_picker(patch_ui.step == .Source ? from.skeleton : onto.skeleton)
		}
	}
	patch_help("Each pair carries a source bone's motion onto a target bone; the rest of the target follows its own clips. Pairs are found from the mapping and body profiles; remove those that fight the target's gait, or add your own (a source arm onto a front leg).")
}

// The list a pair's bone is picked from while it is being added, besides a
// click in the preview.
@(private = "file")
pair_picker :: proc(skeleton: domain.Skeleton) {
	t := ui.theme
	if row() {
		label(patch_ui.step == .Source ? "Source bone: click it in the Source preview or pick it here" : fmt.tprintf("%s → target bone: click it in the Target preview or pick it here", patch_ui.pending), t.text, SIZE_SMALL)
	}
	if row() {
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {
			_ = field("retarget-patch-filter", &patch_ui.filter, "Filter bones")
		}
		if link("retarget-patch-cancel", "Cancel", size = SIZE_SMALL) {
			patch_ui.step = .None
		}
	}
	filter := strings.to_lower(strings.trim_space(field_text(&patch_ui.filter)), context.temp_allocator)
	if clay.UI(clay.ID("retarget-patch-bones"))({
		layout = {sizing = {grow(), clay.SizingFit({max = px(200)})}, layoutDirection = .TopToBottom},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
		border = {color = t.border, width = clay.BorderOutside(1)},
		cornerRadius = clay.CornerRadiusAll(px(CORNER)),
	}) {
		for bone, i in skeleton.bones {
			if filter != "" && !strings.contains(strings.to_lower(bone.name, context.temp_allocator), filter) {
				continue
			}
			id := clay.ID("retarget-patch-bone", u32(i))
			if clicked(id) {
				pair_pick(bone.name)
			}
			decl := list_row(id, false)
			decl.layout.padding = pad(SPACE_2, 2)
			if clay.UI(id)(decl) {
				label(elide(bone.name, .Mono, pxu(SIZE_SMALL), px(300)), t.text, SIZE_SMALL, .Mono, .None)
			}
		}
	}
}

// The side whose bone is picked next while a pair is being added.
@(private = "file")
picking_side :: proc() -> Retarget_Side {
	return patch_ui.step == .Source ? .Source : .Target
}

// Takes a picked bone: the new pair's source, then its target, which ends
// the pair (replacing a picked pair onto the same target bone).
@(private = "file")
pair_pick :: proc(name: string) {
	switch patch_ui.step {
	case .None:
	case .Source:
		patch_ui.pending = strings.clone(name, ui.ctx.allocator)
		patch_ui.step = .Target
		app.retarget.side = .Target
		field_set(&patch_ui.filter, "")
	case .Target:
		for p, i in patch_ui.pairs {
			if p.target == name {
				ordered_remove(&patch_ui.pairs, i)
				break
			}
		}
		append(&patch_ui.pairs, usecases.Bone_Pair_Name{patch_ui.pending, strings.clone(name, ui.ctx.allocator)})
		patch_ui.step = .None
		options_changed()
	}
	ui.again = true
}

// The patch options with the user's pairs and unpaired bones as indices into
// the rigs shown, for listing what patch matching will use.
@(private = "file")
resolved_options :: proc(source, target: domain.Skeleton) -> (options: domain.Patch_Options) {
	options = app.retarget.options.patch_match
	pairs := make([dynamic]domain.Bone_Pair, context.temp_allocator)
	for p in patch_ui.pairs {
		s, t := domain.find_bone(source, p.source), domain.find_bone(target, p.target)
		if s >= 0 && t >= 0 {
			append(&pairs, domain.Bone_Pair{s, t})
		}
	}
	unpaired := make([dynamic]int, context.temp_allocator)
	for name in patch_ui.unpaired {
		if b := domain.find_bone(target, name); b >= 0 {
			append(&unpaired, b)
		}
	}
	options.pairs, options.unpaired = pairs[:], unpaired[:]
	return
}

@(private = "file")
patch_dropped :: proc(name: string) -> bool {
	for d in patch_ui.dropped {
		if d == name {
			return true
		}
	}
	return false
}

@(private = "file")
patch_drop :: proc(name: string, drop: bool) {
	for d, i in patch_ui.dropped {
		if d == name {
			if !drop {
				ordered_remove(&patch_ui.dropped, i)
			}
			return
		}
	}
	if drop {
		append(&patch_ui.dropped, strings.clone(name, ui.ctx.allocator))
	}
}

@(private = "file")
patch_value :: proc(p: ^domain.Patch_Options, n: Patch_Number) -> f64 {
	switch n {
	case .Frames:
		return f64(p.patch_frames)
	case .Stride:
		return f64(p.stride)
	case .Iterations:
		return f64(p.iterations)
	case .Mapped:
		return f64(p.mapped_weight)
	case .Unmapped:
		return f64(p.unmapped_weight)
	case .Noise:
		return f64(p.noise_scale)
	case .Seed:
		return f64(p.seed)
	case .Velocity:
		return f64(p.velocity_scale)
	case .Turn:
		return f64(p.turn_scale)
	case .Loop:
		return f64(p.loop_tolerance)
	}
	return 0
}

@(private = "file")
patch_set :: proc(p: ^domain.Patch_Options, n: Patch_Number, x: f64) {
	switch n {
	case .Frames:
		p.patch_frames = int(x)
	case .Stride:
		p.stride = int(x)
	case .Iterations:
		p.iterations = int(x)
	case .Mapped:
		p.mapped_weight = f32(x)
	case .Unmapped:
		p.unmapped_weight = f32(x)
	case .Noise:
		p.noise_scale = f32(x)
	case .Seed:
		p.seed = u64(x)
	case .Velocity:
		p.velocity_scale = f32(x)
	case .Turn:
		p.turn_scale = f32(x)
	case .Loop:
		p.loop_tolerance = f32(x)
	}
}

@(private = "file")
patch_label :: proc(text: string) {
	if clay.UI()({layout = {sizing = {fixed(150), fit()}}}) {
		label(text, ui.theme.text, SIZE_SMALL, wrap = .None)
	}
}

@(private = "file")
patch_help :: proc(help: string) {
	if clay.UI()({layout = {sizing = {grow(), fit()}, padding = {left = pxu(158)}}}) {
		label(help, ui.theme.text_muted, SIZE_SMALL)
	}
}
