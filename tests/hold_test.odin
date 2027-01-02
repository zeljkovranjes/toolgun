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

Block3 :: struct {
	low, high: [3]f32,
}

// A model of boxes as one mesh with no names, in inches as s&box has them:
// what Movie Maker hands over for any model.
boxes_glb_write :: proc(path: string, boxes: []Block3) -> bool {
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
	testing.expect(t, boxes_glb_write(mesh, boxes))
	path = fmt.tprintf("%s/%s.hold_item.json", folder, name)
	error: string
	item, error = usecases.hold_item_prepare(s, mesh, path, use, type, context.temp_allocator)
	testing.expect_value(t, error, "")
	testing.expect(t, os.write_entire_file(path, transmute([]byte)usecases.hold_item_text(&item, context.temp_allocator)) == nil)
	return
}

@(private = "file")
fitted :: proc(t: ^testing.T, s: usecases.Services, folder, item: string, document := "") -> (session: usecases.Hold_Session, result: usecases.Hold_Result, ok: bool) {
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
	step, own := largest_step(&r.first), largest_step(&one.first)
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
		if !testing.expect(t, boxes_glb_write(mesh, c.boxes)) {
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
			step, own := largest_step(&r.first), largest_step(&one.first)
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
	front :: proc(session: ^usecases.Hold_Session, r: ^usecases.Hold_Result) -> (at: [dynamic]weapon.Vec3) {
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
	// Where s&box compiles it.
	editor := fmt.tprintf("%s/Editor/hold_item", folder)
	testing.expect(t, os.exists(fmt.tprintf("%s/HoldWindow.cs", editor)))
	// Another version: one file differs. What someone put there stays.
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
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	testing.expect(t, !os.exists(editor))
}

// Toolgun up to 0.1.52 made a library of it, which s&box no longer loads.
@(test)
the_movie_maker_button_moves_out_of_libraries :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	library := fmt.tprintf("%s/Libraries/hold_item", folder)
	put :: proc(t: ^testing.T, library: string) {
		testing.expect(t, os.make_directory_all(fmt.tprintf("%s/Editor", library)) == nil)
		for name in ([?]string{"hold_item.sbproj", "Editor/HoldWindow.cs", "Editor/HoldItemTool.cs"}) {
			testing.expect(t, os.write_entire_file(fmt.tprintf("%s/%s", library, name), transmute([]byte)string("{}")) == nil)
		}
	}
	// The same folder without Toolgun's project in it is the user's own.
	put(t, library)
	mark := fmt.tprintf("%s/hold_item.sbproj", library)
	testing.expect(t, os.remove(mark) == nil)
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Missing)
	testing.expect_value(t, usecases.hold_button_install(s, folder), "")
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	testing.expect(t, os.exists(fmt.tprintf("%s/Editor/HoldWindow.cs", library)))
	testing.expect(t, os.write_entire_file(mark, transmute([]byte)string("{}")) == nil)
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Old)
	testing.expect_value(t, usecases.hold_button_install(s, folder), "")
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Installed)
	testing.expect(t, !os.exists(library))
	// Removed without an update first, and beside a file of the user's.
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	put(t, library)
	note := fmt.tprintf("%s/readme.txt", library)
	testing.expect(t, os.write_entire_file(note, transmute([]byte)string("mine")) == nil)
	testing.expect_value(t, usecases.hold_button_remove(s, folder), "")
	testing.expect_value(t, usecases.hold_button(s, folder), usecases.Hold_Button.Missing)
	testing.expect(t, os.exists(note) && !os.exists(fmt.tprintf("%s/Editor", library)))
}

// Two carry a long crate: each has both hands on their end of it all the time.
@(test)
two_carry_one_item :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	one, two := fmt.tprintf("%s/hold/one", folder), fmt.tprintf("%s/hold/two", folder)
	path, _ := prepared(t, s, folder, "crate", {{{-24, -8, 0}, {24, 8, 14}}})
	if !hold_motion(t, one) || !hold_motion(t, two) {
		return
	}
	// The second stands before the first, looks at it, and both walk sideways.
	stand :: proc(folder: string, x, yaw: f32) -> bool {
		data := make([]byte, 75 * 28, context.temp_allocator)
		q := weapon.axis_angle(weapon.UNIT_Z, yaw)
		for i in 0 ..< 75 {
			for v, k in ([7]f32{x, f32(i) * .8, 0, q.x, q.y, q.z, q.w}) {
				endian.unchecked_put_u32le(data[i * 28 + k * 4:], transmute(u32)v)
			}
		}
		return os.write_entire_file(fmt.tprintf("%s/place.f32", folder), data) == nil
	}
	testing.expect(t, stand(one, 0, 0) && stand(two, 74, math.PI))
	session, r, ok := fitted(t, s, one, path, `{"With": "two", "Blocks": [{"To": 0.4, "Kind": "free"}, {"To": 2.5, "Kind": "both", "Ease": 0.3}]}`)
	if !ok {
		return
	}
	low, high := max(f32), min(f32)
	for f in 14 ..< len(r.item) {
		for side in hold.Side {
			// Each palm is on the crate's skin, on the own half of it.
			own := weapon.transform_point(weapon.inverse(r.item[f]), palm_at(&session, &r, side, f))
			n := len(r.partner.motion.skeleton.bones)
			rig := side == .Left ? &r.with.rig.left : &r.with.rig.right
			world := weapon.pose_world_alloc(r.partner.motion.skeleton^, r.partner.motion.locals[f * n:][:n])
			palm := weapon.transform_point(world[rig.hand], rig.palm_center)
			palm = weapon.transform_point(weapon.compose({{74, f32(f) * .8, 0}, weapon.axis_angle(weapon.UNIT_Z, math.PI)}, {palm, weapon.QUAT_IDENTITY}), {}) - {0, f32(f) * .8, 0}
			theirs := weapon.transform_point(weapon.inverse(r.item[f]), palm)
			for at, who in ([2]weapon.Vec3{own, theirs}) {
				off := abs(abs(at.y) - 8)
				testing.expectf(t, off < 1.2, "%s, %v hand: %v in from the side of the crate in frame %d", who == 0 ? "first" : "second", side, off, f)
				testing.expectf(t, who == 0 ? at.x < -10 : at.x > 10, "%s holds the wrong end (%v)", who == 0 ? "first" : "second", at.x)
			}
		}
		low, high = min(low, r.item[f].pos.z), max(high, r.item[f].pos.z)
	}
	testing.expect(t, abs(r.partner.apart) < 8)
	testing.expect_value(t, usecases.hold_result_write(s, &session, &r), "")
	testing.expect(t, os.exists(fmt.tprintf("%s/result.json", two)))
}

