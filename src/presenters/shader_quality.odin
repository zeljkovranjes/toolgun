package presenters

import "core:fmt"
import "core:math"
import "core:path/filepath"
import "core:strings"

import sq "../domain/shaderq"
import "../usecases"

// The command that does what a request asks, for the GUI's command line.
shader_quality_command :: proc(request: usecases.Shader_Quality_Request, plan: Maybe(sq.Plan) = nil, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	parts := make([dynamic]string)
	append(&parts, "toolgun shader quality", quote_argument(request.path))
	if request.name != "" {
		append(&parts, "--name", request.name)
	}
	if m, ok := request.mode.?; ok {
		append(&parts, "--mode", sq.MODE_NAMES[m])
	}
	if f, ok := request.follow.?; ok {
		append(&parts, "--follow", sq.FOLLOWS[f].key)
	}
	if request.output != "" {
		append(&parts, "--to", quote_argument(request.output))
	}
	for set in request.sets {
		append(&parts, "--set", fmt.aprintf("%s=%d,%d,%d,%d", set.id, set.values[.Lowest], set.values[.Low], set.values[.Medium], set.values[.High]))
	}
	if request.project != "" {
		append(&parts, "--project", quote_argument(request.project))
	}
	if request.engine != "" {
		append(&parts, "--engine", quote_argument(request.engine))
	}
	if request.bench {
		append(&parts, "--bench")
	}
	if request.tune {
		append(&parts, "--tune")
	}
	if request.materials {
		append(&parts, "--materials")
	}
	if !request.write && !request.bench && !request.tune && !request.materials {
		append(&parts, "--dry-run")
	}
	return strings.join(parts[:], " ")
}

// An argument quoted for a shell when it holds a space or a quote.
@(private = "file")
quote_argument :: proc(s: string) -> string {
	if !strings.contains_any(s, " \t'\"$&;|()<>*?") {
		return s
	}
	escaped, _ := strings.replace_all(s, "'", "'\\''")
	return fmt.aprintf("'%s'", escaped)
}

// A part's line: what it is, where its count comes from, and where it is.
shader_part_detail :: proc(q: ^usecases.Shader_Quality, id: string) -> string {
	for p in q.analysis.parts {
		if p.id != id {
			continue
		}
		where_ := fmt.tprintf("%s:%d", filepath.base(p.file), p.line)
		switch p.kind {
		case .Feature:
			return fmt.tprintf("feature %s, %d texture reads when on, %s", p.combo, p.taps, where_)
		case .Helper:
			return fmt.tprintf("%d calls, cheaper twin %s, %s", len(p.calls), p.twin, where_)
		case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
			loops := len(p.loops) == 1 ? "1 loop" : fmt.tprintf("%d loops", len(p.loops))
			reads := p.taps == 1 ? "1 read" : fmt.tprintf("%d reads", p.taps)
			return fmt.tprintf("%s, %s, %s a pass, %s", sq.COUNT_SOURCE_NAMES[p.source], loops, reads, where_)
		}
	}
	return ""
}

