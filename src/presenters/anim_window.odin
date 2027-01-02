package presenters

import "core:fmt"
import "core:strings"

import "../domain"

// What the Animation check window says besides the findings themselves.

// A limit's name and the unit it is given in.
ANIM_LIMIT_NAMES := [domain.Anim_Kind][2]string {
	.Shake   = {"Trembling", "mm"},
	.Jolt    = {"Jolts", "mm"},
	.Flip    = {"Bones turned over", "deg"},
	.Slide   = {"Sliding feet", "mm"},
	.Float   = {"Feet above ground", "mm"},
	.Twist   = {"Twisting feet", "deg"},
	.Floor   = {"Under the floor", "mm"},
	.Through = {"Parts inside", "mm"},
	.Seam    = {"Loop's end", "mm"},
	.Join    = {"Joining clips", "mm"},
	.Balance = {"Out of balance", "weights"},
	.Fall    = {"Falling", "m/s2"},
}

// Many findings of one kind in a line: of one part by its name, else by how
// many parts there are.
anim_group_text :: proc(kind: domain.Anim_Kind, count: int, part: string, parts: int) -> string {
	switch {
	case parts == 1 && (kind == .Slide || kind == .Float || kind == .Twist):
		return fmt.tprintf("%d x foot %s %s", count, part, ANIM_KIND_NAMES[kind])
	case parts == 1 && kind == .Through:
		return fmt.tprintf("%d x %s", count, part)
	case parts == 1 && part != "":
		return fmt.tprintf("%d x %s %s", count, part, ANIM_KIND_NAMES[kind])
	case parts > 1 && (kind == .Slide || kind == .Float || kind == .Twist):
		return fmt.tprintf("%d x foot %s, %d feet", count, ANIM_KIND_NAMES[kind], parts)
	case parts > 1 && kind == .Through:
		return fmt.tprintf("%d x parts in each other", count)
	case parts > 1:
		return fmt.tprintf("%d x %s, %d parts", count, ANIM_KIND_NAMES[kind], parts)
	}
	return fmt.tprintf("%d x %s", count, ANIM_KIND_NAMES[kind])
}

// The command that checks what the window does.
anim_check_command :: proc(path: string, clips: []string) -> string {
	args := make([dynamic]string, context.temp_allocator)
	append(&args, "anim", "check", path == "" ? "MODEL" : path)
	append(&args, ..clips)
	return toolgun_command(..args[:])
}

// A finding under the head of its kind: how much first, then when and where.
anim_finding_short :: proc(f: domain.Anim_Finding, fps: f32) -> string {
	at := f.frame / max(fps, 1)
	switch f.kind {
	case .Shake, .Jolt, .Slide, .Float, .Floor, .Through:
		return fmt.tprintf("%s, %.2f s, %s", distance_text(f.value), at, f.part)
	case .Flip, .Twist:
		return fmt.tprintf("%.0f°, %.2f s, %s", f.value, at, f.part)
	case .Seam:
		switch {
		case f.part == "" && f.other == "loops":
			return "Loops in the model, not here"
		case f.part == "":
			return "Loops here, not in the model"
		}
		return fmt.tprintf("%s apart, %s", distance_text(f.value), f.part)
	case .Join:
		end := f.first == 0 ? "Begins" : "Ends"
		if f.part == "" {
			return f.other == "" ? fmt.tprintf("%s alone", end) : fmt.tprintf("%s with no %s", end, f.other)
		}
		return fmt.tprintf("%s %s from %s", end, distance_text(f.value), f.other)
	case .Balance:
		way := "Too hard a push"
		if f.tips.ahead != 0 || f.tips.left != 0 {
			way = f.tips.ahead > 0 ? "Falls forward" : "Falls back"
			if abs(f.tips.left) > abs(f.tips.ahead) {
				way = f.tips.left > 0 ? "Falls left" : "Falls right"
			}
		}
		return fmt.tprintf("%s, %.2f s", way, at)
	case .Fall:
		return fmt.tprintf("%.1f m/s² off, %.2f s", f.value, at)
	}
	return ""
}

// The same where no head says what it is.
anim_finding_line :: proc(f: domain.Anim_Finding, fps: f32) -> string {
	short := anim_finding_short(f, fps)
	switch f.kind {
	case .Shake:
		return fmt.tprint("Trembles", short)
	case .Jolt:
		return fmt.tprint("Jolts", short)
	case .Flip:
		return fmt.tprint("Turns over", short)
	case .Slide:
		return fmt.tprint("Slides", short)
	case .Float:
		return fmt.tprint("Floats", short)
	case .Twist:
		return fmt.tprint("Twists", short)
	case .Floor:
		return fmt.tprint("Under the floor", short)
	case .Seam:
		return f.part == "" ? short : fmt.tprint("Loop ends", short)
	case .Fall:
		return fmt.tprint("Falls wrong", short)
	case .Through, .Join, .Balance:
	}
	return short
}

// A finding in full, as a window says it: without what is for the command line.
anim_finding_said :: proc(f: domain.Anim_Finding, fps: f32) -> string {
	text := anim_finding_text(f, fps)
	#partial switch f.kind {
	case .Seam:
		if f.part == "" {
			text = f.other == "loops" ? "loops in the model, but you said it plays once" : "plays once in the model, but you said it loops"
		}
	case .Join:
		if f.severity == .Note {
			text = strings.trim_suffix(text, ": name the clip it joins, or free")
		}
	}
	if len(text) == 0 {
		return ""
	}
	return fmt.tprint(strings.to_upper(text[:1], context.temp_allocator), text[1:], sep = "")
}
