package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/formats/gltf"
import "../src/formats/model"
import "../src/formats/texture"
import "../src/jsondoc"
import "../src/presenters"
import "../src/usecases"

// A weapon's sounds and effects, throwables and skins.

@(private = "file")
RIFLE := [][2][3]f32{{{-0.02, 0, -0.1}, {0.02, 0.07, 0.25}}, {{-0.008, 0.03, 0.25}, {0.008, 0.046, 0.55}}, {{-0.015, -0.03, -0.35}, {0.015, 0.05, -0.1}}, {{-0.014, -0.1, -0.08}, {0.014, 0, -0.04}}, {{-0.012, -0.14, 0.06}, {0.012, 0, 0.12}}}

@(private = "file")
project_make :: proc(t: ^testing.T) -> string {
	project := temp_folder(t)
	_ = os.make_directory_all(fmt.tprintf("%s/Assets/effects", project))
	return project
}

@(private = "file")
baked_text :: proc(project, path: string) -> string {
	return read_text(fmt.tprintf("%s/Assets/%s", project, path))
}

// The weapon component of a baked prefab.
@(private = "file")
baked_component :: proc(t: ^testing.T, project, prefab: string) -> jsondoc.Object {
	value, _, ok := jsondoc.parse(baked_text(project, prefab))
	testing.expectf(t, ok, "%s does not parse", prefab)
	document, _ := value.(jsondoc.Object)
	root, _ := jsondoc.get(document, "RootObject")
	components, _ := jsondoc.get(root.(jsondoc.Object) or_else nil, "Components")
	return (components.(jsondoc.Array) or_else nil)[0].(jsondoc.Object)
}

@(private = "file")
text_of :: proc(o: jsondoc.Object, key: string) -> string {
	v, _ := jsondoc.get(o, key)
	#partial switch x in v {
	case string: return x
	case jsondoc.Number: return string(x)
	}
	return ""
}

@(test)
sounds_and_skins_on_the_command_line_are_checked :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	sounds, problem := weapon.sounds_parse(`fire=a.wav,"b,1.ogg";dry=off;reload=auto`)
	testing.expect_value(t, problem, "")
	fire := sounds[.Fire].? or_else {}
	testing.expect(t, fire.use == .Files && len(fire.files) == 2 && fire.files[1] == "b,1.ogg")
	testing.expect_value(t, (sounds[.Dry].? or_else {}).use, weapon.Character_Files.Off)
	_, touched := sounds[.Bolt].?
	testing.expect(t, !touched, "a sound that was not named was set")
	for bad in ([]string{"boom=a.wav", "fire=a.txt", "fire", "fire="}) {
		_, error := weapon.sounds_parse(bad)
		testing.expectf(t, error != "", "'%s' was taken", bad)
	}
	// What the window copies reads back the same.
	chosen: [weapon.Sound_Action]weapon.Sound_Choice
	chosen[.Fire], chosen[.Dry] = fire, {use = .Off}
	again, _ := weapon.sounds_parse(presenters.weapon_sounds_flag(chosen))
	back := again[.Fire].? or_else {}
	testing.expect(t, len(back.files) == 2 && back.files[1] == "b,1.ogg" && (again[.Dry].? or_else {}).use == .Off)

	skins, skin_problem := weapon.skins_parse(`Gold=gold.png;Red=tint=1 0.2 0.2,material=Body,first`)
	testing.expect_value(t, skin_problem, "")
	testing.expect(t, len(skins) == 2 && skins[0].source == "gold.png" && skins[0].tint == weapon.SKIN_WHITE)
	testing.expect(t, skins[1].source == "" && skins[1].tint == {1, 0.2, 0.2} && skins[1].material == "Body" && skins[1].first)
	same, _ := weapon.skins_parse(presenters.weapon_skins_flag(skins[:]))
	testing.expect(t, len(same) == 2 && same[0] == skins[0] && same[1] == skins[1])
	for bad in ([]string{"Gold", "Gold=", "Red=tint=2 0 0", "A=a.png;a=b.png", "Standard=a.png", "None=material=Body"}) {
		_, error := weapon.skins_parse(bad)
		testing.expectf(t, error != "", "'%s' was taken", bad)
	}
}

