package vmdl

import "core:fmt"
import "core:strings"

import "../kv3"

// A model's ragdoll as ModelDoc keeps it: collision shapes on bones
// (PhysicsShapeList), joints between the bodies they make (PhysicsJointList),
// each body's mass (PhysicsBodyMarkupList) and the hitboxes damage is read
// from (HitboxSetList). Read with the model (read fills Model.physics, prefabs
// and folders included, disabled nodes left out as ModelDoc compiles them),
// spliced into a model's own text, or written into a new model that pulls the
// original in as a prefab.

// A bone's name as s&box compiles it from a mesh file: every byte but a
// letter, a digit, "_" and "@" becomes "_" ("mixamorig:Hips" is
// mixamorig_Hips, "upperarm.l" upperarm_l, an "Ä" two). Nodes that name a
// bone must use it, or the compiler drops them.
bone_name :: proc(name: string, allocator := context.allocator) -> string {
	out := strings.clone(name, allocator)
	bytes := transmute([]u8)out
	for c, i in bytes {
		switch c {
		case 'a' ..= 'z', 'A' ..= 'Z', '0' ..= '9', '_', '@':
		case:
			bytes[i] = '_'
		}
	}
	return out
}

Physics_Shape_Class :: enum u8 {
	Capsule,
	Cylinder,
	Sphere,
	Box,
	// A convex hull through points (PhysicsShapeHull's hull_vertices).
	Hull,
}

// A shape on a bone, in the bone's frame and the mesh file's units (before
// the model's ScaleAndMirror). A capsule or cylinder runs from point0 to
// point1; a sphere sits at point0; a box is centred at origin, turned by
// angles (pitch, yaw, roll in degrees) and dimensions across; a hull is the
// convex hull of points.
Physics_Shape :: struct {
	class:      Physics_Shape_Class,
	bone:       string,
	surface:    string,
	tags:       string,
	radius:     f32,
	point0:     [3]f32,
	point1:     [3]f32,
	origin:     [3]f32,
	angles:     [3]f32,
	dimensions: [3]f32,
	points:     [][3]f32,
	// Its node's name ("" for none); only a hull's is written.
	name:       string,
	// The Folder it is written in ("" for none).
	folder:     string,
	// Which of the prefabs in the model's own shape list brings it, counted
	// from 1; 0 for none (own_shapes).
	prefab:     int,
}

Physics_Mesh_Class :: enum u8 {
	// A hull or a triangle mesh of a mesh file (PhysicsHullFile, PhysicsMeshFile).
	Hull_File,
	Mesh_File,
	// The same of what the model draws (PhysicsHullFromRender, PhysicsMeshFromRender).
	Hull_From_Render,
	Mesh_From_Render,
	// A triangle mesh in the model itself (PhysicsShapeMesh).
	Mesh,
}

PHYSICS_MESH_CLASS := [Physics_Mesh_Class]string {
	.Hull_File        = "PhysicsHullFile",
	.Mesh_File        = "PhysicsMeshFile",
	.Hull_From_Render = "PhysicsHullFromRender",
	.Mesh_From_Render = "PhysicsMeshFromRender",
	.Mesh             = "PhysicsShapeMesh",
}

// What of a mesh makes a hull each: all of it, every mesh, or every loose part.
Physics_Mesh_Split :: enum u8 {
	None,
	Mesh,
	Element,
}

// A shape ModelDoc makes of a mesh as it compiles: its size is not in the
// model's text.
Physics_Mesh :: struct {
	class:    Physics_Mesh_Class,
	bone:     string,
	surface:  string,
	tags:     string,
	name:     string,
	// The mesh file, an s&box path ("" for one of the render mesh).
	filename: string,
	split:    Physics_Mesh_Split,
	// As a RenderMeshFile's, and which of the file's mesh nodes it takes.
	scale:              f32,
	rotation:           [3]f32,
	translation:        [3]f32,
	exceptions:         []string,
	exclude_by_default: bool,
	// As a Physics_Shape's.
	prefab:             int,
}

Physics_Joint_Class :: enum u8 {
	// A ball joint: a swing cone around the frame's Z axis and a twist about it.
	Conical,
	// A hinge about the frame's Z axis.
	Revolute,
	// A ball joint with no limits.
	Spherical,
	// A slider along the frame's Z axis.
	Prismatic,
	Weld,
	Other,
}

