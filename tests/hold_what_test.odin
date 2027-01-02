package tests

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain/hold"
import "../src/domain/weapon"
import "../src/usecases"

// A round thing of a model's own shape, as one mesh in inches: its rings from
// one end to the other along axis.
@(private = "file")
round_glb :: proc(path: string, rings: [][2]f32, axis: int) -> bool {
	boxes := make([dynamic]Block3, context.temp_allocator)
	STEPS :: 6
	// Slabs turned into boxes close enough to a round thing for a grip.
	for i in 0 ..< len(rings) - 1 {
		a, b := rings[i], rings[i + 1]
		for k in 0 ..< STEPS {
			angle := (f32(k) + .5) / STEPS * math.PI / 2
			x, y := math.cos(angle) * a[1], math.sin(angle) * a[1]
			low, high: [3]f32
			low[axis], high[axis] = a[0], b[0]
			u, v := (axis + 1) % 3, (axis + 2) % 3
			low[u], high[u] = -x, x
			low[v], high[v] = -y, y
			append(&boxes, Block3{low, high})
		}
	}
	return boxes_glb_write(path, boxes[:])
}

// Someone who stands, arms down, for three seconds, as Movie Maker writes it.
@(private = "file")
standing :: proc(t: ^testing.T, folder: string, kind: weapon.Character_Kind) -> bool {
	character, error := weapon.character_load(kind, context.temp_allocator)
	if !testing.expect_value(t, error, "") {
		return false
	}
	bones := character.skeleton.bones
	FPS :: 30
	FRAMES :: 90
	b := strings.builder_make(context.temp_allocator)
	model := kind == .Human ? "models/citizen_human/citizen_human_male.vmdl" : "models/citizen/citizen.vmdl"
	fmt.sbprintf(&b, `{{"Version": 1, "Title": "%s", "Character": "%s", "HangsFrom": "right", "Models": ["%s"], "Fps": %d, "Frames": %d, "Bones": [`, kind == .Human ? "Human" : "Citizen", kind == .Human ? "human" : "citizen", model, FPS, FRAMES)
	pose := character.poses["Item"] or_else character.poses["Pistol"]
	for bone, i in bones {
		r := bone.rest
		fmt.sbprintf(&b, `%s{{"Name": "%s", "Parent": "%s", "Rest": [%v, %v, %v, %v, %v, %v, %v]}}`, i > 0 ? ", " : "", bone.name, bone.parent >= 0 ? bones[bone.parent].name : "", r.pos.x, r.pos.y, r.pos.z, r.rot.x, r.rot.y, r.rot.z, r.rot.w)
	}
	strings.write_string(&b, "]}")
	data := make([]byte, FRAMES * len(bones) * 28, context.temp_allocator)
	for f in 0 ..< FRAMES {
		for bone, i in bones {
			at := len(pose) == len(bones) && !strings.contains(bone.name, "arm_") && !strings.contains(bone.name, "hand_") && !strings.contains(bone.name, "finger") ? pose[i] : bone.rest
			for v, k in ([7]f32{at.pos.x, at.pos.y, at.pos.z, at.rot.x, at.rot.y, at.rot.z, at.rot.w}) {
				endian.unchecked_put_u32le(data[(f * len(bones) + i) * 28 + k * 4:], transmute(u32)v)
			}
		}
	}
	_ = os.make_directory_all(folder)
	return os.write_entire_file(fmt.tprintf("%s/motion.json", folder), transmute([]byte)strings.to_string(b)) == nil && os.write_entire_file(fmt.tprintf("%s/motion.f32", folder), data) == nil
}

// TOOLGUN_HOLD_KEEP=FOLDER keeps what is made, to look at it in the window.
@(private = "file")
what_folder :: proc(t: ^testing.T) -> (folder: string, keep: bool) {
	if kept := os.get_env("TOOLGUN_HOLD_KEEP", context.temp_allocator); kept != "" {
		_ = os.make_directory_all(kept)
		return kept, true
	}
	return temp_folder(t), false
}