@(test)
sounds_effects_throw_and_skins_stay_in_the_setup :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	setup := weapon.setup_default()
	setup.sounds[.Bolt] = {use = .Files, files = make([dynamic]string)}
	append(&setup.sounds[.Bolt].files, "/a/bolt.wav")
	setup.sounds[.Dry].use = .Off
	setup.effects[.Flash].use = .Off
	setup.effects[.Shell] = {.Own, "effects/shell.prefab"}
	setup.throw_kind, setup.throw_manual = .Burn, true
	setup.skins = make([dynamic]weapon.Skin)
	append(&setup.skins, weapon.Skin{"Red", "", {1, 0.25, 0.25}, "Body", true}, weapon.Skin{"Worn", "/a/worn", {1, 1, 1}, "", false})
	read, _, ok := weapon.setup_from_json(weapon.setup_to_json(&setup))
	testing.expect(t, ok)
	testing.expect(t, read.sounds[.Bolt].use == .Files && len(read.sounds[.Bolt].files) == 1 && read.sounds[.Bolt].files[0] == "/a/bolt.wav")
	testing.expect(t, read.sounds[.Dry].use == .Off && read.sounds[.Fire].use == .Auto)
	testing.expect(t, read.effects == setup.effects && read.throw_kind == .Burn && read.throw_manual)
	testing.expect(t, len(read.skins) == 2 && read.skins[0] == setup.skins[0] && read.skins[1] == setup.skins[1])
}

@(test)
what_is_thrown_is_known_by_its_name :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	for c in ([]struct {
			name: string,
			type: weapon.Weapon_Type,
			kind: weapon.Throw_Kind,
		}{{"FragGrenade", .Throwable, .Explode}, {"Molotov_Cocktail", .Throwable, .Burn}, {"throwing_knife", .Throwable, .Stick}, {"Grenade_Launcher", .Launcher, .Explode}}) {
		types := weapon.named_types(c.name)
		thrown := false
		for type in types {
			thrown ||= type == .Throwable
		}
		testing.expectf(t, thrown == (c.type == .Throwable), "%s is %v", c.name, types)
		if c.type == .Throwable {
			testing.expect_value(t, weapon.throw_kind_of(c.name, .Throwable), c.kind)
		}
	}
	testing.expect_value(t, weapon.throw_kind_of("Machete", .Melee), weapon.Throw_Kind.Stick)
}

