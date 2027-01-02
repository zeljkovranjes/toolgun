package tests

import "core:fmt"
import "core:testing"
import "core:time"

import "../src/domain"

@(private = "file")
find :: proc(x: ^domain.Suggest_Index, query: string) -> (names: []string, closest: string) {
	s := domain.suggest_start(domain.suggest_plain(query, context.temp_allocator))
	for !domain.suggest_step(x, &s, 7) {}
	out := make([]string, s.count, context.temp_allocator)
	for m, i in s.best[:s.count] {
		out[i] = x.names[m.index]
	}
	return out, s.closest < 0 ? "" : x.names[s.closest]
}

@(test)
suggest_order :: proc(t: ^testing.T) {
	names := []string{"models/wolf/wolf_run.vmdl", "models/props/crate_wood.vmdl", "models/crate.vmdl", "models/big_crate.vmdl", "sounds/crackle_tape.vmdl", "crates/table.vmdl"}
	x := domain.suggest_index(names, context.temp_allocator)
	got, _ := find(&x, "crate")
	testing.expect_value(t, len(got), 5)
	testing.expect_value(t, got[0], "models/crate.vmdl")
	testing.expect_value(t, got[1], "models/props/crate_wood.vmdl")
	testing.expect_value(t, got[2], "models/big_crate.vmdl")
	// The letters alone are the weakest.
	testing.expect_value(t, got[4], "sounds/crackle_tape.vmdl")
	// Words in any order, capitals and back slashes as they come.
	got, _ = find(&x, "WOOD crate")
	testing.expect_value(t, got[0], "models/props/crate_wood.vmdl")
	got, _ = find(&x, "Models\\Wolf")
	testing.expect_value(t, got[0], "models/wolf/wolf_run.vmdl")
	testing.expect(t, domain.suggest_has(&x, "MODELS\\crate.vmdl"))
	testing.expect(t, !domain.suggest_has(&x, "models/crat.vmdl"))
}

@(test)
suggest_slips :: proc(t: ^testing.T) {
	names := []string{"spine_0", "upper_arm_left", "hand_left", "hand_right", "models/michelle.vmdl", "metal.sheet"}
	x := domain.suggest_index(names, context.temp_allocator)
	cases := [?][2]string{{"hnad_left", "hand_left"}, {"hand_rihgt", "hand_right"}, {"mihcelle", "models/michelle.vmdl"}, {"uper_arm_lefft", "upper_arm_left"}, {"spime_0", "spine_0"}, {"zebra", ""}, {"qq", ""}}
	for c in cases {
		_, closest := find(&x, c[0])
		testing.expectf(t, closest == c[1], "%s: meant %q, got %q", c[0], c[1], closest)
	}
	// What matches needs no guess.
	got, closest := find(&x, "left")
	testing.expect_value(t, len(got), 2)
	testing.expect_value(t, closest, "")
}

@(test)
suggest_nothing_to_find :: proc(t: ^testing.T) {
	x := domain.suggest_index(nil, context.temp_allocator)
	got, closest := find(&x, "crate")
	testing.expect_value(t, len(got), 0)
	testing.expect_value(t, closest, "")
	testing.expect(t, !domain.suggest_has(&x, ""))
}

@(test)
suggest_many :: proc(t: ^testing.T) {
	// As many files as a big project has; a step stays well under a frame.
	names := make([]string, 60_000, context.temp_allocator)
	for &n, i in names {
		n = fmt.tprintf("models/props/set_%d/part_%d_wood.vmdl", i / 100, i)
	}
	x := domain.suggest_index(names, context.temp_allocator)
	s := domain.suggest_start("part_41234")
	worst: time.Duration
	for over := false; !over; {
		from := time.tick_now()
		over = domain.suggest_step(&x, &s, 8_000)
		worst = max(worst, time.tick_since(from))
	}
	testing.expect_value(t, x.names[s.best[0].index], "models/props/set_412/part_41234_wood.vmdl")
	testing.expectf(t, worst < 50 * time.Millisecond, "a step took %v", worst)
	s = domain.suggest_start("part_4i234_wood")
	for !domain.suggest_step(&x, &s, 8_000) {}
	testing.expect(t, s.closest >= 0)
}
