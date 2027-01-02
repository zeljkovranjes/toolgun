package main

import "core:fmt"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:testing"

import sdl "vendor:sdl3"

import "../domain"
import ac "../domain/assetcheck"
import "../usecases"
import clay "../vendor/clay"

// Presses that count twice, and what can be taken back.

// Publish with a model, a team and an address looked up, as if logged in. What
// it would send goes nowhere.
@(private = "file")
publish_ready :: proc(ident: string, exists: bool, ragdoll := true) {
	s := &app.publish
	publish_open_window()
	opened := gui_job(.Publish_Connect)
	opened.path = job_text(opened, gui_file("game/Assets/models/crate.vmdl", "{}"))
	opened.publish.check = {model = opened.path, title = "Crate", ident = "crate", has_ragdoll = ragdoll, can_add_ragdoll = !ragdoll, has_collision = true}
	s.opened = gui_job_done(opened)
	s.path, s.filled_for = publish_copy(opened.path), publish_copy(opened.path)
	field_set(&s.title, "Crate")
	account := gui_job(.Publish_Connect)
	account.publish.account = {state = .Connected, name = "player", orgs = make([]usecases.Publish_Org, 2, job_allocator(account))}
	account.publish.account.orgs[0], account.publish.account.orgs[1] = {ident = "example"}, {ident = "workshop"}
	s.account = gui_job_done(account)
	s.team = 0
	publish_at(ident, exists)
	gui_frames(.Publish, 3)
}

@(private = "file")
publish_copy :: proc(text: string) -> string {
	return strings.clone(text, windows[.Publish].ctx.allocator)
}

// The address typed in, and what was found there.
@(private = "file")
publish_at :: proc(ident: string, exists: bool) {
	s := &app.publish
	ui = &windows[.Publish]
	context.allocator = windows[.Publish].ctx.allocator
	field_set(&s.ident, ident)
	looked := gui_job(.Publish_Lookup)
	looked.publish.org, looked.publish.ident = job_text(looked, publish_team_ident()), job_text(looked, ident)
	looked.publish.found = {exists = exists, type = "model", title = exists ? "Somebody's crate" : ""}
	job_drop(&s.looked)
	s.looked = gui_job_done(looked)
	s.lookup_key = publish_copy(strings.concatenate({publish_team_ident(), "/", ident}, context.temp_allocator))
}

@(private = "file")
publish_sends :: proc() -> bool {
	return app.publish.sending != nil || app.publish.sent != nil
}

// The question about a ragdoll was asked of a new address. The address is
// another one by the time it is answered, or is still looked up.
@(test)
publish_answers_only_what_was_asked :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	s := &app.publish
	publish_ready("crate", exists = false, ragdoll = false)
	gui_click(t, .Publish, clay.ID("publish-go"))
	gui_frames(.Publish, 2)
	testing.expect_value(t, s.asking, Publish_Question.Ragdoll)
	publish_wait()
	publish_at("taken", exists = true)
	publish_answer(false)
	testing.expect(t, !publish_sends(), "an update went out that the button never named")
	gui_frames(.Publish, 2)
	_, there := gui_box(.Publish, clay.ID("publish-without"))
	testing.expect(t, !there, "the question of another address still stands")

	// The same while the new address is looked up.
	publish_at("crate", exists = false)
	gui_frames(.Publish, 2)
	gui_click(t, .Publish, clay.ID("publish-go"))
	publish_wait()
	job_drop(&s.looked)
	ui = &windows[.Publish]
	publish_answer(false)
	testing.expect(t, !publish_sends(), "it was sent while the address was looked up")

	// Another team, and another model.
	publish_at("crate", exists = false)
	gui_frames(.Publish, 2)
	gui_click(t, .Publish, clay.ID("publish-go"))
	publish_wait()
	s.team = 1
	publish_at("crate", exists = false)
	publish_answer(false)
	testing.expect(t, !publish_sends(), "it was sent under another team")

	// Answered as asked, it goes.
	gui_frames(.Publish, 2)
	gui_click(t, .Publish, clay.ID("publish-go"))
	ui = &windows[.Publish]
	publish_answer(false)
	testing.expect(t, !publish_sends(), "the question was answered before it could be read")
	gui_frames(.Publish, 2)
	publish_wait()
	gui_click(t, .Publish, clay.ID("publish-without"))
	testing.expect(t, publish_sends(), "the answer does nothing")
}

