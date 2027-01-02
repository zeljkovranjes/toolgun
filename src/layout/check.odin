package layout

import "core:fmt"
import "core:math"
import "core:strings"

import clay "../vendor/clay"

// Reads a layout as it was declared and placed, and tells what is wrong with it:
// things that lie over each other, are cut off, leave their place, stand too
// close or are a pixel out of line. Only what is inside another by its place in
// the tree may lie on it, and only the overlays named (menus, drop-downs,
// tooltips, dialogs) may lie over the rest of the window.
//
//   watch_start(&w); clay.BeginLayout(); …; clay.EndLayout(0); watch_stop()
//   faults := check(&w, window, controls, scale)

Kind :: enum {
	// Two things in one place.
	Over,
	// Part of it is not drawn.
	Cut,
	// Out of what it is in, or out of the window.
	Outside,
	// Less than four pixels from another control.
	Near,
	// Nearly in line with the one above or beside it.
	Edge,
	// Rows that are not the same way apart.
	Gap,
	// A menu or tooltip that covers what it belongs to, or another one.
	Overlay,
}

Fault :: struct {
	kind: Kind,
	text: string,
}

Node :: struct {
	id:       u32,
	parent:   int,
	// The last node inside it.
	last:     int,
	name:     string,
	offset:   u32,
	// A text's own words.
	text:     string,
	is_text:  bool,
	filled:   bool,
	// A picture or a view: what is drawn in it is its own.
	drawn:    bool,
	clip_x:   bool,
	clip_y:   bool,
	floating: bool,
	clipped:  bool,
	z:        i16,
	// What an overlay hangs on, 0 for none.
	opener:   u32,
	// The overlay it is or is in, -1 for the window itself.
	layer:    int,
	control:  bool,
	box:      clay.BoundingBox,
	// What of it can be seen.
	seen:     clay.BoundingBox,
	children: u32,
	floats:   u32,
}

Watch :: struct {
	nodes:    [dynamic]Node,
	// What is drawn, while it is that of the last frame.
	commands: clay.ClayArray(clay.RenderCommand),
	open:     [dynamic]int,
	// The names of what may lie over the rest.
	overlays: []string,
	// The names of bars higher than a row whose marks lie on each other, as on
	// a time line.
	bars:     []string,
	colours:  map[[3]u8]bool,
}

@(private)
now: ^Watch

@(private)
watcher := clay.Watcher {
	open = proc(id: u32, name: string, offset: u32) {
		parent := len(now.open) > 0 ? now.open[len(now.open) - 1] : -1
		append(&now.open, len(now.nodes))
		append(&now.nodes, Node{id = id, parent = parent, name = name, offset = offset, layer = -1})
	},
	configure = proc(config: ^clay.ElementDeclaration) {
		at := now.open[len(now.open) - 1]
		n := &now.nodes[at]
		n.filled = config.backgroundColor.a > 0 || config.border.color.a > 0 && config.border.width != {}
		if config.backgroundColor.a > 0 {
			now.colours[{u8(config.backgroundColor.r), u8(config.backgroundColor.g), u8(config.backgroundColor.b)}] = true
		}
		n.drawn = config.custom.customData != nil || config.image.imageData != nil
		n.clip_x, n.clip_y = config.clip.horizontal, config.clip.vertical
		n.floating = config.floating.attachTo != .None
		n.clipped = !n.floating || config.floating.clipTo == .AttachedParent
		n.z = config.floating.zIndex
		if config.floating.attachTo == .ElementWithId {
			n.opener = config.floating.parentId
		}
		for name in now.overlays {
			if n.floating && n.name == name {
				n.layer = at
			}
		}
	},
	text = proc(text: string, color: clay.Color) {
		parent := now.open[len(now.open) - 1]
		p := &now.nodes[parent]
		id := hash_number(p.children, p.id)
		if !clay.GetElementData({id = id}).found {
			id = hash_number(p.children + p.floats, p.id)
		}
		append(&now.nodes, Node{id = id, parent = parent, last = len(now.nodes), text = text, is_text = true, clipped = true, layer = -1})
		now.nodes[parent].children += 1
		now.colours[{u8(color.r), u8(color.g), u8(color.b)}] = true
	},
	close = proc() {
		at := pop(&now.open)
		n := &now.nodes[at]
		n.last = len(now.nodes) - 1
		if n.parent >= 0 {
			if n.floating {
				now.nodes[n.parent].floats += 1
			} else {
				now.nodes[n.parent].children += 1
			}
		}
	},
}