// A joint between the bodies of two bones. Its frame is in the parent bone's
// frame: anchor_origin and anchor_angles (pitch, yaw, roll in degrees).
Physics_Joint :: struct {
	class:         Physics_Joint_Class,
	parent:        string,
	child:         string,
	origin:        [3]f32,
	angles:        [3]f32,
	collision:     bool,
	friction:      f32,
	swing_limited: bool,
	swing:         f32,
	twist_limited: bool,
	twist_min:     f32,
	twist_max:     f32,
	// A revolute joint's range.
	limited:       bool,
	min_angle:     f32,
	max_angle:     f32,
	// A prismatic joint's range, in inches: the model's scale leaves it alone.
	min_offset:    f32,
	max_offset:    f32,
	// A weld that gives: springs hold the child in its place and its pose,
	// by their frequency (Hz) and damping ratio (1 settles without swinging
	// past). What s&box sways loose bones with.
	soft:              bool,
	linear_frequency:  f32,
	linear_damping:    f32,
	angular_frequency: f32,
	angular_damping:   f32,
	folder:        string,
}

Hitbox_Class :: enum u8 {
	Capsule,
	Sphere,
	Box,
}

HITBOX_CLASS := [Hitbox_Class]string {
	.Capsule = "HitboxCapsule",
	.Sphere  = "HitboxSphere",
	.Box     = "Hitbox",
}

// A hitbox: what a trace with hitboxes reports, with the tags game code reads
// (head, chest, arm left upper, ...). A sphere sits at point0; a box's least
// and greatest corners are point0 and point1.
Hitbox :: struct {
	class:   Hitbox_Class,
	name:    string,
	bone:    string,
	surface: string,
	tags:    string,
	radius:  f32,
	point0:  [3]f32,
	point1:  [3]f32,
	// The HitboxSet it belongs to.
	set:     string,
	// ModelDoc's switch of that name, kept as the model has it.
	translation_only: bool,
}

// A body's mass in kilograms (PhysicsBodyMarkup's mass_override; 0 leaves
// it to the shapes' volume and surface), and how strongly the air slows it (the
// share of its speed it loses a second).
Body_Markup :: struct {
	body: string,
	mass: f32,
	drag: f32,
}

// The most drag a body takes that is not meant to hang in the air. s&box's
// Human and Citizen have none: no body of theirs has a markup, which leaves
// ModelDoc's 0. Drag is against the world, not against what a body lies on: at
// this much it loses 40% of its speed in a second and falls no faster than 20
// metres a second. Above it a thrown body visibly stops in the air.
BODY_DRAG_LIMIT :: 0.5

// A body over that limit, and where its text says so.
Dragged_Body :: struct {
	body:  string,
	drag:  f32,
	// The number in the text: [start, end).
	start: int,
	end:   int,
}

// The bodies over the limit that a parsed model's own text has. Sway's are left
// out: theirs brings a chain to rest.
dragged_bodies :: proc(root: kv3.Value, text: string, allocator := context.allocator) -> []Dragged_Body {
	out := make([dynamic]Dragged_Body, allocator)
	walk :: proc(node: kv3.Value, text: string, out: ^[dynamic]Dragged_Body) {
		if is_disabled(node) || sway_is_folder(node) {
			return
		}
		if kv3.get_string(node, "_class") == "PhysicsBodyMarkup" {
			value, member, _ := member_of(node, "linear_damping")
			drag, _ := kv3.value_number(value)
			if drag > BODY_DRAG_LIMIT {
				if start, end, found := kv3.member_span(text, member); found {
					append(out, Dragged_Body{kv3.get_string(node, "target_body"), f32(drag), start, end})
				}
			}
		}
		for child in kv3.get_array(node, "children") {
			walk(child, text, out)
		}
	}
	walk(kv3.get(root, "rootNode"), text, &out)
	return out[:]
}

Physics :: struct {
	shapes:   []Physics_Shape,
	// Only read, never written.
	meshes:   []Physics_Mesh,
	joints:   []Physics_Joint,
	hitboxes: []Hitbox,
	markups:  []Body_Markup,
}

// How many shapes a model collides with, of every kind.
physics_shape_count :: proc(p: Physics) -> int {
	return len(p.shapes) + len(p.meshes)
}

// The four ModelDoc lists a ragdoll lives in.
Physics_List :: enum u8 {
	Shapes,
	Joints,
	Markups,
	Hitboxes,
}

Physics_Lists :: bit_set[Physics_List]

PHYSICS_LIST_CLASS := [Physics_List]string {
	.Shapes   = "PhysicsShapeList",
	.Joints   = "PhysicsJointList",
	.Markups  = "PhysicsBodyMarkupList",
	.Hitboxes = "HitboxSetList",
}

// ModelDoc compiles nothing of a disabled node.
is_disabled :: proc(node: kv3.Value) -> bool {
	return kv3.get_bool(node, "disabled")
}

