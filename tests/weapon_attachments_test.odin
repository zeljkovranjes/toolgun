package tests

import "core:fmt"
import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/formats/vmdl"
import "../src/jsondoc"
import "../src/presenters"
import "../src/usecases"

@(private = "file")
SETTINGS :: `scope:zoom=6,x=1.5,yaw=-10,scale=1.2,aim=0.25,scope=lens,lens-x=0.1,lens-size=1.5,lens=/p/glass.glb,reticle=/p/my cross.png,reticle-size=2,rim=0.5,tint=1 0.8 0.5,color=0 1 0,night=/p/ramp.png,night-brightness=40,night-grain=0.5;silencer:damage=-20,sound="/p/quiet, near.wav"`

// What the command line sets comes back from the setup file, and the command
// the window shows makes the same list again.
@(test)
attachment_settings_survive_the_setup_and_the_command :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	list, error := weapon.attachments_parse("scope,red-dot,silencer,/p/Lamp.fbx:underbarrel,laser:off")
	testing.expect_value(t, error, "")
	testing.expect_value(t, weapon.attachments_set(list[:], SETTINGS), "")
	setup := weapon.setup_default()
	setup.attachments = list
	back, _, ok := weapon.setup_from_json(weapon.setup_to_json(&setup))
	testing.expect(t, ok)
	testing.expect_value(t, len(back.attachments), len(list))
	for part, i in back.attachments {
		testing.expectf(t, part == list[i], "%s came back as %v, not %v", part.name, part, list[i])
	}
	scope, silencer := back.attachments[0], back.attachments[2]
	testing.expect_value(t, scope.look.reticle, weapon.Reticle.Image)
	testing.expect_value(t, scope.look.image, "/p/my cross.png")
	testing.expect_value(t, scope.lens_file, "/p/glass.glb")
	testing.expect_value(t, scope.view, weapon.Scope_View.Lens)
	testing.expect_value(t, scope.night, weapon.Night_Vision{.Image, {1, 1, 1}, 40, 1.15, 0.5, "/p/ramp.png"})
	testing.expect_value(t, silencer.sound, "/p/quiet, near.wav")
	// One of a place is on it; the others wait to be swapped in.
	testing.expect(t, scope.fitted && !back.attachments[1].fitted && back.attachments[3].fitted && !back.attachments[4].fitted)
	attach, settings := presenters.weapon_attach_flags(back.attachments[:])
	again, again_error := weapon.attachments_parse(attach)
	testing.expect_value(t, again_error, "")
	testing.expect_value(t, weapon.attachments_set(again[:], settings), "")
	for part, i in again {
		testing.expectf(t, part == list[i], "%s was made again as %v, not %v", part.name, part, list[i])
	}
}

// A setup written before a setting was there reads with what it always did.
@(test)
attachments_without_the_newer_settings_keep_the_standard_look :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	setup, _, ok := weapon.setup_from_json(`{"Version": 1, "Name": "gun", "ToolgunAttachments": [{"Name": "Scope", "Source": "scope", "Slot": "sight", "Effect": "cross", "Fitted": true}]}`)
	testing.expect(t, ok)
	if testing.expect_value(t, len(setup.attachments), 1) {
		part := setup.attachments[0]
		testing.expect_value(t, part.look, weapon.LENS_LOOK)
		testing.expect_value(t, part.view, weapon.Scope_View.Screen)
		testing.expect_value(t, part.night.style, weapon.Night_Style.Off)
		testing.expect_value(t, part.sound, "")
		testing.expect_value(t, part.lens_file, "")
		testing.expect_value(t, part.scale, 1)
	}
}

@(test)
attachment_settings_that_make_no_sense_are_refused :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	_, error := weapon.attachments_parse("bayonet")
	testing.expect(t, strings.contains(error, "red-dot"))
	list, _ := weapon.attachments_parse("scope,silencer")
	before := weapon.Attachment(list[0])
	for bad in ([]string{"laser:zoom=2", "scope:zoom=99", "scope:zoom", "scope:scope=sideways", "silencer:scope=lens", "scope:tint=1 2 0", "scope:reticle=star", "scope:reticle=a.tga", "scope:lens=a.obj", "scope:night=purple", "scope:night-color=1 1", "silencer:sound=a.txt", "silencer:effect=laser", "scope:size=2"}) {
		testing.expectf(t, weapon.attachments_set(list[:], bad) != "", "%s was taken", bad)
	}
	testing.expect_value(t, list[0], before)
	testing.expect_value(t, weapon.attachments_set(list[:], "scope:lens=a.glb,reticle=chevron,night=green;silencer:sound=a.ogg"), "")
	testing.expect_value(t, weapon.attachments_set(list[:], "scope:lens=none,reticle=standard,night=off;silencer:sound=none"), "")
	testing.expect_value(t, list[0], before)
	testing.expect_value(t, list[1].sound, "")
}

