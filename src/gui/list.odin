package main

import "core:fmt"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import clay "../vendor/clay"

// The list every tool uses, for two things or for thousands: it keeps its place
// and scrolls inside itself, lays out only the rows in sight, has a search and a
// count from a dozen on, folds into groups where there are some, and takes the
// same clicks and keys everywhere.
//
//   if v, open := list_open("lod-levels", &s.list, {count = n, data = …, name = …}, &at); open {
//       for i in v.rows {
//           if list_entry(&v, i) { list_name(&v, i, …); … }
//       }
//       list_shut(&v)
//   }

// From so many on a list can be searched and says how many there are.
LIST_SEARCH_FROM :: 12

List :: struct {
	filter:  Field,
	// What is shown, top to bottom: an entry, or a group's head as -1 - group.
	shown:   [dynamic]i32,
	// What was found, in groups that are folded too, one group after another.
	found:   [dynamic]i32,
	groups:  [dynamic]List_Group,
	// What that was worked out for.
	made:    struct {
		count:   int,
		version: u64,
		needle:  u64,
		folds:   int,
		grouped: bool,
	},
	// The groups that are folded, by their names.
	folded:  map[string]bool,
	folds:   int,
	// Where a range with Shift begins.
	anchor:  int,
	// The row the keys are on where nothing is chosen, only ticked.
	cursor:  int,
	// The chosen one is brought into sight.
	reveal:  bool,
	last:    int,
	// The room a name had in any row: a new row has none of its own yet.
	room:    f32,
	// Scrolled to here when its window was last seen.
	kept:    f32,
	opened:  bool,
}

List_Group :: struct {
	name:  string,
	// Its entries in List.found.
	from, count: int,
	first: i32,
}

// What a list is of. name and group are asked for only when something changed;
// version says so (the address of what was read does, mostly).
List_Of :: struct {
	count:    int,
	version:  u64,
	data:     rawptr,
	name:     proc(data: rawptr, i: int) -> string,
	// "" for none. The groups come in the order they are first met.
	group:    proc(data: rawptr, i: int) -> string,
	// More words an entry is found by.
	words:    proc(data: rawptr, i: int) -> string,
	// "clip", "clips".
	one, many: string,
	// The tick of an entry, for a list more than one can be taken from.
	tick:     proc(data: rawptr, i: int) -> ^bool,
	// What is not in the list for now, and what stands at the right of a head.
	skip:     proc(data: rawptr, i: int) -> bool,
	head:     proc(data: rawptr, first: int),
	height:   f32,
}

// Fills what there is, or is as tall as its rows up to a number of them.
List_Room :: union {
	// Rows at most.
	int,
}

List_View :: struct {
	using of: List_Of,
	list:     ^List,
	id:       string,
	eid:      clay.ElementId,
	// The entries and heads to draw, from List.shown.
	rows:     []i32,
	selected: int,
	focused:  bool,
	// The chosen one was changed, or ticks were.
	changed:  bool,
	ticks:    bool,
	// An entry was asked for twice, or with Enter.
	pressed:  int,
	// Nothing is chosen in it: a click on a row ticks it.
	ticks_only: bool,
	below:    int,
	tall:     f32,
}

@(private = "file")
list_hash :: proc(text: string) -> u64 {
	h: u64 = 14695981039346656037
	for c in transmute([]byte)text {
		h = (h ~ u64(c)) * 1099511628211
	}
	return h
}

// Whether all of the words typed are in what an entry is called.
@(private = "file")
list_fits :: proc(of: ^List_Of, i: int, words: []string) -> bool {
	name := strings.to_lower(of.name(of.data, i), context.temp_allocator)
	more := of.words != nil ? strings.to_lower(of.words(of.data, i), context.temp_allocator) : ""
	for w in words {
		if !strings.contains(name, w) && !strings.contains(more, w) {
			return false
		}
	}
	return true
}