// A list's nodes ModelDoc compiles, those in its folders among them.
@(private)
list_nodes :: proc(list: kv3.Value, allocator := context.temp_allocator) -> []kv3.Value {
	out := make([dynamic]kv3.Value, allocator)
	add :: proc(node: kv3.Value, out: ^[dynamic]kv3.Value) {
		for child in kv3.get_array(node, "children") {
			switch {
			case is_disabled(child):
			case kv3.get_string(child, "_class") == "Folder":
				add(child, out)
			case:
				append(out, child)
			}
		}
	}
	add(list, &out)
	return out[:]
}

// The lists a model's own text has at its root (not those its prefabs bring).
own_physics_lists :: proc(text: string) -> (lists: Physics_Lists, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if is_disabled(child) {
			continue
		}
		class := kv3.get_string(child, "_class")
		for name, list in PHYSICS_LIST_CLASS {
			if class == name {
				lists += {list}
			}
		}
	}
	return lists, ""
}

// ---- reading -------------------------------------------------------------------

// The physics and hitboxes under a node, those its prefabs bring left out.
physics_of :: proc(node: kv3.Value, allocator := context.allocator) -> Physics {
	context.allocator = allocator
	r := Reading {
		scale = 1,
	}
	visit(&r, node, 0)
	return reading_physics(r)
}

// The hitboxes in a model's own HitboxSetList, those a prefab inside that list
// brings among them: what splice_physics replaces. A prefab beside the list
// keeps its own.
own_hitboxes :: proc(text: string, loader: Loader, allocator := context.allocator) -> []Hitbox {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return nil
	}
	context.allocator = allocator
	r := Reading {
		loader = loader,
		scale  = 1,
	}
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if kv3.get_string(child, "_class") != PHYSICS_LIST_CLASS[.Hitboxes] || is_disabled(child) {
			continue
		}
		for c in kv3.get_array(child, "children") {
			visit(&r, c, 0)
		}
		break
	}
	return r.physics.hitboxes[:]
}

// The shapes in a model's own PhysicsShapeList, those a prefab inside that list
// brings among them: what splice_physics replaces.
own_shapes :: proc(text: string, loader: Loader, allocator := context.allocator) -> (physics: Physics, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	context.allocator = allocator
	r := Reading {
		loader = loader,
		scale  = 1,
	}
	walk :: proc(r: ^Reading, list: kv3.Value, prefabs: ^int) {
		for c in kv3.get_array(list, "children") {
			switch kv3.get_string(c, "_class") {
			case "Folder":
				if is_disabled(c) {
					continue
				}
				saved := r.physics.folder
				r.physics.folder = kv3.get_string(c, "name")
				walk(r, c, prefabs)
				r.physics.folder = saved
			case "Prefab":
				prefabs^ += 1
				shapes, meshes := len(r.physics.shapes), len(r.physics.meshes)
				visit(r, c, 0)
				for &s in r.physics.shapes[shapes:] {
					s.prefab = prefabs^
				}
				for &m in r.physics.meshes[meshes:] {
					m.prefab = prefabs^
				}
			case:
				visit(r, c, 0)
			}
		}
	}
	for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
		if kv3.get_string(child, "_class") == PHYSICS_LIST_CLASS[.Shapes] && !is_disabled(child) {
			prefabs := 0
			walk(&r, child, &prefabs)
			break
		}
	}
	return {shapes = r.physics.shapes[:], meshes = r.physics.meshes[:]}, ""
}

@(private)
reading_physics :: proc(r: Reading) -> Physics {
	return {shapes = r.physics.shapes[:], meshes = r.physics.meshes[:], joints = r.physics.joints[:], hitboxes = r.physics.hitboxes[:], markups = r.physics.markups[:]}
}

@(private)
Physics_Reading :: struct {
	shapes:   [dynamic]Physics_Shape,
	meshes:   [dynamic]Physics_Mesh,
	joints:   [dynamic]Physics_Joint,
	hitboxes: [dynamic]Hitbox,
	markups:  [dynamic]Body_Markup,
	folder:   string,
	set:      string,
	// In a break piece: its physics is the piece's, not the model's.
	piece:    bool,
}

@(private)
vec3_of :: proc(node: kv3.Value, key: string) -> (v: [3]f32) {
	for item, i in kv3.get_array(node, key) {
		if i < 3 {
			n, _ := kv3.value_number(item)
			v[i] = f32(n)
		}
	}
	return
}

