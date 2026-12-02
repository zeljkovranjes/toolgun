package main

import "core:fmt"
import "core:strconv"
import "core:strings"

import "../domain"
import clay "../vendor/clay"

// Step 6 in the retargeter's Options tab: when patch matching runs, which of
// the target's clips it rebuilds the motion from, and its numbers. The
// Target preview and Convert take them from app.retarget.options and
// patch_example_specs.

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
Patch_Ui :: struct {
	fields:  [Patch_Number]Field,
	// The values the fields were last filled with, to refill them when the
	// options change elsewhere (a reset).
	shown:   [Patch_Number]f64,
	filled:  bool,
	// The target's clips left out of the examples, by name, and the target
	// they belong to: every clip of the target by default.
	dropped: [dynamic]string,
	target:  string,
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
						label(c.name, t.text, SIZE_SMALL, .Mono)
					}
				}
			}
		}
	}
	patch_help("The target's own clips that patch matching takes its motion from; a walk on the target for a walk on the source.")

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

// The example clips for a job: nil for all of the target's own, else the
// ticked ones as TARGET:CLIP, in the job's memory.
patch_example_specs :: proc(job: ^Job) -> []string {
	target := rig_source(&app.retarget.rigs[.Target])
	if target == nil || len(patch_ui.dropped) == 0 {
		return nil
	}
	specs := make([dynamic]string, job_allocator(job))
	for c in target.clips {
		if !patch_dropped(c.name) {
			append(&specs, job_text(job, fmt.tprintf("%s:%s", target.path, c.name)))
		}
	}
	return specs[:]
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