// As if half a second had gone by.
@(private = "file")
publish_wait :: proc() {
	app.publish.said_at -= ANSWER_AFTER_MS
}

@(test)
publish_updates_only_after_two_presses :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	s := &app.publish
	publish_ready("crate", exists = true)
	go := clay.ID("publish-go")
	gui_click(t, .Publish, go)
	testing.expect(t, s.said != "" && !publish_sends())
	gui_click(t, .Publish, go, clicks = 2)
	testing.expect(t, !publish_sends(), "a double-click updates it")
	// A double-click of a slow hand.
	publish_wait()
	gui_click(t, .Publish, go, clicks = 2)
	testing.expect(t, !publish_sends(), "a slow double-click updates it")

	// Held keys: first on the button, then the key of the blue button.
	s.said = ""
	windows[.Publish].focus = go.id
	gui_key(.Publish, sdl.K_RETURN)
	publish_wait()
	for _ in 0 ..< 20 {
		gui_key(.Publish, sdl.K_RETURN, repeat = true)
		gui_key(.Publish, sdl.K_RETURN, CTRL, repeat = true)
	}
	testing.expect(t, s.said != "" && !publish_sends(), "a key held down updates it")

	// Another address in between, and back again.
	publish_at("other", exists = true)
	gui_frames(.Publish)
	publish_at("crate", exists = true)
	gui_frames(.Publish)
	gui_click(t, .Publish, go)
	testing.expect(t, !publish_sends(), "a press for another address counts")
	publish_wait()
	gui_click(t, .Publish, go)
	testing.expect(t, publish_sends(), "two presses do nothing")
}

@(private = "file")
check_project :: proc() -> (folder, unused: string) {
	folder, _ = filepath.join({gui_folder, "shop"}, context.allocator)
	gui_file("shop/shop.sbproj", `{"Title": "Shop", "Type": "game", "Org": "local", "Ident": "shop", "Schema": 1, "Metadata": {"StartupScene": "scenes/main.scene"}}`)
	gui_file("shop/Assets/scenes/main.scene", `{"GameObjects": [], "__references": []}`)
	vmat := "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n"
	gui_file("shop/Assets/materials/other.vmat", vmat)
	return folder, gui_file("shop/Assets/materials/old.vmat", vmat)
}

@(private = "file")
check_scan :: proc(t: ^testing.T, folder: string) {
	s := &app.asset_check
	ui = &windows[.Asset_Check]
	field_set(&s.project, folder)
	asset_check_scan()
	gui_settle(t, .Asset_Check, asset_check_busy)
}

@(test)
project_check_fixes_only_what_was_read :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	folder, unused := check_project()
	asset_check_open_window()
	check_scan(t, folder)
	s := &app.asset_check
	slice.fill(s.on[:], true)
	gui_frames(.Asset_Check)
	all := clay.ID("check-fix-all")
	gui_click(t, .Asset_Check, all)
	gui_frames(.Asset_Check, 2)
	testing.expect(t, len(s.confirm) > 0, "nothing is asked")
	apply := clay.ID("check-apply")
	gui_click(t, .Asset_Check, apply, clicks = 2)
	testing.expect(t, s.fixing == nil, "a double-click fixes it all")
	s.confirm_at -= ANSWER_AFTER_MS
	gui_click(t, .Asset_Check, apply, clicks = 2)
	s.confirm_at = windows[.Asset_Check].last_frame
	gui_key(.Asset_Check, sdl.K_RETURN, CTRL)
	for _ in 0 ..< 10 {
		gui_key(.Asset_Check, sdl.K_RETURN, CTRL, repeat = true)
	}
	testing.expect(t, s.fixing == nil && os.exists(unused), "a held key fixes it all")
	s.confirm_at -= ANSWER_AFTER_MS
	gui_click(t, .Asset_Check, apply)
	testing.expect(t, s.fixing != nil, "the second press does nothing")
	gui_settle(t, .Asset_Check, asset_check_busy)
	testing.expect(t, !os.exists(unused), "nothing was fixed")
}

