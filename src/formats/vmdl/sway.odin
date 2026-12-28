package vmdl

import "core:fmt"
import "core:slice"
import "core:strconv"
import "core:strings"

import "../kv3"

// ---- loose bones: bodies and soft joints -----------------------------------------
//
// What s&box sways on its own: a physics body on each loose bone (a tail's,
// a strand of hair's, a skirt strip's), joined to the body before it by a soft
// weld, a spring that returns it to its pose. The engine simulates such bones
// and leaves the others to the animation; s&box's own hair (hair_pigtails) is
// made this way. ModelDoc's older JiggleBoneList and Softbody nodes are not
// compiled any more, and a model holding one does not compile.
//
// The bodies and joints live in a folder of their own inside the model's
// PhysicsShapeList and PhysicsJointList, one folder inside it for each chain
// under its first bone's name, so a ragdoll's nodes beside them stay byte for
// byte as they were and ModelDoc shows the chains as the tool does. What the
// user called a chain is the folder's note: s&box leaves the model's scale
// (ModelModifier_ScaleAndMirror) out of everything in a folder whose name has
// a space, a colon, a bracket or any other character a bone's name may not
// have. Toolgun once wrote such names; those folders are still read, and
// replaced when written. A folder in the PhysicsBodyMarkupList has the air slow
// the bodies.

SWAY_FOLDER :: "Loose_bones"
@(private)
SWAY_FOLDER_OLD :: "Loose bones"

// A bone never leaves the end of the one before it: at 0 the solver holds the
// two together. The 2500 of s&box's own hair (three stiff bones) is a spring too
// stiff for its steps: it feeds a longer or softer chain speed, which then never
// comes to rest and flies apart in a quick turn.
SWAY_LINEAR_FREQUENCY :: 0
SWAY_LINEAR_DAMPING :: 1

// The angular spring of a weld meant to hold: the stiffest s&box's own hair
// uses, settling without a swing.
SWAY_STIFF_FREQUENCY :: 30
SWAY_STIFF_DAMPING :: 1

// One chain's nodes, and its folder's note (what the user called the chain,
// and its colour).
Sway_Group :: struct {
	name:   string,
	preset: string,
	shapes: []Physics_Shape,
	joints: []Physics_Joint,
	// What its bodies weigh and how strongly the air slows them: that brings a
	// loose chain to rest, as springs only slow each bone about the next.
	markups: []Body_Markup,
	// The stiffness asked for, where the springs are weaker than it (0 where
	// they say it themselves).
	stated: f32,
}

Sway :: struct {
	// Bodies of the tool's own on the bones chains hang from, where the model
	// has none there: they follow the animation. Each is welded stiff to the
	// nearest body above it, so a ragdoll carries it along. Legs under flaps
	// and skirts are among them.
	anchors:       []Physics_Shape,
	anchor_joints: []Physics_Joint,
	groups:        []Sway_Group,
	anchor_markups: []Body_Markup,
	// Read from folders whose names have s&box leave the model's scale out.
	unscaled:      bool,
}

sway_is_folder :: proc(node: kv3.Value) -> bool {
	name := kv3.get_string(node, "name")
	return kv3.get_string(node, "_class") == "Folder" && (name == SWAY_FOLDER || name == SWAY_FOLDER_OLD)
}

sway_empty :: proc(sway: Sway) -> bool {
	return len(sway.anchors) == 0 && len(sway.anchor_joints) == 0 && len(sway.groups) == 0 && len(sway.anchor_markups) == 0
}