// The id Clay gives an element that has no name, from its place.
@(private)
hash_number :: proc(offset, seed: u32) -> u32 {
	hash := seed
	hash += offset + 48
	hash += hash << 10
	hash ~= hash >> 6
	hash += hash << 3
	hash ~= hash >> 11
	hash += hash << 15
	return hash + 1
}

watch_start :: proc(w: ^Watch) {
	clear(&w.nodes)
	clear(&w.open)
	clear(&w.colours)
	now = w
	clay.watcher = &watcher
}

watch_stop :: proc(commands: clay.ClayArray(clay.RenderCommand) = {}) {
	clay.watcher = nil
	if now != nil {
		now.commands = commands
	}
	now = nil
}

watch_drop :: proc(w: ^Watch) {
	delete(w.nodes)
	delete(w.open)
	delete(w.colours)
}

@(private)
right :: proc(b: clay.BoundingBox) -> f32 {return b.x + b.width}
@(private)
bottom :: proc(b: clay.BoundingBox) -> f32 {return b.y + b.height}

both_in :: proc(a, b: clay.BoundingBox) -> clay.BoundingBox {
	x, y := max(a.x, b.x), max(a.y, b.y)
	return {x, y, max(min(right(a), right(b)) - x, 0), max(min(bottom(a), bottom(b)) - y, 0)}
}

@(private)
meet :: proc(a, b: clay.BoundingBox, by: f32) -> bool {
	both := both_in(a, b)
	return both.width > by && both.height > by
}

// What a person who reads the report can find in the code.
name_of :: proc(w: ^Watch, i: int) -> string {
	n := &w.nodes[i]
	if n.is_text {
		cut := n.text
		if len(cut) > 48 {
			end := 48
			for end > 0 && cut[end] & 0xC0 == 0x80 {
				end -= 1
			}
			cut = cut[:end]
		}
		return fmt.tprintf("\"%s\"", cut)
	}
	if n.name != "" {
		return n.offset > 0 ? fmt.tprintf("%s/%d", n.name, n.offset) : n.name
	}
	above := n.parent
	for above >= 0 && w.nodes[above].name == "" {
		above = w.nodes[above].parent
	}
	return fmt.tprintf("%s in %s", n.drawn ? "a picture" : "a box", above >= 0 ? w.nodes[above].name : "the window")
}

@(private)
is_line :: proc(n: ^Node, scale: f32) -> bool {
	return !n.is_text && !n.control && min(n.box.width, n.box.height) <= 2 * scale && max(n.box.width, n.box.height) > 24 * scale
}

// Places the nodes: their boxes and what the clips leave of them.
place :: proc(w: ^Watch, window: clay.BoundingBox, controls: map[u32]bool) {
	for &n in w.nodes {
		n.box = clay.GetElementData({id = n.id}).boundingBox
		if n.is_text && n.parent >= 0 && w.nodes[n.parent].floats > 0 {
			// Beside something that floats Clay gives two things one name: then
			// it is where its words are drawn.
			n.box = drawn_at(w, &n)
		}
		n.control = !n.is_text && n.id in controls
		clip := window
		if n.parent >= 0 {
			p := &w.nodes[n.parent]
			if n.layer < 0 {
				n.layer = p.layer
			}
			if n.clipped {
				clip = p.seen
				// What a parent lets out of itself is seen whole.
				if !p.clip_x && !p.clip_y {
					clip = clip_of(w, n.parent, window)
				}
			}
		}
		n.seen = both_in(n.box, clip)
	}
}

