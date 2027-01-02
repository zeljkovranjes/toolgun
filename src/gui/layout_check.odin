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
// result and a long error in the foot, without pictures; then, at every scale,
// opens every menu and rests on every control for its tooltip. A menu that does
// not open and a tooltip that does not come are faults; an opener that is off
// is skipped, and named. It ends with a line for each menu, and
//
//   SKIP NAME weapon-kind: off (860x560 at 1, dark, 8 times)
//   SWEEP NAME cases 612 menus 24 tips 310 skipped 8 faults 0
//
// Nothing of it runs but for a picture.

// What may lie over the rest of a window.
@(private = "file")
OVERLAYS := [?]string {
	"menu", "suggest-list", "tooltip", "tooltip-bone", "finder", "view-menu-panel", "retarget-get-panel", "hold-menu", "project-menu", "rigger-gmod-menu",
	"retarget-picker", "retarget-presets", "arm-bone-list", "actionmesh-overlay", "arm-mapping-overlay", "arm-preview-overlay", "mocap-overlay",
	"clip-editor-overlay", "smart-port-overlay", "setup-overlay", "update-overlay", "toolgun-overlay",
}

// Time lines, whose marks lie on their pieces.
@(private = "file")
BARS := [?]string{"hold-strip"}

// What a sweep puts into the foot of a tool.
Sweep_Foot :: enum {
	Own,
	Progress,
	Result,
	Error,
}

layout_watch: layout.Watch

layout_watch_start :: proc() {
	if shot.layout != "" && ui.kind == shot.window {
		layout_watch.overlays = OVERLAYS[:]
		layout_watch.bars = BARS[:]
		context.allocator = windows[.Main].ctx.allocator
		layout.watch_start(&layout_watch)
	}
}

