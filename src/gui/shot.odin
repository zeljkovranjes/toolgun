package main

import "base:runtime"
import "core:fmt"
import "core:strconv"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../presenters"

// toolgun-gui --screenshot FILE.bmp|FILE.png [--screen NAME] [--folder DIR]
// [--project PATH] [--window NAME (a window's name or a tool's key, see presenters.TOOL_PARTS)] [--file PATH] [--rig-… see rigger_shot.odin] [--source PATH] [--target PATH]
// [--output VMDL] [--side source|target] [--clip NAME] [--mirror on] [--time SECONDS] [--focus BONE] [--zoom N] [--passes LIST]
// [--editor on] [--editor-side source|target] (the clip editor open on the clip)
// [--arm-… (arm_shot.odin)] [--weapon-… (weapon_shot.odin)] [--hold-… (hold_view.odin)] [--send-… (send.odin)] [--ragdoll-… (ragdoll_shot.odin)] [--publish-… (publish_shot.odin)] [--input STEPS] [--scale N] [--theme dark|light] [--size WxH] [--setup-os OS] draws a screen,
// gives it the input, waits for its jobs, saves the frame and exits: how a
// screen is checked at each scale and theme without anyone at the window.
Shot :: struct {
	path:   string,
	// --check-layout NAME: the picture's layout is checked too (layout_check.odin).
	layout: string,
	// --sweep-layout NAME: at every size, with these as the sweep sets them.
	sweep, open_all: bool,
	foot:   Sweep_Foot,
	// The OS whose setup plan and offer the window shows, for shots of
	// another OS's flow: its plan is made from a fresh machine's facts.
	setup_host: Maybe(runtime.Odin_OS_Type),
	screen:  Maybe(Screen),
	modal:   string,
	// A project to open, a folder to list.
	project: string,
	folder:  string,
	// The window shot and given the input; a tool's window opens for it. The
	// retargeter's source and target files, and a VMDL to add clips to, opened
	// at start, and the side the preview and mapping show (the last opened by default).
	window: Window,
	// The window --window named: what is set up for its picture is not done for
	// another part of its tool that the input switches to.
	asked:  Window,
	source: string,
	target: string,
	output: string,
	side:   Maybe(Retarget_Side),
	// The clip the preview shows and when, the bone it centres on and its zoom.
	clip:   string,
	time:   f32,
	focus:  string,
	zoom:   f32,
	// The clip shown mirrored (Mirror under the preview).
	mirror: bool,
	// The retargeting passes the preview runs (the CLI's names), when given.
	passes: Maybe(bit_set[domain.Retarget_Pass]),
	// Step 5's method (--penetration guard|legacy), the preview's angle
	// (--angle front|side) and its skin contact deformer (--skin-contact on).
	penetration:  Maybe(domain.Penetration_Method),
	angle:        Maybe(View_Angle),
	skin_contact: bool,
	// --bones off hides the preview's bones.
	hide_bones:   bool,
	// --plain on draws meshes untextured in a light skin tone.
	plain:        bool,
	// --residual off runs Retarget Guard without the old step 5 after it.
	no_residual:  bool,
	scale:  f32,
	theme:  Maybe(Palette),
	width:  i32,
	height: i32,
	// Whether --size was given, so a tool's window takes it too.
	sized:  bool,
	quiet:  int,
	// Ticks until which a wait step holds; after it, busy jobs are not waited for.
	waited_until: u64,
	// Input given before the screenshot, one step a frame once jobs settle:
	// "click X,Y", "move X,Y", "down", "up" ("down right" for that button), "wheel DY", "type TEXT",
	// "key NAME", "drop PATH" or "wait MS", separated by ";". After a wait,
	// busy jobs no longer hold steps back.
	steps:  [dynamic]string,
	// Set when the next frame is the one to save; done once it is saved.
	capture: bool,
	done:   bool,
}

shot := Shot {
	width  = 1100,
	height = 720,
}

