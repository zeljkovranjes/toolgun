package tests

import "core:encoding/endian"
import "core:fmt"
import "core:math"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import "../src/adapters"
import "../src/domain/hold"
import "../src/domain/weapon"
import "../src/formats/model"
import "../src/usecases"

@(private = "file")
Block3 :: struct {
	low, high: [3]f32,
}

// A model of boxes as one mesh with no names, in inches as s&box has them:
// what Movie Maker hands over for any model.
@(private = "file")
boxes_glb :: proc(path: string, boxes: []Block3) -> bool {
	points := make([dynamic]f32, context.temp_allocator)
	indices := make([dynamic]u32, context.temp_allocator)
	low, high: [3]f32 = max(f32), min(f32)
	for b in boxes {
		base := u32(len(points) / 3)
		for c in 0 ..< 8 {
			p := [3]f32{c & 1 != 0 ? b.high.x : b.low.x, c & 2 != 0 ? b.high.y : b.low.y, c & 4 != 0 ? b.high.z : b.low.z} * .0254
			q := [3]f32{p.x, p.z, -p.y}
			append(&points, q.x, q.y, q.z)
			for k in 0 ..< 3 {
				low[k], high[k] = min(low[k], q[k]), max(high[k], q[k])
			}
		}
		for i in ([36]u32{0, 2, 1, 1, 2, 3, 4, 5, 6, 5, 7, 6, 0, 1, 4, 1, 5, 4, 2, 6, 3, 3, 6, 7, 0, 4, 2, 2, 4, 6, 1, 3, 5, 3, 7, 5}) {
			append(&indices, base + i)
		}
	}
	json := fmt.tprintf(
		`{{"asset":{{"version":"2.0"}},"scene":0,"scenes":[{{"nodes":[0]}}],"nodes":[{{"mesh":0,"name":"item"}}],"meshes":[{{"primitives":[{{"attributes":{{"POSITION":0}},"indices":1}}]}}],"buffers":[{{"byteLength":%d}}],"bufferViews":[{{"buffer":0,"byteOffset":0,"byteLength":%d}},{{"buffer":0,"byteOffset":%d,"byteLength":%d}}],"accessors":[{{"bufferView":0,"componentType":5126,"count":%d,"type":"VEC3","min":[%v,%v,%v],"max":[%v,%v,%v]}},{{"bufferView":1,"componentType":5125,"count":%d,"type":"SCALAR"}}]}}`,
		len(points) * 4 + len(indices) * 4, len(points) * 4, len(points) * 4, len(indices) * 4, len(points) / 3, low.x, low.y, low.z, high.x, high.y, high.z, len(indices),
	)
	for len(json) % 4 != 0 {
		json = strings.concatenate({json, " "}, context.temp_allocator)
	}
	data := make([dynamic]byte, context.temp_allocator)
	word :: proc(data: ^[dynamic]byte, v: u32) {
		b: [4]byte
		endian.unchecked_put_u32le(b[:], v)
		append(data, ..b[:])
	}
	size := u32(len(points) * 4 + len(indices) * 4)
	for v in ([5]u32{0x46546C67, 2, 28 + u32(len(json)) + size, u32(len(json)), 0x4E4F534A}) {
		word(&data, v)
	}
	append(&data, json)
	word(&data, size)
	word(&data, 0x004E4942)
	for v in points {
		word(&data, transmute(u32)v)
	}
	for v in indices {
		word(&data, v)
	}
	return os.write_entire_file(path, data[:]) == nil
}

// A rifle: stock, receiver, pistol grip, guard, a magazine deeper than the
// grip, handguard and barrel.
@(private = "file")
RIFLE := []Block3 {
	{{-20, -.7, -2}, {-11, .7, 2}},
	{{-11, -.8, .5}, {1, .8, 3.5}},
	{{-10, -.5, -3.8}, {-8, .5, .5}},
	{{-8, -.2, -1}, {-4.5, .2, -.7}},
	{{-4.5, -.5, -5.2}, {-1, .5, .5}},
	{{1, -.9, 1}, {11, .9, 3.4}},
	{{11, -.3, 1.8}, {20, .3, 2.4}},
}