// A fix is of what is in sight, whichever way it is asked for, and says how many
// files it changes. Unused files go away only when they are meant.
@(test)
project_check_fixes_what_is_in_sight :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	folder, unused := check_project()
	gui_file("shop/Assets/materials/floor.vmat", "\"Layer0\"\n{\n\t\"shader\" \"shaders/complex.shader\"\n}\n")
	gui_file("shop/Assets/materials/old.vmat", "\"Layer0\"\n{\n\t\"shader\" \"shaders/glass.shader\"\n}\n")
	unused_copy := gui_file("shop/Assets/materials/other_copy.vmat", gui_read(gui_file("shop/Assets/materials/other.vmat", "\"Layer0\"\n{\n\t\"shader\" \"shaders/blendable.shader\"\n}\n")))
	ROOMS :: 14
	WRONG :: `{"GameObjects": [{"__guid": "a", "Components": [{"__type": "Sandbox.ModelRenderer", "MaterialOverride": "Materials/Floor.vmat"}, {"__type": "Sandbox.ModelRenderer", "MaterialOverride": "MATERIALS/floor.vmat"}]}]}`
	rooms: [ROOMS]string
	for &room, i in rooms {
		room = gui_file(fmt.tprintf("shop/Assets/scenes/room_%d.scene", i + 10), WRONG)
	}
	// Which rooms are not as they were.
	changed :: proc(rooms: []string) -> (n: int, last: string) {
		for room in rooms {
			if gui_read(room) != WRONG {
				n += 1
				last = room
			}
		}
		return
	}
	asset_check_open_window()
	check_scan(t, folder)
	s := &app.asset_check
	agree :: proc(t: ^testing.T, keys := false) {
		gui_frames(.Asset_Check, 2)
		app.asset_check.confirm_at -= ANSWER_AFTER_MS
		if keys {
			gui_key(.Asset_Check, sdl.K_RETURN, CTRL)
		} else {
			gui_click(t, .Asset_Check, clay.ID("check-apply"))
		}
		gui_settle(t, .Asset_Check, asset_check_busy)
	}
	search :: proc(text: string) {
		ui = &windows[.Asset_Check]
		field_set(&app.asset_check.list.filter, text)
		gui_frames(.Asset_Check, 2)
	}
	search("room_12")
	gui_click(t, .Asset_Check, clay.ID("check-fix-all"))
	testing.expect_value(t, usecases.asset_fix_files(asset_check_report(), s.confirm[:]).all, 1)
	agree(t)
	n, last := changed(rooms[:])
	testing.expectf(t, n == 1 && last == rooms[2], "the button changed %d files", n)
	search("room_14")
	gui_key(.Asset_Check, sdl.K_RETURN, CTRL)
	agree(t, keys = true)
	n, _ = changed(rooms[:])
	testing.expectf(t, n == 2 && gui_read(rooms[4]) != WRONG, "the keys changed %d files", n - 1)
	search("room_16")
	gui_click(t, .Asset_Check, clay.ID("check-kind-fix", u32(ac.Kind.Case_Mismatch)))
	agree(t)
	n, _ = changed(rooms[:])
	testing.expectf(t, n == 3 && gui_read(rooms[6]) != WRONG, "the group's button changed %d files", n - 2)

	// All of them: the button's number is that of the files that are others then
	// or gone, and the unused one stays.
	files_of :: proc(folder: string) -> (texts: map[string]string) {
		texts = make(map[string]string)
		walker := os.walker_create(folder)
		defer os.walker_destroy(&walker)
		for info in os.walker_walk(&walker) {
			path, _ := strings.replace_all(info.fullpath, "\\", "/")
			if info.type == .Regular && !strings.contains(path, "/.toolgun/") {
				texts[strings.clone(path)] = gui_read(path)
			}
		}
		return
	}
	search("")
	before := files_of(folder)
	gui_click(t, .Asset_Check, clay.ID("check-fix-all"))
	counted := usecases.asset_fix_files(asset_check_report(), s.confirm[:])
	for i in s.confirm {
		testing.expect(t, asset_check_report().findings[i].kind != .Unused, "an unused file is among them")
	}
	agree(t)
	after := files_of(folder)
	other := 0
	for path, text in before {
		now, there := after[path]
		other += !there || now != text ? 1 : 0
	}
	testing.expect_value(t, counted.changed + counted.away, other)
	n, _ = changed(rooms[:])
	testing.expect_value(t, n, ROOMS)
	testing.expect(t, os.exists(unused) && os.exists(unused_copy), "Fix all put an unused file away")
	// Ticked, it goes.
	for f, i in asset_check_report().findings {
		s.on[i] = f.absolute == unused
	}
	gui_frames(.Asset_Check, 2)
	gui_click(t, .Asset_Check, clay.ID("check-fix-all"))
	testing.expect_value(t, usecases.asset_fix_files(asset_check_report(), s.confirm[:]), usecases.Asset_Fix_Files{all = 1, away = 1})
	agree(t)
	testing.expect(t, !os.exists(unused), "the ticked file is not put away")
}

