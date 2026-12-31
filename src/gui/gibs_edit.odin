package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem"
import "core:path/filepath"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../formats/texture"
import "../presenters"
import "../usecases"
import clay "../vendor/clay"

// Cutting by hand in Gibs' view: lines drawn over the model, the cuts' handles,
// a part picked with a click and given its own way of breaking, and the way
// back for every change.

Gibs_Mode :: enum {
	// A click picks a part or a cut; a cut's dots move, tilt and size it.
	Select,
	// A line dragged over the model cuts it.
	Slice,
	// A click is where a prop is hit.
	Hit,
}

Gibs_Drag :: enum {
	None,
	Line,
	Move,
	Tilt,
	Size,
}

Gibs_Edit :: struct {
	mode:        Gibs_Mode,
	// The part and the cut picked, -1 for none; one of them at a time.
	part:        int,
	// Where on the part it was clicked.
	part_at:     [3]f32,
	cut:         int,
	drag:        Gibs_Drag,
	drag_from:   [2]f32,
	// The cut as it was grabbed, and as it is dragged.
	grabbed:     domain.Fracture_Slice,
	dragged:     domain.Fracture_Slice,
	// The choice a part had as it was sliced: both halves keep it.
	split:       int,
	// Times a line just drawn may still be made longer when it cuts nothing.
	longer:      int,
	// Settings to go back and forward to; kept is what they are now.
	undo:        [dynamic]usecases.Gibs_Settings,
	redo:        [dynamic]usecases.Gibs_Settings,
	kept:        usecases.Gibs_Settings,
	kept_text:   string,
	// A model was opened: there are settings to go back to.
	keeping:     bool,
	choice_open: u32,
	choice_list: Choice_Menu,
	// Whose inside the open dialog is for.
	inside_part: bool,
}

Gibs_View :: struct {
	rows:   [3][3]f32,
	origin: [2]f32,
	scale:  f32,
	look:   [3]f32,
}

@(private = "file")
MOST_UNDO :: 200

// ---- undo -------------------------------------------------------------------------------------

gibs_settings_clone :: proc(settings: usecases.Gibs_Settings, allocator: mem.Allocator) -> usecases.Gibs_Settings {
	context.allocator = allocator
	out := settings
	out.inside = strings.clone(settings.inside)
	out.surface = strings.clone(settings.surface)
	out.break_sound = strings.clone(settings.break_sound)
	slices := make([]domain.Fracture_Slice, len(settings.cut.slices))
	for c, i in settings.cut.slices {
		slices[i] = c
		slices[i].name, slices[i].bone = strings.clone(c.name), strings.clone(c.bone)
	}
	choices := make([]domain.Fracture_Choice, len(settings.cut.choices))
	for c, i in settings.cut.choices {
		choices[i] = c
		choices[i].inside, choices[i].surface = strings.clone(c.inside), strings.clone(c.surface)
	}
	out.cut.slices, out.cut.choices = slices, choices
	return out
}

@(private = "file")
settings_text :: proc(settings: usecases.Gibs_Settings) -> string {
	b := strings.builder_make(context.temp_allocator)
	for key in usecases.GIBS_KEYS {
		strings.write_string(&b, usecases.gibs_get(settings, key))
		strings.write_byte(&b, '\n')
	}
	return strings.to_string(b)
}

// The settings as they are now are the ones a change is measured from.
@(private = "file")
history_keep :: proc() {
	s := &app.gibs
	s.kept = s.settings
	delete(s.kept_text, ui.ctx.allocator)
	s.kept_text = strings.clone(settings_text(s.settings), ui.ctx.allocator)
}

gibs_history_start :: proc() {
	s := &app.gibs
	if !s.keeping {
		s.keeping = true
		s.undo = make([dynamic]usecases.Gibs_Settings, ui.ctx.allocator)
		s.redo = make([dynamic]usecases.Gibs_Settings, ui.ctx.allocator)
	}
	clear(&s.undo)
	clear(&s.redo)
	history_keep()
}

// Notes a change once it is finished: a drag or a typed word is one step.
gibs_history :: proc(now := false) {
	s := &app.gibs
	if gibs_session() == nil || !s.keeping || !now && (ui.down || ui.text_input || ui.work.editing != 0) {
		return
	}
	if settings_text(s.settings) == s.kept_text {
		return
	}
	if len(s.undo) == MOST_UNDO {
		ordered_remove(&s.undo, 0)
	}
	append(&s.undo, s.kept)
	clear(&s.redo)
	history_keep()
}

@(private = "file")
history_go :: proc(back: bool) {
	s := &app.gibs
	if s.drag != .None || !s.keeping {
		return
	}
	gibs_history(now = true)
	from, to := &s.undo, &s.redo
	if !back {
		from, to = to, from
	}
	if len(from) == 0 {
		return
	}
	append(to, s.kept)
	s.longer = 0
	gibs_use(pop(from))
	history_keep()
	s.split = -1
	if s.cut >= len(s.settings.cut.slices) {
		s.cut = -1
	}
	windows[.Gibs].again = true
}