// A grip that is put right once is right for the next character too.
@(test)
a_corrected_grip_is_kept_with_the_item :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	document := `{"Main": "right", "Adjust": {"Right": {"Move": [0, 0, -0.5], "Fingers": [0, 0, 0.3, 0, 0]}, "Left": {"Move": [1, 0, 0]}}}`
	session, before, ok := fitted(t, s, session_folder, path, document)
	if !ok {
		return
	}
	testing.expect_value(t, usecases.hold_item_keep(s, &session, 0), "")
	// Along the barrel it stays with the motion.
	testing.expect_value(t, session.document.adjust.hands, [hold.Side]hold.Hand_Adjust{.Left = {move = {1, 0, 0}}, .Right = {}})
	next, after, again := fitted(t, s, session_folder, path, `{"Main": "right", "Adjust": {"Left": {"Move": [1, 0, 0]}}}`)
	if !again {
		return
	}
	testing.expect(t, next.item.kept)
	for x, i in before.motion.locals {
		if !testing.expectf(t, weapon.distance(x.pos, after.motion.locals[i].pos) < .02 && abs(weapon.q_dot(x.rot, after.motion.locals[i].rot)) > .999, "bone %d of frame %d is %v and %v in elsewhere", i % len(before.motion.skeleton.bones), i / len(before.motion.skeleton.bones), abs(weapon.q_dot(x.rot, after.motion.locals[i].rot)), weapon.distance(x.pos, after.motion.locals[i].pos)) {
			break
		}
	}
	// And in the other hand, mirrored.
	left, right := next.item.held[.Human].hands[.Main][.Left], next.item.held[.Human].hands[.Main][.Right]
	testing.expect(t, abs(left.wrist.pos.y + right.wrist.pos.y) < .05 && abs(left.wrist.pos.z - right.wrist.pos.z) < .05)
}

// The index finger is beside the trigger until the rifle is used, or as it is set.
@(test)
the_trigger_finger_goes_where_it_is_set :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	rifle := [?]Block3{RIFLE[0], RIFLE[1], RIFLE[2], RIFLE[3], RIFLE[4], RIFLE[5], RIFLE[6], {{-6.6, -.1, -.4}, {-6.35, .1, .5}}}
	path, item := prepared(t, s, folder, "rifle", rifle[:])
	if !testing.expect(t, item.held[.Human].has_trigger) || !hold_motion(t, session_folder) {
		return
	}
	bent :: proc(session: ^usecases.Hold_Session, r: ^usecases.Hold_Result, f: int) -> f32 {
		n := len(r.motion.skeleton.bones)
		sum: f32
		for finger in session.rig.right.fingers {
			if finger.kind == .Index {
				for b in finger.joints {
					sum += weapon.deg(weapon.q_angle_between(r.motion.skeleton.bones[b].rest.rot, r.motion.locals[f * n + b].rot))
				}
			}
		}
		return sum
	}
	blocks := `"Main": "right", "Blocks": [{"To": 1.2, "Kind": "right"}, {"To": 2.5, "Kind": "use"}]`
	session, own, ok := fitted(t, s, session_folder, path, fmt.tprintf(`{{%s}}`, blocks))
	_, on, on_ok := fitted(t, s, session_folder, path, fmt.tprintf(`{{%s, "Adjust": {{"Trigger": "on"}}}}`, blocks))
	_, moment, moment_ok := fitted(t, s, session_folder, path, fmt.tprintf(`{{%s, "Moments": [{{"At": 0.5, "Width": 0.3, "Adjust": {{"Trigger": "on"}}}}]}}`, blocks))
	if !ok || !on_ok || !moment_ok {
		return
	}
	testing.expectf(t, bent(&session, &own, 60) > bent(&session, &own, 5) + 40, "it is bent %v while carried and %v while used", bent(&session, &own, 5), bent(&session, &own, 60))
	testing.expect(t, abs(bent(&session, &on, 5) - bent(&session, &on, 60)) < 3)
	testing.expect(t, bent(&session, &moment, 15) > bent(&session, &own, 15) + 35 && abs(bent(&session, &moment, 30) - bent(&session, &own, 30)) < 1)
}

// A motion recorded without the gun has it on its side: it is turned about where
// it points, in the same palm.
@(test)
a_gun_in_one_hand_is_turned_upright :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	// Turned over in the hand, as a wrong roll of the mocap does.
	over := `"Main": "right", "Blocks": [{"To": 2.5, "Kind": "right"}], "Adjust": {"Right": {"Turn": [150, 0, 0]}}`
	_, as_is, ok := fitted(t, s, session_folder, path, fmt.tprintf(`{{%s, "Upright": 0}}`, over))
	session, up, up_ok := fitted(t, s, session_folder, path, fmt.tprintf(`{{%s, "Upright": 1}}`, over))
	if !ok || !up_ok {
		return
	}
	top :: proc(x: weapon.XForm) -> f32 {return weapon.rotate(x.rot, {0, 0, 1}).z}
	ahead :: proc(x: weapon.XForm) -> weapon.Vec3 {return weapon.rotate(x.rot, {1, 0, 0})}
	last := len(up.item) - 1
	testing.expectf(t, top(as_is.item[last]) < .3, "it was not turned over (%v)", top(as_is.item[last]))
	testing.expectf(t, top(up.item[last]) > .85, "its top is not up (%v)", top(up.item[last]))
	// Kept off the forearm it may turn a little.
	testing.expect(t, weapon.distance(ahead(up.item[last]), ahead(as_is.item[last])) < .5)
	testing.expect(t, weapon.distance(palm_at(&session, &up, .Right, last), palm_at(&session, &as_is, .Right, last)) < 1)
	testing.expect_value(t, usecases.hold_document_save(s, &session), "")
	again: usecases.Hold_Session
	again.folder = session_folder
	testing.expect_value(t, usecases.hold_document_load(s, &again, context.temp_allocator), "")
	testing.expect_value(t, again.document.upright, 1)
}

