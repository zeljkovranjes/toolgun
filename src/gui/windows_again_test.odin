package main

import "core:encoding/endian"
import "core:fmt"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"
import "core:time"

import sdl "vendor:sdl3"

import "../domain/weapon"
import "../formats/dmx"
import "../formats/model"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Another model is opened while the pointer rests on the list of problems,
// which holds still under it: it names no clip of the model before.
@(test)
problems_of_the_model_before_are_forgotten :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	FRAMES :: 60
	body, problem := dmx.read(transmute([]byte)gui_read(strings.concatenate({strings.trim_suffix(gui_rigged_model(), ".vmdl"), ".dmx"})))
	testing.expect_value(t, problem, "")
	session := usecases.Conversion {
		source    = {path = strings.concatenate({gui_folder, "/body.fbx"}), skeleton = body.skeleton, meshes = body.meshes},
		materials = make([]model.Source_Material, 1),
	}
	session.materials[0] = model.SOURCE_MATERIAL_DEFAULT
	bones := session.source.skeleton.bones
	thrown := model.Clip{name = "clip_0", fps = 30, frames = FRAMES, bone_count = len(bones)}
	thrown.translations = make([][3]f32, FRAMES * len(bones))
	thrown.rotations = make([]quaternion128, FRAMES * len(bones))
	thrown.scales = make([][3]f32, FRAMES * len(bones))
	for f in 0 ..< FRAMES {
		for bone, i in bones {
			at := f * len(bones) + i
			thrown.translations[at], thrown.rotations[at], thrown.scales[at] = bone.rest.translation, bone.rest.rotation, bone.rest.scale
		}
		// Everything turns over for one frame, and it sinks into the ground later.
		if f == 20 {
			for i in 1 ..< len(bones) {
				thrown.rotations[f * len(bones) + i] *= linalg.quaternion_angle_axis_f32(1.4, {1, 0, 0})
			}
		}
		if f > 35 {
			thrown.translations[f * len(bones)].z -= 15
		}
	}
	clips := make([]model.Clip, 7)
	for &c, i in clips {
		c = thrown
		c.name = fmt.aprintf("clip_%d", i)
	}
	session.clips = clips
	many := strings.concatenate({gui_folder, "/many.glb"})
	_, problem = usecases.convert_write(app.services, &session, {to = many})
	testing.expect_value(t, problem, "")
	session.clips = clips[:1]
	one := strings.concatenate({gui_folder, "/one.glb"})
	_, problem = usecases.convert_write(app.services, &session, {to = one})
	testing.expect_value(t, problem, "")

	anim_check_open_window()
	s := &app.anim_check
	ui = &windows[.Anim_Check]
	anim_check_open_file(many)
	gui_settle(t, .Anim_Check, anim_check_busy)
	s.problems = 1
	gui_frames(.Anim_Check, 3)
	if !testing.expectf(t, len(s.finds) > 7 && s.finds[len(s.finds) - 1].clip > 0, "%d problems: the test tests nothing", len(s.finds)) {
		return
	}
	gui_click(t, .Anim_Check, clay.ID("anim-problem", 2))
	ui = &windows[.Anim_Check]
	anim_check_open_file(one)
	gui_settle(t, .Anim_Check, anim_check_busy)
	for find in s.finds {
		testing.expectf(t, find.clip == 0, "a problem of clip %d, which is not there", find.clip)
	}
}

// What is under a field stays under the pointer while the button is down.
@(test)
a_click_beside_a_misspelt_name_counts :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := gui_rigged_model()
	ragdoll_open_window()
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	s := &app.ragdoll
	box := clay.ID("ragdoll-hitboxes")
	if _, there := gui_box(.Ragdoll, box); !testing.expect(t, there, "no hitboxes to tick") {
		return
	}
	was := s.hitboxes
	gui_click(t, .Ragdoll, clay.ID("ragdoll-surface"))
	gui_type(.Ragdoll, "zzz")
	gui_frames(.Ragdoll, 2)
	before, _ := gui_box(.Ragdoll, box)
	gui_click(t, .Ragdoll, box, held = 4)
	testing.expect(t, s.hitboxes != was, "the click did nothing")
	gui_frames(.Ragdoll, 3)
	after, _ := gui_box(.Ragdoll, box)
	testing.expect(t, after.y > before.y, "nothing is said of the name")
	// The line stays while it is pressed again.
	gui_click(t, .Ragdoll, box, held = 4)
	testing.expect(t, s.hitboxes == was, "the next click did nothing")
}

