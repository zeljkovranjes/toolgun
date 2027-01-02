package main

import "core:fmt"
import "core:math"
import "core:slice"
import "core:strings"
import "core:time"

import sdl "vendor:sdl3"

import "../layout"
import clay "../vendor/clay"

// --check-layout NAME with --screenshot: what src/layout finds wrong with the
// picture's own layout, and how many controls, texts and colours are in sight
// and how long it took. One line each:
//
//   LAYOUT NAME 1280 controls 31 texts 40 colours 9 ms 1.20
//   BAD NAME 1280 Over: lod-surface lies over lod-weight
//
// --sweep-layout NAME does the same for every width from the window's smallest
// to 1920, four scales, both themes, all sections open, and with progress, a
// result and a long error in the foot, without pictures; then opens every menu
// and rests on every control for its tooltip. It ends with
//
//   SWEEP NAME cases 612 faults 0
//
// Nothing of it runs but for a picture.

// What may lie over the rest of a window.
@(private = "file")
OVERLAYS := [?]string {
	"menu", "suggest-list", "tooltip", "tooltip-bone", "finder", "view-menu-panel", "retarget-get-panel", "hold-menu", "project-menu", "rigger-gmod-menu",
	"retarget-picker", "retarget-presets", "arm-bone-list", "actionmesh-overlay", "arm-mapping-overlay", "arm-preview-overlay", "mocap-overlay",
	"clip-editor-overlay", "smart-port-overlay", "setup-overlay", "update-overlay", "toolgun-overlay",
}

// What a sweep puts into the foot of a tool.
Sweep_Foot :: enum {
	Own,
	Progress,
	Result,
	Error,
}

@(private = "file")
watch: layout.Watch

layout_watch_start :: proc() {
	if shot.layout != "" && ui.kind == shot.window {
		watch.overlays = OVERLAYS[:]
		context.allocator = windows[.Main].ctx.allocator
		layout.watch_start(&watch)
	}
}

layout_watch_stop :: proc() {
	if shot.layout != "" {
		layout.watch_stop()
	}
}

@(private = "file")
layout_controls :: proc() -> map[u32]bool {
	controls := make(map[u32]bool, len(ui.order), context.temp_allocator)
	for id in ui.order {
		controls[id] = true
	}
	return controls
}

@(private = "file")
layout_faults :: proc(tip: u32 = 0) -> []layout.Fault {
	return layout.check(&watch, {0, 0, ui.width, ui.height}, layout_controls(), ui.scale, tip)
}

layout_report :: proc(took: time.Duration) {
	if shot.layout == "" {
		return
	}
	if shot.sweep {
		layout_sweep()
		return
	}
	faults := layout_faults()
	controls, texts := 0, 0
	for n in watch.nodes {
		if n.seen.width >= 1 && n.seen.height > n.box.height / 2 {
			controls += n.control ? 1 : 0
			texts += n.is_text && n.text != "" ? 1 : 0
		}
	}
	fmt.printfln("LAYOUT %s %.0f controls %d texts %d colours %d ms %.2f", shot.layout, ui.width, controls, texts, len(watch.colours), time.duration_milliseconds(took))
	for f in faults {
		fmt.printfln("BAD %s %.0f %v: %s", shot.layout, ui.width, f.kind, f.text)
	}
}

// What was found, said once with the first case it was in and how often.
@(private = "file")
Found :: struct {
	first: string,
	times: int,
}

@(private = "file")
sweep_found: map[string]Found
@(private = "file")
sweep_cases: int

@(private = "file")
sweep_settle :: proc(frames := 4) {
	for _ in 0 ..< frames {
		free_all(context.temp_allocator)
		_ = lay_out(ui, 0)
		ui.pressed, ui.released, ui.wheel = false, false, {}
		clear(&ui.keys)
		strings.builder_reset(&ui.typed)
	}
}

@(private = "file")
sweep_case :: proc(name: string, tip: u32 = 0) {
	sweep_cases += 1
	for f in layout_faults(tip) {
		sweep_say(name, fmt.tprintf("%v: %s", f.kind, f.text))
	}
}

@(private = "file")
sweep_say :: proc(name, text: string) {
	context.allocator = windows[.Main].ctx.allocator
	if had, known := &sweep_found[text]; known {
		had.times += 1
	} else {
		sweep_found[strings.clone(text)] = {strings.clone(name), 1}
	}
}

@(private = "file")
sweep_size :: proc(width, height, scale: f32) {
	if scale != ui.scale {
		clay.SetCurrentContext(ui.clay)
		clay.ResetMeasureTextCache()
	}
	ui.scale = scale
	ui.width, ui.height = math.round(width * scale), math.round(height * scale)
}