// What a part is called says which way is up: a carry handle is on top, a
// pistol grip below.
@(test)
a_carry_handle_is_on_top :: proc(t: ^testing.T) {
	asset: weapon.Weapon_Asset
	asset.mesh.positions = {{0, 0, 4}, {1, 0, 4}, {0, 1, 4}, {0, 0, -4}, {1, 0, -4}, {0, 1, -4}}
	asset.mesh.indices = {0, 1, 2, 3, 4, 5}
	asset.mesh.vertex_bone = {-1, -1, -1, -1, -1, -1}
	asset.mesh.triangle_part = {0, 1}
	asset.mesh.part_names = {"carry_handle", "pistol_grip"}
	hints := weapon.orientation_hints(&asset, {0, 1})
	if testing.expect_value(t, len(hints), 2) {
		testing.expect_value(t, hints[0].side, 1)
		testing.expect_value(t, hints[1].side, -1)
	}
}

// Where the palm of a hand is, in the character's space.
@(private = "file")
palm_at :: proc(session: ^usecases.Hold_Session, r: ^usecases.Hold_Result, side: hold.Side, f: int) -> weapon.Vec3 {
	n := len(r.motion.skeleton.bones)
	rig := side == .Left ? &session.rig.left : &session.rig.right
	return weapon.transform_point(weapon.pose_world_alloc(r.motion.skeleton^, r.motion.locals[f * n:][:n])[rig.hand], rig.palm_center)
}

// It lies in the scene; the hand is on it before it moves, and it is put back
// before the hand goes.
@(test)
a_hand_reaches_for_an_item_and_puts_it_back :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "cup", {{{-1.6, -1.6, 0}, {1.6, 1.6, 4}}}, .Mouth)
	if !hold_motion(t, session_folder) {
		return
	}
	// On a table before the right hand.
	session, r, ok := fitted(t, s, session_folder, path, `{"Main": "right", "Lies": [11, -8, 38, 0, 0, 0, 1], "Blocks": [{"To": 0.6, "Kind": "free"}, {"To": 1.8, "Kind": "right", "Ease": 0.3}, {"To": 2.5, "Kind": "free", "Rest": "back", "Ease": 0.3}]}`)
	if !ok {
		return
	}
	lies := weapon.compose({{11, -8, 38}, weapon.QUAT_IDENTITY}, weapon.inverse(session.item.placed))
	n := len(r.item)
	for i in 0 ..< 18 {
		testing.expectf(t, weapon.distance(r.item[i].pos, lies.pos) < .02, "it moves %v in before the hand has it, in frame %d", weapon.distance(r.item[i].pos, lies.pos), i)
	}
	grip := session.item.held[.Human].hands[.Main][.Right].wrist
	on := weapon.transform_point(weapon.compose(r.item[18], grip), session.rig.right.palm_center)
	testing.expectf(t, weapon.distance(palm_at(&session, &r, .Right, 18), on) < .5, "the palm is %v in from it when it is taken", weapon.distance(palm_at(&session, &r, .Right, 18), on))
	testing.expect(t, weapon.distance(r.item[36].pos, lies.pos) > 3)
	for i in 54 ..< n {
		testing.expectf(t, weapon.distance(r.item[i].pos, lies.pos) < .02, "it is %v in from its place after it was put back, in frame %d", weapon.distance(r.item[i].pos, lies.pos), i)
	}
	for x, i in r.item[1:] {
		step := weapon.distance(x.pos, r.item[i].pos)
		testing.expectf(t, step < 5, "it moves %v in into frame %d", step, i + 1)
	}
	// Without a word about the time, it is taken when the hand comes to it.
	_, found, found_ok := fitted(t, s, session_folder, path, `{"Main": "right", "Lies": [11, -8, 38, 0, 0, 0, 1]}`)
	testing.expect(t, found_ok && found.blocks[0].kind == .Free && found.blocks[0].to > .5 && len(found.blocks) > 1)
}

@(test)
each_hand_holds_an_item_of_its_own :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	sword, _ := prepared(t, s, folder, "sword", {{{-4, -.5, -.6}, {4, .5, .6}}, {{4, -.4, -3}, {5, .4, 3}}, {{5, -.15, -1}, {38, .15, 1}}}, nil, .Melee)
	cup, _ := prepared(t, s, folder, "cup", {{{-1.6, -1.6, 0}, {1.6, 1.6, 4}}}, .Mouth)
	if !hold_motion(t, session_folder) {
		return
	}
	session, r, ok := fitted(t, s, session_folder, sword, fmt.tprintf(`{{"Main": "right", "Item": %q, "Other": {{"Item": %q, "Adjust": {{"Move": [0, 0, 1]}}}}}}`, sword, cup))
	if !ok || !testing.expect(t, r.has_other) {
		return
	}
	testing.expect_value(t, r.main, hold.Side.Right)
	testing.expect_value(t, r.other.main, hold.Side.Left)
	for pair in ([2]struct {
			fitted: ^hold.Result,
			item:   ^usecases.Hold_Item,
			side:   hold.Side,
			rig:    ^weapon.Hand_Rig,
		}{{&r.first, &session.item, .Right, &session.rig.right}, {&r.other, &session.other.item, .Left, &session.rig.left}}) {
		grip := pair.item.held[.Human].hands[.Main][pair.side].wrist
		for f in 0 ..< len(r.item) {
			gap := weapon.distance(palm_at(&session, &r, pair.side, f), weapon.transform_point(weapon.compose(pair.fitted.item[f], grip), pair.rig.palm_center))
			testing.expectf(t, gap < .6, "the %v palm is %v in off its item in frame %d", pair.side, gap, f)
		}
	}
	// A hold that says its hand and no main hand, as older ones do: the other
	// item is in the other one.
	for side in ([2]string{"left", "right"}) {
		_, old, old_ok := fitted(t, s, session_folder, sword, fmt.tprintf(`{{"Item": %q, "Blocks": [{{"To": 1.2, "Kind": %q}}, {{"To": 2.5, "Kind": %q}}], "Other": {{"Item": %q}}}}`, sword, side, side, cup))
		if old_ok {
			testing.expect_value(t, old.main, side == "left" ? hold.Side.Left : hold.Side.Right)
			testing.expect_value(t, old.other.main, side == "left" ? hold.Side.Right : hold.Side.Left)
		}
	}
	// Automatic is the same hand for the fit and for who swaps them, whatever is set.
	for kind in ([3]string{"both", "use", "left"}) {
		for hangs in ([2]hold.Side{.Left, .Right}) {
			os.remove(fmt.tprintf("%s/hold.json", session_folder))
			document := fmt.tprintf(`{{"Item": %q, "Blocks": [{{"To": 2.5, "Kind": %q}}], "Other": {{"Item": %q}}}}`, sword, kind, cup)
			testing.expect(t, os.write_entire_file(fmt.tprintf("%s/hold.json", session_folder), transmute([]byte)document) == nil)
			both, problem := usecases.hold_session_read(s, session_folder, context.temp_allocator)
			testing.expect_value(t, problem, "")
			both.fallback = hangs
			made, fit_problem := usecases.hold_session_fit(s, &both, context.temp_allocator)
			testing.expect_value(t, fit_problem, "")
			testing.expect_value(t, made.main, usecases.hold_main(&both))
			testing.expect_value(t, made.other.main, made.main == .Left ? hold.Side.Right : hold.Side.Left)
		}
	}
	// The file keeps the second item, and both come out for s&box.
	testing.expect_value(t, usecases.hold_document_save(s, &session), "")
	again: usecases.Hold_Session
	again.folder = session_folder
	testing.expect_value(t, usecases.hold_document_load(s, &again, context.temp_allocator), "")
	testing.expect_value(t, again.other.item_path, cup)
	testing.expect_value(t, again.other.document.adjust.move, weapon.Vec3{0, 0, 1})
	testing.expect_value(t, usecases.hold_result_write(s, &session, &r), "")
	more, _ := os.read_entire_file(fmt.tprintf("%s/more.f32", session_folder), context.temp_allocator)
	testing.expect_value(t, len(more), len(r.item) * 28)
	to := fmt.tprintf("%s/two.glb", folder)
	testing.expect_value(t, usecases.hold_animation_write(s, &session, &r, to), "")
	testing.expect_value(t, usecases.hold_session_start(s, to, "", fmt.tprintf("%s/two", folder)), "")
	read, error := usecases.hold_session_read(s, fmt.tprintf("%s/two", folder), context.temp_allocator)
	testing.expect_value(t, error, "")
	m := len(read.motion.skeleton.bones)
	world := weapon.pose_world_alloc(read.motion.skeleton^, read.motion.locals[40 * m:][:m])
	left := world[weapon.index_of(read.motion.skeleton^, usecases.hold_carrier(&read, .Left))]
	testing.expect(t, weapon.distance(left.pos, usecases.hold_model_at(&session.other.item, r.other.item[40]).pos) < .05)
}