shot_parse :: proc(args: []string) {
	for i := 0; i + 1 < len(args); i += 2 {
		value := args[i + 1]
		switch args[i] {
		case "--screenshot":
			shot.path = value
		case "--check-layout":
			shot.layout = value
		case "--sweep-layout":
			shot.layout, shot.sweep = value, true
		case "--input":
			for part in strings.split(value, ";", ui.ctx.allocator) {
				step := strings.trim_space(part)
				if strings.has_prefix(step, "click ") {
					// A click is three events, a frame apart.
					at := step[len("click "):]
					append(&shot.steps, strings.concatenate({"move ", at}, ui.ctx.allocator), "down", "up")
				} else if step != "" {
					append(&shot.steps, step)
				}
			}
		case "--project":
			shot.project = value
		case "--window":
			shot.window = .Main
			if link, known := presenters.tool_window_link(value); known && presenters.tool_listed(link.tool) {
				shot.window = TOOL_WINDOW[link.part.? or_else presenters.tool_first_part(link.tool)]
			}
			shot.asked = shot.window
		case "--source":
			shot.source = value
		case "--target":
			shot.target = value
		case "--output":
			shot.output = value
		case "--side":
			shot.side = value == "source" ? .Source : .Target
		case "--clip":
			shot.clip = value
		case "--mirror":
			shot.mirror = value == "on"
		case "--time":
			shot.time, _ = strconv.parse_f32(value)
		case "--focus":
			shot.focus = value
		case "--zoom":
			shot.zoom, _ = strconv.parse_f32(value)
		case "--passes":
			if passes, bad := presenters.names_to_set(value, presenters.RETARGET_PASS_NAMES); bad == "" {
				shot.passes = passes
			}
		case "--penetration":
			shot.penetration = value == "legacy" ? domain.Penetration_Method.Legacy : domain.Penetration_Method.Guard
		case "--angle":
			shot.angle = value == "side" ? View_Angle.Side : value == "free" ? View_Angle.Free : View_Angle.Front
		case "--skin-contact":
			shot.skin_contact = value == "on"
		case "--bones":
			shot.hide_bones = value == "off"
		case "--plain":
			shot.plain = value == "on"
		case "--residual":
			shot.no_residual = value == "off"
		case "--duo-a", "--duo-a-target", "--duo-b", "--duo-b-target", "--duo-mode":
			duo_shot_flag(args[i], value)
		case "--layout", "--tab", "--batch", "--markers", "--out", "--speed", "--finish":
			extras_shot_flag(args[i], value)
		case "--file", "--creature", "--facing", "--rig-move", "--rig-centerline", "--rig-fingers", "--rig-profile", "--rig-until", "--rig-snap-after", "--rig-step", "--rig-pose", "--rig-look", "--rig-name", "--rig-folder", "--rig-formats":
			rigger_shot_flag(args[i], value)
		case "--arm-sources", "--arm-target", "--arm-project", "--arm-model", "--arm-existing", "--arm-fps", "--arm-off", "--arm-untick", "--arm-mapping", "--arm-preview", "--arm-view", "--arm-time", "--arm-ghost", "--arm-skeleton", "--arm-weapon", "--arm-convert", "--arm-snap-after":
			arm_shot_flag(args[i], value)
		case "--weapon-file", "--weapon-character", "--weapon-type", "--weapon-hold", "--weapon-page", "--weapon-view", "--weapon-yaw", "--weapon-pitch", "--weapon-clip", "--weapon-time", "--weapon-eye", "--weapon-angles", "--weapon-fov", "--weapon-project", "--weapon-grip", "--weapon-offset", "--weapon-offset-angles", "--weapon-drag", "--weapon-scale", "--weapon-fit", "--weapon-bake", "--weapon-stats", "--weapon-attach", "--weapon-attach-set", "--weapon-sounds", "--weapon-skins", "--weapon-skin", "--weapon-throw", "--weapon-aim", "--weapon-test", "--weapon-distance", "--weapon-sound":
			weapon_shot_flag(args[i], value)
		case "--hold", "--hold-time", "--hold-part", "--hold-mode", "--hold-yaw", "--hold-zoom":
			hold_shot_flag(args[i], value)
		case "--send", "--send-project", "--send-clip", "--send-time":
			send_shot_flag(args[i], value)
		case "--ragdoll-model", "--ragdoll-select", "--ragdoll-pose", "--ragdoll-show", "--ragdoll-angle", "--ragdoll-yaw", "--ragdoll-edit", "--ragdoll-mode", "--ragdoll-to", "--ragdoll-write":
			ragdoll_shot_flag(args[i], value)
		case "--sway-model", "--sway-angle", "--sway-yaw", "--sway-set", "--sway-select", "--sway-filter", "--sway-cut", "--sway-shake", "--sway-clip", "--sway-to", "--sway-write":
			sway_shot_flag(args[i], value)
		case "--anim-model", "--anim-files", "--anim-clip", "--anim-at", "--anim-angle", "--anim-yaw", "--anim-balance", "--anim-finding", "--anim-body", "--anim-act", "--anim-film-to", "--anim-done":
			anim_check_shot_flag(args[i], value)
		case "--lod-model", "--lod-level", "--lod-distance", "--lod-hulls", "--lod-angle", "--lod-yaw", "--lod-collision", "--lod-within", "--lod-levels", "--lod-to", "--lod-write", "--lod-select-shape":
			lod_shot_flag(args[i], value)
		case "--convert-file", "--convert-model", "--convert-to", "--convert-write", "--convert-animation-only":
			converter_shot_flag(args[i], value)
		case "--gibs-model", "--gibs-preset", "--gibs-set", "--gibs-show", "--gibs-explode", "--gibs-smash", "--gibs-yaw", "--gibs-pitch", "--gibs-select", "--gibs-part", "--gibs-cut", "--gibs-mode", "--gibs-texture", "--gibs-fold", "--gibs-to", "--gibs-write":
			gibs_shot_flag(args[i], value)
		case "--material-sources", "--material-select", "--material-to", "--material-light", "--material-normal", "--material-size", "--material-target", "--material-override", "--material-models", "--material-convert":
			material_shot_flag(args[i], value)
		case "--unity-source", "--unity-kind", "--unity-search", "--unity-folder", "--unity-sort", "--unity-select", "--unity-cursor", "--unity-to", "--unity-import":
			unity_shot_flag(args[i], value)
		case "--unreal-source", "--unreal-engine", "--unreal-engine-dir", "--unreal-mappings", "--unreal-kind", "--unreal-search", "--unreal-folder", "--unreal-sort", "--unreal-select", "--unreal-cursor", "--unreal-to", "--unreal-import":
			unreal_shot_flag(args[i], value)
		case "--godot-source", "--godot-key", "--godot-kind", "--godot-search", "--godot-folder", "--godot-sort", "--godot-select", "--godot-cursor", "--godot-to", "--godot-import":
			godot_shot_flag(args[i], value)
		case "--smartport-source", "--smartport-graph", "--smartport-target", "--smartport-mode", "--smartport-folder", "--smartport-name", "--smartport-go":
			smartport_shot_flag(args[i], value)
		case "--stock", "--stock-search", "--stock-tick", "--stock-preview":
			stock_shot_flag(args[i], value)
		case "--check-project", "--check-model", "--check-contract", "--check-hide", "--check-fix", "--check-apply", "--check-undo":
			asset_check_shot_flag(args[i], value)
		case "--shader-file", "--shader-project", "--shader-set", "--shader-mode", "--shader-follow", "--shader-case", "--shader-write":
			shader_shot_flag(args[i], value)
		case "--face-source", "--face-target", "--face-shape", "--face-weight", "--face-hide", "--face-marker", "--face-angle", "--face-to", "--face-write":
			face_shot_flag(args[i], value)
		case "--editor", "--editor-side":
			clip_editor_shot_flag(args[i], value)
		case "--publish-model", "--publish-state", "--publish-picture", "--publish-teams", "--publish-team", "--publish-menu", "--publish-ident", "--publish-title":
			publish_shot_flag(args[i], value)
		case "--folder":
			shot.folder = value
		case "--setup-os":
			for host in runtime.Odin_OS_Type {
				if strings.equal_fold(fmt.tprint(host), value) {
					shot.setup_host = host
				}
			}
		case "--screen":
			for screen in Screen {
				if strings.equal_fold(fmt.tprint(screen), value) {
					shot.screen = screen
				}
			}
		case "--modal":
			shot.modal = value
		case "--scale":
			shot.scale, _ = strconv.parse_f32(value)
		case "--theme":
			shot.theme = value == "light" ? LIGHT : DARK
		case "--size":
			w, _, h := strings.partition(value, "x")
			width, _ := strconv.parse_int(w)
			height, _ := strconv.parse_int(h)
			shot.width, shot.height, shot.sized = i32(width), i32(height), true
		}
	}
}