// A save that failed has changed some files all the same.
@(test)
a_failed_save_offers_the_way_back :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := gui_rigged_model()
	ragdoll_open_window()
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	old := gui_read(path)
	testing.expect(t, os.chmod(path, {.Read_User}) == nil)
	ui = &windows[.Ragdoll]
	ragdoll_write_start()
	gui_settle(t, .Ragdoll, ragdoll_busy)
	testing.expect(t, app.ragdoll.written != nil && !app.ragdoll.written.ok, "it was saved: the test tests nothing")
	testing.expect(t, os.chmod(path, {.Read_User, .Write_User}) == nil)
	back := clay.ID("ragdoll-result", 5)
	_, there := gui_box(.Ragdoll, back)
	testing.expect(t, there, "no way back is offered")
	if there {
		gui_click(t, .Ragdoll, back)
		testing.expect(t, gui_read(path) == old && app.ragdoll.written == nil)
	}
}

@(private = "file")
HELD :: "0af351dfbaf1"

// What s&box says of itself: one character of the movie, and whether a change waits.
@(private = "file")
sbox_says :: proc(pending: bool, answers: ..string) {
	b := strings.builder_make(context.temp_allocator)
	strings.write_string(&b, `{"Version":1,"Message":null,"Answers":[`)
	for a, i in answers {
		fmt.sbprintf(&b, `%s{{"Request":"%s","Message":null}}`, i > 0 ? "," : "", a)
	}
	fmt.sbprintf(&b, `],"Pending":%v,"Characters":[{{"Name":"Guard","Id":"%s","Holds":"crate","Why":null}}],"Movies":[]}}`, pending, HELD)
	gui_file("game/.toolgun/hold/characters.json", strings.to_string(b))
}

// What Toolgun asked of s&box since, which takes it.
@(private = "file")
sbox_asked :: proc() -> string {
	path := strings.concatenate({gui_folder, "/game/.toolgun/hold/ask.txt"})
	request := gui_read(path)
	_ = os.remove(path)
	return request
}

@(private = "file")
hold_wait :: proc(t: ^testing.T, until: proc() -> bool, loc := #caller_location) -> bool {
	for began := time.tick_now(); !until(); {
		gui_frames(.Hold, 2)
		if time.tick_since(began) > 30 * time.Second {
			return testing.expect(t, false, "it never comes to that", loc = loc)
		}
		time.sleep(10 * time.Millisecond)
	}
	return true
}