@(private = "file")
layout_sweep :: proc() {
	least := [2]f32{f32(ui.least.x), f32(ui.least.y)}
	named := [?][2]f32{least, {900, 600}, {1280, 800}, {1920, 1080}}
	scales := [?]f32{1, 1.25, 1.5, 2}
	old := ui.theme
	for scale in scales {
		for size in named {
			sweep_size(max(size.x, least.x), max(size.y, least.y), scale)
			for theme in ([2]Palette{DARK, LIGHT}) {
				ui.theme = theme
				for open in ([2]bool{false, true}) {
					for foot in Sweep_Foot {
						shot.open_all, shot.foot = open, foot
						sweep_settle()
						sweep_case(fmt.tprintf("%.0fx%.0f at %v, %s%s, foot %v", size.x, size.y, scale, theme == LIGHT ? "light" : "dark", open ? ", all open" : "", foot))
					}
				}
			}
			ui.theme = old
		}
		for width := least.x; width <= 1920; width += 40 {
			sweep_size(width, width < 1240 ? least.y : 800, scale)
			for full in ([2]bool{false, true}) {
				shot.open_all, shot.foot = full, full ? .Error : .Own
				sweep_settle()
				sweep_case(fmt.tprintf("width %.0f at %v%s", width, scale, full ? ", all open, error" : ""))
			}
		}
	}
	shot.open_all, shot.foot = false, .Own
	for size in named {
		sweep_size(max(size.x, least.x), max(size.y, least.y), 1)
		name := fmt.aprintf("%.0fx%.0f", size.x, size.y)
		defer delete(name)
		sweep_menus(name)
		sweep_tips(name)
	}
	keys := make([dynamic]string)
	for text in sweep_found {
		append(&keys, text)
	}
	slice.sort(keys[:])
	for text in keys {
		had := sweep_found[text]
		fmt.printfln("FAULT %s %s (%s, %d times)", shot.layout, text, had.first, had.times)
	}
	fmt.printfln("SWEEP %s cases %d faults %d", shot.layout, sweep_cases, len(keys))
}

@(private = "file")
sweep_box :: proc(id: u32) -> (box: clay.BoundingBox, seen: bool) {
	for n in watch.nodes {
		if n.id == id {
			return n.seen, n.seen.width > 4 && n.seen.height > 4
		}
	}
	return
}

// The overlays that are open, by where they are in the watch.
@(private = "file")
sweep_overlays :: proc() -> (count: int) {
	for n, i in watch.nodes {
		count += n.layer == i && !strings.contains(n.name, "tooltip") ? 1 : 0
	}
	return
}

@(private = "file")
sweep_press :: proc(at: [2]f32) {
	ui.pointer = at
	sweep_settle(2)
	ui.pressed, ui.down = true, true
	sweep_settle(1)
	ui.released, ui.down = true, false
	sweep_settle(1)
	ui.pointer = {-10, -10}
	sweep_settle(3)
}

// Opens each menu, looks at where it lies, and closes it by Esc and by a click
// beside it.
@(private = "file")
sweep_menus :: proc(name: string) {
	sweep_settle()
	_ = layout_faults()
	openers := slice.clone(ui.openers[:])
	defer delete(openers)
	for id in openers {
		box, seen := sweep_box(id)
		if !seen {
			continue
		}
		middle := [2]f32{box.x + box.width / 2, box.y + box.height / 2}
		for by_key in ([2]bool{false, true}) {
			_ = layout_faults()
			before := sweep_overlays()
			sweep_press(middle)
			sweep_case(fmt.tprintf("%s, menu of %s", name, ui_names[id] or_else ""))
			if sweep_overlays() <= before {
				break
			}
			if by_key {
				append(&ui.keys, Key{key = sdl.K_ESCAPE})
				sweep_settle(3)
			} else {
				sweep_press(sweep_free(box))
			}
			_ = layout_faults()
			if sweep_overlays() > before {
				sweep_say(name, fmt.tprintf("Overlay: the menu of %s stays open after %s", ui_names[id] or_else "", by_key ? "Esc" : "a click beside it"))
				append(&ui.keys, Key{key = sdl.K_ESCAPE})
				sweep_settle(3)
			}
		}
		if at, _ := sweep_box(id); at == {} {
			return
		}
	}
}

// A place with no control and no overlay under it.
@(private = "file")
sweep_free :: proc(not: clay.BoundingBox) -> [2]f32 {
	for y := ui.height - 6; y > 0; y -= 14 {
		next: for x := f32(6); x < ui.width; x += 22 {
			for n, i in watch.nodes {
				if (n.control || n.layer == i || n.drawn) && x >= n.seen.x - 2 && x <= n.seen.x + n.seen.width + 2 && y >= n.seen.y - 2 && y <= n.seen.y + n.seen.height + 2 {
					continue next
				}
			}
			return {x, y}
		}
	}
	return {2, 2}
}

@(private = "file")
sweep_tips :: proc(name: string) {
	sweep_settle()
	_ = layout_faults()
	order := slice.clone(ui.order[:])
	defer delete(order)
	for id in order {
		box, seen := sweep_box(id)
		if !seen {
			continue
		}
		ui.pointer = {box.x + min(box.width / 2, 40), box.y + box.height / 2}
		sweep_settle(3)
		shown := false
		for n in watch.nodes {
			shown ||= n.name == "tooltip"
		}
		if shown {
			sweep_case(fmt.tprintf("%s, tip of %s", name, ui_names[id] or_else ""), id)
		}
	}
	ui.pointer = {-10, -10}
	sweep_settle(2)
}

SWEEP_ERROR :: "The model could not be saved: the folder /home/someone/projects/my_very_long_game_name/Assets/models/characters is not there any more, or another program holds the file open. Close it and press the button again."

// The names of the controls of a picture that is checked; nothing otherwise.
ui_names: map[u32]string

layout_name_keep :: proc(id: clay.ElementId) {
	if shot.layout != "" && id.id not_in ui_names && id.stringId.length > 0 {
		context.allocator = windows[.Main].ctx.allocator
		ui_names[id.id] = id.offset > 0 ? fmt.aprintf("%s/%d", string(id.stringId.chars[:id.stringId.length]), id.offset) : strings.clone(string(id.stringId.chars[:id.stringId.length]))
	}
}