// The main hand of two items is chosen: they change hands with what is set for
// each, once.
@(test)
two_items_change_hands_with_what_is_set :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	rifle, _ := prepared(t, s, folder, "rifle", RIFLE)
	cup, _ := prepared(t, s, folder, "cup", {{{-1.6, -1.6, 0}, {1.6, 1.6, 4}}}, .Mouth)
	if !hold_motion(t, folder) {
		return
	}
	session, r, ok := fitted(t, s, folder, rifle, fmt.tprintf(`{{"Main": "right", "Item": %q, "Adjust": {{"Right": {{"Move": [1, 2, 3], "Turn": [4, 5, 6]}}}}, "Other": {{"Item": %q, "Adjust": {{"Left": {{"Move": [0, 1, 0]}}}}}}}}`, rifle, cup))
	if !ok {
		return
	}
	testing.expect_value(t, r.main, hold.Side.Right)
	first, second := &session.document.adjust.hands, &session.other.document.adjust.hands
	set := first[.Right]
	testing.expect_value(t, set.move, weapon.Vec3{1, 2, 3})
	// The hand it is in already.
	testing.expect(t, !usecases.hold_main_set(&session, .Right))
	testing.expect_value(t, first[.Right], set)
	testing.expect(t, usecases.hold_main_set(&session, .Left))
	testing.expect_value(t, first[.Left].move, weapon.Vec3{1, -2, 3})
	testing.expect_value(t, first[.Left].turn, weapon.Vec3{-4, 5, -6})
	testing.expect_value(t, first[.Right].move, weapon.Vec3{})
	testing.expect_value(t, second[.Right].move, weapon.Vec3{0, -1, 0})
	testing.expect_value(t, second[.Left].move, weapon.Vec3{})
	// Automatic is the hand it hangs from, here the right one again.
	testing.expect(t, usecases.hold_main_set(&session, nil))
	testing.expect_value(t, first[.Right], set)
	testing.expect_value(t, second[.Left].move, weapon.Vec3{0, 1, 0})
	// It stays there when holds are set by hand, whatever the motion looks like.
	for side in hold.Side {
		session.fallback = side
		session.document.blocks = {}
		found, error := usecases.hold_session_fit(s, &session, context.temp_allocator)
		testing.expect_value(t, error, "")
		testing.expect_value(t, found.main, side)
		session.document.blocks = found.blocks
		again, again_error := usecases.hold_session_fit(s, &session, context.temp_allocator)
		testing.expect_value(t, again_error, "")
		testing.expect_value(t, again.main, side)
	}
}