gibs_edit_keys :: proc() {
	s := &app.gibs
	if gibs_session() == nil || ui.text_input || ui.work.editing != 0 {
		return
	}
	switch {
	case key_pressed(sdl.K_Z, CTRL):
		history_go(true)
	case key_pressed(sdl.K_R, CTRL), key_pressed(sdl.K_Y, CTRL), key_pressed(sdl.K_Z, CTRL + SHIFT):
		history_go(false)
	case (key_pressed(sdl.K_DELETE) || key_pressed(sdl.K_BACKSPACE)) && s.cut >= 0:
		cut_delete(s.cut)
	case s.choice_open == 0 && key_pressed(sdl.K_ESCAPE):
		switch {
		case s.drag != .None:
			s.drag = .None
		case s.mode != .Select:
			s.mode = .Select
		case:
			s.part, s.cut, s.selected = -1, -1, -1
		}
		windows[.Gibs].again = true
	case gibs_result() != nil && key_pressed(sdl.K_S):
		mode_use(s.mode == .Slice ? .Select : .Slice)
	}
}

// ---- cuts -------------------------------------------------------------------------------------

@(private = "file")
cuts_use :: proc(list: []domain.Fracture_Slice) {
	s := &app.gibs
	cuts := make([]domain.Fracture_Slice, len(list), ui.ctx.allocator)
	copy(cuts, list)
	s.settings.cut.slices = cuts
	s.stale = true
	windows[.Gibs].again = true
}

@(private = "file")
cut_delete :: proc(index: int) {
	s := &app.gibs
	list := make([dynamic]domain.Fracture_Slice, context.temp_allocator)
	for c, i in s.settings.cut.slices {
		if i != index {
			append(&list, c)
		}
	}
	cuts_use(list[:])
	// Not the cut before it.
	s.longer = 0
	s.cut, s.part = -1, -1
}

@(private = "file")
cut_add :: proc(cut: domain.Fracture_Slice) {
	s := &app.gibs
	list := make([dynamic]domain.Fracture_Slice, context.temp_allocator)
	append(&list, ..s.settings.cut.slices)
	append(&list, domain.fracture_slice_round(cut))
	// The model breaks where it is cut, unless it was told how to break.
	if s.settings.cut.style == .Auto && len(s.settings.cut.slices) == 0 {
		s.settings.cut.style = .Cuts
	}
	if s.part >= 0 {
		s.split = part_choice()
	}
	cuts_use(list[:])
	s.selected, s.longer = -1, 4
}

@(private = "file")
mode_use :: proc(mode: Gibs_Mode) {
	s := &app.gibs
	s.mode = mode
	if mode != .Select {
		s.cut = -1
	}
	if mode == .Slice {
		// The cuts are on the model as it is whole.
		s.explode = 0
		gibs_unsmash()
	}
	windows[.Gibs].again = true
}

// How a cut lies in the view: its middle and the two half axes of its face.
@(private = "file")
cut_face :: proc(cut: domain.Fracture_Slice, index: int) -> (centre, along, across: [3]f32) {
	s := &app.gibs
	done: domain.Fracture_Sliced
	if result := gibs_result(); result != nil && index >= 0 && index < len(result.cut.sliced) && s.drag == .None {
		done = result.cut.sliced[index]
	}
	radius := done.cut ? done.radius * 1.15 : 0
	if radius <= 0 {
		radius = gibs_session() != nil ? 0.12 * linalg.length(gibs_session().hi - gibs_session().lo) : 1
	}
	centre = done.cut ? done.centre : cut.at
	along = linalg.normalize0(cut.along - cut.normal * linalg.dot(cut.along, cut.normal))
	across = linalg.cross(cut.normal, along)
	along *= cut.reach.x > 0 && cut.reach.y > 0 ? cut.reach.x : radius
	across *= cut.reach.x > 0 && cut.reach.y > 0 ? cut.reach.y : radius
	return
}

@(private = "file")
seen :: proc(view: Gibs_View, p: [3]f32) -> [2]f32 {
	at, _ := project(view.rows, view.origin, view.scale, view.look, p)
	return at
}

// The place on the plane through the middle of the view under a screen point.
@(private = "file")
under :: proc(view: Gibs_View, at: [2]f32) -> [3]f32 {
	d := (at - view.origin) / view.scale
	return view.look + view.rows[0] * d.x - view.rows[1] * d.y
}

// A cut's dots: the arrow's end that moves it, the edge that tilts it and the
// one across from it that sizes it.
@(private = "file")
cut_dots :: proc(view: Gibs_View, cut: domain.Fracture_Slice, index: int) -> (centre, move, tilt, size: [2]f32) {
	middle, along, across := cut_face(cut, index)
	centre = seen(view, middle)
	way := seen(view, middle + cut.normal) - centre
	if linalg.length(way) < 0.15 * view.scale {
		// Seen from the front there is no way along it.
		way = {0, 0}
	}
	move = centre + linalg.normalize0(way) * px(34)
	edge := along
	if linalg.length(seen(view, middle + across) - centre) > linalg.length(seen(view, middle + along) - centre) {
		edge = across
	}
	reach := seen(view, middle + edge) - centre
	if length := linalg.length(reach); length > 1e-3 && length < px(26) {
		reach *= px(26) / length
	}
	return centre, move, centre + reach, centre - reach
}

@(private = "file")
cut_now :: proc() -> (cut: domain.Fracture_Slice, ok: bool) {
	s := &app.gibs
	if s.cut < 0 || s.cut >= len(s.settings.cut.slices) {
		return
	}
	return s.drag != .None && s.drag != .Line ? s.dragged : s.settings.cut.slices[s.cut], true
}

