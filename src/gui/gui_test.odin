package main

import "base:runtime"
import "core:fmt"
import "core:math/linalg"
import "core:mem"
import "core:mem/virtual"
import "core:os"
import "core:path/filepath"
import "core:slice"
import "core:strings"
import "core:sync"
import "core:testing"
import "core:time"

import sdl "vendor:sdl3"

import "../adapters"
import "../domain"
import "../formats/dmx"
import "../formats/model"
import "../usecases"
import clay "../vendor/clay"

// The windows as a person has them, drawn where nobody sees them: real events
// go in, real frames come out. What is freed is overwritten, a frame's scratch
// memory at its end and a window's or a job's by going back to the system, so
// whatever still reads it fails.

@(private = "file")
turn: sync.Mutex
@(private = "file")
started: bool
// The main window's memory: as in the program, it is never given back.
@(private = "file")
session_arena: virtual.Arena

// The folder of the test's files. Its settings are in there, too.
gui_folder: string

// What windows would send to sbox.game or fetch. Nothing goes out.
gui_sent: int

// Two blocks that take turns: freed memory holds 0xDD for the whole next frame.
@(private = "file")
Scratch :: struct {
	blocks:   [2][]u8,
	at, used: int,
}

@(private = "file")
scratch: Scratch

@(private = "file")
scratch_allocator :: proc(data: rawptr, mode: runtime.Allocator_Mode, size, alignment: int, old: rawptr, old_size: int, loc := #caller_location) -> ([]byte, runtime.Allocator_Error) {
	s := (^Scratch)(data)
	switch mode {
	case .Alloc, .Alloc_Non_Zeroed, .Resize, .Resize_Non_Zeroed:
		base := int(uintptr(raw_data(s.blocks[s.at])))
		from := mem.align_forward_int(base + s.used, max(alignment, 1)) - base
		if from + size > len(s.blocks[s.at]) {
			return nil, .Out_Of_Memory
		}
		s.used = from + size
		out := s.blocks[s.at][from:][:size]
		kept := mode == .Resize || mode == .Resize_Non_Zeroed ? min(old_size, size) : 0
		mem.zero_slice(out[kept:])
		copy(out, ([^]u8)(old)[:kept])
		return out, nil
	case .Free_All:
		mem.set(raw_data(s.blocks[s.at]), 0xDD, s.used)
		s.at, s.used = 1 - s.at, 0
		return nil, nil
	case .Free, .Query_Features, .Query_Info:
	}
	return nil, .Mode_Not_Implemented
}

// Starts a test of the windows, one at a time: they are one program's.
// context = gui_up(t); defer gui_down().
gui_up :: proc(t: ^testing.T) -> runtime.Context {
	for began := time.tick_now(); !sync.mutex_try_lock(&turn); {
		if time.tick_since(began) > 5 * time.Minute {
			testing.fail_now(t, "a test before this one ended in the middle")
		}
		time.sleep(5 * time.Millisecond)
	}
	given := context
	context = runtime.default_context()
	context.assertion_failure_proc, context.logger = given.assertion_failure_proc, given.logger
	context.allocator = virtual.arena_allocator(&session_arena)
	for &block in scratch.blocks {
		if block == nil {
			block = make([]u8, 256 * mem.Megabyte, runtime.heap_allocator())
		}
	}
	scratch.used = 0
	context.temp_allocator = {scratch_allocator, &scratch}
	folder, _ := os.make_directory_temp("", "toolgun-gui-test-*", context.allocator)
	gui_folder, _ = os.get_absolute_path(folder, context.allocator)
	gui_sent = 0
	shot.path = "nowhere"
	shot.width, shot.height = 1100, 720
	for &w, kind in windows {
		window_init(&w, kind)
		w.theme = DARK
	}
	ui = &windows[.Main]
	app = {}
	app.services = adapters.os_services()
	app.services.env.config_directory = proc(allocator: runtime.Allocator) -> string {return strings.concatenate({gui_folder, "/settings"}, allocator)}
	app.services.http.request = proc(request: usecases.Http_Request, allocator: runtime.Allocator) -> usecases.Http_Reply {
		sync.atomic_add(&gui_sent, 1)
		return {error = "A test sends nothing."}
	}
	app.services.http.get_all = proc(urls: []string, allocator: runtime.Allocator) -> []usecases.Http_Response {
		return make([]usecases.Http_Response, len(urls), allocator)
	}
	if !started {
		started = true
		_ = sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "dummy" when ODIN_OS == .Darwin else "offscreen")
		_ = sdl.SetHint(sdl.HINT_RENDER_DRIVER, "software")
		testing.expectf(t, sdl.Init({.VIDEO, .EVENTS}), "SDL: %s", sdl.GetError())
		wake_event = sdl.RegisterEvents(1)
		clay.SetMaxElementCount(32768)
	}
	if glyphs.fonts.width == 0 {
		text_init()
	}
	testing.expect(t, launcher_open(), "the main window does not open")
	return context
}

