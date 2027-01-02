package main

import "core:fmt"
import "core:strings"
import "core:testing"

import sdl "vendor:sdl3"

import "../domain"
import clay "../vendor/clay"

// What was typed or read in one window is still there for the next, and what a
// field was given for a frame it does not read later.

@(test)
the_search_outlives_the_window_it_was_first_used_in :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	converter_open_window()
	gui_frames(.Converter, 2)
	gui_key(.Converter, sdl.K_K, CTRL)
	gui_type(.Converter, "collision")
	_, there := gui_box(.Converter, clay.ID("finder-row", 0))
	testing.expect(t, there, "nothing is found for collision")
	gui_key(.Converter, sdl.K_ESCAPE)
	gui_close(.Converter)
	lod_open_window()
	gui_frames(.Lod, 2)
	gui_key(.Lod, sdl.K_K, CTRL)
	gui_type(.Lod, "ragdoll and more letters than there were before in the first window")
	for _ in 0 ..< 60 {
		gui_key(.Lod, sdl.K_BACKSPACE)
	}
	_, there = gui_box(.Lod, clay.ID("finder-row", 0))
	testing.expect(t, there, "nothing is found for ragdoll")
}

@(test)
the_project_menus_search_outlives_the_window_it_was_first_used_in :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	recent := gui_job(.Publish_Connect)
	recent.rows = make([]Project_Row, 20, job_allocator(recent))
	for &r, i in recent.rows {
		r.path = job_text(recent, fmt.tprintf("/projects/number%d/number%d.sbproj", i, i))
	}
	app.projects.recent = gui_job_done(recent)
	for kind in ([2]Window{.Converter, .Lod}) {
		if kind == .Converter {
			converter_open_window()
		} else {
			lod_open_window()
		}
		gui_frames(kind, 2)
		gui_click(t, kind, clay.ID("project-chip"))
		gui_frames(kind, 2)
		gui_type(kind, kind == .Converter ? "number1" : "number1 and then some more of it than before")
		gui_frames(kind, 2)
		if kind == .Converter {
			_, there := gui_box(kind, clay.ID("project-chip", 2))
			testing.expect(t, !there, "number0 is listed for number1")
		}
		gui_key(kind, sdl.K_ESCAPE)
		gui_close(kind)
	}
}

@(private = "file")
suggest_names_given: []string
@(private = "file")
suggest_typed: Field

// A field of a window's own names, as the tools have them, in a window of its own.
@(private = "file")
suggest_frames :: proc(kind: Window, times := 1) {
	for _ in 0 ..< times {
		w := &windows[kind]
		ui = w
		given := context
		context = w.ctx
		clay.SetCurrentContext(w.clay)
		clay.SetLayoutDimensions({w.width, w.height})
		clay.SetPointerState(w.pointer, w.down)
		focus_frame_begin()
		clay.BeginLayout()
		if clay.UI(clay.ID("test-root"))({layout = {sizing = {fixed(400), grow()}, layoutDirection = .TopToBottom}}) {
			// Made for this frame alone, as anim_bone_names and the others do.
			names := make([]string, len(suggest_names_given), context.temp_allocator)
			for name, i in suggest_names_given {
				names[i] = strings.clone(name, context.temp_allocator)
			}
			_ = suggest_field("test-field", &suggest_typed, .Own, "A bone", names)
		}
		clay.EndLayout(0)
		focus_frame_end()
		clear(&w.keys)
		strings.builder_reset(&w.typed)
		context = given
		ui = &windows[.Main]
		free_all(context.temp_allocator)
	}
}

@(test)
suggestions_keep_the_names_they_were_asked_with :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	converter_open_window()
	names := [?]string{"pelvis", "spine_lower", "spine_upper", "thigh_left", "thigh_right"}
	suggest_names_given = names[:]
	defer suggest_names_given = nil
	suggest_typed = {}
	w := &windows[.Converter]
	w.focus = clay.ID("test-field").id
	suggest_frames(.Converter, 2)
	for letters in ([2]string{"th", "igh_r"}) {
		strings.write_string(&w.typed, letters)
		suggest_frames(.Converter, 4)
	}
	append(&w.keys, Key{key = sdl.K_DOWN})
	suggest_frames(.Converter)
	append(&w.keys, Key{key = sdl.K_RETURN})
	suggest_frames(.Converter)
	testing.expect_value(t, field_text(&suggest_typed), "thigh_right")
	// Left with a slip in it, the nearest is offered from the same names.
	field_set(&suggest_typed, "")
	suggest_frames(.Converter, 2)
	strings.write_string(&w.typed, "spine_uper")
	suggest_frames(.Converter, 4)
	w.focus = 0
	suggest_frames(.Converter, 3)
	_, there := gui_box(.Converter, clay.ID("test-field", 7))
	testing.expect(t, there, "the nearest name is not offered")
}

// The surfaces of a model are in the job that read it. The model is read again
// by itself (another install was found) while the field is open.
@(test)
suggestions_outlive_the_job_that_read_their_names :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	path := gui_rigged_model()
	ragdoll_open_window()
	ragdoll_open_file(path)
	gui_settle(t, .Ragdoll, ragdoll_busy)
	surfaces :: proc(job: ^Job) -> []string {
		return job_strings(job, {"flesh", "metal", "metal.sheet", "wood", "wood.sheet"})
	}
	s := &app.ragdoll
	if !testing.expect(t, ragdoll_session() != nil && s.fitted, s.fit_error) {
		return
	}
	s.opened.ragdoll.session.surfaces = surfaces(s.opened)
	windows[.Ragdoll].focus = clay.ID("ragdoll-surface").id
	gui_frames(.Ragdoll, 2)
	gui_type(.Ragdoll, "met")
	app.engine = domain.Engine{path = gui_folder}
	gui_frames(.Ragdoll)
	testing.expect(t, s.opening != nil, "it is not read again")
	for !job_done(s.opening) {}
	s.opening.ragdoll.session.surfaces = surfaces(s.opening)
	gui_frames(.Ragdoll, 4)
	gui_type(.Ragdoll, "al.s")
	gui_frames(.Ragdoll, 2)
	gui_key(.Ragdoll, sdl.K_DOWN)
	gui_key(.Ragdoll, sdl.K_RETURN)
	gui_frames(.Ragdoll, 2)
	testing.expect_value(t, s.surface, "metal.sheet")
}

// What a view writes into itself is in the atlas the first time it is drawn.
@(test)
a_views_own_text_is_in_its_first_picture :: proc(t: ^testing.T) {
	context = gui_up(t)
	defer gui_down()
	converter_open_window()
	gui_frames(.Converter)
	commands: clay.ClayArray(clay.RenderCommand)
	ui = &windows[.Converter]
	text_prepare(&commands)
	// Every glyph of it is there already: asking for it changes nothing.
	made := glyphs.generation
	studio_label({10, 10}, "XYZ 0123456789 triangles, fps", ui.theme.text)
	text_prepare(&commands)
	testing.expect_value(t, glyphs.generation, made)
}