// Chosen files and those found beside the gun are baked as events, the parts
// of the reload in the order its clip has them; shells have a side to leave.
@(test)
a_bake_carries_the_sounds_and_effects :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	project := project_make(t)
	defer os.remove_all(project)
	source := fmt.aprintf("%s/source", project)
	_ = os.make_directory_all(source)
	path := fmt.aprintf("%s/rifle.glb", source)
	_ = os.write_entire_file(path, boxes_glb(RIFLE))
	for name in ([]string{"rifle_shot.wav", "bolt_pull.wav", "mag_out.wav", "mine.ogg", "mine2.ogg", "dry_fire.wav"}) {
		_ = os.write_entire_file(fmt.aprintf("%s/%s", source, name), "RIFF a sound")
	}
	flash := fmt.aprintf("%s/Assets/effects/Flash.prefab", project)
	_ = os.write_entire_file(flash, "{}")
	s := adapters.os_services()
	request := usecases.Weapon_Open_Request{path = path, type = .Rifle}
	request.sounds, _ = weapon.sounds_parse(fmt.aprintf("fire=%s/mine.ogg,%s/mine2.ogg;dry=off", source, source))
	request.effects[.Flash] = weapon.Effect{.Own, flash}
	request.effects[.Shell] = weapon.Effect{use = .Off}
	session, error := usecases.weapon_open(s, request)
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	testing.expect(t, session.setup.eject != nil, "the rifle has no side to throw shells from")
	bake, bake_error := usecases.weapon_bake(s, session, {project = project})
	testing.expectf(t, bake_error == "", "%s", bake_error)
	c := baked_component(t, project, bake.weapon_prefab)
	event := baked_text(project, text_of(c, "AttackSound"))
	testing.expectf(t, strings.count(event, ".vsnd") == 2 && !strings.contains(event, "rifle_shot"), "the shot is %s", event)
	testing.expect_value(t, text_of(c, "DryFireSound"), "")
	list, _ := jsondoc.get(c, "ReloadSounds")
	reload, _ := list.(jsondoc.Array)
	if testing.expect_value(t, len(reload), 2) {
		testing.expect(t, strings.contains(text_of(reload[0].(jsondoc.Object), "Sound"), "mag_out"), "the magazine is not first")
		testing.expect(t, strings.contains(text_of(reload[1].(jsondoc.Object), "Sound"), "bolt"))
	}
	view := baked_text(project, bake.fp_prefab)
	testing.expect(t, strings.contains(view, `"prefab": "effects/flash.prefab"`), "the flash is not the project's own")
	testing.expect(t, strings.contains(view, `"EjectBrass": null`), "shells still come out")
}

// Each kind of throwable is baked with what it throws, readied and thrown by
// a hand that holds it.
@(test)
a_throwable_bakes_what_it_throws :: proc(t: ^testing.T) {
	project := project_make(t)
	defer os.remove_all(project)
	s := adapters.os_services()
	for c in ([]struct {
			name:  string,
			kind:  weapon.Throw_Kind,
			boxes: [][2][3]f32,
		}{{"grenade", .Explode, {{{-0.03, 0, -0.03}, {0.03, 0.08, 0.03}}, {{-0.01, 0.08, -0.01}, {0.01, 0.1, 0.01}}}}, {"molotov", .Burn, {{{-0.035, 0, -0.035}, {0.035, 0.16, 0.035}}, {{-0.013, 0.16, -0.013}, {0.013, 0.25, 0.013}}}}, {"throwing_knife", .Stick, {{{-0.012, 0, -0.01}, {0.012, 0.11, 0.01}}, {{-0.003, 0.11, -0.016}, {0.003, 0.28, 0.016}}}}}) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		path := fmt.aprintf("%s/%s.glb", project, c.name)
		_ = os.write_entire_file(path, boxes_glb(c.boxes))
		session, error := usecases.weapon_open(s, {path = path, type = .Throwable})
		if !testing.expectf(t, error == "" && session.arms != nil, "%s: no arms: %s%s", c.name, error, session.arms_error) {
			continue
		}
		testing.expect_value(t, session.setup.throw_kind, c.kind)
		testing.expectf(t, session.arms.grip.right_quality.touching_fingers >= 2, "%s: %d fingers touch it", c.name, session.arms.grip.right_quality.touching_fingers)
		// Upright before the eye with its top up, and so in others' hands.
		up := weapon.rotate(session.arms.gun.rot, weapon.UNIT_X * (session.arms.grip.right_request.surface.axis.x < 0 ? -1 : 1))
		testing.expectf(t, up.z > 0.9, "%s: its top points %v", c.name, up)
		if c.kind != .Stick {
			testing.expect(t, weapon.throw_in_fingers(&session.setup))
			seat := weapon.throw_seat(session.grip.right_request.surface)
			middle := weapon.transform_point(seat, session.grip.right_request.surface.center)
			testing.expectf(t, weapon.rotate(seat.rot, weapon.UNIT_X * (session.arms.grip.right_request.surface.axis.x < 0 ? -1 : 1)).z > 0.99 && middle.x > 1, "%s: it is in the fist at %v", c.name, seat)
		}
		for role in ([]weapon.Animation_Role{.Idle, .Draw, .Block, .Fire}) {
			testing.expectf(t, weapon.find_clip(&session.arms.rig.asset, session.arms.animations[role].clip) != nil, "%s: nothing plays %v", c.name, role)
		}
		bake, bake_error := usecases.weapon_bake(s, session, {project = project})
		testing.expectf(t, bake_error == "", "%s: %s", c.name, bake_error)
		w := baked_component(t, project, bake.weapon_prefab)
		testing.expect_value(t, text_of(w, "__type"), "ToolgunThrowable")
		testing.expect_value(t, text_of(w, "StartingAmmo"), "5")
		testing.expect_value(t, text_of(w, "HoldType"), "throwable")
		testing.expect_value(t, text_of(w, "Handedness"), c.kind == .Stick ? "Right" : "Both")
		thrown := baked_component(t, project, bake.thrown)
		testing.expect_value(t, text_of(thrown, "__type"), "ToolgunThrown")
		flying := baked_text(project, bake.thrown)
		testing.expectf(t, strings.contains(flying, "Sandbox.Rigidbody") == (c.kind != .Stick), "%s: a body that bounces is on the wrong one", c.name)
		testing.expect_value(t, os.exists(fmt.tprintf("%s/Assets/weapons/%s/%s_fire.prefab", project, c.name, c.name)), c.kind == .Burn)
		free_all(context.temp_allocator)
	}
}

