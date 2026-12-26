package tests

import "core:testing"

import "../src/domain"
import "../src/domain/motion"
import "../src/jsondoc"

@(private = "file")
reactions :: proc() -> []motion.Reaction {
	value, _, _ := jsondoc.parse(`{"entries": [
		{"name": "face", "clip": "clips/face.clip.json", "mode": "light", "direction": "front", "regions": ["head"], "end": 0.84},
		{"name": "face-hard", "clip": "clips/face.clip.json", "mode": "hard", "direction": "front", "regions": ["Head"], "movingExit": 1.17},
		{"name": "face", "clip": "clips/jaw.clip.json", "mode": "light", "direction": "front", "regions": ["head"], "variant": 1, "minStrength": 0.2, "maxStrength": 0.4, "weight": 2, "hitMoment": 0.1},
		{"name": "any", "clip": "clips/any.clip.json", "mode": "light", "bendKnees": true},
		{"name": "tail", "clip": "clips/tail.clip.json", "mode": "hard", "direction": "any", "regions": ["tail", "back"]}]}`, context.temp_allocator)
	return motion.reactions_read(value.(jsondoc.Object))
}

@(test)
motion_reactions_are_read :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := reactions()
	testing.expect_value(t, len(r), 5)
	testing.expect_value(t, r[0].regions, bit_set[motion.Region]{.Head})
	testing.expect_value(t, r[0].side, motion.Side.Front)
	testing.expect_value(t, r[0].end, 0.84)
	testing.expect_value(t, r[0].walk_on, nil)
	testing.expect_value(t, r[0].to, 1)
	testing.expect(t, r[1].hard && r[1].regions == {.Head} && r[1].walk_on == f32(1.17))
	testing.expect(t, r[2].variant == 1 && r[2].from == 0.2 && r[2].to == 0.4 && r[2].weight == 2 && r[2].hit == 0.1)
	testing.expect(t, r[3].side == nil && r[3].bend_knees && r[3].regions == {})
	testing.expect_value(t, r[4].side, nil)
	// A part of the body only the game knows is written back.
	r[4].regions += {.Chest}
	written := motion.regions_write(r[4]).(jsondoc.Array)
	testing.expect_value(t, len(written), 3)
	testing.expect_value(t, written[2].(string), "tail")
	testing.expect(t, motion.regions_write(r[3]) == nil)
	testing.expect_value(t, motion.reaction_text(r[4]), "Chest, Back, tail")
	testing.expect_value(t, motion.reaction_text(r[3]), "Anywhere")
	testing.expect_value(t, motion.reaction_text(r[0]), "Head · from the front")
}

@(test)
motion_reactions_fit_a_blow :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := reactions()
	fits :: proc(r: []motion.Reaction, region: motion.Region, side: motion.Side, strength: f32) -> (set: bit_set[0 ..< 8]) {
		for one, i in r {
			if motion.reaction_fits(one, region, side, strength) {
				set += {i}
			}
		}
		return
	}
	testing.expect_value(t, fits(r, .Head, .Front, 0.3), bit_set[0 ..< 8]{0, 2, 3})
	testing.expect_value(t, fits(r, .Head, .Front, 0.45), bit_set[0 ..< 8]{0, 3})
	testing.expect_value(t, fits(r, .Head, .Front, 0.5), bit_set[0 ..< 8]{1})
	testing.expect_value(t, fits(r, .Head, .Back, 0.3), bit_set[0 ..< 8]{3})
	testing.expect_value(t, fits(r, .Back, .Left, 0.9), bit_set[0 ..< 8]{4})
	// Meant for a part of its own: it is not one for everywhere.
	testing.expect_value(t, fits(r, .Left_Leg, .Left, 0.9), bit_set[0 ..< 8]{})
	testing.expect_value(t, motion.variant_free(r, "face"), 2)
	testing.expect_value(t, motion.variant_free(r, "face", 0), 0)
	testing.expect_value(t, motion.variant_free(r, "new"), 0)
}

@(test)
motion_reactions_find_the_body :: proc(t: ^testing.T) {
	lo, hi := [3]f32{-5, -20, 0}, [3]f32{5, 20, 70}
	at := motion.region_places(lo, hi)
	testing.expect(t, at[.Head].z > at[.Chest].z && at[.Chest].z > at[.Stomach].z && at[.Stomach].z > at[.Left_Leg].z)
	testing.expect(t, at[.Left_Shoulder].y > 0 && at[.Right_Shoulder].y < 0 && at[.Chest].x > at[.Back].x)
	// A big head on narrow shoulders.
	joints := make(map[domain.Role][3]f32, context.temp_allocator)
	joints[.Head] = {0, 0, 40}
	joints[.Spine_2] = {0, 0, 33}
	joints[.Upper_Arm_L] = {0, 5, 36}
	at = motion.region_places(lo, hi, joints)
	testing.expect_value(t, at[.Head].z, 55)
	testing.expect_value(t, at[.Left_Shoulder], [3]f32{0, 5, 36})
	// The other side's joint has a name nobody knows.
	testing.expect_value(t, at[.Right_Shoulder], [3]f32{0, -5, 36})
	testing.expect(t, at[.Chest].z == 33 && at[.Chest].x > 0 && at[.Back].x < 0)
	testing.expect(t, motion.region_seen(.Chest, at[.Chest], {100, 0, 40}) && !motion.region_seen(.Back, at[.Back], {100, 0, 40}))
}

@(test)
motion_reactions_keep_their_moments_in_order :: proc(t: ^testing.T) {
	r := motion.Reaction{hit = 0.2}
	lo, hi := motion.moment_range(r, .Hit, 2)
	testing.expect(t, lo == 0 && hi > 1.9 && hi < 2)
	testing.expect_value(t, motion.reaction_moment(r, .Walk_On, 2), 2)
	r.walk_on, r.end = 0.8, 1.5
	lo, hi = motion.moment_range(r, .Hit, 2)
	testing.expect(t, hi < 0.8)
	lo, hi = motion.moment_range(r, .Walk_On, 2)
	testing.expect(t, lo > 0.2 && hi == 1.5)
	lo, hi = motion.moment_range(r, .End, 2)
	testing.expect(t, lo > 0.8 && hi == 2)
}

// Undoing a removal puts the reaction back before the one whose settings show.
@(test)
motion_reactions_are_found_again :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	all := reactions()
	testing.expect_value(t, motion.reaction_again(all, all[1], 0, 4), 1)
	testing.expect_value(t, motion.reaction_again(all, all[2], 1, 4), 2)
	renamed := all[3]
	renamed.name = "elsewhere"
	testing.expect_value(t, motion.reaction_again(all, renamed, 3, 5), 3)
	testing.expect_value(t, motion.reaction_again(all[:3], all[4], 2, 4), nil)
	// The next one with the same clip is not the one that went.
	testing.expect_value(t, motion.reaction_again(all[1:], all[0], 0, 5), nil)
}