// A reload: the left hand takes the magazine to the hip and brings it back.
@(test)
a_hand_takes_a_part_away_and_brings_it_back :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	session_folder := fmt.tprintf("%s/session", folder)
	path, _ := prepared(t, s, folder, "rifle", RIFLE)
	if !hold_motion(t, session_folder) {
		return
	}
	document := `{"Main": "right", "Blocks": [{"To": 2.5, "Kind": "right"}],
		"Actions": [{"At": 1.55, "Stay": 0.05, "Ease": 0.3, "Side": "left", "Place": "item", "Spot": [-2.7, 0.5, -4]}, {"At": 1.9, "Stay": 0.05, "Ease": 0.3, "Side": "left", "Place": "hip"}, {"At": 2.25, "Stay": 0.1, "Ease": 0.3, "Side": "left", "Place": "item", "Spot": [-2.7, 0.5, -4]}],
		"Parts": [{"Part": "magazine", "At": 1.6, "Stay": 0.7, "Hand": "left"}, {"Part": "bolt", "At": 0.5, "Stay": 0.1, "Ease": 0.05, "Move": [-2, 0, 0]}]}`
	session, r, ok := fitted(t, s, session_folder, path, document)
	if !ok || !testing.expect_value(t, len(r.parts), 2) {
		return
	}
	n := len(r.item)
	for f in ([2]int{47, 68}) {
		at := weapon.transform_point(r.item[f], {-2.7, .5, -4})
		testing.expectf(t, weapon.distance(palm_at(&session, &r, .Left, f), at) < 1.2, "the hand is %v in from the magazine in frame %d", weapon.distance(palm_at(&session, &r, .Left, f), at), f)
	}
	magazine, bolt := r.moved[:n], r.moved[n:]
	testing.expect_value(t, magazine[10], weapon.XFORM_IDENTITY)
	testing.expect_value(t, magazine[n - 1], weapon.XFORM_IDENTITY)
	// While it is away it stays in the hand as it was taken.
	in_hand :: proc(session: ^usecases.Hold_Session, r: ^usecases.Hold_Result, moved: weapon.XForm, f: int) -> f32 {
		return weapon.distance(palm_at(session, r, .Left, f), weapon.transform_point(weapon.compose(r.item[f], moved), {-2.7, 0, -3}))
	}
	start := in_hand(&session, &r, magazine[48], 48)
	for f in 48 ..= 68 {
		testing.expectf(t, abs(in_hand(&session, &r, magazine[f], f) - start) < .25, "the magazine slips %v in in the hand in frame %d", abs(in_hand(&session, &r, magazine[f], f) - start), f)
	}
	testing.expect(t, weapon.length(magazine[57].pos) > 5)
	testing.expect(t, abs(bolt[17].pos.x + 2) < .01)
	testing.expect_value(t, bolt[30], weapon.XFORM_IDENTITY)
	for f in 1 ..< n {
		step := weapon.distance(palm_at(&session, &r, .Left, f), palm_at(&session, &r, .Left, f - 1))
		testing.expectf(t, step < 6, "the hand jumps %v in into frame %d", step, f)
	}
	// All of it survives the file.
	testing.expect_value(t, usecases.hold_document_save(s, &session), "")
	again: usecases.Hold_Session
	again.folder = session_folder
	testing.expect_value(t, usecases.hold_document_load(s, &again, context.temp_allocator), "")
	testing.expect_value(t, len(again.document.actions), 3)
	testing.expect_value(t, again.document.actions[1], session.document.actions[1])
	testing.expect_value(t, again.document.parts[0].part, "magazine")
	testing.expect_value(t, again.document.parts[0].hand, session.document.parts[0].hand)
	testing.expect_value(t, again.document.parts[1].move, weapon.Vec3{-2, 0, 0})
}

// What s&box writes of its movie: a character to click has a folder inside the
// project, and one that is asked for is named by it.
// What s&box writes of a character and its movement for clean_motion: the
// standing Human of hold_motion, moved on by change.
@(private = "file")
Moved :: struct {
	names:  []string,
	frames: int,
	data:   []byte,
}

@(private = "file")
moved_at :: proc(m: ^Moved, f, bone: int) -> (x: weapon.XForm) {
	v: [7]f32
	for &value, k in v {
		value = transmute(f32)endian.unchecked_get_u32le(m.data[(f * len(m.names) + bone) * 28 + k * 4:])
	}
	return {{v[0], v[1], v[2]}, weapon.quat(v[3], v[4], v[5], v[6])}
}

@(private = "file")
moved_put :: proc(m: ^Moved, f, bone: int, x: weapon.XForm) {
	for value, k in ([7]f32{x.pos.x, x.pos.y, x.pos.z, x.rot.x, x.rot.y, x.rot.z, x.rot.w}) {
		endian.unchecked_put_u32le(m.data[(f * len(m.names) + bone) * 28 + k * 4:], transmute(u32)value)
	}
}

@(private = "file")
moved_world :: proc(m: ^Moved, skeleton: ^weapon.Skeleton, f: int, name: string) -> (x: weapon.XForm) {
	x = weapon.XFORM_IDENTITY
	for i := weapon.index_of(skeleton^, name); i >= 0; i = skeleton.bones[i].parent {
		x = weapon.compose(moved_at(m, f, i), x)
	}
	return
}

@(private = "file")
moved_write :: proc(folder: string, m: ^Moved) -> bool {
	b := strings.builder_make(context.temp_allocator)
	fmt.sbprintf(&b, `{{"Version": 1, "Fps": 30, "Frames": %d, "Name": "", "Bones": [`, m.frames)
	for name, i in m.names {
		fmt.sbprintf(&b, `%s"%s"`, i > 0 ? ", " : "", name)
	}
	strings.write_string(&b, "]}")
	return os.write_entire_file(fmt.tprintf("%s/moves.f32", folder), m.data) == nil && os.write_entire_file(fmt.tprintf("%s/moves.json", folder), transmute([]byte)strings.to_string(b)) == nil
}

// The Human standing for so many frames, and its skeleton.json in folder.
@(private = "file")
standing_moves :: proc(t: ^testing.T, folder: string, frames: int) -> (m: Moved, skeleton: ^weapon.Skeleton) {
	testing.expect(t, hold_motion(t, folder))
	text, _ := os.read_entire_file(fmt.tprintf("%s/motion.json", folder), context.temp_allocator)
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/skeleton.json", folder), text) == nil)
	human, _ := weapon.character_load(.Human, context.temp_allocator)
	skeleton = new_clone(human.skeleton, context.temp_allocator)
	m = {make([]string, len(skeleton.bones), context.temp_allocator), frames, make([]byte, frames * len(skeleton.bones) * 28, context.temp_allocator)}
	for bone, i in skeleton.bones {
		m.names[i] = bone.name
		for f in 0 ..< frames {
			moved_put(&m, f, i, bone.rest)
		}
	}
	return
}

@(private = "file")
cleaned :: proc(t: ^testing.T, s: usecases.Services, folder: string, m: ^Moved, feet, calm: f32) -> (out: Moved, r: usecases.Clean_Result) {
	testing.expect(t, moved_write(folder, m))
	error: string
	r, error = usecases.clean_motion(s, folder, feet, calm, allocator = context.temp_allocator)
	testing.expect_value(t, error, "")
	data, _ := os.read_entire_file(fmt.tprintf("%s/clean.f32", folder), context.temp_allocator)
	testing.expect_value(t, len(data), len(m.data))
	return {m.names, m.frames, data}, r
}