@(private = "file")
list_make :: proc(l: ^List, of: ^List_Of) {
	needle := strings.to_lower(strings.trim_space(field_text(&l.filter)), context.temp_allocator)
	made := type_of(l.made){of.count, of.version, list_hash(needle), l.folds, of.group != nil}
	if l.made == made && l.shown != nil {
		return
	}
	allocator := ui.ctx.allocator
	if l.shown == nil {
		l.shown, l.found, l.groups = make([dynamic]i32, allocator), make([dynamic]i32, allocator), make([dynamic]List_Group, allocator)
		if l.folded == nil {
			l.folded = make(map[string]bool, allocator)
		}
		l.anchor, l.cursor = -1, -1
	}
	l.reveal ||= l.made.needle != made.needle || l.made.version != made.version || l.made.count != made.count
	if l.made.version != made.version || l.made.count != made.count {
		// Another list: a range with Shift does not begin in the old one.
		l.anchor, l.cursor = -1, -1
	}
	l.made = made
	clear(&l.shown)
	clear(&l.found)
	for g in l.groups {
		delete(g.name, allocator)
	}
	clear(&l.groups)
	words := strings.fields(needle, context.temp_allocator)
	if of.group == nil {
		for i in 0 ..< of.count {
			if (of.skip == nil || !of.skip(of.data, i)) && (len(words) == 0 || list_fits(of, i, words)) {
				append(&l.shown, i32(i))
			}
		}
		append(&l.found, ..l.shown[:])
		return
	}
	at := make(map[string]int, context.temp_allocator)
	members := make([dynamic][dynamic]i32, context.temp_allocator)
	for i in 0 ..< of.count {
		if len(words) > 0 && !list_fits(of, i, words) || of.skip != nil && of.skip(of.data, i) {
			continue
		}
		name := of.group(of.data, i)
		g, known := at[name]
		if !known {
			g = len(l.groups)
			append(&l.groups, List_Group{name = strings.clone(name, allocator)})
			append(&members, make([dynamic]i32, context.temp_allocator))
			at[l.groups[g].name] = g
		}
		append(&members[g], i32(i))
	}
	for &g, k in l.groups {
		g.from, g.count, g.first = len(l.found), len(members[k]), members[k][0]
		append(&l.found, ..members[k][:])
		if g.name != "" {
			append(&l.shown, i32(-1 - k))
			// What is searched for is not hidden by a fold.
			if l.folded[g.name] && len(words) == 0 {
				continue
			}
		}
		append(&l.shown, ..members[k][:])
	}
}

// The row an entry is on, or -1 while it is not shown.
@(private = "file")
list_row_of :: proc(l: ^List, entry: int) -> int {
	for s, row in l.shown {
		if int(s) == entry && entry >= 0 {
			return row
		}
	}
	return -1
}

@(private = "file")
list_ticks_set :: proc(v: ^List_View, on: bool) {
	for i in v.list.found {
		v.tick(v.data, int(i))^ = on
	}
	v.ticks = true
}