@(private = "file")
cuts_shown :: proc() -> bool {
	s := &app.gibs
	return !s.smashing && s.explode == 0 && gibs_result() != nil
}

// Drawing a line and dragging a cut's dots. Reports whether the pointer is
// taken: the view does not turn then.
gibs_edit_input :: proc(over: bool) -> bool {
	s := &app.gibs
	view := gibs_view()
	if view.scale <= 0 || gibs_result() == nil {
		s.drag = .None
		return false
	}
	if s.drag == .None {
		if !ui.pressed || !over || !cuts_shown() {
			return false
		}
		if s.mode == .Slice {
			if .LSHIFT in sdl.GetModState() || .RSHIFT in sdl.GetModState() {
				return false
			}
			s.drag, s.drag_from = .Line, ui.pointer
			return true
		}
		cut, ok := cut_now()
		if !ok || s.mode != .Select {
			return false
		}
		centre, move, tilt, size := cut_dots(view, cut, s.cut)
		near :: proc(p: [2]f32) -> bool {
			return linalg.length(ui.pointer - p) <= px(10)
		}
		switch {
		case near(move) && move != centre, near(centre):
			s.drag = .Move
		case near(tilt):
			s.drag = .Tilt
		case near(size):
			s.drag = .Size
		case:
			return false
		}
		middle, along, _ := cut_face(cut, s.cut)
		s.grabbed = cut
		if cut.reach.x <= 0 || cut.reach.y <= 0 {
			// It goes all the way: held by the middle of what it cuts.
			s.grabbed.at = middle
		}
		_ = along
		s.dragged, s.drag_from = s.grabbed, ui.pointer
		return true
	}
	windows[.Gibs].again = true
	if s.drag == .Line {
		if ui.down {
			return true
		}
		s.drag = .None
		if linalg.length(ui.pointer - s.drag_from) < px(12) {
			// A click there picks the part to cut.
			if piece, point, found := gibs_pick(ui.pointer); found {
				gibs_edit_click(piece, point, found)
			} else {
				s.part = -1
			}
			return true
		}
		session, result := gibs_session(), gibs_result()
		lo, hi := session.lo, session.hi
		// Drawn over one part it cuts that one, not what lies behind it; over
		// several it goes all the way through.
		over, on := s.part, Maybe([3]f32){}
		SAMPLES :: 48
		any := false
		if over >= 0 {
			for k in 0 ..= SAMPLES {
				_, _, found := gibs_pick(linalg.lerp(s.drag_from, ui.pointer, f32(k) / SAMPLES), over)
				any ||= found
			}
			if s.part_at != {} {
				on = s.part_at
			} else if point, ok := part_point(result, over); ok {
				on = point
			}
		} else {
			for k in 0 ..= SAMPLES {
				piece, point, found := gibs_pick(linalg.lerp(s.drag_from, ui.pointer, f32(k) / SAMPLES))
				if !found {
					continue
				}
				any = true
				section := result.cut.pieces[piece].section
				if over >= 0 && over != section {
					over, on = -1, nil
					break
				}
				over, on = section, point
			}
		}
		if !any {
			// Beside it, where the line would grow until it cuts what is far away.
			return true
		}
		if over >= 0 && over < len(result.cut.sections) {
			lo, hi = result.cut.sections[over].lo, result.cut.sections[over].hi
		} else {
			on = nil
		}
		if cut, ok := domain.fracture_line_slice(under(view, s.drag_from), under(view, ui.pointer), view.rows[2], (session.lo + session.hi) / 2, lo, hi); ok {
			mine := cut
			mine.on = on
			cut_add(mine)
		}
		return true
	}
	centre, _, _, _ := cut_dots(view, s.grabbed, -1)
	switch s.drag {
	case .None, .Line:
	case .Move:
		way := [2]f32{linalg.dot(view.rows[0], s.grabbed.normal), -linalg.dot(view.rows[1], s.grabbed.normal)} * view.scale
		if long := linalg.dot(way, way); long > 1e-6 {
			s.dragged.at = s.grabbed.at + s.grabbed.normal * linalg.dot(ui.pointer - s.drag_from, way) / long
		}
	case .Tilt:
		a, b := s.drag_from - centre, ui.pointer - centre
		if linalg.length(a) > 1 && linalg.length(b) > 1 {
			turned := math.atan2(-b.y, b.x) - math.atan2(-a.y, a.x)
			turn := linalg.quaternion_angle_axis_f32(turned, linalg.normalize0(view.rows[2]))
			s.dragged.normal = linalg.normalize(linalg.quaternion_mul_vector3(turn, s.grabbed.normal))
			s.dragged.along = linalg.normalize(linalg.quaternion_mul_vector3(turn, s.grabbed.along))
		}
	case .Size:
		from := linalg.length(s.drag_from - centre)
		_, along, across := cut_face(s.grabbed, -1)
		if from > 1 {
			by := max(linalg.length(ui.pointer - centre) / from, 0.1)
			s.dragged.reach = {linalg.length(along) * by, linalg.length(across) * by}
		}
	}
	if ui.down {
		return true
	}
	dragged := domain.fracture_slice_round(s.dragged)
	moved := linalg.length(ui.pointer - s.drag_from) > px(1)
	s.drag = .None
	if moved && s.cut >= 0 && s.cut < len(s.settings.cut.slices) {
		list := make([]domain.Fracture_Slice, len(s.settings.cut.slices), context.temp_allocator)
		copy(list, s.settings.cut.slices)
		list[s.cut] = dragged
		cuts_use(list)
	}
	return true
}