@(test)
shaking_goes_and_a_fast_move_stays :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	m, skeleton := standing_moves(t, folder, 90)
	arm := weapon.index_of(skeleton^, "arm_upper_R")
	for bone, i in skeleton.bones {
		for f in 0 ..< m.frames {
			x := bone.rest
			// Trembles by a degree and a half, another way in every bone.
			shake := math.to_radians(f32(1.5)) * math.sin(f32(f * 97 + i * 31))
			x.rot = weapon.q_mul(x.rot, weapon.quat(0, math.sin(shake / 2), 0, math.cos(shake / 2)))
			if i == arm {
				// Up by 70 degrees and back within a third of a second.
				a := math.to_radians(f32(70)) * max(0, 1 - abs(f32(f) - 45) / 5)
				x.rot = weapon.q_mul(bone.rest.rot, weapon.quat(0, math.sin(a / 2), 0, math.cos(a / 2)))
			}
			moved_put(&m, f, i, x)
		}
	}
	out, _ := cleaned(t, s, folder, &m, 0, .5)
	shaking :: proc(m: ^Moved, skeleton: ^weapon.Skeleton) -> (sum: f32) {
		for f in 1 ..< m.frames - 1 {
			a, b, c := moved_world(m, skeleton, f - 1, "head").pos, moved_world(m, skeleton, f, "head").pos, moved_world(m, skeleton, f + 1, "head").pos
			sum += weapon.length(a + c - b * 2)
		}
		return
	}
	before, after := shaking(&m, skeleton), shaking(&out, skeleton)
	testing.expectf(t, after < before / 8, "the head shakes %v, before %v", after, before)
	was, is := moved_at(&m, 45, arm).rot, moved_at(&out, 45, arm).rot
	testing.expectf(t, weapon.deg(weapon.q_angle_between(was, is)) < 4, "the arm is %v degrees short", weapon.deg(weapon.q_angle_between(was, is)))
}

@(test)
sliding_feet_stand_still :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	m, skeleton := standing_moves(t, folder, 90)
	pelvis := weapon.index_of(skeleton^, "pelvis")
	for f in 0 ..< m.frames {
		x := skeleton.bones[pelvis].rest
		x.pos.x += 1.5 * math.sin(f32(f) / 30 * 2)
		moved_put(&m, f, pelvis, x)
	}
	path :: proc(m: ^Moved, skeleton: ^weapon.Skeleton) -> (sum: f32) {
		for f in 1 ..< m.frames {
			sum += weapon.distance(moved_world(m, skeleton, f, "ankle_L").pos, moved_world(m, skeleton, f - 1, "ankle_L").pos)
		}
		return
	}
	out, r := cleaned(t, s, folder, &m, .5, 0)
	testing.expectf(t, path(&m, skeleton) > 2, "slides %v", path(&m, skeleton))
	testing.expectf(t, path(&out, skeleton) < .3, "still slides %v", path(&out, skeleton))
	testing.expect(t, r.steps > 0 && r.slides < r.slid)
	// The body keeps its sway.
	was, is := moved_world(&m, skeleton, 24, "head").pos, moved_world(&out, skeleton, 24, "head").pos
	testing.expectf(t, weapon.distance(was, is) < .6, "the head is %v away", weapon.distance(was, is))
	// Nothing asked, nothing changed.
	same, _ := cleaned(t, s, folder, &m, 0, 0)
	for f in 0 ..< m.frames {
		testing.expect(t, weapon.distance(moved_world(&m, skeleton, f, "head").pos, moved_world(&same, skeleton, f, "head").pos) < 1e-3)
	}
	// One that fails does not leave the last result to be shown.
	testing.expect(t, os.write_entire_file(fmt.tprintf("%s/moves.f32", folder), m.data[:100]) == nil)
	_, error := usecases.clean_motion(s, folder, .5, .5, allocator = context.temp_allocator)
	testing.expect(t, error != "" && !os.exists(fmt.tprintf("%s/clean.json", folder)))
}

@(test)
stairs_and_jumps_keep_their_height :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	m, skeleton := standing_moves(t, folder, 120)
	pelvis := weapon.index_of(skeleton^, "pelvis")
	for f in 0 ..< m.frames {
		x := skeleton.bones[pelvis].rest
		// Slides, stands on a step 8 inches up from frame 30 to 60, and jumps 20 inches from frame 80 to 100.
		x.pos.x += .8 * math.sin(f32(f) / 30 * 2)
		x.pos.z += 8 * clamp(min(f32(f - 24), f32(66 - f)) / 6, 0, 1)
		if air := (f32(f) - 90) / 10; abs(air) < 1 {
			x.pos.z += 20 * (1 - air * air)
		}
		moved_put(&m, f, pelvis, x)
	}
	for feet in ([]f32{.5, 1}) {
		out, _ := cleaned(t, s, folder, &m, feet, 0)
		for f in ([]int{10, 45, 90, 115}) {
			was, is := moved_world(&m, skeleton, f, "ankle_L").pos, moved_world(&out, skeleton, f, "ankle_L").pos
			testing.expectf(t, abs(was.z - is.z) < .5, "feet %v: the foot is %v high in frame %d, not %v", feet, is.z, f, was.z)
		}
		a, b := moved_world(&out, skeleton, 34, "ankle_L").pos, moved_world(&out, skeleton, 56, "ankle_L").pos
		testing.expectf(t, weapon.distance(a, b) < .1, "feet %v: it slides %v on the step", feet, weapon.distance(a, b))
	}
}

@(test)
a_foot_lifted_slowly_is_not_held_down :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	m, skeleton := standing_moves(t, folder, 120)
	thigh, knee := weapon.index_of(skeleton^, "leg_upper_L"), weapon.index_of(skeleton^, "leg_lower_L")
	for f in 0 ..< m.frames {
		// Up within 1.5 seconds, and held there.
		w := clamp((f32(f) - 30) / 45, 0, 1)
		w = w * w * (3 - 2 * w)
		a := math.to_radians(f32(50)) * w
		moved_put(&m, f, thigh, {skeleton.bones[thigh].rest.pos, weapon.q_mul(skeleton.bones[thigh].rest.rot, weapon.quat(0, 0, math.sin(a / 2), math.cos(a / 2)))})
		moved_put(&m, f, knee, {skeleton.bones[knee].rest.pos, weapon.q_mul(skeleton.bones[knee].rest.rot, weapon.quat(0, 0, -math.sin(a), math.cos(a)))})
	}
	lifted := moved_world(&m, skeleton, 110, "ankle_L").pos.z - moved_world(&m, skeleton, 10, "ankle_L").pos.z
	testing.expectf(t, lifted > 4, "it is lifted by %v", lifted)
	for feet in ([]f32{.5, 1}) {
		out, _ := cleaned(t, s, folder, &m, feet, 0)
		for f in ([]int{10, 40, 52, 65, 110}) {
			was, is := moved_world(&m, skeleton, f, "ankle_L").pos, moved_world(&out, skeleton, f, "ankle_L").pos
			testing.expectf(t, weapon.distance(was, is) < .7, "feet %v: the foot is %v away in frame %d", feet, weapon.distance(was, is), f)
		}
	}
}