// Stats are the gun's with what is on it, and its own again without.
@(test)
fitted_attachments_change_the_stats_and_the_shot :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	list, _ := weapon.attachments_parse("red-dot,scope,silencer,extended-mag,laser")
	_ = weapon.attachments_set(list[:], "silencer:damage=-50,sound=quiet.wav;laser:sound=beep.wav")
	own := weapon.stats_stock(.Rifle)
	on := weapon.attach_fitted(list[:])
	stats := weapon.attached_stats(own, list[:], on)
	testing.expect_value(t, stats[.Damage], own[.Damage] * 0.5)
	testing.expect_value(t, stats[.Clip], math.round(own[.Clip] * 1.5))
	testing.expect_value(t, weapon.attached_stats(own, list[:], weapon.ATTACH_NONE), weapon.attached_stats(own, nil, weapon.ATTACH_NONE))
	// The muzzle's sound before the others', then the gun's own.
	shot :: proc(list: []weapon.Attachment, on: weapon.Attach_On) -> string {
		sound, _ := weapon.attach_shot_sound(list, on)
		return sound
	}
	testing.expect_value(t, shot(list[:], on), "quiet.wav")
	quiet, near := weapon.attach_loudness(.Silencer)
	loud, far := weapon.attach_loudness(.None)
	testing.expect(t, quiet < loud * 0.5 && near < far * 0.5)
	weapon.attach_next(list[:], &on, .Muzzle)
	testing.expect_value(t, on[.Muzzle], -1)
	testing.expect_value(t, shot(list[:], on), "beep.wav")
	weapon.attach_next(list[:], &on, .Side)
	testing.expect_value(t, shot(list[:], on), "")
	// The sights in turn, then none, then the first again.
	turns: [3]int
	for &turn in turns {
		weapon.attach_next(list[:], &on, .Sight)
		turn = on[.Sight]
	}
	testing.expect_value(t, turns, [3]int{1, -1, 0})
}

// The glass of the ready-made scope is found at both ends, and the rear one
// is used, the other when the scope is turned around.
@(test)
a_scopes_lens_is_found_and_set_by_hand :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	part, _ := weapon.attach_made("scope")
	part.view = .Lens
	model, ok := weapon.attach_make("scope", {slot = .Sight})
	testing.expect(t, ok && weapon.attach_through_lens(part))
	rear := weapon.attach_lens(&model, part)
	testing.expectf(t, rear.found && abs(rear.radius - 0.64) < 0.05 && abs(rear.at.x + 4.2) < 0.1 && abs(rear.at.z - 1.15) < 0.05, "the rear lens is %v", rear)
	part.angles.y = 180
	front := weapon.attach_lens(&model, part)
	testing.expectf(t, front.found && front.at.x > 5 && abs(front.radius - 0.85) < 0.06, "the front lens is %v", front)
	part.angles.y, part.scale, part.lens_move, part.lens_size = 0, 2, {0.5, 0, 0}, 3
	moved := weapon.attach_lens(&model, part)
	testing.expect_value(t, moved.radius, 1.5)
	testing.expect(t, abs(moved.at.x - (rear.at.x * 2 + 0.5)) < 1e-4)
	// A foregrip has no round end to take for one.
	grip, _ := weapon.attach_make("foregrip", {slot = .Sight})
	testing.expect(t, !grip.lenses[0].found)
}