// A shot draws offscreen, before SDL starts: no window is mapped and none
// takes the user's keys, pointer or focus. SDL_VIDEO_DRIVER in the
// environment, when the caller sets it, still wins over this hint; windows
// it maps are not focusable and are never activated. On macOS SDL gives every
// window of a driver with OpenGL an OpenGL context, which the offscreen
// driver makes with EGL, missing there ("Could not initialize OpenGL / GLES
// library"): the dummy driver draws the same frames without it.
shot_hints :: proc() {
	if shot.path == "" {
		return
	}
	_ = sdl.SetHint(sdl.HINT_VIDEO_DRIVER, "dummy" when ODIN_OS == .Darwin else "offscreen")
	_ = sdl.SetHint(sdl.HINT_WINDOW_ACTIVATE_WHEN_SHOWN, "0")
	_ = sdl.SetHint(sdl.HINT_WINDOW_ACTIVATE_WHEN_RAISED, "0")
}

shot_start :: proc() {
	if shot.folder != "" {
		projects_list(shot.folder)
	}
	if screen, ok := shot.screen.?; ok {
		go(screen)
	}
	if shot.modal == "update" {
		update_open()
	} else if shot.modal == "editor" {
		update_open_editor("")
	} else if strings.has_prefix(shot.modal, "switch:") {
		update_open_branch("", shot.modal[len("switch:"):])
	}
	if shot.project != "" {
		project_open(shot.project)
	}
	if shot.window == .Retarget {
		retarget_open_window()
		app.retarget.camera.focus = shot.focus
		if shot.zoom > 0 {
			app.retarget.camera.zoom = shot.zoom
		}
		if passes, ok := shot.passes.?; ok {
			app.retarget.options.passes = passes
		}
		if method, ok := shot.penetration.?; ok {
			app.retarget.options.penetration_method = method
		}
		if shot.no_residual {
			app.retarget.options.guard.residual = false
		}
		if angle, ok := shot.angle.?; ok {
			app.retarget.camera.angle = angle
		}
		app.retarget.camera.skin_contact = shot.skin_contact
		if shot.hide_bones {
			app.retarget.camera.show_bones = false
		}
	}
	if shot.source != "" {
		retarget_open_source(shot.source)
	}
	if shot.target != "" {
		retarget_open_target(shot.target)
	}
	if side, ok := shot.side.?; ok {
		app.retarget.side = side
	}
	if shot.output != "" {
		app.retarget.output_mode = .Existing
		retarget_dialog_answer(.Retarget_Output, shot.output)
	}
	duo_shot_start()
	extras_shot_start()
	rigger_shot_start()
	arm_shot_start()
	anim_check_shot_start()
	weapon_shot_start()
	hold_shot_start()
	send_shot_start()
	ragdoll_shot_start()
	sway_shot_start()
	lod_shot_start()
	gibs_shot_start()
	converter_shot_start()
	material_shot_start()
	unity_shot_start()
	unreal_shot_start()
	godot_shot_start()
	asset_check_shot_start()
	smartport_shot_start()
	stock_shot_start()
	shader_shot_start()
	face_shot_start()
	publish_shot_start()
}