// Where the words of a text are drawn, nowhere when they are out of sight.
@(private)
drawn_at :: proc(w: ^Watch, n: ^Node) -> (box: clay.BoundingBox) {
	inside := w.nodes[n.parent].box
	for i in 0 ..< w.commands.length {
		c := clay.RenderCommandArray_Get(&w.commands, i)
		if c.commandType != .Text || rawptr(c.renderData.text.stringContents.baseChars) != rawptr(raw_data(n.text)) || !meet(c.boundingBox, inside, 0) {
			continue
		}
		if box.width == 0 {
			box = c.boundingBox
		} else {
			x, y := min(box.x, c.boundingBox.x), min(box.y, c.boundingBox.y)
			box = {x, y, max(right(box), right(c.boundingBox)) - x, max(bottom(box), bottom(c.boundingBox)) - y}
		}
	}
	return
}

// The room the clips around a node leave.
@(private)
clip_of :: proc(w: ^Watch, from: int, window: clay.BoundingBox) -> clay.BoundingBox {
	for i := from; i >= 0; i = w.nodes[i].parent {
		n := &w.nodes[i]
		if n.clip_x || n.clip_y {
			return n.seen
		}
		if !n.clipped {
			break
		}
	}
	return window
}

@(private)
clipping :: proc(w: ^Watch, i: int) -> int {
	for at := w.nodes[i].parent; at >= 0; at = w.nodes[at].parent {
		if w.nodes[at].clip_x || w.nodes[at].clip_y {
			return at
		}
		if !w.nodes[at].clipped {
			return -1
		}
	}
	return -1
}