// Reads one physics or hitbox node into r; false when node is none of them.
@(private)
read_physics_node :: proc(r: ^Physics_Reading, node: kv3.Value, class: string) -> bool {
	number :: proc(node: kv3.Value, key: string) -> f32 {
		return f32(kv3.get_number(node, key, 0))
	}
	for name, mesh in PHYSICS_MESH_CLASS {
		if class == name {
			m := Physics_Mesh {
				class       = mesh,
				bone        = kv3.get_string(node, "parent_bone"),
				surface     = kv3.get_string(node, "surface_prop"),
				tags        = kv3.get_string(node, "collision_tags"),
				name        = kv3.get_string(node, "name"),
				filename    = kv3.get_string(node, "filename"),
				scale       = f32(kv3.get_number(node, "import_scale", 1)),
				rotation    = vec3_of(node, "import_rotation"),
				translation = vec3_of(node, "import_translation"),
			}
			switch kv3.get_string(node, "import_mode") {
			case "HullPerMesh":
				m.split = .Mesh
			case "HullPerElement":
				m.split = .Element
			}
			m.exceptions, m.exclude_by_default = import_filter(node)
			append(&r.meshes, m)
			return true
		}
	}
	switch class {
	case "PhysicsShapeCapsule", "PhysicsShapeCylinder", "PhysicsShapeSphere", "PhysicsShapeBox", "PhysicsShapeHull":
		s := Physics_Shape {
			bone    = kv3.get_string(node, "parent_bone"),
			surface = kv3.get_string(node, "surface_prop"),
			tags    = kv3.get_string(node, "collision_tags"),
			name    = kv3.get_string(node, "name"),
			radius  = number(node, "radius"),
			folder  = r.folder,
		}
		switch class {
		case "PhysicsShapeCapsule", "PhysicsShapeCylinder":
			s.class = class == "PhysicsShapeCapsule" ? .Capsule : .Cylinder
			s.point0, s.point1 = vec3_of(node, "point0"), vec3_of(node, "point1")
		case "PhysicsShapeSphere":
			s.class = .Sphere
			s.point0 = vec3_of(node, "center")
		case "PhysicsShapeBox":
			s.class = .Box
			s.origin, s.angles, s.dimensions = vec3_of(node, "origin"), vec3_of(node, "angles"), vec3_of(node, "dimensions")
		case:
			s.class = .Hull
			points := make([dynamic][3]f32, 0, 16)
			for item in kv3.get_array(node, "hull_vertices") {
				p: [3]f32
				row, _ := item.(kv3.Array)
				for c, i in row {
					if i < 3 {
						n, _ := kv3.value_number(c)
						p[i] = f32(n)
					}
				}
				append(&points, p)
			}
			s.points = points[:]
		}
		append(&r.shapes, s)
	case "PhysicsJointConical", "PhysicsJointRevolute", "PhysicsJointSpherical", "PhysicsJointPrismatic", "PhysicsJointWeld", "PhysicsJointFixed":
		joint: Physics_Joint_Class = .Weld
		switch class {
		case "PhysicsJointConical":
			joint = .Conical
		case "PhysicsJointRevolute":
			joint = .Revolute
		case "PhysicsJointSpherical":
			joint = .Spherical
		case "PhysicsJointPrismatic":
			joint = .Prismatic
		}
		j := Physics_Joint {
			class         = joint,
			parent        = kv3.get_string(node, "parent_body"),
			child         = kv3.get_string(node, "child_body"),
			origin        = vec3_of(node, "anchor_origin"),
			angles        = vec3_of(node, "anchor_angles"),
			collision     = kv3.get_bool(node, "collision_enabled"),
			friction      = number(node, "friction"),
			swing_limited = kv3.get_bool(node, "enable_swing_limit"),
			swing         = number(node, "swing_limit"),
			twist_limited = kv3.get_bool(node, "enable_twist_limit"),
			twist_min     = number(node, "min_twist_angle"),
			twist_max     = number(node, "max_twist_angle"),
			limited       = kv3.get_bool(node, "enable_limit"),
			min_angle     = number(node, "min_angle"),
			max_angle     = number(node, "max_angle"),
			min_offset    = number(node, "min_offset"),
			max_offset    = number(node, "max_offset"),
			folder        = r.folder,
		}
		if j.class == .Weld {
			// ModelDoc spells the linear spring's key this way.
			j.linear_frequency, j.linear_damping = number(node, "linear_freqeuncy"), number(node, "linear_damping_ratio")
			j.angular_frequency, j.angular_damping = number(node, "angular_frequency"), number(node, "angular_damping_ratio")
			j.soft = j.angular_frequency > 0 || j.linear_frequency > 0
		}
		append(&r.joints, j)
	case "HitboxCapsule", "HitboxSphere", "Hitbox":
		h := Hitbox {
			name             = kv3.get_string(node, "name"),
			bone             = kv3.get_string(node, "parent_bone"),
			surface          = kv3.get_string(node, "surface_property"),
			tags             = kv3.get_string(node, "tags"),
			set              = r.set,
			translation_only = kv3.get_bool(node, "translation_only"),
		}
		switch class {
		case "HitboxCapsule":
			h.radius, h.point0, h.point1 = number(node, "radius"), vec3_of(node, "point0"), vec3_of(node, "point1")
		case "HitboxSphere":
			h.class = .Sphere
			h.radius, h.point0 = number(node, "radius"), vec3_of(node, "center")
		case:
			h.class = .Box
			h.point0, h.point1 = vec3_of(node, "hitbox_mins"), vec3_of(node, "hitbox_maxs")
		}
		append(&r.hitboxes, h)
	case "PhysicsBodyMarkup":
		append(&r.markups, Body_Markup{body = kv3.get_string(node, "target_body"), mass = number(node, "mass_override"), drag = number(node, "linear_damping")})
	case:
		return false
	}
	return true
}