@(test)
an_animation_is_sent_to_a_character :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	_, skeleton := standing_moves(t, folder, 1)
	item, _ := prepared(t, s, folder, "rifle", RIFLE)
	session, result, ok := fitted(t, s, folder, item)
	if !ok {
		return
	}
	file := fmt.tprintf("%s/saved.glb", folder)
	testing.expect_value(t, usecases.hold_animation_write(s, &session, &result, file, true), "")
	r, error := usecases.send_clip(s, file, "", folder, allocator = context.temp_allocator)
	if !testing.expect_value(t, error, "") {
		return
	}
	testing.expect(t, r.as_is)
	testing.expect_value(t, r.frames, session.motion.frames)
	data, _ := os.read_entire_file(fmt.tprintf("%s/send.f32", folder), context.temp_allocator)
	names := make([]string, len(skeleton.bones), context.temp_allocator)
	for bone, i in skeleton.bones {
		names[i] = bone.name
	}
	if !testing.expect_value(t, len(data), r.frames * len(names) * 28) {
		return
	}
	sent := Moved{names, r.frames, data}
	motion, _ := os.read_entire_file(fmt.tprintf("%s/motion.f32", folder), context.temp_allocator)
	was := Moved{names, r.frames, motion}
	for name in ([]string{"pelvis", "head", "ankle_L"}) {
		a, b := moved_world(&was, skeleton, r.frames - 1, name).pos, moved_world(&sent, skeleton, r.frames - 1, name).pos
		testing.expectf(t, weapon.distance(a, b) < .05, "%s is %v away", name, weapon.distance(a, b))
	}
	// A part of it.
	part, part_error := usecases.send_clip(s, file, "", folder, 1, 2, allocator = context.temp_allocator)
	testing.expect_value(t, part_error, "")
	testing.expect_value(t, part.frames, 31)
	_, missing := usecases.send_clip(s, file, "nothing", folder, allocator = context.temp_allocator)
	testing.expect(t, strings.contains(missing, "nothing") && !os.exists(fmt.tprintf("%s/send.json", folder)))
}