// The Human standing with its arms down, then with both hands at a rifle, as
// Movie Maker writes it: one second each and half a second between.
@(private = "file")
hold_motion :: proc(t: ^testing.T, folder: string, fps := f32(30)) -> bool {
	human, error := weapon.character_load(.Human, context.temp_allocator)
	if !testing.expect_value(t, error, "") {
		return false
	}
	bones := human.skeleton.bones
	rifle := human.poses["Rifle"]
	if !testing.expect_value(t, len(rifle), len(bones)) {
		return false
	}
	b := strings.builder_make(context.temp_allocator)
	frames := int(fps * 2.5)
	fmt.sbprintf(&b, `{{"Version": 1, "Title": "guard", "Character": "human", "HangsFrom": "right", "Models": [], "Fps": %v, "Frames": %d, "Bones": [`, fps, frames)
	for bone, i in bones {
		r := bone.rest
		fmt.sbprintf(&b, `%s{{"Name": "%s", "Parent": "%s", "Rest": [%v, %v, %v, %v, %v, %v, %v]}}`, i > 0 ? ", " : "", bone.name, bone.parent >= 0 ? bones[bone.parent].name : "", r.pos.x, r.pos.y, r.pos.z, r.rot.x, r.rot.y, r.rot.z, r.rot.w)
	}
	strings.write_string(&b, "]}")
	data := make([]byte, frames * len(bones) * 28, context.temp_allocator)
	for f in 0 ..< frames {
		w := clamp((f32(f) / fps - 1) / .5, 0, 1)
		w = w * w * (3 - 2 * w)
		for bone, i in bones {
			pos := weapon.lerp3(bone.rest.pos, rifle[i].pos, w)
			rot := weapon.slerp(bone.rest.rot, rifle[i].rot, w)
			for v, k in ([7]f32{pos.x, pos.y, pos.z, rot.x, rot.y, rot.z, rot.w}) {
				endian.unchecked_put_u32le(data[(f * len(bones) + i) * 28 + k * 4:], transmute(u32)v)
			}
		}
	}
	_ = os.make_directory_all(folder)
	return os.write_entire_file(fmt.tprintf("%s/motion.json", folder), transmute([]byte)strings.to_string(b)) == nil && os.write_entire_file(fmt.tprintf("%s/motion.f32", folder), data) == nil
}

@(private = "file")
prepared :: proc(t: ^testing.T, s: usecases.Services, folder, name: string, boxes: []Block3, use: Maybe(hold.Use_Kind) = nil, type: Maybe(weapon.Weapon_Type) = nil) -> (path: string, item: usecases.Hold_Item) {
	mesh := fmt.tprintf("%s/%s.glb", folder, name)
	testing.expect(t, boxes_glb(mesh, boxes))
	path = fmt.tprintf("%s/%s.hold_item.json", folder, name)
	error: string
	item, error = usecases.hold_item_prepare(s, mesh, path, use, type, context.temp_allocator)
	testing.expect_value(t, error, "")
	testing.expect(t, os.write_entire_file(path, transmute([]byte)usecases.hold_item_text(&item, context.temp_allocator)) == nil)
	return
}

@(private = "file")
fitted :: proc(t: ^testing.T, s: usecases.Services, folder, item: string, document := "") -> (session: usecases.Hold_Session, result: hold.Result, ok: bool) {
	os.remove(fmt.tprintf("%s/hold.json", folder))
	if document != "" {
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/hold.json", folder), transmute([]byte)document) == nil)
	}
	error: string
	session, error = usecases.hold_session_read(s, folder, context.temp_allocator)
	if !testing.expect_value(t, error, "") {
		return
	}
	session.item_path = item
	result, error = usecases.hold_session_fit(s, &session, context.temp_allocator)
	return session, result, testing.expect_value(t, error, "")
}