// Ctrl+Z is for what was done in this window; an older fix has its button, and
// a question that names it.
@(test)
project_check_asks_before_it_undoes_an_older_fix :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	folder, unused := check_project()
	asset_check_open_window()
	fix :: proc(t: ^testing.T) {
		slice.fill(app.asset_check.on[:], true)
		gui_frames(.Asset_Check)
		ui = &windows[.Asset_Check]
		fixable, _ := asset_check_fixable()
		asset_check_ask(fixable)
		asset_check_fix_start()
		gui_settle(t, .Asset_Check, asset_check_busy)
	}
	check_scan(t, folder)
	fix(t)
	testing.expect(t, !os.exists(unused), "nothing was fixed")
	// Another day.
	window_close(.Asset_Check)
	asset_check_open_window()
	check_scan(t, folder)
	s := &app.asset_check
	gui_key(.Asset_Check, sdl.K_Z, CTRL)
	gui_settle(t, .Asset_Check, asset_check_busy)
	testing.expect(t, !os.exists(unused) && s.older == "", "Ctrl+Z undid a fix from before")
	gui_click(t, .Asset_Check, clay.ID("check-undo"))
	gui_frames(.Asset_Check, 2)
	testing.expect(t, s.undoing == nil && s.older != "", "an older fix is undone without a question")
	testing.expect(t, strings.contains(s.older_text, "20") && strings.contains(s.older_text, ":"), s.older_text)
	gui_click(t, .Asset_Check, clay.ID("check-older-undo"))
	testing.expect(t, s.undoing == nil, "answered before it could be read")
	s.older_at -= ANSWER_AFTER_MS
	gui_click(t, .Asset_Check, clay.ID("check-older-undo"))
	gui_settle(t, .Asset_Check, asset_check_busy)
	testing.expect(t, os.exists(unused), "the older fix was not undone")
	// Made here, Ctrl+Z takes it back.
	fix(t)
	testing.expect(t, !os.exists(unused), "nothing was fixed again")
	gui_key(.Asset_Check, sdl.K_Z, CTRL)
	gui_settle(t, .Asset_Check, asset_check_busy)
	testing.expect(t, os.exists(unused), "Ctrl+Z does not undo the fix made here")
}

@(private = "file")
ragdoll_with_body :: proc(t: ^testing.T) -> (path: string, ok: bool) {
	path = gui_rigged_model()
	ragdoll_open_window()
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	s := &app.ragdoll
	return path, testing.expect(t, s.fitted && len(s.ragdoll.bodies) > 4, s.fit_error)
}

@(private = "file")
ragdoll_body_named :: proc(name: string) -> int {
	for b, i in app.ragdoll.ragdoll.bodies {
		if b.name == name {
			return i
		}
	}
	return -1
}

@(test)
ragdoll_undoes_a_change_after_another_body_was_chosen :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	if _, ok := ragdoll_with_body(t); !ok {
		return
	}
	s := &app.ragdoll
	s.list, s.mirror = .Bodies, false
	s.selected = ragdoll_body_named("pelvis")
	gui_frames(.Ragdoll, 2)
	testing.expect_value(t, len(s.undo), 0)
	// Its weight, typed in.
	windows[.Ragdoll].focus = clay.ID("ragdoll-body-mass").id
	gui_frames(.Ragdoll, 2)
	gui_type(.Ragdoll, "9")
	gui_frames(.Ragdoll, 2)
	windows[.Ragdoll].focus = 0
	testing.expect_value(t, ragdoll_body_edit("pelvis").mass, 9)
	testing.expect_value(t, len(s.undo), 1)
	// Looking at another is no step.
	s.selected = ragdoll_body_named("head")
	gui_frames(.Ragdoll, 3)
	testing.expect_value(t, len(s.undo), 1)
	gui_key(.Ragdoll, sdl.K_Z, CTRL)
	gui_frames(.Ragdoll, 2)
	testing.expect_value(t, ragdoll_body_edit("pelvis").mass, 0)
	testing.expect_value(t, len(s.redo), 1)
	gui_key(.Ragdoll, sdl.K_Y, CTRL)
	gui_frames(.Ragdoll, 2)
	testing.expect_value(t, ragdoll_body_edit("pelvis").mass, 9)
}