// Characters of Source games: some are built lying on their back, and some have
// the spine beside the hips.
@(test)
an_animation_is_sent_to_a_source_character :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	_, human := standing_moves(t, folder, 1)
	// The human walks off along X.
	path := fmt.tprintf("%s/motion.f32", folder)
	motion, _ := os.read_entire_file(path, context.temp_allocator)
	n := len(human.bones)
	hips := weapon.index_of(human^, "pelvis")
	for f in 0 ..< len(motion) / (n * 28) {
		x, _ := endian.get_f32(motion[(f * n + hips) * 28:], .Little)
		endian.unchecked_put_u32le(motion[(f * n + hips) * 28:], transmute(u32)(x + f32(f)))
	}
	testing.expect(t, os.write_entire_file(path, motion) == nil)
	item, _ := prepared(t, s, folder, "rifle", RIFLE)
	session, result, ok := fitted(t, s, folder, item)
	if !ok {
		return
	}
	file := fmt.tprintf("%s/saved.glb", folder)
	testing.expect_value(t, usecases.hold_animation_write(s, &session, &result, file, true), "")
	names := [?][3]string {
		{"pelvis", "Pelvis", ""},
		{"spine_0", "Spine", "Pelvis"},
		{"spine_1", "Spine1", "Spine"},
		{"spine_2", "Spine2", "Spine1"},
		{"neck_0", "Neck1", "Spine2"},
		{"head", "Head1", "Neck1"},
		{"clavicle_L", "L_Clavicle", "Spine2"},
		{"arm_upper_L", "L_UpperArm", "L_Clavicle"},
		{"arm_lower_L", "L_Forearm", "L_UpperArm"},
		{"hand_L", "L_Hand", "L_Forearm"},
		{"clavicle_R", "R_Clavicle", "Spine2"},
		{"arm_upper_R", "R_UpperArm", "R_Clavicle"},
		{"arm_lower_R", "R_Forearm", "R_UpperArm"},
		{"hand_R", "R_Hand", "R_Forearm"},
		{"leg_upper_L", "L_Thigh", "Pelvis"},
		{"leg_lower_L", "L_Calf", "L_Thigh"},
		{"ankle_L", "L_Foot", "L_Calf"},
		{"ball_L", "L_Toe0", "L_Foot"},
		{"leg_upper_R", "R_Thigh", "Pelvis"},
		{"leg_lower_R", "R_Calf", "R_Thigh"},
		{"ankle_R", "R_Foot", "R_Calf"},
		{"ball_R", "R_Toe0", "R_Foot"},
	}
	for lying in ([2]bool{true, false}) {
		// The other one has both on a bone of their own.
		defs := make([dynamic]weapon.Bone_Def, context.temp_allocator)
		if !lying {
			append(&defs, weapon.Bone_Def{"ValveBiped.Bip01", "", weapon.XFORM_IDENTITY})
		}
		built := weapon.XForm{{}, lying ? weapon.quat(0, -.70710678, 0, .70710678) : weapon.QUAT_IDENTITY}
		world_of :: proc(human: ^weapon.Skeleton, names: [][3]string, name: string) -> weapon.XForm {
			for row in names {
				if row[1] == name {
					return human.rest_world[weapon.index_of(human^, row[0])]
				}
			}
			return weapon.XFORM_IDENTITY
		}
		for row in names {
			world := weapon.compose(built, world_of(human, names[:], row[1]))
			above := row[2]
			if !lying && (above == "" || row[1] == "Spine") {
				append(&defs, weapon.Bone_Def{fmt.tprintf("ValveBiped.Bip01_%s", row[1]), "ValveBiped.Bip01", world})
				continue
			}
			rest := above == "" ? world : weapon.compose(weapon.inverse(weapon.compose(built, world_of(human, names[:], above))), world)
			append(&defs, weapon.Bone_Def{fmt.tprintf("ValveBiped.Bip01_%s", row[1]), above == "" ? "" : fmt.tprintf("ValveBiped.Bip01_%s", above), rest})
		}
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"Version": 1, "Model": "", "Bones": [`)
		moved_names := make([]string, len(defs), context.temp_allocator)
		for d, i in defs {
			moved_names[i] = d.name
			r := d.rest
			fmt.sbprintf(&b, `%s{{"Name": "%s", "Parent": "%s", "Rest": [%v, %v, %v, %v, %v, %v, %v]}}`, i > 0 ? ", " : "", d.name, d.parent, r.pos.x, r.pos.y, r.pos.z, r.rot.x, r.rot.y, r.rot.z, r.rot.w)
		}
		strings.write_string(&b, "]}")
		testing.expect(t, os.write_entire_file(fmt.tprintf("%s/skeleton.json", folder), transmute([]byte)strings.to_string(b)) == nil)
		r, error := usecases.send_clip(s, file, "", folder, allocator = context.temp_allocator)
		if !testing.expect_value(t, error, "") {
			return
		}
		skeleton, skeleton_error := weapon.skeleton_create(defs[:], context.temp_allocator)
		testing.expect_value(t, skeleton_error, "")
		data, _ := os.read_entire_file(fmt.tprintf("%s/send.f32", folder), context.temp_allocator)
		sent := Moved{moved_names, r.frames, data}
		first, last := moved_world(&sent, &skeleton, 0, "ValveBiped.Bip01_Pelvis").pos, moved_world(&sent, &skeleton, r.frames - 1, "ValveBiped.Bip01_Pelvis").pos
		testing.expectf(t, last.x - first.x > 40 && abs(last.z - first.z) < 4, "lying %v: it goes from %v to %v", lying, first, last)
		for f in ([2]int{0, r.frames - 1}) {
			pelvis := moved_world(&sent, &skeleton, f, "ValveBiped.Bip01_Pelvis").pos
			head := moved_world(&sent, &skeleton, f, "ValveBiped.Bip01_Head1").pos
			foot := moved_world(&sent, &skeleton, f, "ValveBiped.Bip01_L_Foot").pos
			testing.expectf(t, head.z - pelvis.z > 20 && weapon.distance(head, pelvis) < 32 && foot.z > 0 && foot.z < 12, "lying %v frame %d: head %v, hips %v, foot %v", lying, f, head, pelvis, foot)
		}
	}
}

@(test)
the_characters_of_the_open_movie_are_listed :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	testing.expect_value(t, usecases.hold_live_text(s, folder, context.temp_allocator), "")
	root := fmt.tprintf("%s/.toolgun/hold", folder)
	testing.expect(t, os.make_directory_all(root) == nil)
	list := fmt.tprintf("%s/characters.json", root)
	text := `{"Version":1,"Message":null,"Characters":[{"Name":"Soldier","Id":"0af351dfbaf1","Holds":"crate","Why":null},{"Name":"human","Id":"","Holds":null,"Why":"Not yet.","Object":"77aa"},{"Name":"outside","Id":"../../x","Holds":null,"Why":null}],"Movies":[{"Id":"51","Name":"intro","Scene":"town","Current":true},{"Id":"52","Name":"outro","Scene":"beach","Current":false},{"Name":"no id"}]}`
	testing.expect(t, os.write_entire_file(list, transmute([]byte)text) == nil)
	read := usecases.hold_live_text(s, folder, context.temp_allocator)
	testing.expect_value(t, read, text)
	live := usecases.hold_live_parse(folder, read)
	defer usecases.hold_live_delete(&live)
	if !testing.expect_value(t, len(live.characters), 3) {
		return
	}
	testing.expect_value(t, live.characters[0].holds, "crate")
	{
		// Each window finds its own answer, also from a project with the button of an older version.
		two := usecases.hold_live_parse(folder, `{"Message":"No.","Pending":true,"Answers":[{"Request":"a 1","Message":null},{"Request":"b 2 movie","Message":"No."}]}`, context.temp_allocator)
		message, answered := usecases.hold_live_answer(&two, "a 1")
		testing.expect(t, two.pending && answered && message == "")
		message, answered = usecases.hold_live_answer(&two, "b 2 movie")
		testing.expect(t, answered && message == "No.")
		_, answered = usecases.hold_live_answer(&two, "")
		testing.expect(t, !answered)
		old := usecases.hold_live_parse(folder, `{"Request":"a 1","Message":"Why."}`, context.temp_allocator)
		message, answered = usecases.hold_live_answer(&old, "a 1")
		testing.expect(t, !old.pending && answered && message == "Why.")
	}
	testing.expect_value(t, live.characters[1].folder, "")
	testing.expect_value(t, live.characters[1].why, "Not yet.")
	{
		request, sent := usecases.hold_ask_add(s, folder, live.characters[1].object, context.temp_allocator)
		testing.expect(t, sent && strings.has_prefix(request, "77aa ") && strings.has_suffix(request, " add"))
	}
	testing.expect_value(t, live.characters[2].folder, "")
	if testing.expect_value(t, len(live.movies), 2) {
		testing.expect_value(t, live.movies[0], usecases.Hold_Live_Movie{"51", "intro", "town", true})
		testing.expect(t, live.movies[1].scene == "beach" && !live.movies[1].current)
		request, sent := usecases.hold_ask_movie(s, folder, live.movies[1].id, context.temp_allocator)
		asked, _ := os.read_entire_file(fmt.tprintf("%s/ask.txt", root), context.temp_allocator)
		testing.expect(t, sent && strings.has_prefix(request, "52 ") && strings.has_suffix(request, " movie"))
		testing.expect_value(t, string(asked), request)
	}
	request, sent := usecases.hold_ask(s, live.characters[0].folder, context.temp_allocator)
	testing.expect(t, sent && strings.has_prefix(request, "0af351dfbaf1 "))
	asked, _ := os.read_entire_file(fmt.tprintf("%s/ask.txt", root), context.temp_allocator)
	testing.expect_value(t, string(asked), request)
	{
		apply, written := usecases.hold_ask_apply(s, live.characters[0].folder, context.temp_allocator)
		testing.expect(t, written && strings.has_prefix(apply, "0af351dfbaf1 ") && strings.has_suffix(apply, " apply"))
	}
	request, sent = usecases.hold_ask(s, live.characters[0].folder, context.temp_allocator)
	testing.expect(t, sent)
	usecases.hold_ask_back(s, folder, "of another window")
	testing.expect(t, os.exists(fmt.tprintf("%s/ask.txt", root)))
	usecases.hold_ask_back(s, folder, request)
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