// The loose-bone nodes a model's own text has (not those its prefabs bring).
read_sway :: proc(text: string, allocator := context.allocator) -> (sway: Sway, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	// What each body weighs and what slows it.
	air := Physics_Reading{markups = make([dynamic]Body_Markup, context.temp_allocator)}
	// A chain's folder in one of the two lists. Its other half is the folder
	// with its bone's name in the other list; one an older Toolgun wrote has
	// the user's name for the chain there, which two chains may share.
	Reading :: struct {
		bone:   string,
		name:   string,
		joints: bool,
		paired: bool,
		r:      Physics_Reading,
	}
	halves := make([dynamic]Reading, context.temp_allocator)
	anchors: Physics_Reading
	anchors.shapes = make([dynamic]Physics_Shape)
	anchors.joints = make([dynamic]Physics_Joint)
	for list in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		class := kv3.get_string(list, "_class")
		if class != PHYSICS_LIST_CLASS[.Shapes] && class != PHYSICS_LIST_CLASS[.Joints] && class != PHYSICS_LIST_CLASS[.Markups] || is_disabled(list) {
			continue
		}
		for folder in kv3.get_array(list, "children") {
			if !sway_is_folder(folder) || is_disabled(folder) {
				continue
			}
			sway.unscaled ||= kv3.get_string(folder, "name") == SWAY_FOLDER_OLD
			for node in kv3.get_array(folder, "children") {
				if is_disabled(node) {
					continue
				}
				if class == PHYSICS_LIST_CLASS[.Markups] {
					read_physics_node(&air, node, kv3.get_string(node, "_class"))
					continue
				}
				if kv3.get_string(node, "_class") != "Folder" {
					read_physics_node(&anchors, node, kv3.get_string(node, "_class"))
					continue
				}
				bone := kv3.get_string(node, "name")
				name := bone
				sway.unscaled ||= name != bone_name(name, context.temp_allocator)
				if note := kv3.get_string(node, "note"); note != "" {
					name = note
				}
				half := Reading {
					bone   = bone,
					name   = name,
					joints = class == PHYSICS_LIST_CLASS[.Joints],
				}
				half.r.shapes = make([dynamic]Physics_Shape)
				half.r.joints = make([dynamic]Physics_Joint)
				for inner in kv3.get_array(node, "children") {
					if !is_disabled(inner) {
						read_physics_node(&half.r, inner, kv3.get_string(inner, "_class"))
					}
				}
				append(&halves, half)
			}
		}
	}
	Group :: struct {
		name: string,
		r:    Physics_Reading,
	}
	groups := make([dynamic]Group, context.temp_allocator)
	for &half in halves {
		if half.paired {
			continue
		}
		half.paired = true
		g := Group{strings.clone(half.name), half.r}
		// The first folder of that name in the other list not taken yet:
		// both lists are written in the chains' order.
		for &other in halves {
			if !other.paired && other.joints != half.joints && other.bone == half.bone {
				other.paired = true
				append(&g.r.shapes, ..other.r.shapes[:])
				append(&g.r.joints, ..other.r.joints[:])
				break
			}
		}
		append(&groups, g)
	}
	own :: proc(shapes: []Physics_Shape, joints: []Physics_Joint) {
		for &s in shapes {
			s.bone, s.surface, s.tags = strings.clone(s.bone), strings.clone(s.surface), strings.clone(s.tags)
		}
		for &j in joints {
			j.parent, j.child = strings.clone(j.parent), strings.clone(j.child)
		}
	}
	own(anchors.shapes[:], anchors.joints[:])
	sway.anchors, sway.anchor_joints = anchors.shapes[:], anchors.joints[:]
	out := make([]Sway_Group, len(groups))
	for &g, i in groups {
		own(g.r.shapes[:], g.r.joints[:])
		// Toolgun's preset is independent of the spring numbers (the
		// user can tune them). Older folders carry just the title.
		name, preset := g.name, ""
		if at := strings.last_index(name, " [sway:"); at >= 0 && strings.has_suffix(name, "]") {
			name, preset = name[:at], name[at + len(" [sway:"):len(name) - 1]
		}
		stated: f32
		if at := strings.index_byte(preset, ' '); at >= 0 {
			stated, _ = strconv.parse_f32(preset[at + 1:])
			preset = preset[:at]
		}
		markups := make([dynamic]Body_Markup, 0, len(g.r.shapes))
		for s in g.r.shapes {
			for &m in air.markups {
				if m.body == s.bone {
					append(&markups, Body_Markup{s.bone, m.mass, m.drag})
					m.body = ""
				}
			}
		}
		out[i] = {name, preset, g.r.shapes[:], g.r.joints[:], markups[:], stated}
	}
	sway.groups = out
	left := make([dynamic]Body_Markup)
	for m in air.markups {
		if m.body != "" {
			append(&left, Body_Markup{strings.clone(m.body), m.mass, m.drag})
		}
	}
	sway.anchor_markups = left[:]
	return sway, ""
}

@(private)
sway_count :: proc(sway: Sway, list: Physics_List) -> (count: int) {
	#partial switch list {
	case .Shapes:
		count = len(sway.anchors)
	case .Joints:
		count = len(sway.anchor_joints)
	case .Markups:
		count = len(sway.anchor_markups)
	}
	for g in sway.groups {
		#partial switch list {
		case .Shapes:
			count += len(g.shapes)
		case .Joints:
			count += len(g.joints)
		case .Markups:
			count += len(g.markups)
		}
	}
	return
}