@(test)
ragdoll_undoes_made_for_and_the_defaults :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	if _, ok := ragdoll_with_body(t); !ok {
		return
	}
	s := &app.ragdoll
	ui = &windows[.Ragdoll]
	w := ui
	context.allocator = w.ctx.allocator
	ragdoll_body_set("pelvis", {mass = 9})
	s.changed = true
	gui_frames(.Ragdoll, 2)
	kilos := s.ragdoll.bodies[ragdoll_body_named("pelvis")].mass
	testing.expect(t, abs(kilos - 9) < .01, "the weight is not taken")
	bodies := len(s.ragdoll.bodies)

	gui_click(t, .Ragdoll, clay.ID("ragdoll-mode", u32(domain.Ragdoll_Mode.Chain)))
	gui_frames(.Ragdoll, 3)
	testing.expect_value(t, s.mode, domain.Ragdoll_Mode.Chain)
	testing.expect_value(t, len(s.edits), 0)
	gui_key(.Ragdoll, sdl.K_Z, CTRL)
	gui_frames(.Ragdoll, 3)
	testing.expect_value(t, s.mode, domain.Ragdoll_Mode.Auto)
	testing.expect_value(t, ragdoll_body_edit("pelvis").mass, 9)
	testing.expect_value(t, len(s.ragdoll.bodies), bodies)

	s.closed.fine = false
	field_set(&s.density, "1200")
	s.capsules, s.stale = true, true
	gui_frames(.Ragdoll, 3)
	gui_click(t, .Ragdoll, clay.ID("ragdoll-defaults"))
	gui_frames(.Ragdoll, 3)
	testing.expect_value(t, field_text(&s.density), RAGDOLL_DENSITY_TEXT)
	testing.expect(t, !s.capsules && len(s.edits) == 0)
	gui_key(.Ragdoll, sdl.K_Z, CTRL)
	gui_frames(.Ragdoll, 3)
	testing.expect_value(t, field_text(&s.density), "1200")
	testing.expect(t, s.capsules, "the capsules are not back")
	testing.expect_value(t, ragdoll_body_edit("pelvis").mass, 9)
	kilos = s.ragdoll.bodies[ragdoll_body_named("pelvis")].mass
	testing.expect(t, abs(kilos - 9) < .01, "the weight is not back")
}