// ---- writing -------------------------------------------------------------------

// A ragdoll's nodes grouped as ModelDoc's outliner shows them: shapes and
// joints in folders (Body, Arms, Legs, ...) in the order given.
PHYSICS_SURFACE :: "flesh"
PHYSICS_COLLISION_TAGS :: "solid"
HITBOX_SET_NAME :: "Hitboxes"

// text with the lists in `lists` written from physics: each list the root
// already has is replaced where it stands, the others are added at the end of
// the root's children. Every other byte stays. error says what stood in the
// way; nothing is changed then.
splice_physics :: proc(text: string, physics: Physics, lists: Physics_Lists, allocator := context.allocator) -> (result: string, error: string) {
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
	edits := make([dynamic]Edit, context.temp_allocator)
	missing: Physics_Lists
	for list in lists {
		at := -1
		for item, i in list_items {
			if kv3.get_string(item, "_class") == PHYSICS_LIST_CLASS[list] && !is_disabled(item) {
				at = i
				break
			}
		}
		if at < 0 {
			missing += {list}
			continue
		}
		w := Writer {
			b       = strings.builder_make(context.temp_allocator),
			newline = newline,
			indent  = line_indent(text, items[at][0]),
			inline  = true,
		}
		physics_list(&w, physics, list, last_comma = false)
		append(&edits, Edit{items[at][0], items[at][1], strings.to_string(w.b)})
	}
	if missing != {} {
		added := Added_Lists{physics, missing}
		append(&edits, insertion(text, children_start, children_close, items, newline, proc(w: ^Writer, data: rawptr) {
			a := (^Added_Lists)(data)
			for list in a.lists {
				physics_list(w, a.physics, list)
			}
		}, &added))
	}
	return apply(text, edits[:]), ""
}

// Whether a shape's name has one of the words in it, in any case: the user
// wants to keep it.
shape_kept :: proc(name: string, keep: []string) -> bool {
	lower := strings.to_lower(name, context.temp_allocator)
	for word in keep {
		if word != "" && strings.contains(lower, strings.to_lower(word, context.temp_allocator)) {
			return true
		}
	}
	return false
}