// Asks for the next frame to be saved once no job has run for a few frames.
// Reports whether the screenshot is saved.
shot_taken :: proc(busy: bool) -> bool {
	if shot.done {
		return true
	}
	// A wait step holds for its time; after one, jobs that never end (an update
	// waiting on Steam) no longer hold the next step back.
	switch {
	case sdl.GetTicks() < shot.waited_until:
		shot.quiet = 0
	case busy && shot.waited_until == 0:
		shot.quiet = 0
	case:
		shot.quiet += 1
	}
	if len(shot.steps) > 0 && shot.quiet >= 2 {
		step := pop_front(&shot.steps)
		if strings.has_prefix(step, "wait ") {
			ms, _ := strconv.parse_u64(step[len("wait "):])
			shot.waited_until = sdl.GetTicks() + ms
		} else {
			shot_step(step)
		}
		shot.quiet = 0
	}
	shot.capture = len(shot.steps) == 0 && shot.quiet >= 3
	windows[shot.window].again = true
	return false
}

// Pushes one input step as the SDL events a person would cause.
@(private = "file")
shot_step :: proc(step: string) {
	verb, _, rest := strings.partition(step, " ")
	event: sdl.Event
	switch verb {
	case "move":
		x, _, y := strings.partition(rest, ",")
		event.type = .MOUSE_MOTION
		event.motion.x, _ = strconv.parse_f32(x)
		event.motion.y, _ = strconv.parse_f32(y)
	case "down", "up":
		event.type = verb == "down" ? .MOUSE_BUTTON_DOWN : .MOUSE_BUTTON_UP
		event.button.button = rest == "right" ? 3 : 1
	case "wheel":
		event.type = .MOUSE_WHEEL
		event.wheel.y, _ = strconv.parse_f32(rest)
	case "type":
		event.type = .TEXT_INPUT
		event.text.text = strings.clone_to_cstring(rest, ui.ctx.allocator)
	case "drop":
		event.type = .DROP_FILE
		event.drop.data = strings.clone_to_cstring(rest, ui.ctx.allocator)
	case "key":
		name, _, mod := strings.partition(rest, "+")
		if mod != "" {
			// "key ctrl+O": the modifier first, then the key.
			name, mod = mod, name
		}
		event.type = .KEY_DOWN
		event.key.key = sdl.GetKeyFromName(strings.clone_to_cstring(name, context.temp_allocator))
		if strings.equal_fold(mod, "ctrl") {
			event.key.mod = sdl.KMOD_LCTRL
		} else if strings.equal_fold(mod, "shift") {
			event.key.mod = sdl.KMOD_LSHIFT
		}
	case:
		fmt.eprintfln("toolgun: unknown input step %q", step)
		return
	}
	_ = sdl.PushEvent(&event)
}