// Two boxes, each of a material of its own with an image beside the file.
@(private = "file")
painted_glb :: proc() -> []byte {
	positions := [][3]f32{{-0.02, 0, -0.3}, {0.02, 0, -0.3}, {0.02, 0.07, 0.3}, {-0.02, 0.07, 0.3}, {-0.01, 0.07, -0.1}, {0.01, 0.07, -0.1}, {0.01, 0.1, 0.1}, {-0.01, 0.1, 0.1}}
	uvs := [][2]f32{{0, 0}, {1, 0}, {1, 1}, {0, 1}, {0, 0}, {1, 0}, {1, 1}, {0, 1}}
	indices := []u16{0, 1, 2, 0, 2, 3, 0, 2, 1, 0, 3, 2, 4, 5, 6, 4, 6, 7}
	data := make([dynamic]byte)
	append(&data, ..([^]byte)(raw_data(positions))[:len(positions) * 12])
	append(&data, ..([^]byte)(raw_data(uvs))[:len(uvs) * 8])
	append(&data, ..([^]byte)(raw_data(indices))[:len(indices) * 2])
	doc := `{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0]}],"nodes":[{"mesh":0,"name":"body"}],"images":[{"uri":"Body_color.png"},{"uri":"Sight_color.png"}],"textures":[{"source":0},{"source":1}],"materials":[{"name":"Body","pbrMetallicRoughness":{"baseColorTexture":{"index":0}}},{"name":"Sight","pbrMetallicRoughness":{"baseColorTexture":{"index":1}}}],"meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1},"indices":2,"material":0},{"attributes":{"POSITION":0,"TEXCOORD_0":1},"indices":3,"material":1}]}],"buffers":[{"byteLength":196}],"bufferViews":[{"buffer":0,"byteLength":96},{"buffer":0,"byteOffset":96,"byteLength":64},{"buffer":0,"byteOffset":160,"byteLength":36}],"accessors":[{"bufferView":0,"componentType":5126,"count":8,"type":"VEC3","min":[-0.02,0,-0.3],"max":[0.02,0.1,0.3]},{"bufferView":1,"componentType":5126,"count":8,"type":"VEC2"},{"bufferView":2,"componentType":5123,"count":12,"type":"SCALAR"},{"bufferView":2,"byteOffset":24,"componentType":5123,"count":6,"type":"SCALAR"}]}`
	return gltf.write_glb(transmute([]byte)doc, data[:], context.allocator)
}