// The furthest a point 15 in along the item goes from one frame to the next.
@(private = "file")
largest_step :: proc(r: ^hold.Result) -> (step: f32) {
	for x, i in r.item[1:] {
		for p in ([2]weapon.Vec3{{}, {15, 0, 0}}) {
			step = max(step, weapon.distance(weapon.transform_point(x, p), weapon.transform_point(r.item[i], p)))
		}
	}
	return
}

@(test)
a_rifle_goes_from_one_hand_to_two :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, item := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	testing.expect_value(t, item.kind, "Rifle")
	_, r, ok := fitted(t, s, session_folder, path)
	if !ok {
		return
	}
	testing.expect_value(t, r.main, hold.Side.Right)
	testing.expect_value(t, r.blocks[0].kind, hold.Block_Kind.Right)
	last := r.blocks[len(r.blocks) - 1].kind
	testing.expect(t, last == .Both || last == .Use)
	testing.expectf(t, r.blocks[0].to > .8 && r.blocks[0].to < 1.7, "the change is at %v s", r.blocks[0].to)
	testing.expectf(t, r.worst_gap < .3, "a palm is %v in off", r.worst_gap)
	_, one, one_ok := fitted(t, s, session_folder, path, ONE_HAND)
	step, own := largest_step(&r), largest_step(&one)
	testing.expectf(t, one_ok && step < own * SMOOTH, "the rifle moves %v in from one frame to the next, the hand alone moves it %v", step, own)
}

// Changing hands it turns in the hand as well, a little faster than the motion.
@(private = "file")
SMOOTH :: f32(1.25)
// The item as the right hand alone carries it: as smooth as the motion.
@(private = "file")
ONE_HAND :: `{"Main": "right", "Blocks": [{"To": 2.5, "Kind": "right"}]}`

// With no part named, the deepest drop under a rifle is its magazine and not
// what the hand goes to.
@(test)
the_hand_goes_to_the_grip_behind_the_magazine :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	// An M4: its short stock has a bump, and its receiver, grip and magazine
	// hang below the handguard as one.
	carbine := []Block3 {
		{{-15.5, -.7, -1.9}, {-13.5, .7, 3}},
		{{-13.5, -.7, -.4}, {-11.6, .7, 3}},
		{{-11.6, -.6, .3}, {-9, .6, 3}},
		{{-11, -.3, 0}, {-10.6, .3, .4}},
		// The grip is hollow, its front wall the thickest.
		{{-9, -.5, -3.4}, {-8.8, .5, 3}},
		{{-6.8, -.5, -3.4}, {-6.2, .5, 3}},
		{{-9, -.5, -3.4}, {-6.2, -.35, 3}},
		{{-9, .35, -3.4}, {-6.2, .5, 3}},
		{{-6.2, -.7, -.83}, {.3, .7, 4.8}},
		{{-3, -.45, -5.1}, {.3, .45, 0}},
		{{.3, -1.1, 1.04}, {7, 1.1, 3.6}},
		{{7, -.35, 1.85}, {15.5, .35, 2.65}},
	}
	for c in ([]struct {
		name:     string,
		boxes:    []Block3,
		from, to: f32,
	}{{"rifle", RIFLE, -11, -7}, {"carbine", carbine, -8.4, -6.9}}) {
		mesh := fmt.tprintf("%s/%s.glb", folder, c.name)
		if !testing.expect(t, boxes_glb(mesh, c.boxes)) {
			return
		}
		session, error := usecases.weapon_open(s, {path = mesh, character = .Human, scale = 1}, context.temp_allocator)
		if !testing.expect_value(t, error, "") {
			return
		}
		x := session.setup.primary.contact.x
		testing.expectf(t, x > c.from && x < c.to, "%s: the hand is at %v, the grip is from %v to %v", c.name, x, c.from, c.to)
		// The other one is ahead of the magazine, not round it.
		if support, has := session.setup.support.?; testing.expectf(t, has, "%s: no place for the other hand", c.name) {
			testing.expectf(t, support.contact.x > 1, "%s: the other hand is at %v", c.name, support.contact.x)
		}
	}
}