// The link is for the save it stands under, whatever copies lie around.
@(test)
a_save_puts_back_what_it_replaced :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path, ok := ragdoll_with_body(t)
	if !ok {
		return
	}
	s := &app.ragdoll
	back := clay.ID("ragdoll-result", 5)
	old := gui_read(path)
	// One of another day, and one that sorts after every other.
	gui_file("game/Assets/models/body.vmdl.20200101-000000.bak", "of another day")
	gui_file("game/Assets/models/body.vmdl.29990101-000000.bak", "of a clock that was ahead")
	save :: proc(t: ^testing.T) {
		ui = &windows[.Ragdoll]
		ragdoll_write_start()
		gui_settle(t, .Ragdoll, ragdoll_busy)
	}
	save(t)
	first := gui_read(path)
	testing.expect(t, first != old, "nothing was saved")
	gui_click(t, .Ragdoll, back)
	testing.expect(t, gui_read(path) == old, "the file is not what it was before the save")
	_, there := gui_box(.Ragdoll, clay.ID("ragdoll-result", 2))
	gui_frames(.Ragdoll, 2)
	// Two in one second: each has its own.
	save(t)
	first = gui_read(path)
	ragdoll_body_set("pelvis", {mass = 9})
	s.changed = true
	gui_frames(.Ragdoll, 2)
	save(t)
	testing.expect(t, gui_read(path) != first)
	gui_click(t, .Ragdoll, back)
	testing.expect(t, gui_read(path) == first, "the second save put the first one's copy back")
	// Changed since by somebody else: it stays, and the notice says so.
	save(t)
	_ = os.write_entire_file(path, strings.concatenate({gui_read(path), "\n"}))
	gui_frames(.Ragdoll, 2)
	mine := gui_read(path)
	gui_click(t, .Ragdoll, back)
	gui_frames(.Ragdoll, 2)
	testing.expect(t, gui_read(path) == mine, "a later change is lost")
	testing.expect(t, s.written != nil && strings.contains(s.written.saved.problem, "changed since"), "nothing is said")
	// A new model replaces nothing, though there is an old copy of its name.
	gui_file("game/Assets/models/body.vmdl", old)
	ui = &windows[.Ragdoll]
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	gui_file("game/Assets/models/fresh.vmdl.20200101-000000.bak", "of another day")
	s.output_mode = .New_Model
	field_set(&s.output, strings.concatenate({gui_folder, "/game/Assets/models/fresh.vmdl"}))
	save(t)
	if testing.expect(t, s.written != nil && s.written.ok, s.written != nil ? s.written.error : "") {
		_, there = gui_box(.Ragdoll, back)
		testing.expect(t, !there, "an old copy is offered for a new model")
	}
}

@(test)
the_converter_replaces_only_the_file_it_named :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	gui_file("walk.bvh", GUI_BVH)
	first, second := gui_file("first.fbx", "my first"), gui_file("second.fbx", "my second")
	converter_open_window()
	ui = &windows[.Converter]
	converter_open_file(strings.concatenate({gui_folder, "/walk.bvh"}))
	gui_settle(t, .Converter, converter_busy)
	s := &app.converter
	convert :: proc(t: ^testing.T, to: string) {
		ui = &windows[.Converter]
		converter_dialog_answer(.Converter_Output, to)
		gui_frames(.Converter, 2)
		gui_click(t, .Converter, clay.ID("converter-write"))
		gui_settle(t, .Converter, converter_busy)
	}
	replace := clay.ID("converter-replace")
	convert(t, first)
	_, there := gui_box(.Converter, replace)
	testing.expect(t, there && gui_read(first) == "my first", "it is not asked about")
	// Another name that is taken, and the button of the first one.
	ui = &windows[.Converter]
	converter_dialog_answer(.Converter_Output, second)
	gui_frames(.Converter, 2)
	_, there = gui_box(.Converter, replace)
	testing.expect(t, !there, "the button stands for a file it did not name")
	testing.expect_value(t, gui_read(second), "my second")
	converter_dialog_answer(.Converter_Output, first)
	s.written_at -= ANSWER_AFTER_MS
	gui_frames(.Converter, 2)
	gui_click(t, .Converter, replace)
	gui_settle(t, .Converter, converter_busy)
	testing.expect(t, s.written != nil && s.written.ok && gui_read(first) != "my first", "it was not replaced")
	copies, _ := filepath.glob(strings.concatenate({first, ".*.bak"}), context.allocator)
	if testing.expect_value(t, len(copies), 1) {
		testing.expect_value(t, gui_read(copies[0]), "my first")
	}
	gui_click(t, .Converter, clay.ID("converter-result", 5))
	testing.expect_value(t, gui_read(first), "my first")
}

