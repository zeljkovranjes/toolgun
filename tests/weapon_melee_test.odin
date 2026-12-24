package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/jsondoc"
import "../src/presenters"
import "../src/usecases"

// A melee weapon gets hands round its handle, both when it is long enough,
// and every move: three swings with their hits, a heavy one, a block.
@(test)
a_melee_weapon_gets_hands_and_every_move :: proc(t: ^testing.T) {
	project := temp_folder(t)
	defer os.remove_all(project)
	s := adapters.os_services()
	Case :: struct {
		name:  string,
		two:   bool,
		boxes: [][2][3]f32,
	}
	for c in ([]Case {
			{"knife", false, {{{-0.012, 0, -0.01}, {0.012, 0.11, 0.01}}, {{-0.003, 0.11, -0.016}, {0.003, 0.32, 0.016}}}},
			{"hammer", true, {{{-0.016, 0, -0.016}, {0.016, 0.8, 0.016}}, {{-0.05, 0.78, -0.12}, {0.05, 0.9, 0.12}}}},
		}) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		path := fmt.aprintf("%s/%s.glb", project, c.name)
		_ = os.write_entire_file(path, boxes_glb(c.boxes))
		session, error := usecases.weapon_open(s, {path = path, type = .Melee})
		if !testing.expectf(t, error == "" && session.arms != nil, "%s: no arms: %s%s", c.name, error, session.arms_error) {
			continue
		}
		arms := session.arms
		testing.expectf(t, arms.grip.right_quality.touching_fingers >= 3, "%s: %d right fingers touch", c.name, arms.grip.right_quality.touching_fingers)
		left, two := arms.grip.left_quality.?
		testing.expectf(t, two == c.two && (!two || left.touching_fingers >= 3), "%s: held in two hands %v, %d left fingers touch", c.name, two, left.touching_fingers)
		for role in ([]weapon.Animation_Role{.Idle, .Draw, .Fire, .Attack2, .Block, .Inspect}) {
			clip := weapon.find_clip(&arms.rig.asset, arms.animations[role].clip)
			testing.expectf(t, clip != nil && weapon.frame_count(clip^) > 1, "%s: nothing plays %v", c.name, role)
		}
		// Each swing, then each one's hit; the heavy one and its hit.
		testing.expect_value(t, len(arms.animations[.Fire].variants), weapon.MELEE_SWINGS * 2 - 1)
		testing.expect_value(t, len(arms.animations[.Attack2].variants), 1)
		for name in arms.animations[.Fire].variants {
			testing.expectf(t, weapon.find_clip(&arms.rig.asset, name) != nil, "%s: no clip %s", c.name, name)
		}
		free_all(context.temp_allocator)
	}
}

// The right button's heavy attack hits harder and waits longer; nothing is
// swung while the weapon is held up to block.
@(test)
the_test_range_blocks_and_hits_hard :: proc(t: ^testing.T) {
	stats := weapon.stats_stock(.Melee)
	stats[.Damage], stats[.Heavy_Damage], stats[.Heavy_Delay], stats[.Deploy], stats[.Block] = 20, 50, 1.5, 0, 0.6
	run := weapon.range_start(stats, 30)
	events := weapon.range_step(&run, .Melee, stats, 0.01, {1, 0, 0}, false, false, false, heavy = true)
	testing.expect(t, .Attack in events && run.heavy && run.met)
	testing.expect_value(t, run.last_damage, 50)
	events = weapon.range_step(&run, .Melee, stats, 1.4, {1, 0, 0}, true, true, false)
	testing.expect(t, .Attack not_in events, "swung again before the heavy attack was over")
	events = weapon.range_step(&run, .Melee, stats, 0.2, {1, 0, 0}, true, true, false, blocking = true)
	testing.expect(t, .Attack not_in events && run.blocking)
	events = weapon.range_step(&run, .Melee, stats, 0.01, {1, 0, 0}, true, true, false)
	testing.expect(t, .Attack in events && !run.heavy && run.last_damage == 20)
}

// Collapsed categories are remembered by themselves, whatever else is saved.
@(test)
collapsed_tool_categories_are_remembered :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	settings := make(jsondoc.Object)
	jsondoc.set(&settings, "theme", string("dark"))
	testing.expect_value(t, presenters.tools_collapsed(settings), bit_set[presenters.Tool_Category]{})
	presenters.tools_set_collapsed(&settings, .Weapons, true)
	presenters.tools_set_collapsed(&settings, .Importers, true)
	presenters.tools_set_collapsed(&settings, .Weapons, false)
	value, _, ok := jsondoc.parse(jsondoc.to_string(settings))
	testing.expect(t, ok)
	testing.expect_value(t, presenters.tools_collapsed(value.(jsondoc.Object)), bit_set[presenters.Tool_Category]{.Importers})
	theme, _ := jsondoc.get(value.(jsondoc.Object), "theme")
	testing.expect_value(t, theme.(string), "dark")
}