// An item is held the same by either hand: every fingertip of one is across
// the item from the other's, the thumb's too.
@(test)
the_other_hand_holds_as_the_first :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	_, item := prepared(t, s, folder, "rifle", RIFLE)
	human, error := weapon.character_load(.Human, context.temp_allocator)
	if !testing.expect_value(t, error, "") {
		return
	}
	rig, ok := weapon.character_rig_from(&human.skeleton, allocator = context.temp_allocator)
	if !testing.expect(t, ok) {
		return
	}
	tips :: proc(rig: ^weapon.Hand_Rig, pose: ^weapon.Hand_Pose) -> (out: [weapon.Finger_Kind]weapon.Vec3) {
		bones := rig.skeleton.bones
		for &f in rig.fingers {
			// A finger's first joint may hang from a bone of the palm.
			x := weapon.XFORM_IDENTITY
			for b := bones[f.joints[0]].parent; b != rig.hand; b = bones[b].parent {
				x = weapon.compose(bones[b].rest, x)
			}
			x = weapon.compose(pose.wrist, x)
			for b, j in f.joints {
				x = weapon.compose(x, {bones[b].rest.pos, weapon.pose_local_rotation(pose, rig, &f, j)})
			}
			out[f.kind] = weapon.transform_point(x, f.along[len(f.along) - 1] * f.lengths[len(f.lengths) - 1])
		}
		return
	}
	held := &item.held[.Human]
	for spot in hold.Spot {
		right, left := tips(&rig.right, &held.hands[spot][.Right]), tips(&rig.left, &held.hands[spot][.Left])
		for finger in weapon.Finger_Kind {
			across := weapon.Vec3{right[finger].x, -right[finger].y, right[finger].z}
			testing.expectf(t, weapon.distance(across, left[finger]) < .02, "%v %v: %v in off", spot, finger, weapon.distance(across, left[finger]))
		}
	}
}

// The second hand is at the end of a sword and ahead on a rifle, so the hand
// at the guard is the one further from the body.
@(test)
a_sword_points_away_from_who_holds_it :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	if !hold_motion(t, session_folder) {
		return
	}
	path, item := prepared(t, s, folder, "sword", {{{-8, -.5, -.6}, {4, .5, .6}}, {{4, -.4, -3}, {5, .4, 3}}, {{5, -.15, -1}, {42, .15, 1}}}, nil, .Melee)
	if !testing.expect(t, item.held[.Human].has[.Support], "a long sword is for two hands") {
		return
	}
	session, r, ok := fitted(t, s, session_folder, path)
	if !ok {
		return
	}
	testing.expect_value(t, r.main, hold.Side.Left)
	f := 60
	n := len(r.motion.skeleton.bones)
	world := weapon.pose_world_alloc(r.motion.skeleton^, r.motion.locals[f * n:][:n])
	palms := [hold.Side]weapon.Vec3{}
	palms[.Left] = weapon.transform_point(world[session.rig.left.hand], session.rig.left.palm_center)
	palms[.Right] = weapon.transform_point(world[session.rig.right.hand], session.rig.right.palm_center)
	blade := weapon.rotate(r.item[f].rot, weapon.UNIT_X)
	testing.expectf(t, weapon.dot(blade, palms[.Left] - palms[.Right]) > 0, "the blade points at the character: %v", blade)
}