// text with the shapes in its PhysicsShapeList replaced by physics', but for
// those whose name has one of keep's words: they stay byte for byte, in the
// folders they are in. A prefab stays whole when a shape in it is kept; loader
// reads it.
splice_shapes :: proc(text: string, physics: Physics, keep: []string, loader: Loader, allocator := context.allocator) -> (result: string, error: string) {
	LOST :: "VMDL: a physics list's children cannot be located"
	Walk :: struct {
		text:   string,
		keep:   []string,
		loader: Loader,
		edits:  [dynamic]Edit,
	}
	prefab_kept :: proc(w: ^Walk, prefab: kv3.Value) -> bool {
		context.allocator = context.temp_allocator
		r := Reading {
			loader = w.loader,
			scale  = 1,
		}
		visit(&r, prefab, 0)
		for s in r.physics.shapes {
			if shape_kept(s.name, w.keep) {
				return true
			}
		}
		for m in r.physics.meshes {
			if shape_kept(m.name, w.keep) {
				return true
			}
		}
		return false
	}
	walk :: proc(w: ^Walk, list: kv3.Value) -> (kept: int, ok: bool) {
		children, member, has := member_of(list, "children")
		if !has {
			return 0, true
		}
		start, _, found := kv3.member_span(w.text, member)
		if !found {
			return 0, false
		}
		spans, _, spans_ok := kv3.item_spans(w.text, start, context.temp_allocator)
		items, _ := children.(kv3.Array)
		if !spans_ok || len(spans) != len(items) {
			return 0, false
		}
		for item, i in items {
			switch kv3.get_string(item, "_class") {
			case "Folder":
				before := len(w.edits)
				inner := walk(w, item) or_return
				if inner > 0 {
					kept += inner
					continue
				}
				// Nothing in it stays: the folder goes whole.
				resize(&w.edits, before)
			case "Prefab":
				if prefab_kept(w, item) {
					kept += 1
					continue
				}
			case:
				if shape_kept(kv3.get_string(item, "name"), w.keep) {
					kept += 1
					continue
				}
			}
			append(&w.edits, removal(w.text, spans[i]))
		}
		return kept, true
	}
	list_of :: proc(text: string) -> (list: kv3.Value, found: bool, error: string) {
		root, parse_error := kv3.parse(text, context.temp_allocator)
		if parse_error != "" {
			return nil, false, parse_error
		}
		for child in kv3.get_array(kv3.get(root, "rootNode"), "children") {
			if kv3.get_string(child, "_class") == PHYSICS_LIST_CLASS[.Shapes] && !is_disabled(child) {
				return child, true, ""
			}
		}
		return nil, false, ""
	}
	w := Walk {
		text   = text,
		keep   = keep,
		loader = loader,
		edits  = make([dynamic]Edit, context.temp_allocator),
	}
	list, found, read_error := list_of(text)
	if read_error != "" {
		return "", read_error
	}
	kept := 0
	if found {
		ok: bool
		if kept, ok = walk(&w, list); !ok {
			return "", LOST
		}
	}
	if kept == 0 {
		return splice_physics(text, physics, {.Shapes}, allocator)
	}
	left := apply(text, w.edits[:], context.temp_allocator)
	if len(physics.shapes) == 0 {
		return strings.clone(left, allocator), ""
	}
	// Found again, as what was taken out moved it.
	if list, _, read_error = list_of(left); read_error != "" {
		return "", read_error
	}
	_, member, _ := member_of(list, "children")
	start, _, start_ok := kv3.member_span(left, member)
	spans, close, spans_ok := kv3.item_spans(left, start, context.temp_allocator)
	if !start_ok || !spans_ok {
		return "", LOST
	}
	physics := physics
	newline := strings.contains(text, "\r\n") ? "\r\n" : "\n"
	edits := [1]Edit{insertion(left, start, close, spans, newline, proc(w: ^Writer, data: rawptr) {
		for s in (^Physics)(data).shapes {
			physics_shape(w, s)
		}
	}, &physics)}
	return apply(left, edits[:], allocator), ""
}

@(private)
Added_Lists :: struct {
	physics: Physics,
	lists:   Physics_Lists,
}

// A new model that pulls `include` (an s&box path, models/x/y.vmdl) in as a
// prefab and adds the lists in `lists`; root holds the included model's root
// settings (graph, archetype), which a prefab does not bring.
Root_Settings :: struct {
	model_archetype:           string,
	primary_associated_entity: string,
	anim_graph_name:           string,
	base_model_name:           string,
}

write_physics_model :: proc(include: string, root: Root_Settings, physics: Physics, lists: Physics_Lists, allocator := context.allocator) -> string {
	w := Writer {
		b       = strings.builder_make(0, 4096 + 600 * (len(physics.shapes) + len(physics.joints) + len(physics.hitboxes)), allocator),
		newline = "\n",
	}
	strings.write_string(&w.b, MODELDOC_HEADER)
	strings.write_string(&w.b, w.newline)
	open_object(&w, "")
	open_object(&w, "rootNode")
	str_member(&w, "_class", "RootNode")
	open_array(&w, "children")
	open_object(&w, "")
	str_member(&w, "_class", "Prefab")
	str_member(&w, "target_file", include)
	close_object(&w, true)
	for list in lists {
		physics_list(&w, physics, list)
	}
	close_array(&w)
	str_member(&w, "model_archetype", root.model_archetype)
	str_member(&w, "primary_associated_entity", root.primary_associated_entity)
	str_member(&w, "anim_graph_name", root.anim_graph_name)
	str_member(&w, "base_model_name", root.base_model_name)
	close_object(&w, false)
	close_object(&w, false)
	return strings.to_string(w.b)
}

// The root settings of a model's own text.
root_settings :: proc(text: string) -> (settings: Root_Settings, error: string) {
	root, parse_error := kv3.parse(text, context.temp_allocator)
	if parse_error != "" {
		return {}, parse_error
	}
	node := kv3.get(root, "rootNode")
	if node == nil {
		return {}, "VMDL: no rootNode"
	}
	return {
			model_archetype = strings.clone(kv3.get_string(node, "model_archetype")),
			primary_associated_entity = strings.clone(kv3.get_string(node, "primary_associated_entity")),
			anim_graph_name = strings.clone(kv3.get_string(node, "anim_graph_name")),
			base_model_name = strings.clone(kv3.get_string(node, "base_model_name")),
		},
		""
}