// A lens of any shape, without UVs and lying flat, stands across the gun
// with the picture laid straight over it.
@(test)
an_own_lens_faces_the_eye_with_the_picture_across_it :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	flat := weapon.Tri_Mesh{positions = {{5, 5, 1}, {9, 5, 1}, {9, 7, 1}, {5, 7, 1}}, indices = {0, 1, 2, 0, 2, 3}}
	lens, error := weapon.lens_from_mesh(flat)
	testing.expect_value(t, error, "")
	size := weapon.b_size(lens.mesh.bounds)
	testing.expectf(t, size.x < 1e-5 && abs(size.y - 2) < 1e-4 && abs(size.z - 1) < 1e-4, "it is %v", size)
	testing.expect(t, abs(lens.shape.half.x - 1) < 1e-4 && abs(lens.shape.half.y - 0.5) < 1e-4 && lens.shape.square > 6)
	for tri in 0 ..< 2 {
		a, b, c := lens.mesh.positions[lens.mesh.indices[tri * 3]], lens.mesh.positions[lens.mesh.indices[tri * 3 + 1]], lens.mesh.positions[lens.mesh.indices[tri * 3 + 2]]
		testing.expect(t, weapon.cross(b - a, c - a).x < 0)
	}
	for v, k in lens.mesh.indices {
		p, uv := lens.mesh.positions[v], lens.mesh.corner_uvs[k]
		testing.expect(t, abs(uv.x - (0.5 - p.y * 0.5)) < 1e-5 && abs(uv.y - (0.5 - p.z * 0.5)) < 1e-5)
	}
	// Its corners are glass, not rim; a round lens's square's are not.
	testing.expect(t, weapon.lens_out(lens.shape, {0.8, 0.4}) < 0.95)
	testing.expect(t, weapon.lens_out(weapon.LENS_ROUND, {0.8, 0.8}) > 1)
	_, error = weapon.lens_from_mesh({positions = {{0, 0, 0}, {1, 0, 0}, {2, 0, 0}}, indices = {0, 1, 2}})
	testing.expect(t, error != "")
	_, error = weapon.lens_from_mesh({})
	testing.expect(t, error != "")
}

@(test)
the_lens_look_changes_what_is_drawn_in_it :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	part, _ := weapon.attach_made("scope")
	PIXEL :: f32(0.008)
	at :: proc(part: weapon.Attachment, p: [2]f32, image := weapon.Picture{}) -> [4]f32 {
		return weapon.lens_over_at(part, weapon.LENS_ROUND, image, p, PIXEL)
	}
	// The standard look: a lit dot, a thick post, clear glass, a dark edge.
	testing.expect(t, at(part, {}).r > 0.9 && at(part, {}).a > 0.9)
	testing.expect(t, at(part, {0.7, 0.01}).a > 0.9 && at(part, {0.7, 0.01}).r < 0.01)
	testing.expect(t, at(part, {0.3, 0.3}).a < 0.01)
	testing.expect(t, at(part, {0.7, 0.7}).a > 0.99)
	part.look.rim = 0
	testing.expect(t, at(part, {0.7, 0.7}).a < 0.01)
	part.look.rim = 2
	testing.expect(t, at(part, {0.55, 0.45}).a > 0.5)
	part.look = weapon.LENS_LOOK
	part.look.reticle, part.color = .Circle, {0, 1, 0}
	testing.expect(t, at(part, {0.35, 0}).g > 0.9 && at(part, {0.7, 0.01}).a < 0.01)
	part.look.size = 1.6
	testing.expect(t, at(part, {0.35, 0}).a < 0.01 && at(part, {0.56, 0}).g > 0.9)
	part.look.size, part.look.reticle = 1, .Cross
	testing.expect(t, at(part, {0.4, 0.02}).a < 0.01)
	part.look.line = 8
	testing.expect(t, at(part, {0.4, 0.02}).a > 0.9)
	// The user's own picture, clear where it is.
	pixels := make([]u8, 4 * 4 * 4)
	for i in 0 ..< 8 {
		pixels[i * 4 + 2], pixels[i * 4 + 3] = 255, 255
	}
	part.look = weapon.LENS_LOOK
	part.look.reticle = .Image
	picture := weapon.Picture{4, 4, pixels}
	testing.expect(t, at(part, {0, -0.5}, picture).b > 0.99 && at(part, {0, 0.5}, picture).a < 0.01)
	testing.expect(t, at(part, {}).a < 0.01)
}