@(test)
every_kind_of_item_finds_its_hands :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	if !hold_motion(t, session_folder) {
		return
	}
	Case :: struct {
		name:  string,
		boxes: []Block3,
		use:   Maybe(hold.Use_Kind),
		type:  Maybe(weapon.Weapon_Type),
	}
	for c in ([]Case {
		{"sword", {{{-4, -.5, -.6}, {4, .5, .6}}, {{4, -.4, -3}, {5, .4, 3}}, {{5, -.15, -1}, {38, .15, 1}}}, nil, .Melee},
		{"cup", {{{-1.6, -1.6, 0}, {1.6, 1.6, 4}}}, .Mouth, nil},
		{"box", {{{-8, -7, 0}, {8, 7, 10}}}, nil, nil},
	}) {
		path, item := prepared(t, s, folder, c.name, c.boxes, c.use, c.type)
		testing.expectf(t, item.has == {.Citizen, .Human}, "%s: held by %v", c.name, item.has)
		for side in ([2]string{"left", "right"}) {
			_, r, ok := fitted(t, s, session_folder, path, fmt.tprintf(`{{"Main": "%s"}}`, side))
			if !ok {
				continue
			}
			if c.name == "box" {
				for b in r.blocks {
					testing.expect(t, b.kind == .Both || b.kind == .Use, "a box is carried in one hand")
				}
			}
			testing.expectf(t, r.mean_gap < .5, "%s, %s: palms are %v in off", c.name, side, r.mean_gap)
			_, one, _ := fitted(t, s, session_folder, path, fmt.tprintf(`{{"Main": "%s", "Blocks": [{{"To": 2.5, "Kind": "%s"}}]}}`, side, side))
			step, own := largest_step(&r), largest_step(&one)
			testing.expectf(t, step < own * SMOOTH, "%s, %s: it moves %v in from one frame to the next, one hand alone moves it %v", c.name, side, step, own)
		}
	}
}

@(test)
what_is_let_go_falls_and_lies_still :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	session, r, ok := fitted(t, s, session_folder, path, `{"Blocks": [{"To": 0.5, "Kind": "right", "Ease": 0.1}, {"To": 2.5, "Kind": "free", "Ease": 0.1}]}`)
	if !ok {
		return
	}
	held := &session.item.held[.Human]
	lowest :: proc(item: ^hold.Item, x: weapon.XForm) -> f32 {
		z := max(f32)
		for c in 0 ..< 8 {
			z = min(z, weapon.transform_point(x, {c & 1 != 0 ? item.high.x : item.low.x, c & 2 != 0 ? item.high.y : item.low.y, c & 4 != 0 ? item.high.z : item.low.z}).z)
		}
		return z
	}
	n := len(r.item)
	testing.expectf(t, lowest(held, r.item[5]) > 5, "it is already down while it is held")
	testing.expectf(t, abs(lowest(held, r.item[n - 1])) < 1.5, "it lies %v in from the floor", lowest(held, r.item[n - 1]))
	testing.expect(t, weapon.distance(r.item[n - 1].pos, r.item[n - 6].pos) < .3)
	for x, i in r.item {
		testing.expectf(t, lowest(held, x) > -2.5, "it is through the floor in frame %d", i)
	}
}

@(test)
adjustments_count_where_they_are_set :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	_, plain, plain_ok := fitted(t, s, session_folder, path)
	_, moved, moved_ok := fitted(t, s, session_folder, path, `{"Adjust": {"Move": [0, 0, 2]}}`)
	_, moment, moment_ok := fitted(t, s, session_folder, path, `{"Moments": [{"At": 0.5, "Width": 0.2, "Adjust": {"Move": [0, 0, 2]}}]}`)
	if !plain_ok || !moved_ok || !moment_ok {
		return
	}
	for i in 0 ..< len(plain.item) {
		d := weapon.distance(plain.item[i].pos, moved.item[i].pos)
		testing.expectf(t, abs(d - 2) < .01, "frame %d moved %v in", i, d)
	}
	testing.expect(t, weapon.distance(plain.item[15].pos, moment.item[15].pos) > 1.8)
	testing.expect(t, weapon.distance(plain.item[0].pos, moment.item[0].pos) < .001)
	testing.expect(t, weapon.distance(plain.item[60].pos, moment.item[60].pos) < .001)
}