layout_watch_stop :: proc(commands: clay.ClayArray(clay.RenderCommand)) {
	if shot.layout != "" {
		layout.watch_stop(commands)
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

layout_faults :: proc(tip: u32 = 0) -> []layout.Fault {
	return layout.check(&layout_watch, {0, 0, ui.width, ui.height}, layout_controls(), ui.scale, tip)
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
	for n in layout_watch.nodes {
		if n.seen.width >= 1 && n.seen.height > n.box.height / 2 {
			controls += n.control ? 1 : 0
			texts += n.is_text && n.text != "" ? 1 : 0
		}
	}
	fmt.printfln("LAYOUT %s %.0f controls %d texts %d colours %d ms %.2f", shot.layout, ui.width, controls, texts, len(layout_watch.colours), time.duration_milliseconds(took))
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
sweep_found, sweep_opened, sweep_skipped: map[string]Found
@(private = "file")
sweep_cases, sweep_menus_seen, sweep_tips_seen, sweep_openers: int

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
	if ui.work.silent && shot.foot == .Own {
		sweep_say(name, fmt.tprintf("Silent: %s is off and the foot does not say why", ui_names[ui.work.off] or_else ""))
	}
}

@(private = "file")
sweep_say :: proc(name, text: string, in_list: ^map[string]Found = nil) {
	of := in_list != nil ? in_list : &sweep_found
	context.allocator = windows[.Main].ctx.allocator
	if had, known := &of[text]; known {
		had.times += 1
	} else {
		of[strings.clone(text)] = {strings.clone(name), 1}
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
	shot.foot = .Own
	for scale, i in scales {
		for size, k in ([2][2]f32{least, {1280, 800}}) {
			for dark in ([2]bool{true, false}) {
				// Both themes at the first scale, in turns at the others.
				if i > 0 && dark != ((i + k) % 2 == 0) {
					continue
				}
				ui.theme = dark ? DARK : LIGHT
				sweep_size(size.x, size.y, scale)
				for open in ([2]bool{false, true}) {
					shot.open_all = open
					name := fmt.aprintf("%.0fx%.0f at %v, %s%s", size.x, size.y, scale, dark ? "dark" : "light", open ? ", all open" : "")
					defer delete(name)
					if open {
						sweep_scroll(name)
					}
					sweep_menus(name)
					sweep_tips(name)
				}
			}
		}
	}
	ui.theme, shot.open_all = old, false
	if sweep_menus_seen == 0 && sweep_openers > 0 {
		sweep_say("any size", "Overlay: it has menus and none was opened")
	}
	lines :: proc(kind: string, of: map[string]Found) -> (times: int) {
		keys := make([dynamic]string)
		defer delete(keys)
		for text in of {
			append(&keys, text)
		}
		slice.sort(keys[:])
		for text in keys {
			fmt.printfln("%s %s %s (%s, %d times)", kind, shot.layout, text, of[text].first, of[text].times)
			times += of[text].times
		}
		return
	}
	_ = lines("MENU", sweep_opened)
	skipped := lines("SKIP", sweep_skipped)
	_ = lines("FAULT", sweep_found)
	fmt.printfln("SWEEP %s cases %d menus %d tips %d skipped %d faults %d", shot.layout, sweep_cases, sweep_menus_seen, sweep_tips_seen, skipped, len(sweep_found))
}

@(private = "file")
sweep_box :: proc(id: u32) -> (box: clay.BoundingBox, seen: bool) {
	for n in layout_watch.nodes {
		if n.id == id {
			return n.seen, n.seen.width > 4 && n.seen.height > 4
		}
	}
	return
}

// The overlays that are open, by where they are in the watch.
@(private = "file")
sweep_overlays :: proc() -> (count: int) {
	for n, i in layout_watch.nodes {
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

// Looks at all of each place that scrolls, a height of it at a time.
@(private = "file")
sweep_scroll :: proc(name: string) {
	sweep_settle()
	_ = layout_faults()
	panes := make([dynamic]u32)
	defer delete(panes)
	for n in layout_watch.nodes {
		if n.clip_y && n.id != 0 {
			append(&panes, n.id)
		}
	}
	for id in panes {
		data := clay.GetScrollContainerData({id = id})
		if !data.found || data.scrollPosition == nil {
			continue
		}
		// Of thousands of rows the first and the last are enough.
		for page in 1 ..= 8 {
			data = clay.GetScrollContainerData({id = id})
			if !data.found || data.scrollPosition == nil || -data.scrollPosition.y + data.scrollContainerDimensions.height >= data.contentDimensions.height - 1 {
				break
			}
			least := data.scrollContainerDimensions.height - data.contentDimensions.height
			data.scrollPosition.y = page == 8 ? least : max(data.scrollPosition.y - data.scrollContainerDimensions.height * .8, least)
			sweep_settle(3)
			sweep_case(fmt.tprintf("%s, page %d of %s", name, page, ui_names[id] or_else "a list"))
		}
		if data = clay.GetScrollContainerData({id = id}); data.found && data.scrollPosition != nil {
			data.scrollPosition.y = 0
			sweep_settle(2)
		}
	}
}

// Brings a control into sight where it was scrolled out of it.
@(private = "file")
sweep_reveal :: proc(id: u32) -> (box: clay.BoundingBox, seen: bool) {
	for n in layout_watch.nodes {
		if n.id != id {
			continue
		}
		for at := n.parent; at >= 0; at = layout_watch.nodes[at].parent {
			pane := &layout_watch.nodes[at]
			if !pane.clip_y {
				continue
			}
			data := clay.GetScrollContainerData({id = pane.id})
			if !data.found {
				break
			}
			high, low := n.box.y - pane.box.y, n.box.y + n.box.height - pane.box.y - pane.box.height
			if high < 0 || low > 0 {
				data.scrollPosition.y -= high < 0 ? high - px(4) : low + px(4)
				sweep_settle(3)
				_ = layout_faults()
			}
			break
		}
		break
	}
	return sweep_box(id)
}

// Opens each menu, looks at where it lies, and closes it by Esc and by a click
// beside it. One that does not open is a fault.
@(private = "file")
sweep_menus :: proc(name: string) {
	sweep_settle()
	_ = layout_faults()
	openers, off := slice.clone(ui.openers[:]), slice.clone(ui.openers_off[:])
	defer delete(openers)
	defer delete(off)
	sweep_openers += len(openers)
	for id in off {
		sweep_say(name, fmt.tprintf("%s: off", ui_names[id] or_else ""), &sweep_skipped)
	}
	for id in openers {
		if _, seen := sweep_reveal(id); !seen {
			sweep_say(name, fmt.tprintf("%s: not in sight", ui_names[id] or_else ""), &sweep_skipped)
			continue
		}
		for by_key in ([2]bool{false, true}) {
			box, _ := sweep_box(id)
			before := sweep_overlays()
			sweep_press({box.x + box.width / 2, box.y + box.height / 2})
			faults := layout_faults()
			if sweep_overlays() <= before {
				sweep_say(name, fmt.tprintf("Overlay: the menu of %s did not open", ui_names[id] or_else ""))
				break
			}
			sweep_menus_seen += 1
			long := ""
			for n in layout_watch.nodes {
				if data := clay.GetScrollContainerData({id = n.id}); n.layer >= 0 && n.clip_y && data.found && data.contentDimensions.height > ui.height {
					long = ", longer than the window"
				}
			}
			sweep_say(name, fmt.tprintf("%s at %v%s", ui_names[id] or_else "", ui.scale, long), &sweep_opened)
			sweep_cases += 1
			for f in faults {
				sweep_say(fmt.tprintf("%s, menu of %s", name, ui_names[id] or_else ""), fmt.tprintf("%v: %s", f.kind, f.text))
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
				_ = layout_faults()
			}
		}
	}
}

// A place with no control and no overlay under it.
@(private = "file")
sweep_free :: proc(not: clay.BoundingBox) -> [2]f32 {
	for y := ui.height - 6; y > 0; y -= 14 {
		next: for x := f32(6); x < ui.width; x += 22 {
			for n, i in layout_watch.nodes {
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
		box, seen := sweep_reveal(id)
		if !seen {
			continue
		}
		ui.pointer = {box.x + min(box.width / 2, 40), box.y + box.height / 2}
		sweep_settle(3)
		shown := false
		for n in layout_watch.nodes {
			shown ||= n.name == "tooltip"
		}
		if ui.tip_asked && !shown {
			sweep_say(name, fmt.tprintf("Overlay: the tooltip of %s did not come", ui_names[id] or_else ""))
		}
		if shown {
			sweep_tips_seen += 1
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