gui_down :: proc() {
	for kind in Window {
		if kind != .Main {
			window_close(kind)
		}
	}
	window_close(.Main)
	for jobs_collect() {
		time.sleep(time.Millisecond)
	}
	app = {}
	_ = os.remove_all(gui_folder)
	sync.mutex_unlock(&turn)
}

// Draws a window some times, as the program's loop does.
// Closes a window. Where its memory was nothing else goes, so what still reads
// it does not get another window's by chance.
gui_close :: proc(kind: Window) {
	window_close(kind)
	for _ in 0 ..< 2048 {
		_, _ = virtual.reserve(64 * mem.Kilobyte)
	}
}

gui_frames :: proc(kind: Window, times := 1) {
	for _ in 0 ..< times {
		window_frame(&windows[kind])
		ui = &windows[.Main]
		free_all(context.temp_allocator)
		_ = jobs_collect()
	}
}

// Draws a window until its jobs are done.
gui_settle :: proc(t: ^testing.T, kind: Window, busy: proc() -> bool, loc := #caller_location) {
	began := time.tick_now()
	for {
		gui_frames(kind, 2)
		if !busy() {
			gui_frames(kind, 2)
			return
		}
		if time.tick_since(began) > 60 * time.Second {
			testing.expect(t, false, "its work does not end", loc = loc)
			return
		}
		time.sleep(5 * time.Millisecond)
	}
}

gui_key :: proc(kind: Window, key: sdl.Keycode, mod: sdl.Keymod = {}, repeat := false) {
	event: sdl.Event
	event.type = .KEY_DOWN
	event.key.windowID, event.key.key, event.key.mod, event.key.repeat = windows[kind].id, key, mod, repeat
	_ = handle_event(&event)
	gui_frames(kind)
}

gui_type :: proc(kind: Window, text: string) {
	event: sdl.Event
	event.type = .TEXT_INPUT
	event.text.windowID, event.text.text = windows[kind].id, strings.clone_to_cstring(text, context.temp_allocator)
	_ = handle_event(&event)
	gui_frames(kind)
}

// Whether something is drawn there, and where.
gui_box :: proc(kind: Window, id: Element) -> (box: clay.BoundingBox, there: bool) {
	clay.SetCurrentContext(windows[kind].clay)
	data := clay.GetElementData(id)
	return data.boundingBox, data.found && data.boundingBox.width > 0
}

// Presses the middle of something; clicks is 2 for the other half of a
// double-click, held how many frames the button stays down.
gui_click :: proc(t: ^testing.T, kind: Window, id: Element, clicks: u8 = 1, held := 1, loc := #caller_location) {
	box, there := gui_box(kind, id)
	if !testing.expectf(t, there, "%s is not there to click", string(id.stringId.chars[:id.stringId.length]), loc = loc) {
		return
	}
	w := &windows[kind]
	event: sdl.Event
	event.type = .MOUSE_MOTION
	event.motion.windowID, event.motion.x, event.motion.y = w.id, (box.x + box.width / 2) / w.density, (box.y + box.height / 2) / w.density
	_ = handle_event(&event)
	gui_frames(kind)
	for type in ([2]sdl.EventType{.MOUSE_BUTTON_DOWN, .MOUSE_BUTTON_UP}) {
		event = {}
		event.type = type
		event.button.windowID, event.button.button, event.button.clicks = w.id, 1, clicks
		_ = handle_event(&event)
		gui_frames(kind, type == .MOUSE_BUTTON_DOWN ? held : 1)
	}
}

gui_file :: proc(name, text: string) -> string {
	path, _ := filepath.join({gui_folder, name}, context.allocator)
	_ = os.make_directory_all(filepath.dir(path))
	_ = os.write_entire_file(path, text)
	return path
}

gui_read :: proc(path: string) -> string {
	data, _ := os.read_entire_file(path, context.allocator)
	return string(data)
}

// A job whose results are set by the test, done as it starts.
gui_job :: proc(kind: Job_Kind) -> ^Job {
	job := job_new(kind)
	job.publish.staged = true
	job.ok = true
	return job
}

// Starts it and waits: only for the kinds of Publish, which can be stood in for.
gui_job_done :: proc(job: ^Job) -> ^Job {
	_ = job_go(job)
	for !job_done(job) {
		time.sleep(time.Millisecond)
	}
	return job
}

// A short motion of three bones.
GUI_BVH :: "HIERARCHY\nROOT Hips\n{\n\tOFFSET 0 0 0\n\tCHANNELS 6 Xposition Yposition Zposition Zrotation Xrotation Yrotation\n\tJOINT Spine\n\t{\n\t\tOFFSET 0 20 0\n\t\tCHANNELS 3 Zrotation Xrotation Yrotation\n\t\tJOINT Head\n\t\t{\n\t\t\tOFFSET 0 30 0\n\t\t\tCHANNELS 3 Zrotation Xrotation Yrotation\n\t\t\tEnd Site\n\t\t\t{\n\t\t\t\tOFFSET 0 10 0\n\t\t\t}\n\t\t}\n\t}\n}\nMOTION\nFrames: 4\nFrame Time: 0.033333\n0 90 0 0 0 0 0 0 0 0 0 0\n0 91 0 0 0 0 5 0 0 0 0 0\n0 92 0 0 0 0 9 0 0 0 0 0\n0 90 0 0 0 0 0 0 0 0 0 0\n"