@(test)
each_tile_takes_an_item_to_its_place_on_three_bodies :: proc(t: ^testing.T) {
	folder, keep := what_folder(t)
	defer if !keep {
		os.remove_all(folder)
	}
	s := adapters.os_services()
	Item :: struct {
		name: string,
		does: []hold.What,
	}
	items := []Item{{"cup", {.Drink, .Carry_Both}}, {"bottle", {.Drink}}, {"phone", {.Call, .Look}}, {"cigarette", {.Smoke}}, {"book", {.Read}}, {"apple", {.Eat}}, {"torch", {.Aim}}}
	for item in items {
		mesh := fmt.tprintf("%s/%s.glb", folder, item.name)
		ok: bool
		switch item.name {
		case "cup":
			ok = round_glb(mesh, {{0, 1.3}, {.2, 1.4}, {3.8, 1.55}}, 2)
		case "bottle":
			ok = round_glb(mesh, {{0, 1.25}, {5.5, 1.25}, {6.5, .8}, {8.5, .5}}, 2)
		case "phone":
			ok = boxes_glb_write(mesh, []Block3{{{-1.4, -.16, 0}, {1.4, .16, 5.8}}})
		case "cigarette":
			ok = round_glb(mesh, {{-1.65, .15}, {1.65, .15}}, 0)
		case "book":
			ok = boxes_glb_write(mesh, []Block3{{{-5.5, -.35, 0}, {5.5, .35, 8}}})
		case "apple":
			ok = round_glb(mesh, {{-1.4, .6}, {-.9, 1.2}, {0, 1.4}, {.9, 1.2}, {1.4, .6}}, 2)
		case "torch":
			ok = round_glb(mesh, {{-3, .55}, {2, .55}, {3.2, .9}}, 0)
		}
		testing.expect(t, ok)
	}
	bodies := [3]string{"human", "citizen", "soldier"}
	for body, k in bodies {
		home := fmt.tprintf("%s/%s", folder, body)
		switch k {
		case 0:
			_ = standing(t, home, .Human)
		case 1:
			_ = standing(t, home, .Citizen)
		case 2:
			// Another skeleton, with a clip that knows nothing of any of it.
			testing.expect_value(t, usecases.hold_session_start(s, "/tmp/toolgun-fixtures/threejs/gltf/Soldier.glb", "Idle", home), "")
		}
		for item in items {
			for what in item.does {
				name := fmt.tprintf("%s, %s", body, hold.WHATS[what].id)
				here := fmt.tprintf("%s/%s_%s", folder, body, hold.WHATS[what].id)
				_ = os.make_directory_all(here)
				for file in ([2]string{"motion.json", "motion.f32"}) {
					data, _ := os.read_entire_file(fmt.tprintf("%s/%s", home, file), context.temp_allocator)
					_ = os.write_entire_file(fmt.tprintf("%s/%s", here, file), data)
				}
				path := fmt.tprintf("%s/%s_%s.hold_item.json", here, item.name, hold.WHATS[what].id)
				prepared, problem := usecases.hold_item_prepare(s, fmt.tprintf("%s/%s.glb", folder, item.name), path, allocator = context.temp_allocator, what = what)
				if !testing.expect_value(t, problem, "") {
					continue
				}
				testing.expect(t, os.write_entire_file(path, transmute([]byte)usecases.hold_item_text(&prepared, context.temp_allocator)) == nil)
				session, read_problem := usecases.hold_session_read(s, here, context.temp_allocator)
				testing.expect_value(t, read_problem, "")
				session.item_path = path
				testing.expect_value(t, usecases.hold_document_save(s, &session), "")
				r, fit_problem := usecases.hold_session_fit(s, &session, context.temp_allocator)
				if !testing.expect_value(t, fit_problem, "") {
					continue
				}
				check_what(t, name, what, &session, &r.first)
			}
		}
	}
}