gibs_edit_click :: proc(piece: int, point: [3]f32, found: bool) {
	s := &app.gibs
	result := gibs_result()
	if s.mode == .Select && cuts_shown() {
		view := gibs_view()
		best, near := -1, px(9)
		for cut, i in s.settings.cut.slices {
			middle, _, _ := cut_face(cut, i)
			if d := linalg.length(ui.pointer - seen(view, middle)); d < near {
				best, near = i, d
			}
		}
		if best >= 0 {
			s.cut, s.part, s.selected = best, -1, -1
			return
		}
	}
	s.cut = -1
	if !found || result == nil {
		s.part, s.selected = -1, -1
		return
	}
	s.part_at = point
	section := result.cut.pieces[piece].section
	if len(result.cut.sections) == 0 {
		// Not cut into parts yet: the piece stands for the part it is of.
		s.part, s.selected = -1, s.selected == piece ? -1 : piece
		return
	}
	s.selected = -1
	s.part = s.part == section && s.mode == .Select ? -1 : section
}

// ---- the parts' own ways of breaking ----------------------------------------------------------

@(private = "file")
part_choice :: proc() -> int {
	s := &app.gibs
	result := gibs_result()
	if result == nil {
		return -1
	}
	part := part_picked()
	if part < 0 {
		// A piece of a model that is not in parts yet: by where it was clicked.
		for c, i in s.settings.cut.choices {
			if s.selected >= 0 && c.at == s.part_at {
				return i
			}
		}
		return -1
	}
	at := result.cut.sections[part].choice
	if at < 0 && s.part_at != {} {
		// Chosen since these pieces were begun.
		for c, i in s.settings.cut.choices {
			if c.at == s.part_at {
				return i
			}
		}
	}
	return at < len(s.settings.cut.choices) ? at : -1
}

// The part picked, or the one the piece picked is of; -1 for none.
@(private = "file")
part_picked :: proc() -> int {
	s := &app.gibs
	result := gibs_result()
	part := s.part
	if result != nil && part < 0 && s.selected >= 0 && s.selected < len(result.cut.pieces) {
		part = result.cut.pieces[s.selected].section
	}
	return result != nil && part < len(result.cut.sections) ? part : -1
}

// A piece picked in the list: its part's settings show, for a place on it.
gibs_piece_pick :: proc(index: int) {
	s := &app.gibs
	s.selected = index
	s.part, s.cut, s.part_at = -1, -1, {}
	if result := gibs_result(); result != nil && index >= 0 && index < len(result.cut.pieces) {
		if mesh := result.cut.pieces[index].mesh; len(mesh.indices) >= 3 {
			// Its outside comes first.
			for i in mesh.indices[:3] {
				s.part_at += mesh.positions[i] / 3
			}
		}
	}
}

// The part picked breaks in its own way, or as the rest does with none. What
// is shown knows at once, before the pieces are cut again: a drag changes it
// many times until then.
@(private = "file")
part_choose :: proc(choice: Maybe(domain.Fracture_Choice)) {
	s := &app.gibs
	result := gibs_result()
	index := part_choice()
	list := make([dynamic]domain.Fracture_Choice, context.temp_allocator)
	append(&list, ..s.settings.cut.choices)
	if c, given := choice.?; given {
		// How the part is found again in the next pieces.
		s.part_at = c.at
		if index >= 0 {
			list[index] = c
		} else {
			append(&list, c)
			if part := part_picked(); part >= 0 {
				result.cut.sections[part].choice = len(list) - 1
			}
		}
	} else if index >= 0 {
		ordered_remove(&list, index)
		for &section in result.cut.sections {
			switch {
			case section.choice == index:
				section.choice = -1
			case section.choice > index:
				section.choice -= 1
			}
		}
	}
	choices_use(list[:])
}

@(private = "file")
choices_use :: proc(list: []domain.Fracture_Choice) {
	s := &app.gibs
	choices := make([]domain.Fracture_Choice, len(list), ui.ctx.allocator)
	copy(choices, list)
	s.settings.cut.choices = choices
	s.stale = true
	windows[.Gibs].again = true
}

// A place on the model's own surface in a part.
@(private = "file")
part_point :: proc(result: ^usecases.Gibs_Result, part: int) -> (point: [3]f32, ok: bool) {
	most: f64
	for p in result.cut.pieces {
		if p.section == part && len(p.mesh.indices) >= 3 && p.outside_area > most {
			// Its outside comes first.
			sum: [3]f32
			for i in p.mesh.indices[:3] {
				sum += p.mesh.positions[i]
			}
			most, point, ok = p.outside_area, sum / 3, true
		}
	}
	return
}