// Off leaves the picture as it is; on, the dark is raised, in the style's
// colour or along the user's ramp.
@(test)
night_vision_raises_the_dark_in_its_own_colours :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dark, darker := weapon.Vec3{0.02, 0.02, 0.02}, weapon.Vec3{0.002, 0.002, 0.002}
	testing.expect_value(t, weapon.night_seen(weapon.night_style(.Off), {}, dark, 0.5), dark)
	green := weapon.night_style(.Green)
	seen := weapon.night_seen(green, {}, dark, 0)
	testing.expectf(t, seen.g > dark.g * 8 && seen.r < seen.g * 0.3, "green shows %v", seen)
	testing.expect(t, weapon.night_seen(green, {}, darker, 0).g < seen.g)
	brighter := green
	brighter.brightness *= 4
	testing.expect(t, weapon.night_seen(brighter, {}, dark, 0).g > seen.g)
	testing.expect(t, weapon.night_seen(green, {}, dark, 0.5).g > seen.g && weapon.night_seen(green, {}, dark, -0.5).g < seen.g)
	clean := green
	clean.grain = 0
	testing.expect_value(t, weapon.night_seen(clean, {}, dark, 0.5), weapon.night_seen(clean, {}, dark, 0))
	flat := clean
	flat.contrast = 0
	testing.expect_value(t, weapon.night_seen(flat, {}, dark, 0), weapon.night_seen(flat, {}, darker, 0))
	// A ramp of blue to red, across and standing up.
	own := weapon.night_style(.Image)
	own.grain = 0
	pixels := []u8{0, 0, 255, 255, 255, 0, 0, 255}
	low, high := weapon.night_seen(own, {2, 1, pixels}, {}, 0), weapon.night_seen(own, {2, 1, pixels}, {9, 9, 9}, 0)
	testing.expectf(t, low.b > 0.9 && low.r < 0.1 && high.r > 0.9 && high.b < 0.1, "the ramp shows %v and %v", low, high)
	stood := weapon.night_seen(own, {1, 2, pixels}, {}, 0)
	testing.expect(t, stood.r > 0.9 && stood.b < 0.1)
}

@(private = "file")
baked_attachments :: proc(t: ^testing.T, project, prefab: string) -> (type: string, list: jsondoc.Array) {
	data, error := os.read_entire_file(fmt.tprintf("%s/Assets/%s", project, prefab), context.allocator)
	testing.expectf(t, error == nil, "no weapon prefab %s", prefab)
	value, _, _ := jsondoc.parse(string(data))
	root, _ := jsondoc.get(value.(jsondoc.Object), "RootObject")
	components, _ := jsondoc.get(root.(jsondoc.Object), "Components")
	component := components.(jsondoc.Array)[0].(jsondoc.Object)
	kind, _ := jsondoc.get(component, "__type")
	type, _ = kind.(string)
	found, _ := jsondoc.get(component, "Attachments")
	list, _ = found.(jsondoc.Array)
	return
}

