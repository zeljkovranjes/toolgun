package tests

import "core:fmt"
import "core:log"
import "core:strings"
import "core:testing"

import "../src/layout"
import clay "../src/vendor/clay"

// The check of the windows' layout is only worth its zero if it finds what is
// wrong: a made window with one fault at a time, and one without any.

@(private = "file")
Made :: enum {
	Clean,
	Same_Buttons,
	Same_Texts,
	Small_On_Large,
	Text_In_Another,
	Two_Pixels_Over,
	Cut_Text,
	Lost_Text,
	Near,
	Off_Edge,
	Off_Line,
	Uneven,
	Line_Through_Text,
	Button_On_View,
	Panels_Over,
	Out_Of_Panel,
	Out_Of_Window,
	Unnamed_Float,
	Tip_On_Opener,
	Tip_On_Next,
	Menu_On_Opener,
	Menus_Over,
	Menu_Outside,
}

@(private = "file")
WANTED := [Made]Maybe(layout.Kind) {
	.Clean             = nil,
	.Same_Buttons      = .Over,
	.Same_Texts        = .Over,
	.Small_On_Large    = .Over,
	.Text_In_Another   = .Over,
	.Two_Pixels_Over   = .Over,
	.Cut_Text          = .Cut,
	.Lost_Text         = .Cut,
	.Near              = .Near,
	.Off_Edge          = .Edge,
	.Off_Line          = .Edge,
	.Uneven            = .Gap,
	.Line_Through_Text = .Over,
	.Button_On_View    = .Over,
	.Panels_Over       = .Over,
	.Out_Of_Panel      = .Outside,
	.Out_Of_Window     = .Outside,
	.Unnamed_Float     = .Over,
	.Tip_On_Opener     = .Overlay,
	.Tip_On_Next       = .Overlay,
	.Menu_On_Opener    = .Overlay,
	.Menus_Over        = .Overlay,
	.Menu_Outside      = .Overlay,
}

@(private = "file")
GREY :: clay.Color{60, 60, 60, 255}

@(private = "file")
button :: proc(controls: ^map[u32]bool, name, text: string, width: f32 = 100, at: Maybe(clay.Vector2) = nil) {
	id := clay.ID(name)
	controls[id.id] = true
	d := clay.ElementDeclaration {
		layout = {sizing = {clay.SizingFixed(width), clay.SizingFixed(24)}, childAlignment = {x = .Center, y = .Center}},
		backgroundColor = GREY,
	}
	if offset, moved := at.?; moved {
		d.floating = {attachTo = .Parent, offset = offset}
	}
	if clay.UI(id)(d) {
		words(text)
	}
}

@(private = "file")
words :: proc(text: string) {
	clay.TextDynamic(text, {textColor = {255, 255, 255, 255}, fontSize = 12, wrapMode = .None})
}

@(private = "file")
float :: proc(name: string, size, at: clay.Vector2, opener: u32 = 0) {
	d := clay.ElementDeclaration {
		layout = {sizing = {clay.SizingFixed(size.x), clay.SizingFixed(size.y)}},
		floating = {attachTo = opener != 0 ? .ElementWithId : .Root, parentId = opener, offset = at, zIndex = 40},
		backgroundColor = GREY,
	}
	if name == "" {
		if clay.UI()(d) {}
	} else if clay.UI(clay.ID(name))(d) {}
}

