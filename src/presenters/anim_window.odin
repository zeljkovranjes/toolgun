package presenters

import "core:fmt"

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