// One list node; last_comma false leaves the comma after it to the text around.
@(private)
physics_list :: proc(w: ^Writer, p: Physics, list: Physics_List, last_comma := true) {
	open_object(w, "")
	str_member(w, "_class", PHYSICS_LIST_CLASS[list])
	open_array(w, "children")
	switch list {
	case .Shapes:
		folder := ""
		open := false
		for s in p.shapes {
			if s.folder != folder || !open && s.folder != "" {
				if open {
					close_array(w)
					close_object(w, true)
					open = false
				}
				folder = s.folder
				if folder != "" {
					open_folder(w, folder)
					open = true
				}
			}
			physics_shape(w, s)
		}
		if open {
			close_array(w)
			close_object(w, true)
		}
	case .Joints:
		folder := ""
		open := false
		for j in p.joints {
			if j.folder != folder || !open && j.folder != "" {
				if open {
					close_array(w)
					close_object(w, true)
					open = false
				}
				folder = j.folder
				if folder != "" {
					open_folder(w, folder)
					open = true
				}
			}
			physics_joint(w, j)
		}
		if open {
			close_array(w)
			close_object(w, true)
		}
	case .Markups:
		for m in p.markups {
			body_markup(w, m)
		}
	case .Hitboxes:
		set := ""
		open := false
		for h in p.hitboxes {
			name := h.set != "" ? h.set : HITBOX_SET_NAME
			if !open || name != set {
				if open {
					close_array(w)
					close_object(w, true)
				}
				set = name
				open = true
				open_object(w, "")
				str_member(w, "_class", "HitboxSet")
				str_member(w, "name", set)
				open_array(w, "children")
			}
			open_object(w, "")
			str_member(w, "_class", HITBOX_CLASS[h.class])
			str_member(w, "name", h.name)
			str_member(w, "parent_bone", h.bone)
			str_member(w, "surface_property", h.surface != "" ? h.surface : PHYSICS_SURFACE)
			boolean(w, "translation_only", h.translation_only)
			str_member(w, "tags", h.tags)
			switch h.class {
			case .Capsule:
				float_member(w, "radius", h.radius)
				vector_member(w, "point0", h.point0)
				vector_member(w, "point1", h.point1)
			case .Sphere:
				float_member(w, "radius", h.radius)
				vector_member(w, "center", h.point0)
			case .Box:
				vector_member(w, "hitbox_mins", h.point0)
				vector_member(w, "hitbox_maxs", h.point1)
			}
			close_object(w, true)
		}
		if open {
			close_array(w)
			close_object(w, true)
		}
	}
	close_array(w)
	if last_comma {
		close_object(w, true)
		return
	}
	w.depth -= 1
	start_line(w)
	strings.write_byte(&w.b, '}')
}

@(private)
body_markup :: proc(w: ^Writer, m: Body_Markup) {
	open_object(w, "")
	str_member(w, "_class", "PhysicsBodyMarkup")
	str_member(w, "target_body", m.body)
	float_member(w, "mass_override", m.mass)
	float_member(w, "inertia_scale", 1)
	float_member(w, "linear_damping", m.drag)
	float_member(w, "angular_damping", 0)
	boolean(w, "use_mass_center_override", false)
	vector_member(w, "mass_center_override", {})
	close_object(w, true)
}

@(private)
open_folder :: proc(w: ^Writer, name: string, note := "") {
	open_object(w, "")
	str_member(w, "_class", "Folder")
	str_member(w, "name", name)
	if note != "" {
		str_member(w, "note", note)
	}
	open_array(w, "children")
}