// tip is the control the pointer rests on, 0 for none.
check :: proc(w: ^Watch, window: clay.BoundingBox, controls: map[u32]bool, scale: f32 = 1, tip: u32 = 0, allocator := context.temp_allocator) -> []Fault {
	context.allocator = allocator
	place(w, window, controls)
	faults := make([dynamic]Fault)
	say :: proc(faults: ^[dynamic]Fault, kind: Kind, format: string, args: ..any) {
		append(faults, Fault{kind, fmt.aprintf(format, ..args)})
	}
	seen := make([dynamic]int)
	for &n, i in w.nodes {
		if n.seen.width < 1 || n.seen.height < .5 {
			// Scrolled out of sight is no fault; gone in a place that does not scroll is.
			if (n.is_text && n.text != "" || n.control) && n.box.width > 0 && n.box.height > 0 {
				if at := clipping(w, i); at < 0 {
					say(&faults, .Outside, "%s is out of the window", name_of(w, i))
				} else if !scrolls(w, i) && w.nodes[at].seen.width > 0 && w.nodes[at].seen.height > 0 {
					say(&faults, .Cut, "%s is not to be seen in %s", name_of(w, i), name_of(w, at))
				}
			}
			continue
		}
		if n.is_text || n.control || n.drawn || n.filled {
			append(&seen, i)
		}
		if !(n.is_text || n.control || n.drawn || n.floating && n.layer != i) {
			continue
		}
		// Cut off.
		across, along := true, true
		for at := i; at >= 0; at = w.nodes[at].parent {
			p := &w.nodes[at]
			if at != i && (p.clip_x || p.clip_y) {
				if d := max(p.box.x - n.box.x, right(n.box) - right(p.box)); across && d > 1 {
					say(&faults, .Cut, "%s ends %.0f px outside %s", name_of(w, i), d, name_of(w, at))
				}
				across = false
				if d := max(p.box.y - n.box.y, bottom(n.box) - bottom(p.box)); along && !p.clip_y && d > 1 {
					say(&faults, .Cut, "%s ends %.0f px over or under %s", name_of(w, i), d, name_of(w, at))
				}
				along = false
				break
			}
			if !p.clipped {
				break
			}
		}
		if !n.floating && n.parent >= 0 {
			p := &w.nodes[n.parent]
			beside := max(p.box.x - n.box.x, right(n.box) - right(p.box))
			over := max(p.box.y - n.box.y, bottom(n.box) - bottom(p.box))
			switch {
			case p.clip_x || p.clip_y:
			case beside > 1:
				say(&faults, .Outside, "%s leaves %s by %.0f px", name_of(w, i), name_of(w, n.parent), beside)
			case over > 1:
				say(&faults, .Outside, "%s is %.0f px higher or lower than %s", name_of(w, i), over, name_of(w, n.parent))
			}
		}
		if across && max(-n.box.x, right(n.box) - right(window)) > 1 || along && max(-n.box.y, bottom(n.box) - bottom(window)) > 1 {
			say(&faults, .Outside, "%s leaves the window", name_of(w, i))
		}
	}
	four := 4 * scale - .6
	for i, k in seen {
		a := &w.nodes[i]
		for j in seen[k + 1:] {
			b := &w.nodes[j]
			// Inside it by its place in the tree, or in another layer.
			if j <= a.last || a.layer != b.layer {
				continue
			}
			if !a.is_text && !b.is_text && bar_of(w, i, scale) >= 0 && bar_of(w, i, scale) == bar_of(w, j, scale) && !a.control && !b.control {
				continue
			}
			if is_line(a, scale) || is_line(b, scale) {
				// The playhead of a time line passes its words.
				if at := bar_of(w, i, scale); at >= 0 && at == bar_of(w, j, scale) && w.nodes[at].box.height > 25 * scale {
					continue
				}
				line, other := is_line(a, scale) ? a : b, is_line(a, scale) ? b : a
				both := both_in(line.seen, other.seen)
				if !is_line(other, scale) && both.width > .4 && both.height > .4 {
					x, y := line.box.x + line.box.width / 2, line.box.y + line.box.height / 2
					through := line.box.width > line.box.height ? y > other.box.y + 1 && y < bottom(other.box) - 1 && both.width > 1 : x > other.box.x + 1 && x < right(other.box) - 1 && both.height > 1
					if through {
						say(&faults, .Over, "a line goes through %s", name_of(w, line == a ? j : i))
					}
				}
				continue
			}
			// A bar with its knob and marks is one picture.
			if !a.control && !b.control && !a.is_text && !b.is_text && bar_of(w, i, scale) >= 0 && bar_of(w, i, scale) == bar_of(w, j, scale) {
				continue
			}
			if meet(a.seen, b.seen, 1) {
				say(&faults, .Over, "%s lies over %s", name_of(w, j), name_of(w, i))
				continue
			}
			if !a.control || !b.control || a.name != "" && family(a.name) == family(b.name) {
				continue
			}
			beside := both_in({0, a.seen.y, 1, a.seen.height}, {0, b.seen.y, 1, b.seen.height}).height
			under := both_in({a.seen.x, 0, a.seen.width, 1}, {b.seen.x, 0, b.seen.width, 1}).width
			across := max(a.seen.x, b.seen.x) - min(right(a.seen), right(b.seen))
			along := max(a.seen.y, b.seen.y) - min(bottom(a.seen), bottom(b.seen))
			// A list ends where its panel does, and its rows lie on each other.
			whole := a.clip_y || b.clip_y || a.drawn || b.drawn || abs(along) < .6 && abs(a.box.x - b.box.x) < .6 && abs(a.box.width - b.box.width) < .6
			// Half scrolled out of sight it comes as near as it likes to what is above.
			whole ||= clipping(w, i) != clipping(w, j) && (at_clip(w, i, four) || at_clip(w, j, four))
			if !whole && (beside > min(a.seen.height, b.seen.height) * .5 && across < four || under > 1 && along < four) {
				say(&faults, .Near, "%s is %.1f px from %s", name_of(w, j), max(across, along, 0), name_of(w, i))
			}
			if panel_of(w, i) != panel_of(w, j) {
				continue
			}
			if along >= 0 && along < 40 * scale {
				a, b := outer(w, i, scale), outer(w, j, scale)
				if d := abs(a.x - b.x); d > .6 && d < 4 * scale && at_end(w, seen[:], i, true) && at_end(w, seen[:], j, true) {
					say(&faults, .Edge, "%s starts %.1f px beside %s", name_of(w, j), d, name_of(w, i))
				}
				if d := abs(right(a) - right(b)); w.nodes[i].filled && w.nodes[j].filled && d > .6 && d < 4 * scale && abs(a.width - b.width) < 60 * scale && at_end(w, seen[:], i, false) && at_end(w, seen[:], j, false) {
					say(&faults, .Edge, "%s ends %.1f px beside %s", name_of(w, j), d, name_of(w, i))
				}
			}
			if across >= 0 && across < 40 * scale && beside > min(a.seen.height, b.seen.height) * .5 {
				if d := abs(a.box.y + a.box.height / 2 - b.box.y - b.box.height / 2); d > .75 && d < 6 * scale {
					say(&faults, .Edge, "%s is %.1f px higher or lower than %s", name_of(w, j), d, name_of(w, i))
				}
			}
		}
	}
	// Rows of a kind, one under the other.
	for k in 2 ..< len(seen) {
		c := seen[k]
		if !w.nodes[c].control {
			continue
		}
		before := [2]int{-1, -1}
		for at, found := k - 1, 0; at >= 0 && found < 2; at -= 1 {
			n := &w.nodes[seen[at]]
			if n.control && n.box.x == w.nodes[c].box.x && clipping(w, seen[at]) == clipping(w, c) {
				before[found] = seen[at]
				found += 1
			}
		}
		if before[1] < 0 {
			continue
		}
		x, y, z := w.nodes[before[1]].box, w.nodes[before[0]].box, w.nodes[c].box
		if abs(x.x - z.x) > .5 || abs(y.x - z.x) > .5 || abs(x.height - y.height) > .5 || abs(y.height - z.height) > .5 {
			continue
		}
		first, second := y.y - bottom(x), z.y - bottom(y)
		if d := abs(first - second); first >= 0 && second >= 0 && max(first, second) < 20 * scale && d > .75 && d < 4 * scale {
			say(&faults, .Gap, "%s is %.1f px further off than the one before", name_of(w, c), math.abs(d))
		}
	}
	// The overlays themselves.
	for &n, i in w.nodes {
		if n.layer != i {
			continue
		}
		if n.box.x < -1 || n.box.y < -1 || right(n.box) > right(window) + 1 || bottom(n.box) > bottom(window) + 1 {
			say(&faults, .Overlay, "%s leaves the window", name_of(w, i))
		}
		dialog := n.box.width >= window.width - 1 && n.box.height >= window.height - 1
		opener := strings.contains(n.name, "tooltip") ? tip : n.opener
		for &o, j in w.nodes {
			if j > i && o.layer == j && !dialog && !(j <= n.last) && meet(n.box, o.box, 1) && !(o.box.width >= window.width - 1 && o.box.height >= window.height - 1) {
				say(&faults, .Overlay, "%s lies over %s", name_of(w, j), name_of(w, i))
			}
			if opener != 0 && o.id == opener && meet(n.box, o.seen, 1) {
				say(&faults, .Overlay, "%s covers %s, which it belongs to", name_of(w, i), name_of(w, j))
			}
		}
		if tip != 0 && strings.contains(n.name, "tooltip") {
			of := clay.GetElementData({id = tip}).boundingBox
			for j in seen {
				o := &w.nodes[j]
				same := both_in({of.x, 0, of.width, 1}, {o.seen.x, 0, o.seen.width, 1}).width > 1
				if o.control && o.id != tip && o.layer != i && same && meet(n.box, o.seen, 1) && !inside(w, j, tip) {
					say(&faults, .Overlay, "%s covers %s, the next to %s", name_of(w, i), name_of(w, j), name_of(w, index_of(w, tip)))
				}
			}
		}
	}
	return faults[:]
}