// The hand on the barrel goes as far as it is told, by the option or as an
// adjustment of that hand, and lies as still on the rifle as before.
@(test)
the_front_hand_moves_along_the_barrel_without_jitter :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	// The left palm on the rifle in the frames both hands hold it.
	front :: proc(session: ^usecases.Hold_Session, r: ^hold.Result) -> (at: [dynamic]weapon.Vec3) {
		at.allocator = context.temp_allocator
		n := len(r.motion.skeleton.bones)
		for f in 58 ..< r.motion.frames {
			world := weapon.pose_world_alloc(r.motion.skeleton^, r.motion.locals[f * n:][:n])
			palm := weapon.transform_point(world[session.rig.left.hand], session.rig.left.palm_center)
			append(&at, weapon.transform_point(weapon.inverse(r.item[f]), palm))
		}
		return
	}
	plain_session, plain, plain_ok := fitted(t, s, session_folder, path)
	if !plain_ok {
		return
	}
	before := front(&plain_session, &plain)
	for document in ([]string{`{"Front": 3}`, `{"Adjust": {"Left": {"Move": [3, 0, 0]}}}`}) {
		session, r, ok := fitted(t, s, session_folder, path, document)
		if !ok {
			continue
		}
		after := front(&session, &r)
		for p, i in after {
			testing.expectf(t, abs(p.x - before[i].x - 3) < .1, "%s: the hand moved %v in", document, p.x - before[i].x)
			if i > 0 {
				step := weapon.distance(p, after[i - 1])
				testing.expectf(t, step < .02, "%s: the hand shifts %v in on the rifle from one frame to the next", document, step)
			}
		}
	}
	// Never off its end.
	session, r, ok := fitted(t, s, session_folder, path, `{"Front": 20}`)
	if ok {
		for p in front(&session, &r) {
			testing.expect(t, p.x < 20)
		}
	}
}

// Saved as an animation it is the same motion, and the item is where the bone
// it hangs from in s&box is.
@(test)
a_hold_is_saved_as_an_animation :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	session, r, ok := fitted(t, s, session_folder, path)
	if !ok {
		return
	}
	for extension in ([]string{"fbx", "glb"}) {
		to := fmt.tprintf("%s/held.%s", folder, extension)
		testing.expect_value(t, usecases.hold_animation_write(s, &session, &r, to), "")
		// Read as an animation opened in the window is.
		again := fmt.tprintf("%s/again_%s", folder, extension)
		testing.expect_value(t, usecases.hold_session_start(s, to, "", again), "")
		read, error := usecases.hold_session_read(s, again, context.temp_allocator)
		if !testing.expect_value(t, error, "") {
			continue
		}
		n, m := len(r.motion.skeleton.bones), len(read.motion.skeleton.bones)
		testing.expectf(t, abs(read.motion.frames - r.motion.frames) <= 1, "%s: %d frames of %d", extension, read.motion.frames, r.motion.frames)
		carrier := weapon.index_of(read.motion.skeleton^, usecases.hold_carrier(&read, r.main))
		hand, hand_read := session.rig.right.hand, read.rig.right.hand
		for f in ([]int{0, 40, 60}) {
			a := weapon.pose_world_alloc(r.motion.skeleton^, r.motion.locals[f * n:][:n])
			b := weapon.pose_world_alloc(read.motion.skeleton^, read.motion.locals[f * m:][:m])
			testing.expectf(t, weapon.distance(a[hand].pos, b[hand_read].pos) < .05, "%s: the hand is %v in off in frame %d", extension, weapon.distance(a[hand].pos, b[hand_read].pos), f)
			item := usecases.hold_model_at(&session.item, r.item[f])
			testing.expectf(t, weapon.distance(item.pos, b[carrier].pos) < .05, "%s: the item is %v in off in frame %d", extension, weapon.distance(item.pos, b[carrier].pos), f)
			testing.expectf(t, abs(weapon.q_dot(item.rot, b[carrier].rot)) > .9999, "%s: the item is turned in frame %d", extension, f)
		}
	}
}