// text with its loose-bone folders written from sway: a folder a list has is
// replaced where it stands, one it lacks is added at the end of the list, a
// list the root lacks is added at the end of its children, and a folder sway
// has nothing for is taken out. Every other byte stays. error says what stood
// in the way; nothing is changed then.
splice_sway :: proc(text: string, sway: Sway, allocator := context.allocator) -> (result: string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", parse_error
	}
	node, _, found := member_of(root, "rootNode")
	if !found {
		return "", "VMDL: no rootNode"
	}
	children, children_member, has_children := member_of(node, "children")
	if !has_children {
		return "", "VMDL: its root has no children list"
	}
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	children_start, _, span_ok := kv3.member_span(text, children_member)
	if !span_ok {
		return "", "VMDL: its root's children cannot be located"
	}
	items, children_close, items_ok := kv3.item_spans(text, children_start, context.temp_allocator)
	list_items, _ := children.(kv3.Array)
	if !items_ok || len(items) != len(list_items) {
		return "", "VMDL: its root's children cannot be located"
	}
	folders := make([]Sway_Folder, 3, context.temp_allocator)
	edits := make([dynamic]Edit, context.temp_allocator)
	missing := Sway_Missing{sway = sway}
	for list, n in ([3]Physics_List{.Shapes, .Joints, .Markups}) {
		count := sway_count(sway, list)
		folders[n] = {sway, list}
		at := -1
		for item, i in list_items {
			if kv3.get_string(item, "_class") == PHYSICS_LIST_CLASS[list] && !is_disabled(item) {
				at = i
				break
			}
		}
		if at < 0 {
			if count > 0 {
				missing.lists += {list}
			}
			continue
		}
		inner, inner_member, has_inner := member_of(list_items[at], "children")
		inner_start, _, inner_ok := kv3.member_span(text, inner_member)
		if !has_inner || !inner_ok {
			return "", "VMDL: a physics list's children cannot be located"
		}
		inner_spans, inner_close, spans_ok := kv3.item_spans(text, inner_start, context.temp_allocator)
		inner_items, _ := inner.(kv3.Array)
		if !spans_ok || len(inner_spans) != len(inner_items) {
			return "", "VMDL: a physics list's children cannot be located"
		}
		folder := -1
		for item, i in inner_items {
			if !sway_is_folder(item) {
				continue
			}
			// An older Toolgun adds its own folder beside the new one.
			if folder < 0 {
				folder = i
			} else {
				append(&edits, removal(text, inner_spans[i]))
			}
		}
		switch {
		case folder >= 0 && count > 0:
			w := Writer {
				b       = strings.builder_make(context.temp_allocator),
				newline = newline,
				indent  = line_indent(text, inner_spans[folder][0]),
				inline  = true,
			}
			sway_folder(&w, sway, list, false)
			append(&edits, Edit{inner_spans[folder][0], inner_spans[folder][1], strings.to_string(w.b)})
		case folder >= 0:
			append(&edits, removal(text, inner_spans[folder]))
		case count > 0:
			append(&edits, insertion(text, inner_start, inner_close, inner_spans, newline, proc(w: ^Writer, data: rawptr) {
				f := (^Sway_Folder)(data)
				sway_folder(w, f.sway, f.list, true)
			}, &folders[n]))
		}
	}
	if missing.lists != {} {
		append(&edits, insertion(text, children_start, children_close, items, newline, proc(w: ^Writer, data: rawptr) {
			m := (^Sway_Missing)(data)
			for list in m.lists {
				open_object(w, "")
				str_member(w, "_class", PHYSICS_LIST_CLASS[list])
				open_array(w, "children")
				sway_folder(w, m.sway, list, true)
				close_array(w)
				close_object(w, true)
			}
		}, &missing))
	}
	if len(edits) == 0 {
		return strings.clone(text), ""
	}
	return apply(text, edits[:]), ""
}