// A gun baked with attachments brings its models, sounds, lenses and
// reticles along, and says what it could not; one without needs none of it.
@(test)
a_bake_carries_the_attachments :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	project := temp_folder(t)
	defer os.remove_all(project)
	_ = os.make_directory_all(fmt.tprintf("%s/Assets", project))
	file :: proc(project, name: string) -> string {return fmt.aprintf("%s/%s", project, name)}
	// A rifle: its body, barrel, stock, grip and magazine.
	rifle := boxes_glb({{{-0.02, 0, -0.1}, {0.02, 0.07, 0.25}}, {{-0.008, 0.03, 0.25}, {0.008, 0.046, 0.55}}, {{-0.015, -0.03, -0.35}, {0.015, 0.05, -0.1}}, {{-0.014, -0.1, -0.08}, {0.014, 0, -0.04}}, {{-0.012, -0.14, 0.06}, {0.012, 0, 0.12}}})
	_ = os.write_entire_file(file(project, "rifle.glb"), rifle)
	_ = os.write_entire_file(file(project, "glass.glb"), boxes_glb({{{-0.02, -0.01, 0}, {0.02, 0.01, 0.001}}}))
	_ = os.write_entire_file(file(project, "broken.glb"), "no model")
	_ = os.write_entire_file(file(project, "quiet.wav"), "RIFF a sound")
	_ = os.write_entire_file(file(project, "mark.png"), #load("fixtures/reticle.png"))
	list, _ := weapon.attachments_parse("scope,red-dot,silencer,laser,muzzle-brake")
	problem := weapon.attachments_set(list[:], fmt.aprintf("scope:scope=lens,lens=%s,reticle=%s,rim=0.5,tint=1 0.5 0,night=%s,night-grain=0.4;red-dot:scope=lens,lens=%s,night=%s;silencer:sound=%s;muzzle-brake:sound=%s", file(project, "glass.glb"), file(project, "mark.png"), file(project, "mark.png"), file(project, "broken.glb"), file(project, "gone.png"), file(project, "quiet.wav"), file(project, "gone.wav")))
	testing.expect_value(t, problem, "")
	s := adapters.os_services()
	session, error := usecases.weapon_open(s, {path = file(project, "rifle.glb"), type = .Rifle, attachments = list[:]})
	if !testing.expectf(t, error == "", "%s", error) {
		return
	}
	testing.expect(t, session.mounts[.Sight].found && session.mounts[.Muzzle].found && session.mounts[.Side].found)
	bake, bake_error := usecases.weapon_bake(s, session, {project = project})
	testing.expectf(t, bake_error == "", "%s", bake_error)
	type, parts := baked_attachments(t, project, bake.weapon_prefab)
	testing.expect_value(t, type, "ToolgunGun")
	if !testing.expect_value(t, len(parts), 5) {
		return
	}
	text :: proc(part: jsondoc.Value, key: string) -> string {
		v, _ := jsondoc.get(part.(jsondoc.Object), key)
		return v.(string) or_else ""
	}
	there :: proc(t: ^testing.T, project, path: string) {
		testing.expectf(t, path != "" && os.exists(fmt.tprintf("%s/Assets/%s", project, path)), "'%s' is not in the project", path)
	}
	for part in parts {
		there(t, project, text(part, "Model"))
	}
	for key in ([]string{"Lens", "Model"}) {
		there(t, project, text(parts[0], key))
	}
	// Its own lens; the one whose file is no model has the round one.
	testing.expect(t, text(parts[0], "Lens") != text(parts[1], "Lens"))
	there(t, project, text(parts[1], "Lens"))
	testing.expect(t, text(parts[0], "LensShape") != "1,1,2")
	testing.expect_value(t, text(parts[1], "LensShape"), "1,1,2")
	testing.expect_value(t, text(parts[0], "Reticle"), "Image")
	testing.expect_value(t, text(parts[0], "GlassTint"), "1,0.5,0,1")
	image, _ := jsondoc.get(parts[0].(jsondoc.Object), "ReticleImage")
	image_data, _ := jsondoc.get(image.(jsondoc.Object) or_else {}, "data")
	there(t, project, text(image_data, "FilePath"))
	there(t, project, "shaders/toolgun_scope.shader")
	ramp, _ := jsondoc.get(parts[0].(jsondoc.Object), "NightImage")
	ramp_data, _ := jsondoc.get(ramp.(jsondoc.Object) or_else {}, "data")
	there(t, project, text(ramp_data, "FilePath"))
	_, has_ramp := jsondoc.get(parts[1].(jsondoc.Object), "NightImage")
	seen, _ := jsondoc.get(parts[1].(jsondoc.Object), "NightVision")
	testing.expect(t, (seen.(bool) or_else false) && !has_ramp)
	sound := text(parts[2], "ShotSound")
	there(t, project, sound)
	there(t, project, strings.concatenate({strings.trim_suffix(sound, ".sound"), ".wav"}))
	testing.expect_value(t, text(parts[3], "ShotSound"), "")
	testing.expect_value(t, text(parts[4], "ShotSound"), "")
	said: [3]bool
	for note in bake.notes {
		said[0] |= strings.contains(note, "round lens") && strings.contains(note, "broken.glb")
		said[1] |= strings.contains(note, "gone.wav")
		said[2] |= strings.contains(note, "one colour") && strings.contains(note, "gone.png")
	}
	testing.expectf(t, said == {true, true, true}, "the notes are %v", bake.notes)
	event, _ := os.read_entire_file(fmt.tprintf("%s/Assets/%s", project, sound), context.allocator)
	testing.expectf(t, strings.contains(string(event), `"Volume": "0.35"`) && strings.contains(string(event), `"Distance": 1200`), "a silencer's shot is %s", string(event))
	// What it lies on when it is dropped, with the weight of a rifle.
	world, _ := os.read_entire_file(fmt.tprintf("%s/Assets/%s", project, bake.model), context.allocator)
	physics, physics_error := vmdl.read(string(world), {})
	testing.expect_value(t, physics_error, "")
	testing.expectf(t, len(physics.physics.shapes) > 0 && len(physics.physics.markups) == 1 && physics.physics.markups[0].mass == 3, "the dropped rifle has %v", physics.physics)
	// Round the rifle as it is drawn, not turned as its root bone is.
	low, high := physics.physics.shapes[0].points[0], physics.physics.shapes[0].points[0]
	for shape in physics.physics.shapes {
		for p in shape.points {
			for k in 0 ..< 3 {
				low[k], high[k] = min(low[k], p[k]), max(high[k], p[k])
			}
		}
	}
	box := session.analysis.weapon_bounds
	for k in 0 ..< 3 {
		testing.expectf(t, abs(low[k] - box.min[k]) < 1 && abs(high[k] - box.max[k]) < 1, "the hulls reach %v to %v, the rifle %v", low, high, box)
	}
	// Without attachments the gun is s&box's own component, but for its drop.
	plain, _ := usecases.weapon_open(s, {path = file(project, "rifle.glb"), type = .Rifle, name = "plain"})
	plain_bake, _ := usecases.weapon_bake(s, plain, {project = project})
	plain_type, _ := baked_attachments(t, project, plain_bake.weapon_prefab)
	testing.expect_value(t, plain_type, "ToolgunWeapon")
}