// Blender's armature is 100 times as large as what is in it.
@(test)
a_scaled_armature_keeps_its_size :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	first := fmt.tprintf("%s/first", folder)
	if !hold_motion(t, first) {
		return
	}
	own, own_error := usecases.hold_session_read(s, first, context.temp_allocator)
	if !testing.expect_value(t, own_error, "") {
		return
	}
	n := len(own.motion.skeleton.bones)
	bones := make([]model.Bone, n + 1, context.temp_allocator)
	bones[0] = {name = "Armature", parent = -1, rest = {rotation = 1, scale = 100}}
	clip := model.Clip{name = "guard", fps = 30, frames = own.motion.frames, bone_count = n + 1}
	clip.translations = make([][3]f32, clip.frames * (n + 1), context.temp_allocator)
	clip.rotations = make([]quaternion128, clip.frames * (n + 1), context.temp_allocator)
	clip.scales = make([][3]f32, clip.frames * (n + 1), context.temp_allocator)
	for b, i in own.motion.skeleton.bones {
		bones[i + 1] = {name = b.name, parent = b.parent + 1, rest = {b.rest.pos / 100, b.rest.rot, 1}}
	}
	for f in 0 ..< clip.frames {
		clip.rotations[f * (n + 1)], clip.scales[f * (n + 1)] = 1, 100
		for x, i in own.motion.locals[f * n:][:n] {
			at := f * (n + 1) + i + 1
			clip.translations[at], clip.rotations[at], clip.scales[at] = x.pos / 100, x.rot, 1
		}
	}
	conversion := usecases.Conversion{source = {path = "guard.test", skeleton = {bones = bones, up_axis = .Z, unit_meters = .0254, unit_stated = true}}, clips = {clip}}
	to, again := fmt.tprintf("%s/scaled.glb", folder), fmt.tprintf("%s/again", folder)
	_, error := usecases.convert_write(s, &conversion, {to = to, animation_only = true})
	testing.expect_value(t, error, "")
	testing.expect_value(t, usecases.hold_session_start(s, to, "", again), "")
	read, read_error := usecases.hold_session_read(s, again, context.temp_allocator)
	if !testing.expect_value(t, read_error, "") {
		return
	}
	m := len(read.motion.skeleton.bones)
	a := weapon.pose_world_alloc(own.motion.skeleton^, own.motion.locals[60 * n:][:n])[own.rig.right.hand].pos
	b := weapon.pose_world_alloc(read.motion.skeleton^, read.motion.locals[60 * m:][:m])[read.rig.right.hand].pos
	testing.expectf(t, weapon.distance(a, b) < .05, "the hand is at %v, not %v", b, a)
}

@(test)
what_is_set_for_a_hold_survives_the_file :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session: usecases.Hold_Session
	session.folder = folder
	session.item_path = "/somewhere/a \"rifle\".hold_item.json"
	session.revision = 6
	d := hold.DOCUMENT_DEFAULT
	d.main = .Left
	d.calm = .75
	d.front = 3.5
	d.adjust.hands[.Left] = {move = {1, 2, 3}, turn = {0, 45, 0}, close = -.25}
	d.adjust.elbows[.Right] = 12
	d.blocks = {{from = 0, to = 1.5, kind = .Left, ease = .2, sure = 1}, {from = 1.5, to = 4, kind = .Use, ease = .5, sure = .5, adjust = {turn = {5, 0, 0}}}}
	d.moments = {{at = 2, width = .4, adjust = {move = {0, 0, 1}}}}
	session.document = d
	testing.expect_value(t, usecases.hold_document_save(s, &session), "")
	testing.expect_value(t, session.revision, 7)
	read: usecases.Hold_Session
	read.folder = folder
	testing.expect_value(t, usecases.hold_document_load(s, &read, context.temp_allocator), "")
	testing.expect_value(t, read.revision, 7)
	testing.expect_value(t, read.item_path, session.item_path)
	testing.expect_value(t, read.document.main, d.main)
	testing.expect_value(t, read.document.calm, d.calm)
	testing.expect_value(t, read.document.front, d.front)
	testing.expect_value(t, read.document.adjust, d.adjust)
	testing.expect_value(t, len(read.document.blocks), 2)
	testing.expect_value(t, read.document.blocks[1], d.blocks[1])
	testing.expect_value(t, read.document.moments[0], d.moments[0])
}

