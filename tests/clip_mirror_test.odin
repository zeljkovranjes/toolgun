package tests

import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// A walk mirrored twice is the walk again, and once mirrored its feet swap:
// the left foot is planted when the original's right one was. On a biped
// and on a four-legged rig.
@(test)
mirrored_walks_swap_their_feet :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	Walk :: struct {
		file, clip: string,
		pairs:      [][2]string,
	}
	walks := [?]Walk {
		{"quaternius/ual/UAL1_Standard.fbx", "Armature|Walk_Loop", {{"left", "right"}}},
		{"quaternius/Wolf.glb", "Walking", {{"front-left", "front-right"}, {"back-left", "back-right"}}},
	}
	s := adapters.os_services()
	for walk in walks {
		path := join("/tmp/toolgun-fixtures", walk.file)
		if !os.exists(path) {
			continue
		}
		source, error := usecases.retarget_open(s, path, images = false)
		if !testing.expectf(t, error == "", "%s: %s", walk.file, error) {
			continue
		}
		index := -1
		for c, i in source.clips {
			if c.name == walk.clip {
				index = i
			}
		}
		if !testing.expectf(t, index >= 0, "%s: no clip %s", walk.file, walk.clip) {
			continue
		}
		clip, _ := usecases.retarget_load_clip(s, source, index)
		mapping, _ := usecases.retarget_detect(s, source.skeleton, usecases.retarget_presets(s))
		profile := usecases.retarget_profile(source, mapping)
		twins, plane := domain.mirror_twins(source.skeleton, mapping, profile)
		for tw, i in twins {
			testing.expectf(t, twins[tw] == i, "%s: twins are not mutual at %s", walk.file, source.skeleton.bones[i].name)
		}

		once := domain.mirror_clip(source.skeleton, clip, twins, plane)
		twice := domain.mirror_clip(source.skeleton, once, twins, plane)
		worst: f32 = 0
		for p, i in clip.translations {
			worst = max(worst, linalg.length(p - twice.translations[i]) / max(profile.height, 1e-6))
			q, r := clip.rotations[i], twice.rotations[i]
			worst = max(worst, 1 - abs(real(q) * real(r) + imag(q) * imag(r) + jmag(q) * jmag(r) + kmag(q) * kmag(r)))
		}
		testing.expectf(t, worst < 1e-4, "%s: mirrored twice is %g off the original", walk.file, worst)

		options := domain.DEFAULT_FOOT_CONTACTS
		original := domain.detect_foot_contacts(source.skeleton, clip, profile, options, source.standing)
		mirrored := domain.detect_foot_contacts(source.skeleton, once, profile, options, source.standing)
		for pair in walk.pairs {
			for side in 0 ..< 2 {
				a, a_ok := leg_of(original, pair[side])
				b, b_ok := leg_of(mirrored, pair[1 - side])
				if !testing.expectf(t, a_ok && b_ok, "%s: no leg %s", walk.file, pair[side]) {
					continue
				}
				testing.expectf(t, len(a.heel) + len(a.ball) > 0, "%s: %s never plants", walk.file, pair[side])
				testing.expectf(t, same_intervals(a.heel, b.heel) && same_intervals(a.ball, b.ball), "%s: mirrored %s %v %v is not the original %s %v %v", walk.file, pair[1 - side], b.heel, b.ball, pair[side], a.heel, a.ball)
			}
		}
	}
}

@(private = "file")
leg_of :: proc(contacts: domain.Foot_Contacts, slot: string) -> (domain.Leg_Contacts, bool) {
	for leg in contacts.legs {
		if leg.slot == slot {
			return leg, true
		}
	}
	return {}, false
}

// Intervals alike, each end within a frame.
@(private = "file")
same_intervals :: proc(a, b: []domain.Contact_Interval) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		if abs(x.first - b[i].first) > 1 || abs(x.last - b[i].last) > 1 {
			return false
		}
	}
	return true
}