// The CLI's report.
shader_quality_text :: proc(q: ^usecases.Shader_Quality, allocator := context.temp_allocator) -> string {
	context.allocator = allocator
	b := strings.builder_make()
	a := &q.analysis
	plan := q.plan
	follow := sq.FOLLOWS[plan.follow]
	fmt.sbprintf(&b, "%s: %s shader", filepath.base(q.path), sq.SHADER_KIND_NAMES[a.kind])
	if plan.follow == .Project {
		fmt.sbprintf(&b, ", tier set by the convar %s\n", sq.names_of(plan.name).convar)
	} else {
		fmt.sbprintf(&b, ", follows %s (%s)\n", follow.label, follow.convars)
		if follow.note != "" {
			fmt.sbprintf(&b, "%s\n", follow.note)
		}
	}
	if q.is_graph {
		fmt.sbprintf(&b, "Shader Graph: %s\n", q.graph_taps == 1 ? "1 texture read" : fmt.tprintf("%d texture reads", q.graph_taps))
		for c in q.graph_counts {
			fmt.sbprintf(&b, "  %s\n", sq.graph_count_text(c))
		}
		if len(q.program.units) == 0 {
			for n in q.notes {
				fmt.sbprintf(&b, "%s\n", n)
			}
			return strings.to_string(b)
		}
		fmt.sbprintf(&b, "Its code: %s\n", filepath.base(q.shader))
	}
	if a.entry != "" {
		fmt.sbprintf(&b, "%s\n", shader_total_text(a))
	}
	for e in a.existing {
		fmt.sbprintf(&b, "Already reads a quality value: %s.\n", e)
	}
	if len(plan.parts) == 0 {
		strings.write_string(&b, "\nNothing in it changes by tier: no sample loop, raymarch, blur kernel, octaves, parallax or optional feature with texture reads.\n")
	} else {
		width := len("Part")
		for p in plan.parts {
			width = max(width, len(p.id) + len(sq.PART_KIND_NAMES[p.kind]) + 3)
		}
		fmt.sbprintf(&b, "\n%s  %7s %7s %7s %7s\n", pad_right("Part", width), "lowest", "low", "medium", "high")
		for p in plan.parts {
			label := fmt.tprintf("%s (%s)", p.id, sq.PART_KIND_NAMES[p.kind])
			fmt.sbprintf(&b, "%s ", pad_right(label, width))
			for v in p.values {
				fmt.sbprintf(&b, " %7s", value_word(p.kind, v))
			}
			edited := p.values != p.suggested ? "  (edited; suggested " : ""
			if edited != "" {
				fmt.sbprintf(&b, "%s%s)", edited, sq.values_text(p.kind, p.suggested))
			}
			fmt.sbprintf(&b, "\n%s  %s\n", pad_right("", width), shader_part_detail(q, p.id))
		}
		if a.entry != "" {
			fmt.sbprintf(&b, "%s  %7d %7d %7d %7d\n", pad_right("Texture reads", width), q.costs[.Lowest].taps, q.costs[.Low].taps, q.costs[.Medium].taps, q.costs[.High].taps)
			fmt.sbprintf(&b, "%s  %7d %7d %7d %7d\n", pad_right("Loop passes", width), q.costs[.Lowest].iterations, q.costs[.Low].iterations, q.costs[.Medium].iterations, q.costs[.High].iterations)
		}
	}
	if len(a.others) > 0 {
		fmt.sbprintf(&b, "\nLeft as they are (%d):\n", len(a.others))
		for o in a.others {
			fmt.sbprintf(&b, "  %s\n", o)
		}
	}
	if q.has_bench {
		bench := &q.bench
		frames := 0
		for c in bench.cases {
			frames = max(frames, c.effect.n)
		}
		fmt.sbprintf(&b, "\nMeasured in s&box (%s, %dx%d, %d GPU frames a case):\n", bench.when_, bench.width, bench.height, frames)
		fmt.sbprintf(&b, "%s\n", bench_passes_text(bench))
		fmt.sbprintf(&b, "  %-10s %10s %8s %10s  %-34s %8s %9s %8s\n", "Tier", "shader ms", "sd", "frame ms", "saves against High", "SSIM", "PSNR dB", "changed")
		for &c in bench.cases {
			fmt.sbprintf(&b, "  %-10s %10.3f %8.3f %10.3f  %-34s %8s %9s %8s\n", c.name, sq.case_cost(bench, &c), c.effect.sd, c.frame.mean, saving_text(bench, &c), ssim_text(c), psnr_text(c), changed_text(c))
		}
		for line in bench_verdicts(bench) {
			fmt.sbprintf(&b, "%s\n", line)
		}
	} else if q.bench_folder != "" {
		fmt.sbprintf(&b, "\nNot measured yet: write the bench with --bench, then in s&box press Play and run Editor → toolgun → Measure %s tiers.\n", plan.shader)
	}
	if len(q.tuned) > 0 {
		strings.write_string(&b, "\nTuned from the bench:\n")
		for t in q.tuned {
			fmt.sbprintf(&b, "  %s\n", t)
		}
		strings.write_string(&b, "Run the bench again to measure the new values.\n")
	} else if q.has_bench && q.settled {
		strings.write_string(&b, "\nTuned: no tier moves. Each stays within its SSIM floor (medium 0.98, low 0.95, lowest 0.90), and a tier that saves nothing measurable stays as close to the one above as it can.\n")
	}
	if len(q.materials) > 0 {
		fmt.sbprintf(&b, "\n%s use %s:\n", plural(len(q.materials), "material", "materials"), filepath.base(q.shader))
		for m in q.materials {
			fmt.sbprintf(&b, "  %s\n", m)
		}
	}
	if len(q.written) > 0 {
		strings.write_string(&b, "\nWrote:\n")
		for w in q.written {
			fmt.sbprintf(&b, "  %s\n", w)
		}
	}
	for n in q.notes {
		fmt.sbprintf(&b, "%s\n", n)
	}
	for n in a.notes {
		fmt.sbprintf(&b, "%s\n", n)
	}
	return strings.to_string(b)
}