// Saves the frame being drawn in the window being shot, before it is presented.
shot_capture :: proc() {
	if !shot.capture || ui.kind != shot.window {
		return
	}
	shot.done = true
	if shot.sweep {
		return
	}
	surface := sdl.RenderReadPixels(ui.renderer, nil)
	if surface == nil {
		fmt.eprintfln("toolgun: could not read the frame: %s", sdl.GetError())
		return
	}
	defer sdl.DestroySurface(surface)
	path := strings.clone_to_cstring(shot.path, context.temp_allocator)
	saved := false
	if strings.has_suffix(shot.path, ".png") {
		saved = sdl.SavePNG_IO(surface, sdl.IOFromFile(path, "wb"), true)
	} else {
		saved = sdl.SaveBMP(surface, path)
	}
	if !saved {
		fmt.eprintfln("toolgun: could not save %s: %s", shot.path, sdl.GetError())
	}
}

// The OS the setup offer and plan are for: this one, or the one a shot asks for.
setup_host :: proc() -> runtime.Odin_OS_Type {
	return shot.setup_host.? or_else ODIN_OS
}

// The plan a fresh machine of another OS gets, for a shot of it: nothing of
// s&box's there, Rosetta in place on a Mac with 8 GB.
shot_plan :: proc(host: runtime.Odin_OS_Type, route: domain.Setup_Route) -> domain.Setup_Plan {
	facts := domain.Setup_Facts{host = host, rosetta = true, memory = 8 << 30}
	if host == .Darwin {
		facts.wine = domain.wine_layout("/Users/you/Library/Application Support/toolgun/wine")
		facts.steam_root = facts.wine.steam
	}
	return domain.setup_plan(facts, route, domain.setup_kinds(route, host, nil), true)
}
