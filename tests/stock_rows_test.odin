package tests

import "core:strings"
import "core:testing"

import "../src/domain"

@(private = "file")
NAMES := [?]string {
	"walk_forward", "walk_forward_left", "walk_left", "walk_backward_left", "walk_backward", "walk_backward_right", "walk_right", "walk_forward_right",
	"Run_N", "Run_NE", "idlepose_default", "idlepose_01_l", "idlepose_02", "jump_standing", "crouch_idle", "crouch_forward", "crouch_left",
	"climb_up", "climb_down", "swim_idle", "sitpose_01", "pistol_2h_reload_01", "rifle_fire", "melee_punch_attack_left", "avatarmenu_entry_wave_01",
	"roll_n", "pistol_2h_attack_01_delta", "expressions_smile_01", "holditem_rh_pose_standing_01", "qwerty",
}

@(private = "file")
row_of :: proc(rows: []domain.Stock_Row, clip: string) -> domain.Stock_Row {
	for r in rows {
		for c in r.clips {
			if NAMES[c] == clip {
				return r
			}
		}
	}
	return {}
}

@(private = "file")
rows_made :: proc() -> []domain.Stock_Row {
	leave := make([]bool, len(NAMES), context.temp_allocator)
	for name, i in NAMES {
		leave[i] = domain.stock_is_part(name)
	}
	return domain.stock_rows(NAMES[:], leave, context.temp_allocator)
}

@(test)
stock_clips_are_read_as_what_they_do :: proc(t: ^testing.T) {
	rows := rows_made()
	for want in ([?]struct {
			clip, title: string,
			group:       domain.Stock_Group,
			count:       int,
		} {
			{"walk_left", "Walk", .Walk, 8},
			{"Run_NE", "Run", .Walk, 2},
			{"idlepose_default", "Idle normal", .Walk, 1},
			{"crouch_idle", "Crouch idle", .Crouch, 1},
			{"climb_down", "Climb", .Climb, 2},
			{"pistol_2h_reload_01", "Pistol two hands reload", .Weapons, 1},
			{"melee_punch_attack_left", "Melee punch attack left", .Weapons, 1},
			{"avatarmenu_entry_wave_01", "Enter wave", .Gestures, 1},
			{"roll_n", "Roll forward", .Jump, 1},
			{"holditem_rh_pose_standing_01", "Hold item right hand standing", .Weapons, 1},
			{"qwerty", "Qwerty", .Other, 1},
		}) {
		r := row_of(rows, want.clip)
		testing.expectf(t, r.title == want.title && r.group == want.group && len(r.clips) == want.count, "%s: %s, %v, %d clips", want.clip, r.title, r.group, len(r.clips))
	}
	// A part put on top of another clip is no animation of its own.
	testing.expect(t, row_of(rows, "pistol_2h_attack_01_delta").title == "")
	testing.expect_value(t, domain.stock_row_count(row_of(rows, "walk_left"), context.temp_allocator), "8 directions")
	testing.expect_value(t, domain.stock_row_count(row_of(rows, "idlepose_02"), context.temp_allocator), "2 takes")
	testing.expect_value(t, row_of(rows, "Run_NE").variants[1], "forward right")
}

@(test)
stock_clips_are_found_by_plain_words :: proc(t: ^testing.T) {
	rows := rows_made()
	for want in ([?][2]string{{"gun", "pistol_2h_reload_01"}, {"gun", "rifle_fire"}, {"hit", "melee_punch_attack_left"}, {"stairs", "climb_up"}, {"hello", "avatarmenu_entry_wave_01"}, {"reload pistol", "pistol_2h_reload_01"}, {"stand", "idlepose_default"}, {"walk_backward_left", "walk_left"}}) {
		testing.expectf(t, domain.stock_row_fits(row_of(rows, want[1]), want[0]), "%s does not find %s", want[0], want[1])
	}
	testing.expect(t, !domain.stock_row_fits(row_of(rows, "swim_idle"), "gun"))
}

@(test)
the_starter_set_is_what_a_game_needs_first :: proc(t: ^testing.T) {
	titles := make([dynamic]string, context.temp_allocator)
	for r in rows_made() {
		if r.starter {
			append(&titles, r.title)
		}
	}
	testing.expect_value(t, strings.join(titles[:], ", ", context.temp_allocator), "Idle normal, Run, Walk, Jump standing, Crouch, Crouch idle")
}