// A panel with three buttons, a line, a text and a view beside it.
@(private = "file")
make_window :: proc(made: Made, controls: ^map[u32]bool) {
	@(static) picture: int
	if clay.UI(clay.ID("root"))({layout = {sizing = {clay.SizingGrow(), clay.SizingGrow()}}}) {
		if clay.UI(clay.ID("panel"))({
			layout = {sizing = {clay.SizingFixed(240), clay.SizingGrow()}, padding = {12, 12, 12, 12}, childGap = made == .Near ? 3 : 8, layoutDirection = .TopToBottom},
			backgroundColor = {42, 42, 42, 255},
		}) {
			button(controls, "first", "First")
			button(controls, "second", "Second")
			if made == .Uneven {
				if clay.UI()({layout = {padding = {top = 2}}}) {
					button(controls, "third", "Third")
				}
			}
			if made == .Off_Edge {
				if clay.UI()({layout = {padding = {left = 2}}}) {
					button(controls, "third", "Third")
				}
			}
			if made == .Off_Line {
				if clay.UI()({layout = {childGap = 8}}) {
					button(controls, "left", "Left", 60)
					if clay.UI()({layout = {padding = {top = 2}}}) {
						button(controls, "other", "Other", 60)
					}
				}
			}
			if clay.UI(clay.ID("line"))({layout = {sizing = {clay.SizingGrow(), clay.SizingFixed(1)}}, backgroundColor = {90, 90, 90, 255}}) {}
			if clay.UI(clay.ID("said"))({layout = {sizing = {clay.SizingGrow(), clay.SizingFit()}}, clip = {horizontal = true}}) {
				words(made == .Cut_Text ? "Much too long for the room that it has in here" : "Saved")
			}
			#partial switch made {
			case .Lost_Text:
				if clay.UI(clay.ID("small"))({layout = {sizing = {clay.SizingFixed(80), clay.SizingFixed(20)}, layoutDirection = .TopToBottom}, clip = {horizontal = true}}) {
					words("One")
					words("Two")
					words("Three")
				}
			case .Same_Buttons:
				button(controls, "twin", "Twin", at = clay.Vector2{12, 12})
			case .Same_Texts:
				if clay.UI()({floating = {attachTo = .Parent, offset = {12, 85}}}) {
					words("Ready")
				}
			case .Small_On_Large:
				button(controls, "small", "", 16, clay.Vector2{90, 16})
			case .Text_In_Another:
				if clay.UI()({floating = {attachTo = .Parent, offset = {14, 46}}}) {
					words("No")
				}
			case .Two_Pixels_Over:
				button(controls, "late", "Late", at = clay.Vector2{110, 14})
			case .Line_Through_Text:
				if clay.UI()({layout = {sizing = {clay.SizingFixed(200), clay.SizingFixed(1)}}, floating = {attachTo = .Parent, offset = {12, 92}}, backgroundColor = {200, 200, 200, 255}}) {}
			case .Out_Of_Panel:
				button(controls, "wide", "Wide", 300)
			}
		}
		if clay.UI(clay.ID("view"))({layout = {sizing = {clay.SizingGrow(), clay.SizingGrow()}}, custom = {customData = &picture}}) {}
	}
	opener := clay.ID("first").id
	#partial switch made {
	case .Button_On_View:
		float("", {60, 24}, {400, 100})
	case .Panels_Over, .Unnamed_Float:
		float(made == .Panels_Over ? "other-panel" : "", {100, 60}, {200, 200})
	case .Out_Of_Window:
		float("late-panel", {100, 60}, {560, 200})
	case .Tip_On_Opener:
		float("tooltip", {90, 20}, {20, 20})
	case .Tip_On_Next:
		float("tooltip", {90, 20}, {20, 46})
	case .Menu_On_Opener:
		float("menu", {100, 80}, {0, 10}, opener)
	case .Menus_Over:
		float("menu", {100, 80}, {120, 0}, opener)
		float("dropdown", {100, 80}, {180, 40})
	case .Menu_Outside:
		float("menu", {100, 80}, {540, 10})
	case .Clean:
		float("menu", {100, 80}, {120, 0}, opener)
	}
}

@(test)
the_layout_check_finds_every_kind_of_fault :: proc(t: ^testing.T) {
	memory := make([]u8, clay.MinMemorySize())
	defer delete(memory)
	before := clay.GetCurrentContext()
	_ = clay.Initialize(clay.CreateArenaWithCapacityAndMemory(len(memory), raw_data(memory)), {600, 400}, {handler = proc "c" (_: clay.ErrorData) {}})
	defer if before != nil {
		clay.SetCurrentContext(before)
	}
	clay.SetMeasureTextFunction(proc "c" (text: clay.StringSlice, _: ^clay.TextElementConfig, _: rawptr) -> clay.Dimensions {
		return {f32(text.length) * 7, 14}
	}, nil)
	w: layout.Watch
	w.overlays = {"menu", "dropdown", "tooltip"}
	defer layout.watch_drop(&w)
	for made in Made {
		controls := make(map[u32]bool, context.temp_allocator)
		for _ in 0 ..< 2 {
			layout.watch_start(&w)
			clay.BeginLayout()
			make_window(made, &controls)
			commands := clay.EndLayout(0)
			layout.watch_stop(commands)
		}
		tip := made == .Tip_On_Opener || made == .Tip_On_Next ? clay.ID("first").id : 0
		faults := layout.check(&w, {0, 0, 600, 400}, controls, 1, tip)
		said := make([dynamic]string, context.temp_allocator)
		found := false
		for f in faults {
			append(&said, fmt.tprintf("%v: %s", f.kind, f.text))
			if kind, wanted := WANTED[made].?; wanted {
				found ||= f.kind == kind
			}
		}
		text := strings.join(said[:], "; ", context.temp_allocator)
		log.infof("%v -> %s", made, text == "" ? "nothing" : text)
		if _, wanted := WANTED[made].?; wanted {
			testing.expectf(t, found, "%v is not reported: %s", made, text)
		} else {
			testing.expectf(t, len(faults) == 0, "a clean window: %s", text)
		}
	}
}