// The list's head (its search, its count, what is ticked) and then its rows.
list_open :: proc(id: string, l: ^List, of: List_Of, selected: ^int = nil, most: List_Room = nil) -> (v: List_View, open: bool) {
	v = {of = of, list = l, id = id, eid = clay.ID(id), selected = -1, pressed = -1}
	if v.height == 0 {
		v.height = ROW_HEIGHT
	}
	field_id := fmt_tprint(id, "-search")
	if of.count >= LIST_SEARCH_FROM {
		_ = field(field_id, &l.filter, fmt.tprintf("Search %d %s", of.count, of.many))
		if act_search_for(clay.ID(field_id)) {
			l.filter.anchor, l.filter.cursor = 0, len(l.filter.text)
		}
	} else if len(l.filter.text) > 0 {
		field_set(&l.filter, "")
	}
	list_make(l, &v.of)
	searched := len(l.filter.text) > 0
	if of.tick != nil && of.count > 1 || searched {
		if row() {
			if of.tick != nil && of.count > 1 {
				on := 0
				for i in 0 ..< of.count {
					on += of.tick(of.data, i)^ ? 1 : 0
				}
				// Those of a folded group are, too: its head says how many it has.
				in_sight := 0
				for i in l.found {
					in_sight += of.tick(of.data, int(i))^ ? 1 : 0
				}
				text := fmt.tprintf("%d of %d ticked", on, of.count)
				if searched && on > in_sight {
					text = fmt.tprintf("%d of %d ticked, %d not in sight", on, of.count, on - in_sight)
				}
				muted(text, SIZE_SMALL)
				if clay.UI()({layout = {sizing = {grow(), fit()}}}) {}
				if in_sight < len(l.found) && link(id, searched ? fmt.tprintf("Tick these %d", len(l.found)) : "Tick all", 0xF0001, SIZE_SMALL) {
					list_ticks_set(&v, true)
				}
				if in_sight > 0 && link(id, "None", 0xF0002, SIZE_SMALL) {
					list_ticks_set(&v, false)
				}
			} else {
				muted(fmt.tprintf("%d of %d", len(l.found), of.count), SIZE_SMALL)
			}
		}
	}
	v.ticks_only = selected == nil && of.tick != nil
	at := selected != nil ? selected^ : l.cursor
	if ui.focus == clay.ID(field_id).id && len(l.shown) > 0 && (key_pressed(sdl.K_DOWN) || key_pressed(sdl.K_RETURN)) {
		focus_on(v.eid)
		if list_row_of(l, at) < 0 {
			at = list_step(l, -1, 1)
		}
	}
	v.focused = of.count > 0 && focusable(v.eid)
	if v.focused {
		before := at
		page := max(int(element_height(v.eid) / px(v.height)) - 1, 1)
		switch {
		case key_pressed(sdl.K_DOWN), key_pressed(sdl.K_DOWN, SHIFT):
			at = list_step(l, list_row_of(l, at), 1)
		case key_pressed(sdl.K_UP), key_pressed(sdl.K_UP, SHIFT):
			at = list_step(l, list_row_of(l, at), -1)
		case key_pressed(sdl.K_PAGEDOWN):
			at = list_step(l, list_row_of(l, at) + page - 1, 1)
		case key_pressed(sdl.K_PAGEUP):
			at = list_step(l, list_row_of(l, at) - page + 1, -1)
		case key_pressed(sdl.K_HOME):
			at = list_step(l, -1, 1)
		case key_pressed(sdl.K_END):
			at = list_step(l, len(l.shown), -1)
		case of.tick != nil && key_pressed(sdl.K_A, CTRL):
			list_ticks_set(&v, true)
		case .Play in ui.acts_asked && key_pressed(sdl.K_SPACE):
			// Space plays wherever something plays.
			ui.play_next = true
		case of.tick != nil && at >= 0 && .Play not_in ui.acts_asked && (key_pressed(sdl.K_SPACE) || ui.play_asked):
			ui.play_asked = false
			on := of.tick(of.data, at)
			on^ = !on^
			v.ticks = true
		case at >= 0 && key_pressed(sdl.K_RETURN):
			v.pressed = at
		}
		if at != before {
			l.reveal = true
		}
	}
	if selected != nil && at != selected^ && at >= 0 {
		selected^ = at
		v.changed = true
	}
	if selected == nil {
		l.cursor = at
	}
	v.selected = at
	if at != l.last {
		l.last, l.reveal = at, true
	}
	// As tall as its rows, and half a row more where it scrolls.
	tall := f32(len(l.shown)) * v.height
	size := grow()
	if rows, limited := most.(int); limited {
		if len(l.shown) > rows {
			size = fixed((f32(rows) + .5) * v.height)
		} else {
			size = fixed(max(tall, 0))
		}
	}
	if of.count == 0 || len(l.shown) == 0 {
		if of.count > 0 {
			muted(fmt.tprintf("No %s by that name", of.one), SIZE_SMALL)
		}
		if _, limited := most.(int); limited {
			return v, false
		}
	}
	row_tall := px(v.height)
	data := clay.GetScrollContainerData(v.eid)
	room := data.found && data.scrollContainerDimensions.height > 0 ? data.scrollContainerDimensions.height : ui.height
	scrolled: f32
	if data.found {
		// Where it was when it was last seen.
		if !l.opened {
			data.scrollPosition.y = l.kept
			l.opened = true
		}
		if l.reveal && room > 0 && data.scrollContainerDimensions.height > 0 {
			l.reveal = false
			if row := list_row_of(l, at); row >= 0 {
				y := f32(row) * row_tall
				if y + data.scrollPosition.y < 0 {
					data.scrollPosition.y = -y
				} else if y + row_tall + data.scrollPosition.y > room {
					data.scrollPosition.y = room - y - row_tall
				}
			}
		}
		low := min(room - f32(len(l.shown)) * row_tall, 0)
		data.scrollPosition.y = clamp(data.scrollPosition.y, low, 0)
		scrolled, l.kept = -data.scrollPosition.y, data.scrollPosition.y
	} else {
		l.opened = false
		ui.again = true
	}
	first := clamp(int(scrolled / row_tall), 0, len(l.shown))
	last := clamp(first + int(room / row_tall) + 2, first, len(l.shown))
	v.rows, v.below, v.tall = l.shown[first:last], len(l.shown) - last, row_tall
	clay._OpenElementWithId(v.eid)
	clay.ConfigureOpenElement({
		layout = {sizing = {grow(), size}, layoutDirection = .TopToBottom},
		border = v.focused && ui.keyed ? list_frame(true) : {},
		clip = {vertical = true, childOffset = clay.GetScrollOffset()},
	})
	if first > 0 {
		if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(first) * row_tall)}}}) {}
	}
	return v, true
}