@(private)
physics_shape :: proc(w: ^Writer, s: Physics_Shape) {
	open_object(w, "")
	switch s.class {
	case .Capsule:
		str_member(w, "_class", "PhysicsShapeCapsule")
	case .Cylinder:
		str_member(w, "_class", "PhysicsShapeCylinder")
	case .Sphere:
		str_member(w, "_class", "PhysicsShapeSphere")
	case .Box:
		str_member(w, "_class", "PhysicsShapeBox")
	case .Hull:
		str_member(w, "_class", "PhysicsShapeHull")
		str_member(w, "name", s.name)
	}
	str_member(w, "parent_bone", s.bone)
	str_member(w, "surface_prop", s.surface != "" ? s.surface : PHYSICS_SURFACE)
	str_member(w, "collision_tags", s.tags != "" ? s.tags : PHYSICS_COLLISION_TAGS)
	switch s.class {
	case .Capsule, .Cylinder:
		float_member(w, "radius", s.radius)
		vector_member(w, "point0", s.point0)
		vector_member(w, "point1", s.point1)
	case .Sphere:
		float_member(w, "radius", s.radius)
		vector_member(w, "center", s.point0)
	case .Box:
		vector_member(w, "origin", s.origin)
		vector_member(w, "angles", s.angles)
		vector_member(w, "dimensions", s.dimensions)
	case .Hull:
		boolean(w, "recenter_on_parent_bone", false)
		vector_member(w, "offset_origin", {})
		vector_member(w, "offset_angles", {})
		str_member(w, "align_origin_x_type", "None")
		str_member(w, "align_origin_y_type", "None")
		str_member(w, "align_origin_z_type", "None")
		open_array(w, "hull_vertices")
		for p in s.points {
			start_line(w)
			buffers: [3][64]byte
			strings.write_string(&w.b, fmt.tprintf("[ %s, %s, %s ],", physics_number(buffers[0][:], p.x), physics_number(buffers[1][:], p.y), physics_number(buffers[2][:], p.z)))
		}
		close_array(w)
	}
	close_object(w, true)
}

@(private)
physics_joint :: proc(w: ^Writer, j: Physics_Joint) {
	open_object(w, "")
	switch j.class {
	case .Conical:
		str_member(w, "_class", "PhysicsJointConical")
	case .Revolute:
		str_member(w, "_class", "PhysicsJointRevolute")
	case .Spherical:
		str_member(w, "_class", "PhysicsJointSpherical")
	case .Prismatic:
		str_member(w, "_class", "PhysicsJointPrismatic")
	case .Weld, .Other:
		str_member(w, "_class", "PhysicsJointWeld")
	}
	str_member(w, "parent_body", j.parent)
	str_member(w, "child_body", j.child)
	vector_member(w, "anchor_origin", j.origin)
	vector_member(w, "anchor_angles", j.angles)
	boolean(w, "collision_enabled", j.collision)
	if j.class == .Weld && j.soft {
		// The keys of s&box's own soft welds (hair_pigtails). Their strengths
		// are 10, which a ragdoll breaks at the first jerk; 0 never breaks.
		float_member(w, "linear_strength", 0)
		float_member(w, "angular_strength", 0)
		float_member(w, "linear_freqeuncy", j.linear_frequency)
		float_member(w, "linear_damping_ratio", j.linear_damping)
		float_member(w, "max_force", 0.02)
		float_member(w, "angular_frequency", j.angular_frequency)
		float_member(w, "angular_damping_ratio", j.angular_damping)
		float_member(w, "max_torque", 0)
		close_object(w, true)
		return
	}
	float_member(w, "linear_strength", 0)
	float_member(w, "angular_strength", 0)
	float_member(w, "friction", j.friction)
	switch j.class {
	case .Conical:
		boolean(w, "enable_swing_limit", j.swing_limited)
		float_member(w, "swing_limit", j.swing)
		vector_member(w, "swing_offset_angle", {})
		boolean(w, "enable_twist_limit", j.twist_limited)
		float_member(w, "min_twist_angle", j.twist_min)
		float_member(w, "max_twist_angle", j.twist_max)
	case .Revolute:
		boolean(w, "enable_limit", j.limited)
		float_member(w, "min_angle", j.min_angle)
		float_member(w, "max_angle", j.max_angle)
	case .Prismatic:
		boolean(w, "enable_limit", j.limited)
		float_member(w, "min_offset", j.min_offset)
		float_member(w, "max_offset", j.max_offset)
	case .Spherical, .Weld, .Other:
	}
	close_object(w, true)
}

// A float as ModelDoc writes one: always with a point (10.0), at most six
// decimals, no trailing zeros past the first.
physics_number :: proc(buffer: []byte, value: f32) -> string {
	v := f64(value)
	if abs(v) < 5e-7 {
		v = 0
	}
	text := fmt.bprintf(buffer, "%.6f", v)
	end := len(text)
	for end > 0 && text[end - 1] == '0' && end >= 2 && text[end - 2] != '.' {
		end -= 1
	}
	return text[:end]
}

@(private)
float_member :: proc(w: ^Writer, key: string, value: f32) {
	buffer: [64]byte
	raw_member(w, key, physics_number(buffer[:], value))
}

@(private)
vector_member :: proc(w: ^Writer, key: string, v: [3]f32) {
	buffers: [3][64]byte
	raw_member(w, key, fmt.tprintf("[ %s, %s, %s ]", physics_number(buffers[0][:], v.x), physics_number(buffers[1][:], v.y), physics_number(buffers[2][:], v.z)))
}