// s&box is done with a character once its change is applied. The next change is
// shown there again by itself, and one made while it is applied is not called in
// the movie.
@(test)
a_change_after_apply_goes_to_sbox_again :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	gui_file("game/game.sbproj", `{"Title": "Game", "Type": "game", "Org": "local", "Ident": "game", "Schema": 1}`)
	project := strings.concatenate({gui_folder, "/game"})
	testing.expect_value(t, usecases.hold_button_install(app.services, project), "")
	folder := strings.concatenate({project, "/.toolgun/hold/", HELD})
	human, problem := weapon.character_load(.Human, context.allocator)
	testing.expect_value(t, problem, "")
	FRAMES :: 90
	bones := human.skeleton.bones
	b := strings.builder_make()
	fmt.sbprintf(&b, `{{"Version": 1, "Title": "Guard", "Character": "human", "HangsFrom": "right", "Models": [], "Fps": 30, "Frames": %d, "Bones": [`, FRAMES)
	data := make([]byte, FRAMES * len(bones) * 28)
	for bone, i in bones {
		r := bone.rest
		fmt.sbprintf(&b, `%s{{"Name": "%s", "Parent": "%s", "Rest": [%v, %v, %v, %v, %v, %v, %v]}}`, i > 0 ? ", " : "", bone.name, bone.parent >= 0 ? bones[bone.parent].name : "", r.pos.x, r.pos.y, r.pos.z, r.rot.x, r.rot.y, r.rot.z, r.rot.w)
		for f in 0 ..< FRAMES {
			for v, k in ([7]f32{r.pos.x, r.pos.y, r.pos.z, r.rot.x, r.rot.y, r.rot.z, r.rot.w}) {
				endian.unchecked_put_u32le(data[(f * len(bones) + i) * 28 + k * 4:], transmute(u32)v)
			}
		}
	}
	strings.write_string(&b, "]}")
	name :: proc(file: string) -> string {return strings.concatenate({"game/.toolgun/hold/", HELD, "/", file})}
	gui_file(name("motion.json"), strings.to_string(b))
	gui_file(name("motion.f32"), string(data))
	gui_file("game/.toolgun/hold/open.txt", HELD)
	mesh := gui_file("game/.toolgun/hold/items/crate.obj", "v -4 -3 -3\nv 4 -3 -3\nv -4 3 -3\nv 4 3 -3\nv -4 -3 3\nv 4 -3 3\nv -4 3 3\nv 4 3 3\nf 1 3 2\nf 2 3 4\nf 5 6 7\nf 6 8 7\nf 1 2 5\nf 2 6 5\nf 3 7 4\nf 4 7 8\nf 1 5 3\nf 3 5 7\nf 2 4 6\nf 4 8 6\n")
	item := strings.concatenate({project, "/.toolgun/hold/items/crate.hold_item.json"})
	made, item_problem := usecases.hold_item_prepare(app.services, mesh, item)
	testing.expect_value(t, item_problem, "")
	gui_file("game/.toolgun/hold/items/crate.hold_item.json", usecases.hold_item_text(&made))
	session, read_problem := usecases.hold_session_read(app.services, folder)
	testing.expect_value(t, read_problem, "")
	session.item_path = item
	testing.expect_value(t, usecases.hold_document_save(app.services, &session), "")

	sbox_says(true)
	hold_open_window()
	ui = &windows[.Hold]
	hold_project_set(project)
	s := &app.hold
	shown :: proc() -> bool {return app.hold.fitted != nil && app.hold.fitting == nil && app.hold.live.pending}
	if !hold_wait(t, shown) {
		testing.expect_value(t, s.error, "")
		return
	}
	gui_frames(.Hold, 2)
	apply, after := clay.ID("hold-apply"), proc(i: u32) -> Element {return clay.ID("hold-after", i)}
	gui_click(t, .Hold, apply)
	request := sbox_asked()
	testing.expect(t, strings.has_suffix(request, " apply"), request)
	sbox_says(false, request)
	if !hold_wait(t, proc() -> bool {return app.hold.applied}) {
		return
	}
	testing.expect_value(t, sbox_asked(), "")

	// The next change.
	gui_click(t, .Hold, after(1))
	again := sbox_asked()
	testing.expectf(t, strings.has_prefix(again, HELD) && strings.count(again, " ") == 1, "s&box was asked for %q", again)
	testing.expect(t, !s.applied)
	gui_click(t, .Hold, after(2))
	testing.expect_value(t, sbox_asked(), "")
	sbox_says(true, request, again)
	if !hold_wait(t, proc() -> bool {return app.hold.asked == "" && app.hold.live.pending && app.hold.fitting == nil}) {
		return
	}
	gui_frames(.Hold, 2)
	gui_click(t, .Hold, after(1))
	testing.expect_value(t, sbox_asked(), "")

	// One more while it is put into the movie.
	gui_frames(.Hold, 2)
	gui_click(t, .Hold, apply)
	second := sbox_asked()
	testing.expect(t, strings.has_suffix(second, " apply"), second)
	gui_click(t, .Hold, after(0))
	sbox_says(false, request, again, second)
	if !hold_wait(t, proc() -> bool {return !app.hold.applying}) {
		return
	}
	testing.expect(t, !s.applied, "the change made since is said to be in the movie")
	again = sbox_asked()
	testing.expectf(t, strings.has_prefix(again, HELD) && strings.count(again, " ") == 1, "s&box was asked for %q", again)
	sbox_says(true, second, again)
	if !hold_wait(t, proc() -> bool {return app.hold.asked == "" && app.hold.live.pending}) {
		return
	}

	// Cancelled in Movie Maker: an undo here shows it again, too.
	sbox_says(false, second, again)
	if !hold_wait(t, proc() -> bool {return !app.hold.live.pending}) {
		return
	}
	gui_frames(.Hold, 2)
	gui_key(.Hold, sdl.K_Z, CTRL)
	again = sbox_asked()
	testing.expectf(t, strings.has_prefix(again, HELD) && strings.count(again, " ") == 1, "s&box was asked for %q", again)
}

// A font of the system that is empty or cut short is passed over.
@(test)
a_font_cut_short_is_no_font :: proc(t: ^testing.T) {
	whole := #load("../../assets/fonts/Inter-Regular.ttf", []byte)
	testing.expect(t, font_whole(whole))
	for cut in ([?]int{0, 3, 11, 40, len(whole) / 2, len(whole) - 64}) {
		testing.expectf(t, !font_whole(whole[:cut]), "%d bytes", cut)
	}
}

// What the Retargeter keeps under Get animations is found by its name, and opens.
@(test)
the_search_opens_what_get_animations_hides :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	for name in ([?]string{"Smart Port", "Motion capture", "ActionMesh", "Two characters that touch", "Stock clips"}) {
		found: ^presenters.Setting
		for f in presenters.find_all(name) {
			if setting, is := f.(^presenters.Setting); is && setting.name == name {
				found = setting
			}
		}
		if !testing.expectf(t, found != nil, "%s is not found", name) {
			continue
		}
		setting_show(found)
		gui_frames(.Retarget, 3)
		shown := false
		switch name {
		case "Smart Port":
			shown = smartport_shown()
			smart_port.open = false
		case "Motion capture":
			shown = mocap_panel.open
			mocap_close()
		case "ActionMesh":
			shown = actionmesh_panel.open
			actionmesh_close()
		case "Two characters that touch":
			shown = app.retarget.duo.on
			app.retarget.duo.on = false
		case "Stock clips":
			shown = stock_picker_shown()
		}
		testing.expectf(t, shown, "%s does not open", name)
		gui_frames(.Retarget, 2)
	}
}