list_shut :: proc(v: ^List_View) {
	if v.below > 0 {
		if clay.UI()({layout = {sizing = {grow(), clay.SizingFixed(f32(v.below) * v.tall)}}}) {}
	}
	clay._CloseElement()
}

// The next entry from a row on, over the heads of groups.
@(private = "file")
list_step :: proc(l: ^List, from, by: int) -> int {
	for row := clamp(from + by, -1, len(l.shown)); row >= 0 && row < len(l.shown); row += by {
		if l.shown[row] >= 0 {
			return int(l.shown[row])
		}
	}
	// At an end already.
	for row := clamp(from, 0, max(len(l.shown) - 1, 0)); row >= 0 && row < len(l.shown); row -= by {
		if l.shown[row] >= 0 {
			return int(l.shown[row])
		}
	}
	return -1
}

// A row; true for an entry, whose content follows. A group's head is drawn here.
@(deferred_out = list_entry_end)
list_entry :: proc(v: ^List_View, entry: i32, marked := false) -> bool {
	l := v.list
	t := ui.theme
	if entry < 0 {
		g := &l.groups[-1 - entry]
		id := clay.ID(v.id, 0xE0000 + u32(-1 - entry))
		folded := l.folded[g.name]
		tick := clay.ID(fmt_tprint(v.id, "-group-tick"), u32(-1 - entry))
		if clicked(id) && !(v.tick != nil && hovered(tick)) {
			list_fold(l, g.name, !folded)
		}
		decl := list_row(id, false)
		decl.layout.sizing.height = fixed(v.height)
		decl.layout.childGap = pxu(SPACE_2)
		if clay.UI(id)(decl) {
			rail_icon(folded && len(l.filter.text) == 0 ? .Right : .Down, t.text_muted, 10)
			if v.tick != nil {
				// Of those the search finds, as are the ones it ticks.
				members := l.found[g.from:][:g.count]
				all := true
				for i in members {
					all &&= v.tick(v.data, int(i))^
				}
				if check(fmt_tprint(v.id, "-group-tick"), "", &all, index = u32(-1 - entry)) {
					for i in members {
						v.tick(v.data, int(i))^ = all
					}
					v.ticks = true
				}
			}
			name := clay.ID(fmt_tprint(v.id, "-head"), u32(-1 - entry))
			count := fmt.tprintf("%d", g.count)
			room := element_width(name) - px(SPACE_2) - text_width(count, .Regular, pxu(SIZE_SMALL))
			ui.again ||= room <= 0
			if clay.UI(name)({layout = {sizing = {grow(), fit()}, childGap = pxu(SPACE_2)}, clip = {horizontal = true}}) {
				label(room > 0 ? elide_middle(g.name, .Semibold, pxu(SIZE_SMALL), room) : "", t.text, SIZE_SMALL, .Semibold, .None)
				label(count, t.text_muted, SIZE_SMALL, wrap = .None)
			}
			if v.head != nil {
				v.head(v.data, int(g.first))
			}
		}
		return false
	}
	i := int(entry)
	id := clay.ID(v.id, u32(i) + 1)
	tick := clay.ID(fmt_tprint(v.id, "-tick"), u32(i))
	if clicked(id) && !(v.tick != nil && hovered(tick)) {
		focus_on(v.eid)
		held := sdl.GetModState()
		a, b := list_row_of(l, l.anchor), list_row_of(l, i)
		switch {
		case v.tick != nil && held & sdl.KMOD_SHIFT != {} && a >= 0:
			for row in min(a, b) ..= max(a, b) {
				if row >= 0 && l.shown[row] >= 0 {
					v.tick(v.data, int(l.shown[row]))^ = true
				}
			}
			v.ticks = true
		case v.ticks_only || v.tick != nil && held & (sdl.KMOD_CTRL + sdl.KMOD_GUI) != {}:
			on := v.tick(v.data, i)
			on^ = !on^
			v.ticks, l.anchor = true, i
			if v.ticks_only {
				l.cursor, l.last = i, i
			}
		case:
			l.anchor = i
			v.changed ||= v.selected != i
			v.selected, l.last = i, i
			if ui.double {
				v.pressed = i
			}
		}
	}
	chosen := i == v.selected && (!v.ticks_only || v.focused && ui.keyed)
	decl := list_row(id, chosen || marked)
	decl.layout.sizing.height = fixed(v.height)
	decl.layout.childGap = pxu(SPACE_2)
	clay._OpenElementWithId(id)
	clay.ConfigureOpenElement(decl)
	if v.tick != nil {
		if check(fmt_tprint(v.id, "-tick"), "", v.tick(v.data, i), index = u32(i)) {
			v.ticks, l.anchor = true, i
		}
	}
	return true
}