// A body of boxes on named bones in a project: two legs, a neck and two arms.
gui_rigged_model :: proc() -> string {
	gui_file("game/game.sbproj", `{"Title": "Game", "Type": "game", "Org": "local", "Ident": "game", "Schema": 1}`)
	bones := make([dynamic]model.Bone)
	places, positions := make([dynamic][3]f32), make([dynamic][3]f32)
	joints, weights, indices := make([dynamic][4]u16), make([dynamic][4]f32), make([dynamic]u32)
	Part :: struct {
		name:    string,
		parent:  int,
		at, end: [3]f32,
		thick:   f32,
	}
	parts := make([dynamic]Part)
	append(&parts, Part{"pelvis", -1, {0, 0, 38}, {0, 0, 42}, 5}, Part{"spine_01", 0, {0, 0, 44}, {0, 0, 48}, 5}, Part{"chest", 1, {0, 0, 50}, {0, 0, 56}, 5}, Part{"neck_01", 2, {0, 0, 60}, {0, 0, 62}, 1.5}, Part{"head", 3, {0, 0, 63}, {3, 0, 68}, 3})
	for side in ([2]f32{1, -1}) {
		tag := side > 0 ? "L" : "R"
		at := len(parts)
		append(&parts, Part{fmt.aprintf("thigh_%s", tag), 0, {0, side * 4, 36}, {1, side * 4, 20}, 2}, Part{fmt.aprintf("calf_%s", tag), at, {1, side * 4, 19}, {0, side * 4, 4}, 1.5}, Part{fmt.aprintf("foot_%s", tag), at + 1, {0, side * 4, 3}, {6, side * 4, 2}, 1.5})
		append(&parts, Part{fmt.aprintf("arm_upper_%s", tag), 2, {0, side * 7, 56}, {0, side * 16, 54}, 1.5}, Part{fmt.aprintf("arm_lower_%s", tag), at + 3, {0, side * 17, 54}, {0, side * 27, 52}, 1.5}, Part{fmt.aprintf("hand_%s", tag), at + 4, {0, side * 28, 52}, {0, side * 32, 52}, 1})
	}
	for p, id in parts {
		append(&bones, model.Bone{name = p.name, parent = p.parent, rest = {p.parent >= 0 ? p.at - places[p.parent] : p.at, 1, {1, 1, 1}}})
		append(&places, p.at)
		low, high := linalg.min(p.at, p.end) - p.thick, linalg.max(p.at, p.end) + p.thick
		first := u32(len(positions))
		for corner in 0 ..< 8 {
			append(&positions, [3]f32{corner & 1 != 0 ? high.x : low.x, corner & 2 != 0 ? high.y : low.y, corner & 4 != 0 ? high.z : low.z})
			append(&joints, [4]u16{u16(id), 0, 0, 0})
			append(&weights, [4]f32{1, 0, 0, 0})
		}
		for face in ([12][3]u32{{0, 2, 1}, {1, 2, 3}, {4, 5, 6}, {5, 7, 6}, {0, 1, 4}, {1, 5, 4}, {2, 6, 3}, {3, 6, 7}, {0, 4, 2}, {2, 4, 6}, {1, 3, 5}, {3, 7, 5}}) {
			append(&indices, first + face.x, first + face.y, first + face.z)
		}
	}
	mesh := model.Mesh{positions = positions[:], joints = joints[:], weights = weights[:], indices = indices[:], normals = make([][3]f32, len(positions)), parts = make([]model.Mesh_Part, 1)}
	slice.fill(mesh.normals, [3]f32{0, 0, 1})
	mesh.parts[0].count = len(indices)
	// The same without bones, lying on its side as such files do: Y is up.
	shape := strings.builder_make()
	for p in positions {
		fmt.sbprintf(&shape, "v %f %f %f\n", p.y, p.z, p.x)
	}
	for i := 0; i < len(indices); i += 3 {
		fmt.sbprintf(&shape, "f %d %d %d\n", indices[i] + 1, indices[i + 1] + 1, indices[i + 2] + 1)
	}
	gui_file("game/Assets/models/body.obj", strings.to_string(shape))
	skeleton := model.Skeleton{bones = bones[:], up_axis = .Z, unit_meters = domain.INCH_METERS}
	gui_file("game/Assets/models/body.dmx", string(dmx.write_model(skeleton, {mesh}, {"skin"}, "body", .Text)))
	return gui_file("game/Assets/models/body.vmdl", `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "RenderMeshList"
				children = 
				[
					{
						_class = "RenderMeshFile"
						name = "body"
						filename = "models/body.dmx"
						import_scale = 1.0
					},
				]
			},
		]
		base_model_name = ""
	}
}
`)
}