// What the rows of one list have in common in their names.
@(private)
family :: proc(name: string) -> string {
	return strings.trim_right(name, "0123456789-")
}

// The bar a box is a part of: the nearest thing with a name, no higher than a row.
@(private)
bar_of :: proc(w: ^Watch, i: int, scale: f32) -> int {
	for at := w.nodes[i].parent; at >= 0; at = w.nodes[at].parent {
		if w.nodes[at].name != "" {
			for name in w.bars {
				if name == w.nodes[at].name {
					return at
				}
			}
			return w.nodes[at].box.height <= 25 * scale ? at : -1
		}
	}
	return -1
}

// Whether a node is at the upper or lower end of a place that scrolls.
@(private)
at_clip :: proc(w: ^Watch, i: int, by: f32) -> bool {
	at := clipping(w, i)
	if at < 0 || !w.nodes[at].clip_y {
		return false
	}
	n, p := w.nodes[i].seen, w.nodes[at].seen
	return n.y - p.y < by || bottom(p) - bottom(n) < by
}

// The panel a node is in: what fills the room behind it, or clips it.
@(private)
panel_of :: proc(w: ^Watch, i: int) -> int {
	for at := w.nodes[i].parent; at >= 0; at = w.nodes[at].parent {
		n := &w.nodes[at]
		if n.clip_x || n.clip_y || n.filled && n.box.height > 3 * w.nodes[i].box.height {
			return at
		}
	}
	return -1
}