// Two packs with a pistol.glb each give two weapons, and each one comes back
// with its own when its file is opened again.
@(test)
two_weapons_with_one_file_name_keep_apart :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	project := temp_folder(t)
	defer os.remove_all(project)
	_ = os.make_directory_all(join(project, "Assets"))
	s := adapters.os_services()
	files: [2]string
	for &file, i in files {
		file = join(project, i == 0 ? "a/pistol.glb" : "b/pistol.glb")
		long := f32(0.2) * f32(i + 1)
		put_file(t, file, string(boxes_glb({{{-0.02, 0, -0.1}, {0.02, 0.07, long}}, {{-0.014, -0.1, -0.08}, {0.014, 0, -0.04}}})))
	}
	bake :: proc(t: ^testing.T, s: usecases.Services, project, file: string, folder := "") -> (name, source: string) {
		session, error := usecases.weapon_open(s, {path = file, project = project, folder = folder, type = .Pistol})
		if !testing.expectf(t, error == "", "%s", error) {
			return
		}
		_, error = usecases.weapon_bake(s, session, {project = project, folder = folder})
		testing.expectf(t, error == "", "%s", error)
		return session.setup.name, session.setup.source
	}
	// The second time each file finds its own.
	for _ in 0 ..< 2 {
		for file, i in files {
			name, source := bake(t, s, project, file)
			testing.expect_value(t, name, i == 0 ? "pistol" : "pistol_2")
			testing.expect_value(t, slashed(source), slashed(file))
		}
	}
	for name in ([]string{"pistol", "pistol_2"}) {
		testing.expect(t, os.exists(fmt.tprintf("%s/Assets/weapons/%s/%s.weapon.json", project, name, name)))
	}
	// Baked into one folder the second gets its own inside, and finds it again.
	for _ in 0 ..< 2 {
		for file in files {
			_, source := bake(t, s, project, file, "guns")
			testing.expect_value(t, slashed(source), slashed(file))
		}
	}
	testing.expect(t, os.exists(join(project, "Assets/guns/pistol.weapon.json")) && os.exists(join(project, "Assets/guns/pistol/pistol.weapon.json")))
	testing.expect(t, !os.exists(join(project, "Assets/guns/pistol_2.weapon.json")) && !os.exists(join(project, "Assets/guns/pistol/pistol")))
}

// A folder typed the Windows way is written with forward slashes in every
// file of the weapon.
@(test)
a_weapon_folder_typed_with_backslashes_works :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	project := temp_folder(t)
	defer os.remove_all(project)
	_ = os.make_directory_all(join(project, "Assets"))
	s := adapters.os_services()
	file := join(project, "pistol.glb")
	put_file(t, file, string(boxes_glb({{{-0.02, 0, -0.1}, {0.02, 0.07, 0.2}}, {{-0.014, -0.1, -0.08}, {0.014, 0, -0.04}}})))
	folder := `guns\mine`
	session, error := usecases.weapon_open(s, {path = file, project = project, folder = folder, type = .Pistol})
	if !testing.expect_value(t, error, "") {
		return
	}
	baked, bake_error := usecases.weapon_bake(s, session, {project = project, folder = folder})
	testing.expect_value(t, bake_error, "")
	testing.expect(t, os.exists(join(project, "Assets", "guns", "mine", "pistol.weapon.json")))
	for f in baked.files {
		switch filepath.ext(f) {
		case ".vmdl", ".vmat", ".prefab", ".sound", ".vanmgrph":
			testing.expectf(t, !strings.contains(read_text(f), `guns\`), "%s has a backslash path", f)
		}
	}
}