@(private = "file")
check_what :: proc(t: ^testing.T, name: string, what: hold.What, session: ^usecases.Hold_Session, r: ^hold.Result) {
	info := hold.WHATS[what]
	held := &session.item.held[session.character]
	testing.expectf(t, held.what == what, "%s: the item is set up for %v", name, held.what)
	testing.expectf(t, r.worst_gap < 1, "%s: a palm is %v in off its place", name, r.worst_gap)
	if what == .Carry_Both {
		for b in r.blocks {
			testing.expectf(t, b.kind == .Both || b.kind == .Use, "%s: carried as %v", name, b.kind)
		}
		return
	}
	use := -1
	for b, i in r.blocks {
		if b.kind == .Use {
			use = i
		}
	}
	if !testing.expectf(t, use >= 0, "%s: it is never used", name) {
		return
	}
	b := r.blocks[use]
	frame := int((b.from + b.to) / 2 * r.motion.fps)
	x := r.item[frame]
	places := hold.use_places(&session.motion, &session.rig, frame, r.main)
	if info.use == .Mouth || info.use == .Ear {
		off := weapon.distance(weapon.transform_point(x, held.use_at), places[info.use])
		testing.expectf(t, off < .6, "%s: it is %v in from the %v", name, off, info.use)
	}
	// Not in the face: none of it is well inside the head.
	eyes := places[.Eyes]
	mouth := places[.Mouth]
	look := weapon.normalize(eyes - places[.Ear])
	_ = look
	analysis, problem := usecases.weapon_open(adapters.os_services(), {path = session.item.mesh, scale = 1}, context.temp_allocator)
	if testing.expect_value(t, problem, "") {
		n := len(session.motion.skeleton.bones)
		world := weapon.pose_world_alloc(session.motion.skeleton^, r.motion.locals[frame * n:][:n], context.temp_allocator)
		// Behind the mouth, between the ears.
		left := hold.use_places(&session.motion, &session.rig, frame, .Left)[.Ear]
		right := hold.use_places(&session.motion, &session.rig, frame, .Right)[.Ear]
		middle := (left + right) / 2
		deepest: f32
		for p in analysis.analysis.asset.mesh.positions {
			at := weapon.transform_point(x, p)
			deepest = max(deepest, weapon.distance(mouth, middle) - .8 - weapon.distance(at, middle))
		}
		testing.expectf(t, deepest < .5, "%s: it goes %v in into the head", name, deepest)
		// Fingers on it, not in it.
		bvh := weapon.weapon_bvh(analysis.analysis)
		for side in weapon.Side {
			if side != r.main && !held.has[.Support] {
				continue
			}
			rig := side == .Left ? &session.rig.left : &session.rig.right
			wrist := weapon.compose(weapon.inverse(x), world[rig.hand])
			sunk: f32
			for &finger in rig.fingers {
				for joint, j in finger.joints {
					from := weapon.transform_point(weapon.inverse(x), world[joint].pos)
					to := weapon.transform_point(weapon.inverse(x), weapon.transform_point(world[joint], finger.along[j] * finger.lengths[j]))
					for step in 1 ..= 4 {
						if c, near := weapon.bvh_closest(bvh, weapon.lerp3(from, to, f32(step) / 4), 2); near && c.inside {
							sunk = max(sunk, c.distance)
						}
					}
				}
			}
			_ = wrist
			testing.expectf(t, sunk < .3, "%s: a finger is %v in inside it", name, sunk)
		}
	}
	for m in r.marks {
		if m.from < b.to - .1 && m.to > b.from + .1 && (m.kind == .Reach || m.kind == .Wrist) {
			testing.expectf(t, false, "%s: %v of the %v hand, %v", name, m.kind, m.side, m.value)
		}
	}
}

@(test)
a_name_says_what_is_done_with_an_item :: proc(t: ^testing.T) {
	for want in ([?]struct {
			name: string,
			what: hold.What,
		}{{"coffeemug01", .Drink}, {"Cigarette_lit", .Smoke}, {"old phone", .Call}, {"hotdog01", .Eat}, {"newspaper01", .Read}, {"cardboardbox01", .Carry_Both}, {"sodacan01", .Drink}, {"candle", .None}, {"statue_02", .None}}) {
		testing.expectf(t, hold.what_guess(want.name) == want.what, "%s: %v", want.name, hold.what_guess(want.name))
	}
}