@(private = "file")
list_entry_end :: proc(open: bool) {
	if open {
		clay._CloseElement()
	}
}

list_fold :: proc(l: ^List, name: string, folded: bool) {
	if l.folded == nil {
		// Before it was ever shown.
		l.folded = make(map[string]bool, ui.ctx.allocator)
	}
	if folded {
		if name not_in l.folded {
			l.folded[strings.clone(name, ui.ctx.allocator)] = true
		} else {
			l.folded[name] = true
		}
	} else {
		l.folded[name] = false
	}
	l.folds += 1
	ui.again = true
}

// An entry's name in the room that is left, cut in its middle; all of it once
// the pointer rests on it. more stands at the right end and is never covered.
list_name :: proc(v: ^List_View, entry: i32, name: string, more := "", color: Maybe(clay.Color) = nil) {
	id := clay.ID(fmt_tprint(v.id, "-name"), u32(entry))
	room := element_width(id)
	if room > 0 {
		v.list.room = room
	} else {
		room = v.list.room
		ui.again = true
	}
	shown := room > 0 ? elide_middle(name, .Regular, pxu(SIZE_SMALL), room) : ""
	if clay.UI(id)({layout = {sizing = {grow(), fit()}}, clip = {horizontal = true}}) {
		label(shown, color.? or_else ui.theme.text, SIZE_SMALL, wrap = .None)
	}
	if more != "" {
		label(more, ui.theme.text_muted, SIZE_SMALL, wrap = .None)
	}
	if shown != name && hovered(clay.ID(v.id, u32(entry) + 1)) {
		tooltip(name, .Regular)
	}
}

// Gives the chosen one back to the tool after the rows were drawn: a click is
// known only then.
list_chosen :: proc(v: ^List_View, selected: ^int) -> bool {
	if v.selected != selected^ && v.selected >= 0 {
		selected^ = v.selected
		return true
	}
	return v.changed
}

// A list of things that have a name of their own.
list_of :: proc(items: []$T, one, many: string) -> List_Of {
	return {count = len(items), version = u64(uintptr(raw_data(items))), data = raw_data(items), name = proc(data: rawptr, i: int) -> string {return ([^]T)(data)[i].name}, one = one, many = many}
}

// How alike the beginnings of all names are, to leave it out in a list:
// "mixamorig:", "SpiderArmature|Spider_".
list_shared_start :: proc(of: ^List_Of) -> int {
	if of.count < 3 {
		return 0
	}
	first := of.name(of.data, 0)
	n := len(first)
	for i in 1 ..< of.count {
		name := of.name(of.data, i)
		k := 0
		for k < min(n, len(name)) && name[k] == first[k] {
			k += 1
		}
		n = k
		if n == 0 {
			return 0
		}
	}
	return domain.shared_name_start(first[:n])
}

@(private = "file")
element_height :: proc(id: clay.ElementId) -> f32 {
	data := clay.GetElementData(id)
	return data.found ? data.boundingBox.height : 0
}

// Ctrl+F goes to the search of the first list a window draws.
@(private = "file")
act_search_for :: proc(id: clay.ElementId) -> bool {
	if !ui.inert && ui.focus != id.id && act(.Search) {
		focus_on(id)
		return true
	}
	return false
}