// text without the bodies that are not Sway's on these bones: their shapes and
// masses, and the joints that hold them. dropped names the bones that had one.
drop_bodies :: proc(text: string, bones: []string, allocator := context.allocator) -> (result: string, dropped: []string, error: string) {
	context.allocator = allocator
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return "", nil, parse_error
	}
	Walk :: struct {
		text:    string,
		bones:   []string,
		edits:   [dynamic]Edit,
		dropped: [dynamic]string,
	}
	walk :: proc(w: ^Walk, list: kv3.Value) -> bool {
		children, member, has := member_of(list, "children")
		if !has {
			return true
		}
		start, _, found := kv3.member_span(w.text, member)
		if !found {
			return false
		}
		spans, _, ok := kv3.item_spans(w.text, start, context.temp_allocator)
		items, _ := children.(kv3.Array)
		if !ok || len(spans) != len(items) {
			return false
		}
		for item, i in items {
			if is_disabled(item) || sway_is_folder(item) {
				continue
			}
			if kv3.get_string(item, "_class") == "Folder" {
				walk(w, item) or_return
				continue
			}
			r := Physics_Reading {
				shapes  = make([dynamic]Physics_Shape, context.temp_allocator),
				meshes  = make([dynamic]Physics_Mesh, context.temp_allocator),
				joints  = make([dynamic]Physics_Joint, context.temp_allocator),
				markups = make([dynamic]Body_Markup, context.temp_allocator),
			}
			read_physics_node(&r, item, kv3.get_string(item, "_class"))
			shape := len(r.shapes) > 0 ? r.shapes[0].bone : len(r.meshes) > 0 ? r.meshes[0].bone : ""
			body := shape != "" ? shape : len(r.joints) > 0 ? r.joints[0].child : len(r.markups) > 0 ? r.markups[0].body : ""
			if body == "" || !slice.contains(w.bones, body) {
				continue
			}
			append(&w.edits, removal(w.text, spans[i]))
			if shape != "" && !slice.contains(w.dropped[:], shape) {
				append(&w.dropped, strings.clone(shape))
			}
		}
		return true
	}
	w := Walk{text, bones, make([dynamic]Edit, context.temp_allocator), make([dynamic]string)}
	for list in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		class := kv3.get_string(list, "_class")
		if class != PHYSICS_LIST_CLASS[.Shapes] && class != PHYSICS_LIST_CLASS[.Joints] && class != PHYSICS_LIST_CLASS[.Markups] || is_disabled(list) {
			continue
		}
		if !walk(&w, list) {
			return "", nil, "VMDL: a physics list's children cannot be located"
		}
	}
	return len(w.edits) > 0 ? apply(text, w.edits[:]) : strings.clone(text), w.dropped[:], ""
}

// The bones Sway's chains have bodies on.
sway_bones :: proc(sway: Sway, allocator := context.allocator) -> []string {
	bones := make([dynamic]string, allocator)
	for g in sway.groups {
		for s in g.shapes {
			append(&bones, s.bone)
		}
	}
	return bones[:]
}

@(private)
Sway_Folder :: struct {
	sway: Sway,
	list: Physics_List,
}

@(private)
Sway_Missing :: struct {
	sway:  Sway,
	lists: Physics_Lists,
}

// An array's item with the comma after it: its whole lines, or only itself
// where something else stands on them.
@(private)
removal :: proc(text: string, span: [2]int) -> Edit {
	start := span[0]
	for start > 0 && (text[start - 1] == ' ' || text[start - 1] == '\t') {
		start -= 1
	}
	alone := start == 0 || text[start - 1] == '\n'
	if !alone {
		// The space before it may be the end of the item before, taken out too.
		start = span[0]
	}
	end := span[1]
	for end < len(text) && (text[end] == ' ' || text[end] == '\t') {
		end += 1
	}
	if end < len(text) && text[end] == ',' {
		end += 1
	}
	for end < len(text) && (text[end] == ' ' || text[end] == '\t' || text[end] == '\r') {
		end += 1
	}
	if alone && end < len(text) && text[end] == '\n' {
		end += 1
	}
	return {start, end, ""}
}

// The folder with a list's loose-bone nodes: the anchors, then a folder for
// each chain. last_comma false leaves the comma after it to the text around
// (it replaces a folder in place).
@(private)
sway_folder :: proc(w: ^Writer, sway: Sway, list: Physics_List, last_comma: bool) {
	open_folder(w, SWAY_FOLDER)
	defer {
		close_array(w)
		if last_comma {
			close_object(w, true)
		} else {
			w.depth -= 1
			start_line(w)
			strings.write_byte(&w.b, '}')
		}
	}
	if list == .Markups {
		for m in sway.anchor_markups {
			body_markup(w, m)
		}
		for g in sway.groups {
			for m in g.markups {
				body_markup(w, m)
			}
		}
		return
	}
	if list == .Shapes {
		for s in sway.anchors {
			physics_shape(w, s)
		}
	} else {
		for j in sway.anchor_joints {
			physics_joint(w, j)
		}
	}
	for g in sway.groups {
		if (list == .Shapes ? len(g.shapes) : len(g.joints)) == 0 {
			continue
		}
		name := g.name
		if g.preset != "" {
			name = g.stated > 0 ? fmt.tprintf("%s [sway:%s %g]", name, g.preset, g.stated) : strings.concatenate({name, " [sway:", g.preset, "]"}, context.temp_allocator)
		}
		open_folder(w, len(g.shapes) > 0 ? g.shapes[0].bone : bone_name(g.name, context.temp_allocator), name)
		if list == .Shapes {
			for s in g.shapes {
				physics_shape(w, s)
			}
		} else {
			for j in g.joints {
				physics_joint(w, j)
			}
		}
		close_array(w)
		close_object(w, true)
	}
}