// What the entry point costs as written: only what it reaches, through the
// includes, on its dearest path.
shader_total_text :: proc(a: ^sq.Analysis, allocator := context.temp_allocator) -> string {
	return fmt.aprintf("As written, %s does %s and %s per %s on its dearest path: only code it calls, the dearer branch of each if, loops bounded at run time (lights, probe volumes) once.", a.entry, plural(a.taps, "texture read", "texture reads"), plural(a.iterations, "loop pass", "loop passes"), a.kind == .Compute ? "thread" : "pixel", allocator = allocator)
}

value_word :: proc(kind: sq.Part_Kind, v: int) -> string {
	switch kind {
	case .Feature:
		return v != 0 ? "on" : "off"
	case .Helper:
		return v != 0 ? "full" : "cheap"
	case .Samples, .Steps, .Octaves, .Blur_Kernel, .Parallax, .Iterations:
	}
	return fmt.tprintf("%d", v)
}

// Which passes the shader's cost is read from.
bench_passes_text :: proc(bench: ^sq.Bench) -> string {
	if bench.whole_frame {
		return "No pass's GPU time changed beyond the noise between High and the frame without the shader, so the times below are the whole frame's."
	}
	base := sq.bench_case(bench, -1) != nil ? "the frame without it" : "Lowest"
	return fmt.tprintf("The shader's passes (their GPU time changes between High and %s): %s.", base, strings.join(bench.passes[:], ", ", context.temp_allocator))
}

// What a tier saves against High, or that it saves nothing measurable.
saving_text :: proc(bench: ^sq.Bench, c: ^sq.Bench_Case) -> string {
	high := sq.bench_case(bench, 3)
	if c.tier < 0 || c.tier >= 3 || high == nil {
		return "-"
	}
	s := sq.saving(bench, high, c)
	if s.measurable {
		return fmt.tprintf("%.3f ms (%.0f%%, noise %.3f)", s.ms, 100 * s.ms / max(sq.case_cost(bench, high), 1e-9), s.noise)
	}
	return fmt.tprintf("none measurable (%+.3f, noise %.3f)", s.ms, s.noise)
}

// A line for each tier that is not measurably faster than High, and how far
// High drifted while measuring.
bench_verdicts :: proc(bench: ^sq.Bench, allocator := context.temp_allocator) -> []string {
	context.allocator = allocator
	lines := make([dynamic]string)
	high := sq.bench_case(bench, 3)
	if high == nil {
		return lines[:]
	}
	slow := make([dynamic]string)
	for &c in bench.cases {
		if c.tier >= 0 && c.tier < 3 && !sq.saving(bench, high, &c).measurable {
			append(&slow, c.name)
		}
	}
	if len(slow) > 0 {
		append(&lines, fmt.aprintf("Not measurably faster than High: %s. Their savings are within the noise, so they only cost picture quality here.", strings.join(slow[:], ", ")))
	}
	append(&lines, fmt.aprintf("High measured again at the end moved %.3f ms; a saving must beat that and the 95%% interval of the difference.", bench.drift))
	return lines[:]
}

ssim_text :: proc(c: sq.Bench_Case) -> string {
	if !c.diff.comparable {
		return "-"
	}
	return fmt.tprintf("%.4f", c.diff.ssim)
}

psnr_text :: proc(c: sq.Bench_Case) -> string {
	if !c.diff.comparable {
		return "-"
	}
	if math.is_inf(c.diff.psnr) {
		return "same"
	}
	return fmt.tprintf("%.1f", c.diff.psnr)
}

changed_text :: proc(c: sq.Bench_Case) -> string {
	if !c.diff.comparable {
		return "-"
	}
	return fmt.tprintf("%.1f%%", c.diff.changed * 100)
}

@(private = "file")
pad_right :: proc(s: string, width: int) -> string {
	if len(s) >= width {
		return s
	}
	return strings.concatenate({s, strings.repeat(" ", width - len(s), context.temp_allocator)}, context.temp_allocator)
}