// A cell of a few choices is seen as the frame they lie in.
@(private)
outer :: proc(w: ^Watch, i: int, scale: f32) -> clay.BoundingBox {
	box := w.nodes[i].box
	for at := w.nodes[i].parent; at >= 0; at = w.nodes[at].parent {
		n := &w.nodes[at]
		if n.clip_x || n.clip_y || n.box.height - w.nodes[i].box.height > 60 * scale {
			break
		}
		if n.filled {
			return n.box
		}
	}
	return box
}

// Whether a control is the first or the last of its row.
@(private)
at_end :: proc(w: ^Watch, seen: []int, i: int, first: bool) -> bool {
	a := w.nodes[i].box
	for j in seen {
		b := &w.nodes[j]
		if j == i || !(b.control || b.is_text) || b.layer != w.nodes[i].layer || j > i && j <= w.nodes[i].last {
			continue
		}
		if both_in({0, a.y, 1, a.height}, {0, b.box.y, 1, b.box.height}).height > a.height * .5 && panel_of(w, i) == panel_of(w, j) {
			if first && right(b.box) <= a.x || !first && b.box.x >= right(a) {
				return false
			}
		}
	}
	return true
}

// Whether what is out of sight can be brought back by the wheel.
@(private)
scrolls :: proc(w: ^Watch, i: int) -> bool {
	for at := w.nodes[i].parent; at >= 0; at = w.nodes[at].parent {
		n := &w.nodes[at]
		if n.clip_y {
			return true
		}
		if !n.clipped {
			break
		}
	}
	return false
}

@(private)
index_of :: proc(w: ^Watch, id: u32) -> int {
	for n, i in w.nodes {
		if n.id == id {
			return i
		}
	}
	return 0
}

// Whether one of two nodes is in the other.
@(private)
inside :: proc(w: ^Watch, i: int, id: u32) -> bool {
	j := index_of(w, id)
	return j >= i && j <= w.nodes[i].last || i >= j && i <= w.nodes[j].last
}