// A stock clip plays in the open animation's place and gives it back as it was.
@(test)
a_stock_clip_leaves_the_open_animation_as_it_was_set :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	own, stock := gui_file("own.bvh", GUI_BVH), gui_file("stock.bvh", GUI_BVH)
	app.engine = domain.Engine{path = strings.clone(gui_folder)}
	retarget_open_window()
	busy :: proc() -> bool {
		s := &app.retarget
		return s.rigs[.Source].loading != nil || s.rigs[.Source].clip_job != nil && !job_done(s.rigs[.Source].clip_job)
	}
	ui = &windows[.Retarget]
	retarget_open_source(own)
	gui_settle(t, .Retarget, busy)
	s := &app.retarget
	rig := &s.rigs[.Source]
	if !testing.expect(t, rig.shown != nil, rig.error) {
		return
	}
	ui = &windows[.Retarget]
	context.allocator = ui.ctx.allocator
	edits := clip_edits(0)
	append(&edits.done, domain.Frame_Range{first = 1, last = 2})
	edits.mirror = true
	rig.picked[0] = false
	rig_assign(rig, .Head, 1)
	extras_toggle_marker(1, 3)
	gui_frames(.Retarget, 2)

	// As the list does when a row is clicked.
	p := &stock_picker
	stock_picker_start()
	job_drop(&p.job)
	list := gui_job(.Publish_Connect)
	list.stock.animations = make([]usecases.Stock_Animation, 1, job_allocator(list))
	graphs := make([]string, 1, job_allocator(list))
	graphs[0] = "stock.ag"
	list.stock.animations[0] = {name = "stock", graphs = graphs, model = "stock", model_file = job_text(list, stock)}
	p.job = gui_job_done(list)
	gui_frames(.Retarget, 2)
	for name in domain.STOCK_GROUP_NAMES {
		ui = &windows[.Retarget]
		list_fold(&p.list, name, false)
	}
	gui_frames(.Retarget, 3)
	gui_click(t, .Retarget, clay.ID("stock-clip", 1))
	gui_settle(t, .Retarget, busy)
	testing.expect(t, rig.shown != nil && rig.shown.path == stock, "the stock clip is not shown")
	ui = &windows[.Retarget]
	stock_picker_close()
	gui_settle(t, .Retarget, busy)
	if !testing.expect(t, rig.shown != nil && rig.shown.path == own, "the animation is not back") {
		return
	}
	edits = clip_edits(0)
	testing.expect(t, edits.mirror && len(edits.done) == 1 && edits.done[0].first == 1 && edits.done[0].last == 2, "its trims are gone")
	testing.expect(t, !rig.picked[0], "it is ticked again")
	testing.expect_value(t, rig.mapping.bones[.Head], 1)
	testing.expect(t, rig.edited, "its bones count as found")
	split := clip_split(0)
	testing.expect(t, len(split.markers) == 1 && split.markers[0] == 1, "its pieces are gone")
}

// A mesh file with so many materials, walls first.
gui_materials :: proc(name: string, count: int) {
	mesh, looks := strings.builder_make(), strings.builder_make()
	fmt.sbprintf(&mesh, "mtllib %s.mtl\nv 0 0 0\nv 1 0 0\nv 0 1 0\n", filepath.base(name))
	for i in 0 ..< count {
		look := fmt.tprintf("%s_%s_%d", filepath.base(name), i < 7 ? "wall" : "brick", i)
		fmt.sbprintf(&looks, "newmtl %s\nKd 1 1 1\n", look)
		fmt.sbprintf(&mesh, "usemtl %s\nf 1 2 3\n", look)
	}
	gui_file(strings.concatenate({name, ".obj"}), strings.to_string(mesh))
	gui_file(strings.concatenate({name, ".mtl"}), strings.to_string(looks))
}

// A search that is cleared leaves no setting of it, and what was left out of a
// conversion stays out when a file is added.
@(test)
materials_keep_their_ticks_and_say_what_is_edited :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	gui_materials("sources/house", 14)
	material_open_window()
	ui = &windows[.Material]
	material_add_sources({strings.concatenate({gui_folder, "/sources"})})
	gui_settle(t, .Material, material_busy)
	s := &app.material
	session := material_session()
	if !testing.expect(t, session != nil && len(session.materials) == 14, s.error) {
		return
	}
	off := strings.clone(session.materials[1].name)
	s.on[1] = false
	gui_materials("more/shed", 1)
	material_add_sources({strings.concatenate({gui_folder, "/more"})})
	gui_settle(t, .Material, material_busy)
	session = material_session()
	testing.expect_value(t, len(session.materials), 15)
	for m, i in session.materials {
		testing.expectf(t, s.on[i] == (m.name != off), "%s is ticked: %v", m.name, s.on[i])
	}
	field_set(&s.list.filter, "wall")
	gui_frames(.Material, 2)
	s.inspector = 2
	gui_frames(.Material, 2)
	testing.expect_value(t, s.inspector, 2)
	field_set(&s.list.filter, "")
	gui_frames(.Material, 2)
	testing.expect_value(t, s.inspector, 0)
}