@(test)
the_movie_maker_button_is_added_and_updated :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	testing.expect_value(t, usecases.hold_project(s, folder, context.temp_allocator), "")
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/game.sbproj", folder), transmute([]byte)string("{}")) == nil)
	testing.expect_value(t, usecases.hold_project(s, folder, context.temp_allocator), folder)
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Missing)
	testing.expect_value(t, usecases.hold_button_install(s, folder), "")
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Installed)
	// Another version: one file differs. What someone put there stays.
	editor := fmt.tprintf("%s/Libraries/hold_item/Editor", folder)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/HoldWindow.cs", editor), transmute([]byte)string("// old")) == nil)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/Mine.cs", editor), transmute([]byte)string("// mine")) == nil)
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Old)
	testing.expect_value(t, usecases.hold_button_install(s, folder), "")
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Installed)
	testing.expect(t, os.exists(fmt.tprintf("%s/Mine.cs", editor)))
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Missing)
	testing.expect(t, os.exists(fmt.tprintf("%s/Mine.cs", editor)) && !os.exists(fmt.tprintf("%s/HoldWindow.cs", editor)))
	testing.expect(t, os.remove(fmt.tprintf("%s/Mine.cs", editor)) == nil)
	// Beside Toolgun's folder of code too.
	note := fmt.tprintf("%s/Libraries/hold_item/readme.txt", folder)
	testing.expect(t, os.write_entire_file(note, transmute([]byte)string("mine")) == nil)
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	testing.expect(t, os.exists(note))
	testing.expect(t, os.remove(note) == nil)
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	testing.expect(t, !os.exists(fmt.tprintf("%s/Libraries/hold_item", folder)))
}

// What s&box writes of its movie: a character to click has a folder inside the
// project, and one that is asked for is named by it.
@(test)
the_characters_of_the_open_movie_are_listed :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	testing.expect_value(t, usecases.hold_live_text(s, folder, context.temp_allocator), "")
	root := fmt.tprintf("%s/.toolgun/hold", folder)
	testing.expect(t, os.make_directory_all(root) == nil)
	list := fmt.tprintf("%s/characters.json", root)
	text := `{"Version":1,"Message":null,"Characters":[{"Name":"Soldier","Id":"0af351dfbaf1","Holds":"crate","Why":null},{"Name":"human","Id":"","Holds":null,"Why":"Not yet."},{"Name":"outside","Id":"../../x","Holds":null,"Why":null}]}`
	testing.expect(t, os.write_entire_file(list, transmute([]byte)text) == nil)
	read := usecases.hold_live_text(s, folder, context.temp_allocator)
	testing.expect_value(t, read, text)
	live := usecases.hold_live_parse(folder, read)
	defer usecases.hold_live_delete(&live)
	if !testing.expect_value(t, len(live.characters), 3) {
		return
	}
	testing.expect_value(t, live.characters[0].holds, "crate")
	testing.expect_value(t, live.characters[1].folder, "")
	testing.expect_value(t, live.characters[1].why, "Not yet.")
	testing.expect_value(t, live.characters[2].folder, "")
	request, sent := usecases.hold_ask(s, live.characters[0].folder, context.temp_allocator)
	testing.expect(t, sent && strings.has_prefix(request, "0af351dfbaf1 "))
	asked, _ := os.read_entire_file(fmt.tprintf("%s/ask.txt", root), context.temp_allocator)
	testing.expect_value(t, string(asked), request)
	usecases.hold_ask_back(s, folder)
	testing.expect(t, !os.exists(fmt.tprintf("%s/ask.txt", root)))
	// s&box was closed: its list is old.
	long_ago := time.time_add(time.now(), -time.Minute)
	testing.expect(t, os.change_times(list, long_ago, long_ago) == nil)
	testing.expect_value(t, usecases.hold_live_text(s, folder, context.temp_allocator), "")
	// Half a file is no list.
	testing.expect_value(t, len(usecases.hold_live_parse(folder, text[:60], context.temp_allocator).characters), 0)
}

@(private = "file")
_ :: math.PI