// After the pieces were cut again: the part picked is still the same one, and
// both halves of a part that was sliced break as it did.
gibs_edit_built :: proc() {
	s := &app.gibs
	result := gibs_result()
	if result == nil {
		return
	}
	sections := result.cut.sections
	if s.part >= len(sections) {
		s.part = -1
	}
	if s.part < 0 && s.selected >= 0 && len(sections) > 0 {
		// The piece picked is of a part now, which has what was chosen for the
		// place it was picked at: the pieces have other numbers.
		for c, index in s.settings.cut.choices {
			if s.part_at == {} || c.at != s.part_at {
				continue
			}
			for section, k in sections {
				if section.choice == index {
					s.part, s.selected = k, -1
				}
			}
		}
		if s.selected >= 0 && !s.stale {
			s.selected, s.part_at = -1, {}
		}
	}
	if s.stale {
		// Changed again meanwhile: the next pieces say what the slice left.
		return
	}
	if s.part >= 0 {
		// It may lie on the other half of a part that was sliced.
		s.part_at = {}
	}
	if last := len(s.settings.cut.slices) - 1; s.longer > 0 && last >= 0 && last < len(result.cut.sliced) {
		s.longer -= 1
		if cut := s.settings.cut.slices[last]; cut.bone == "" && !result.cut.sliced[last].cut && cut.reach.x > 0 {
			// It ends inside what it was drawn over, which only slits it.
			list := make([]domain.Fracture_Slice, last + 1, context.temp_allocator)
			copy(list, s.settings.cut.slices)
			_, own := cut.on.?
			// Never past the part it is for, so in the end all the way there.
			list[last].reach = own && s.longer == 0 ? {} : cut.reach * 1.6
			cuts_use(list)
			// One step with the line.
			history_keep()
			return
		}
		s.longer = 0
	}
	if s.split >= 0 && s.split < len(s.settings.cut.choices) {
		list := make([dynamic]domain.Fracture_Choice, context.temp_allocator)
		append(&list, ..s.settings.cut.choices)
		for section, k in sections {
			if section.choice >= 0 || k != s.part && (section.from != s.part || k != len(sections) - 1) {
				continue
			}
			if point, ok := part_point(result, k); ok {
				half := s.settings.cut.choices[s.split]
				half.at = point
				append(&list, half)
			}
		}
		if len(list) > len(s.settings.cut.choices) {
			choices_use(list[:])
			// One step with the slice.
			history_keep()
		}
	}
	s.split = -1
}

// Whether there is something picked to show settings for.
gibs_edit_selected :: proc() -> bool {
	s := &app.gibs
	return gibs_result() != nil && (s.part >= 0 || s.cut >= 0 && s.cut < len(s.settings.cut.slices) || s.selected >= 0)
}

@(private = "file")
part_name :: proc(result: ^usecases.Gibs_Result, part: int) -> string {
	if name := presenters.gibs_part_name(result.cut.sections[part].name); name != "" {
		// A sliced part's two halves have one name.
		same, before := 0, 0
		for section, k in result.cut.sections {
			if presenters.gibs_part_name(section.name) == name {
				same += 1
				before += k < part ? 1 : 0
			}
		}
		return same > 1 ? fmt.tprintf("%s %d", name, before + 1) : name
	}
	if part == 0 && result.character {
		return "Body"
	}
	return fmt.tprintf("Part %d", part + 1)
}

@(private = "file")
cut_name :: proc(index: int) -> string {
	name := presenters.gibs_part_name(app.gibs.settings.cut.slices[index].name)
	if name != "" {
		return name
	}
	own := 0
	for c in app.gibs.settings.cut.slices[:index + 1] {
		own += c.name == "" ? 1 : 0
	}
	return fmt.tprintf("Cut %d", own)
}

gibs_edit_title :: proc() -> string {
	s := &app.gibs
	switch {
	case s.cut >= 0:
		return fmt.tprintf("Cut: %s", cut_name(s.cut))
	case s.part >= 0:
		return fmt.tprintf("Part: %s", part_name(gibs_result(), s.part))
	}
	return "This part"
}

gibs_edit_hint :: proc() -> string {
	s := &app.gibs
	result := gibs_result()
	switch s.mode {
	case .Hit:
		return "Click the model to set where it is hit"
	case .Slice:
		if s.part >= 0 {
			return fmt.tprintf("Drag a line to cut %s only · Shift turns the view · Esc when done", part_name(result, s.part))
		}
		return "Drag a line across what you want to cut · Shift turns the view · Esc when done"
	case .Select:
	}
	switch {
	case s.cut >= 0:
		return "Drag the arrow to move the cut, an edge to tilt it, the ring to resize it · Delete removes it"
	case s.part >= 0:
		return "Set how this part breaks on the right · S to slice it"
	}
	return "Click a part or a cut · S to slice"
}