@(private = "file")
image_put :: proc(path: string, color: [3]u8) {
	pixels := make([]u8, 8 * 8 * 4)
	for i in 0 ..< 64 {
		pixels[i * 4], pixels[i * 4 + 1], pixels[i * 4 + 2], pixels[i * 4 + 3] = color.r, color.g, color.b, 255
	}
	_ = os.write_entire_file(path, texture.encode_png(model.Image{width = 8, height = 8, pixels = pixels}))
}

// An image, a folder named after the materials and a colour, each a material
// group that changes only what it says; one that fits nothing is left out.
@(test)
a_bake_carries_the_skins :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	project := project_make(t)
	defer os.remove_all(project)
	at :: proc(project, name: string) -> string {return fmt.aprintf("%s/%s", project, name)}
	_ = os.make_directory_all(at(project, "worn"))
	_ = os.make_directory_all(at(project, "empty"))
	_ = os.write_entire_file(at(project, "rifle.glb"), painted_glb())
	image_put(at(project, "Body_color.png"), {100, 100, 100})
	image_put(at(project, "Sight_color.png"), {200, 200, 200})
	image_put(at(project, "gold.png"), {220, 170, 40})
	image_put(at(project, "worn/Body_color.png"), {60, 40, 20})
	image_put(at(project, "worn/Sight_color.png"), {20, 20, 20})
	s := adapters.os_services()
	skins, problem := weapon.skins_parse(fmt.aprintf("Gold=%s/gold.png;Worn=%s/worn;Red=tint=1 0 0,material=Sight,first;Empty=%s/empty", project, project, project))
	testing.expect_value(t, problem, "")
	session, error := usecases.weapon_open(s, {path = at(project, "rifle.glb"), type = .Rifle, skins = skins[:]})
	if !testing.expectf(t, error == "", "%s", error) || !testing.expect_value(t, len(session.skins), 4) {
		return
	}
	changed :: proc(skin: usecases.Weapon_Skin) -> (n: int) {
		for one in skin.changed {
			n += one ? 1 : 0
		}
		return
	}
	testing.expectf(t, changed(session.skins[0]) == 1 && changed(session.skins[1]) == 2 && changed(session.skins[2]) == 1, "the skins change %v", session.skins)
	testing.expect(t, session.skins[3].error != "", "a folder without images is a skin")
	// The preview shows the colour over the brightened paint.
	own := usecases.weapon_images(s, session)
	seen := usecases.weapon_skin_images(s, session, &session.skins[2], own)
	red := 0
	for image in seen {
		if image.width > 0 && image.pixels[0] >= 200 && image.pixels[1] == 0 {
			red += 1
		}
	}
	testing.expect_value(t, red, 1)
	bake, bake_error := usecases.weapon_bake(s, session, {project = project})
	testing.expectf(t, bake_error == "", "%s", bake_error)
	for path in ([]string{bake.model, bake.fp_model}) {
		text := baked_text(project, path)
		testing.expectf(t, strings.count(text, `"MaterialGroup"`) == 3, "%s has not three looks more", path)
		for name in ([]string{"gold", "worn", "red"}) {
			testing.expectf(t, strings.contains(text, fmt.tprintf("materials/skins/%s/", name)), "%s has no materials of %s", path, name)
		}
	}
	c := baked_component(t, project, bake.weapon_prefab)
	names, _ := jsondoc.get(c, "Skins")
	testing.expect_value(t, len(names.(jsondoc.Array)), 4)
	testing.expect_value(t, text_of(c, "Skin"), "Red")
	said := false
	for note in bake.notes {
		said ||= strings.contains(note, "Empty") && strings.contains(note, "left out")
	}
	testing.expect(t, said, "nothing says a skin was left out")
}