// The settings of what is picked.
gibs_edit_panel :: proc() {
	s := &app.gibs
	result := gibs_result()
	if s.cut >= 0 {
		cut := s.settings.cut.slices[s.cut]
		if s.cut < len(result.cut.sliced) && !result.cut.sliced[s.cut].cut && !s.stale && s.building == nil {
			muted("It cuts nothing here: move it into the model, or make it larger.", SIZE_SMALL)
		}
		if row() {
			label("Cuts", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
			at := cut.reach.x > 0 ? 0 : 1
			if segmented("gibs-cut-reach", {"Inside its ring", "All the way"}, &at) {
				list := make([]domain.Fracture_Slice, len(s.settings.cut.slices), context.temp_allocator)
				copy(list, s.settings.cut.slices)
				_, along, across := cut_face(cut, s.cut)
				if at == 0 && s.cut < len(result.cut.sliced) && result.cut.sliced[s.cut].cut {
					list[s.cut].at = result.cut.sliced[s.cut].centre
				}
				list[s.cut].reach = at == 1 ? {} : {linalg.length(along), linalg.length(across)}
				list[s.cut] = domain.fracture_slice_round(list[s.cut])
				cuts_use(list)
			}
		}
		if button("gibs-cut-delete", "Delete this cut") {
			cut_delete(s.cut)
		}
		return
	}

	index := part_choice()
	choice := domain.Fracture_Choice{at = s.part_at}
	if index >= 0 {
		choice = s.settings.cut.choices[index]
	} else if s.part >= 0 {
		if s.part_at == {} {
			choice.at, _ = part_point(result, s.part)
		}
	}
	changed := false
	names := [?]string{"As the model does", "Only my cuts", "Its parts", "Glass", "Wood", "Stone", "Metal"}
	styles := [?]domain.Fracture_Style{.Auto, .Cuts, .Parts, .Glass, .Wood, .Stone, .Metal}
	at := 0
	for style, i in styles {
		at = style == choice.style ? i : at
	}
	if gibs_menu_row("gibs-part-style", "Breaks like", names[:], &at) {
		choice.style, changed = styles[at], true
	}
	count := choice.count
	if count == 0 {
		for p, i in result.cut.pieces {
			count += s.part >= 0 && p.section == s.part || i == s.selected ? 1 : 0
		}
	}
	if int_scrub("gibs-part-count", choice.count == 0 ? "Pieces (auto)" : "Pieces", &count, 1, domain.FRACTURE_MOST_PIECES) {
		choice.count, changed = count, true
	}
	if value, picked := gibs_inside_menu("gibs-part-inside", choice.inside, true); picked {
		choice.inside, changed = value, true
	}
	if session := gibs_session(); session.surfaces != nil {
		list := make([dynamic]string, context.temp_allocator)
		append(&list, "As the model's")
		append(&list, ..session.surfaces)
		at = 0
		for name, i in list {
			at = i > 0 && name == choice.surface ? i : at
		}
		if gibs_menu_row("gibs-part-surface", "Surface", list[:], &at) {
			choice.surface, changed = at == 0 ? "" : strings.clone(list[at], ui.ctx.allocator), true
		}
	}
	if changed {
		part_choose(choice)
	}
	if index >= 0 {
		if row() {
			if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
			if link("gibs-part-reset", "Break like the rest", size = SIZE_SMALL) {
				part_choose(nil)
			}
		}
	}
}

// ---- the insides ------------------------------------------------------------------------------

@(private = "file")
gibs_menu_row :: proc(id, caption: string, choices: []string, selected: ^int) -> (changed: bool) {
	s := &app.gibs
	if row() {
		if clay.UI()({layout = {sizing = {fixed(76), fit()}}}) {
			label(caption, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		}
		opener := clay.ID(id).id
		open := s.choice_open == opener
		was := open
		changed = choice_menu(&s.choice_list, id, &open, choices, selected, 164)
		if open != was {
			s.choice_open = open ? opener : 0
		}
	}
	return
}

// What the inside of the cuts looks like: made here, or a picture or material
// of one's own.
gibs_inside_menu :: proc(id, value: string, part: bool) -> (picked: string, changed: bool) {
	Kind :: struct {
		title, value: string,
	}
	kinds := make([dynamic]Kind, context.temp_allocator)
	if part {
		append(&kinds, Kind{"As the model's", ""})
	}
	append(&kinds, ..[]Kind {
		{"Made to match", "auto"},
		{"Flesh and bone", "flesh"},
		{"Machine", "machine"},
		{"Clean, no blood", "clean"},
		{"Same as outside", "outside"},
		{"Wood", "wood"},
		{"Stone", "stone"},
		{"Metal", "metal"},
		{"Glass", "glass"},
		{"Ceramic", "ceramic"},
		{"Plastic", "plastic"},
		{"Cardboard", "cardboard"},
		{"Foam", "foam"},
		{"My own…", "own"},
	})
	titles := make([]string, len(kinds), context.temp_allocator)
	at := len(kinds) - 1
	for k, i in kinds {
		titles[i] = k.title
		at = k.value == value ? i : at
	}
	own := at == len(kinds) - 1
	if gibs_menu_row(id, "Inside", titles, &at) {
		if at == len(kinds) - 1 {
			choose_inside(part)
		} else {
			return kinds[at].value, true
		}
	}
	if own {
		path_line(fmt.tprintf("%s-path", id), value, ui.theme.text)
		if row() {
			if button(fmt.tprintf("%s-choose", id), "Choose…") {
				choose_inside(part)
			}
			if button(fmt.tprintf("%s-reload", id), "Reload") {
				app.gibs.stale = true
			}
		}
	} else if value != "outside" && value != "" {
		if row() {
			if button(fmt.tprintf("%s-save", id), "Edit as a picture…") {
				app.gibs.inside_part = part
				dialog_save_file(.Gibs_Texture)
			}
		}
	}
	return
}

@(private = "file")
choose_inside :: proc(part: bool) {
	app.gibs.inside_part = part
	dialog_open_file(.Gibs_Inside)
}

// A picture or a material for the model's cuts, or for the picked part's.
gibs_inside_chosen :: proc(path: string) {
	s := &app.gibs
	value := strings.clone(path, ui.ctx.allocator)
	if strings.has_suffix(strings.to_lower(path, context.temp_allocator), ".vmat") {
		// By the path s&box finds it by.
		if value = usecases.gibs_material_asset(app.services, path, ui.ctx.allocator); value == "" {
			s.open_error = strings.clone("Pick a material that lies in a project's Assets folder: s&box finds it only there.", ui.ctx.allocator)
			return
		}
		s.open_error = ""
	}
	if !s.inside_part || gibs_result() == nil || !gibs_edit_selected() || s.cut >= 0 {
		s.settings.inside = value
		s.stale = true
		return
	}
	choice := domain.Fracture_Choice{at = s.part_at, inside = value}
	if index := part_choice(); index >= 0 {
		choice = s.settings.cut.choices[index]
		choice.inside = value
	} else if s.part >= 0 && s.part_at == {} {
		choice.at, _ = part_point(gibs_result(), s.part)
	}
	part_choose(choice)
}

// Where the dialogs start: the picture in use, else one beside the model.
gibs_texture_path :: proc(purpose: Dialog) -> string {
	s := &app.gibs
	value := s.settings.inside
	if s.inside_part {
		if index := part_choice(); index >= 0 {
			value = s.settings.cut.choices[index].inside
		}
	}
	if purpose == .Gibs_Inside && usecases.gibs_is_picture(value) {
		return value
	}
	name := s.inside_part && s.part >= 0 && gibs_result() != nil ? fmt.tprintf("%s_%s_cut.png", filepath.stem(s.path), strings.to_snake_case(part_name(gibs_result(), s.part), context.temp_allocator)) : fmt.tprintf("%s_cut.png", filepath.stem(s.path))
	joined, _ := filepath.join({filepath.dir(s.path), name}, context.temp_allocator)
	return joined
}

// The texture made for the cuts as a PNG to paint over, used from then on.
gibs_texture_save :: proc(path: string) {
	s := &app.gibs
	result := gibs_result()
	if result == nil || len(result.slots) == 0 {
		return
	}
	kind := result.slots[0].kind
	for p, i in result.cut.pieces {
		if s.inside_part && (s.part >= 0 ? p.section == s.part : i == s.selected) && result.slot_of[i] >= 0 {
			kind = result.slots[result.slot_of[i]].kind
			break
		}
	}
	out := path
	if !strings.has_suffix(strings.to_lower(out, context.temp_allocator), ".png") {
		out = strings.concatenate({out, ".png"}, context.temp_allocator)
	}
	color, _ := domain.fracture_inside_images(kind, context.temp_allocator)
	if !app.services.files.write_file(out, texture.encode_png(color, allocator = context.temp_allocator, rgb = true)) {
		s.open_error = fmt.aprintf("cannot write %s", out, allocator = ui.ctx.allocator)
		return
	}
	s.open_error = ""
	gibs_inside_chosen(out)
}

// ---- the panels -------------------------------------------------------------------------------

// How finely a character's joints are cut. Cuts made by hand stay.
gibs_limbs_row :: proc(session: ^usecases.Gibs_Session) {
	s := &app.gibs
	joints := make([dynamic]domain.Fracture_Slice, context.temp_allocator)
	for c in s.settings.cut.slices {
		if c.bone != "" {
			append(&joints, c)
		}
	}
	at := len(joints) == 0 ? 0 : -1
	for list, level in session.limbs {
		if len(joints) == 0 || len(list) != len(joints) {
			continue
		}
		same := true
		for c, i in list {
			same &&= c.name == joints[i].name && linalg.length(c.at - joints[i].at) < 0.01 && linalg.dot(c.normal, joints[i].normal) > 0.9999
		}
		if same {
			at = level + 1
			break
		}
	}
	if row() {
		label("Joints", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		if segmented("gibs-limbs", {"None", "Few", "More", "All"}, &at) {
			list := make([dynamic]domain.Fracture_Slice, context.temp_allocator)
			if at > 0 {
				append(&list, ..session.limbs[at - 1])
			}
			for c in s.settings.cut.slices {
				if c.bone == "" {
					append(&list, c)
				}
			}
			cuts_use(list[:])
			s.settings.cut.slices = gibs_settings_clone(s.settings, ui.ctx.allocator).cut.slices
			s.part, s.cut, s.selected = -1, -1, -1
		}
	}
	if row() {
		label("Made as", ui.theme.text_muted, SIZE_SMALL, wrap = .None)
		kind := int(s.settings.made_for)
		if segmented("gibs-for", {"Auto", "Prop", "Character"}, &kind) {
			s.settings.made_for = usecases.Gibs_For(kind)
			s.stale = true
		}
	}
}

// The modes and the way back, over the view.
gibs_edit_strip :: proc() {
	s := &app.gibs
	result := gibs_result()
	if clay.UI()(mesh_strip()) {
		mode := int(s.mode)
		modes := [?]string{"Select", "Slice", "Hit point"}
		if s.mode == .Hit && result.character {
			s.mode, mode = .Select, 0
		}
		if segmented("gibs-mode", result.character ? modes[:2] : modes[:], &mode) {
			mode_use(Gibs_Mode(mode))
		}
		if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
		if button("gibs-undo", "Undo", enabled = len(s.undo) > 0) {
			history_go(true)
		}
		if hovered(clay.ID("gibs-undo")) {
			tooltip("Ctrl+Z", .Regular)
		}
		if button("gibs-redo", "Redo", enabled = len(s.redo) > 0) {
			history_go(false)
		}
		if hovered(clay.ID("gibs-redo")) {
			tooltip("Ctrl+R", .Regular)
		}
	}
}

// The cuts, the parts they leave and the pieces.
gibs_tree :: proc() {
	s := &app.gibs
	result := gibs_result()
	t := ui.theme
	if len(s.settings.cut.slices) > 0 && disclosure("gibs-cuts-section", "Cuts", &s.closed.cuts) {
		list := clay.ID("gibs-cuts")
		if _, changed := list_keys(list, &s.cut, len(s.settings.cut.slices)); changed {
			s.part, s.selected = -1, -1
			windows[.Gibs].again = true
		}
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			for _, i in s.settings.cut.slices {
				id := clay.ID("gibs-cut-row", u32(i))
				if clicked(id) {
					focus_on(list)
					s.cut = s.cut == i ? -1 : i
					s.part, s.selected = -1, -1
					s.mode = .Select
					if s.cut >= 0 {
						s.explode = 0
						gibs_unsmash()
					}
				}
				if clay.UI(id)(mesh_row(id, s.cut == i)) {
					label(cut_name(i), t.text, SIZE_SMALL, wrap = .None)
					if i < len(result.cut.sliced) && !result.cut.sliced[i].cut {
						label("cuts nothing", t.text_muted, SIZE_SMALL, wrap = .None)
					}
				}
			}
		}
	}
	if len(result.cut.sections) > 1 && disclosure("gibs-parts-section", "Parts", &s.closed.parts) {
		list := clay.ID("gibs-parts-list")
		if _, changed := list_keys(list, &s.part, len(result.cut.sections)); changed {
			s.cut, s.selected, s.part_at = -1, -1, {}
			windows[.Gibs].again = true
		}
		if clay.UI(list)({layout = {sizing = {grow(), fit()}, layoutDirection = .TopToBottom}}) {
			counts := make([]int, len(result.cut.sections), context.temp_allocator)
			for p in result.cut.pieces {
				if p.section >= 0 && p.section < len(counts) {
					counts[p.section] += 1
				}
			}
			for section, i in result.cut.sections {
				id := clay.ID("gibs-part-row", u32(i))
				if clicked(id) {
					focus_on(list)
					s.part = s.part == i ? -1 : i
					s.cut, s.selected, s.part_at = -1, -1, {}
				}
				if clay.UI(id)(mesh_row(id, s.part == i)) {
					label(part_name(result, i), t.text, SIZE_SMALL, wrap = .None)
					if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
					label(fmt.tprintf("%s%s", section.choice >= 0 ? "its own · " : "", presenters.plural(counts[i], "piece", "pieces")), t.text_muted, SIZE_SMALL, wrap = .None)
				}
			}
		}
	}
	if disclosure("gibs-pieces-section", "Pieces", &s.closed.pieces) {
		gibs_pieces()
	}
}

// ---- over the view ----------------------------------------------------------------------------

gibs_draw_cuts :: proc(view: Gibs_View) {
	s := &app.gibs
	t := ui.theme
	dark := sdl.FColor{0, 0, 0, 0.55}
	accent, plain, wrong := to_fcolor(t.accent), to_fcolor(t.text), to_fcolor(t.warning)
	result := gibs_result()
	for own, i in s.settings.cut.slices {
		chosen := i == s.cut && s.mode == .Select
		cut := own
		if chosen {
			cut, _ = cut_now()
		}
		middle, along, across := cut_face(cut, i)
		color := chosen ? accent : plain
		if i < len(result.cut.sliced) && !result.cut.sliced[i].cut && !chosen {
			color = wrong
		}
		color.a = chosen ? 1 : 0.65
		if chosen {
			SIDES :: 40
			for wide in ([2]bool{true, false}) {
				last := seen(view, middle + along)
				for k in 1 ..= SIDES {
					a := f32(k) * math.TAU / SIDES
					at := seen(view, middle + along * math.cos(a) + across * math.sin(a))
					stroke(last, at, wide ? px(4) : px(2), wide ? dark : color)
					last = at
				}
			}
			centre, move, tilt, size := cut_dots(view, cut, i)
			if move != centre {
				stroke(centre, move, px(4), dark)
				stroke(centre, move, px(2), color)
				way := linalg.normalize0(move - centre)
				side := [2]f32{-way.y, way.x}
				for d in ([2][2]f32{side, -side}) {
					stroke(move + way * px(4), move - way * px(5) + d * px(5), px(2.5), color)
				}
			}
			for dot in ([3][2]f32{centre, tilt, size}) {
				disc(dot, px(6), dark)
				disc(dot, px(4.5), color)
			}
			// The one that sizes it is hollow.
			disc(size, px(2.5), dark)
			continue
		}
		at := seen(view, middle)
		disc(at, px(5), dark)
		disc(at, px(3.5), color)
	}
	if s.drag == .Line {
		stroke(s.drag_from, ui.pointer, px(4), dark)
		stroke(s.drag_from, ui.pointer, px(2), accent)
		disc(s.drag_from, px(4), accent)
		disc(ui.pointer, px(4), accent)
	}
}
