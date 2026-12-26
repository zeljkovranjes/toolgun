package main

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:strings"

import sdl "vendor:sdl3"

import "../domain"
import "../domain/motion"
import "../jsondoc"
import clay "../vendor/clay"
import "raster"

// The motion editor's 3D view: the object as it stands in the scene, and a
// figure at every pose in the colour of its block on the timeline. A figure is
// clicked to choose it and dragged over the floor; the arrow lifts it and the
// ring turns it, and its hands, feet and hips are dragged by their dots. A hand
// or foot let go on the object stays on that point. What is dragged moves here
// at once and in the scene right after. A played motion is kept frame by frame,
// so the timeline goes back and forth through it.

Motion_View_Draw :: struct {}

@(private = "file")
Motion_Drag :: enum {
	None,
	Orbit,
	Pan,
	Move,
	Lift,
	Turn,
	Part,
}

// A place on the object's surface.
Motion_Surface :: struct {
	at, normal: [3]f32,
}

// A pose's figure as it is drawn: its skin and joints in its model's space.
Motion_Figure :: struct {
	node:      int,
	joints:    [][3]f32,
	positions: [][3]f32,
	normals:   [][3]f32,
}

Motion_View :: struct {
	camera:       motion.Orbit,
	// Everything was brought into view, and with it the first figures.
	framed:       bool,
	peopled:      bool,
	// Where the object is in the scene, once the editor has said so.
	place:        domain.Transform,
	placed:       bool,
	// The project's MotionBricks cannot say what the view needs.
	outdated:     bool,
	// The revision and the character the figures were asked for, the model whose
	// mesh was, and when the scene was looked at last.
	asked_revision: int,
	who:          string,
	// The character's model was compiled because it was not found: once.
	compiled:     string,
	rig_model:    string,
	scene_at:     u64,
	scene:        motion.Scene,
	scene_arena:  virtual.Arena,
	figures:      motion.Figures,
	shown:        []Motion_Figure,
	figure_arena: virtual.Arena,
	// The character's mesh, and which of the figures' bones each of its is.
	rig_ask:      ^Motion_Ask,
	rig:          Rig_View,
	has_rig:      bool,
	drag:         Motion_Drag,
	// Drags so far: each is one step to undo.
	drags:        int,
	last:         [2]f32,
	press:        [2]f32,
	// Where a drag took hold, and the node as it was then.
	grabbed:      [3]f32,
	from:         [3]f32,
	from_yaw:     f32,
	from_angle:   f32,
	// The part being dragged, where it goes, and the object under the pointer.
	// moved: the drag has asked for a place off the object already.
	part:         motion.Part,
	part_at:      [3]f32,
	surface:      Maybe(Motion_Surface),
	moved:        bool,
	// The object's block or prop is being given another size: the size it had
	// and the middle of its underside, in the scene.
	sizing:       bool,
	size_from:    [3]f32,
	size_foot:    [3]f32,
	// The motion as it was played last, for the revision and character it was
	// made with; its frames as they come in.
	record:       motion.Recording,
	frames:       [dynamic][]domain.Transform,
	record_arena: virtual.Arena,
	record_of:    int,
	making:       bool,
	making_since: u64,
	// Its first frames are yet to be shown.
	arriving:     bool,
	playing:      bool,
	// The bar of what was played is being dragged.
	scrubbing:    bool,
	// The moment of it shown, in seconds from its start.
	seconds:      f32,
	// The view goes along with the played character.
	followed:     bool,
	tick:         u64,
	texture:      ^sdl.Texture,
	target:       raster.Target,
}

INCHES :: f32(39.3700787)

@(private = "file")
RING_RADIUS :: f32(22)
@(private = "file")
LIFT_LENGTH :: f32(16)
@(private = "file")
RING_POINTS_3D :: 48
@(private = "file")
NEAR_PLANE :: f32(2)
// A drag toward the horizon would go on for ever.
@(private = "file")
DRAG_LIMIT :: f32(800)

// The poses' colours, by their place in the order.
@(private = "file", rodata)
POSE_COLORS := [6]clay.Color{{92, 156, 235, 255}, {240, 178, 72, 255}, {112, 194, 116, 255}, {178, 132, 230, 255}, {74, 192, 192, 255}, {232, 122, 142, 255}}

motion_pose_color :: proc(index: int) -> clay.Color {
	return POSE_COLORS[max(index, 0) % len(POSE_COLORS)]
}

motion_view_open :: proc(v: ^Motion_View) {
	_ = virtual.arena_init_growing(&v.scene_arena)
	_ = virtual.arena_init_growing(&v.figure_arena)
	_ = virtual.arena_init_growing(&v.record_arena)
	motion_view_reset(v)
}

motion_view_close :: proc(v: ^Motion_View) {
	virtual.arena_destroy(&v.scene_arena)
	virtual.arena_destroy(&v.figure_arena)
	virtual.arena_destroy(&v.record_arena)
	virtual.arena_destroy(&v.rig.arena)
	motion_keep(&v.who, "")
	motion_keep(&v.compiled, "")
	motion_keep(&v.rig_model, "")
	if v.rig_ask != nil {
		motion_ask_free(v.rig_ask)
	}
	if v.texture != nil {
		sdl.DestroyTexture(v.texture)
	}
	delete(v.target.color, windows[.Motion].ctx.allocator)
	delete(v.target.depth, windows[.Motion].ctx.allocator)
	v^ = {}
}

// Another object: nothing of the last one stays.
motion_view_reset :: proc(v: ^Motion_View) {
	virtual.arena_free_all(&v.scene_arena)
	virtual.arena_free_all(&v.figure_arena)
	motion_record_drop(v)
	v.scene, v.figures, v.shown = {}, {}, nil
	v.place = {rotation = 1, scale = {1, 1, 1}}
	v.camera = {yaw = math.to_radians(f32(40)), pitch = math.to_radians(f32(18)), distance = 160}
	v.framed, v.peopled, v.drag, v.outdated, v.placed, v.sizing = false, false, .None, false, false, false
	v.asked_revision, v.scene_at = -1, 0
}

motion_view_scene_take :: proc(v: ^Motion_View, object: jsondoc.Object) {
	// The answer for a scene that is still the same has no meshes.
	if _, changed := jsondoc.get(object, "meshes"); !changed {
		return
	}
	virtual.arena_free_all(&v.scene_arena)
	v.scene = motion.scene_read(object, virtual.arena_allocator(&v.scene_arena))
}

motion_view_figures_take :: proc(v: ^Motion_View, object: jsondoc.Object) {
	virtual.arena_free_all(&v.figure_arena)
	v.figures = motion.figures_read(object, virtual.arena_allocator(&v.figure_arena))
	motion_view_pose(v)
}

// Forgets the played motion: it is not what the poses say any more.
motion_record_drop :: proc(v: ^Motion_View) {
	virtual.arena_free_all(&v.record_arena)
	v.record, v.frames = {}, nil
	v.making, v.playing = false, false
	v.seconds = 0
}

// Another motion of the same object: the scene stays, its figures do not.
motion_view_motion_drop :: proc(v: ^Motion_View) {
	motion_record_drop(v)
	v.figures.list, v.shown = nil, nil
	v.asked_revision, v.peopled = -1, false
}

motion_record_start :: proc(v: ^Motion_View) {
	motion_record_drop(v)
	v.making, v.record_of = true, app.motion.revision
	v.making_since, v.arriving = sdl.GetTicks(), true
}

// A motion that does not begin: MotionBricks took it on but gives no picture of
// it. The first one loads the model, which takes a while.
motion_record_stuck :: proc(v: ^Motion_View) -> bool {
	return v.making && len(v.frames) == 0 && sdl.GetTicks() - v.making_since > MAKING_MS
}

@(private = "file")
MAKING_MS :: 60_000

MOTION_STUCK :: "MotionBricks did not start the motion. Try again, or restart s&box if it stays this way."

// The next frames of the motion being made. It plays as soon as it begins.
motion_record_take :: proc(v: ^Motion_View, object: jsondoc.Object) {
	allocator := virtual.arena_allocator(&v.record_arena)
	part := motion.recording_read(object, v.record.bones, allocator)
	if v.frames == nil {
		v.frames = make([dynamic][]domain.Transform, allocator)
		v.record.anchor = part.anchor
	}
	append(&v.frames, ..part.frames)
	anchor := v.record.anchor
	v.record = part
	v.record.anchor = anchor
	v.making = !part.done
	if len(v.frames) > 0 && len(v.frames) == len(part.frames) {
		v.playing, v.tick = true, sdl.GetTicks()
	}
}

// How long the played motion is, 0 without one.
motion_record_seconds :: proc(v: ^Motion_View) -> f32 {
	return v.record.fps > 0 ? f32(len(v.frames)) / v.record.fps : 0
}

motion_record_step :: proc(v: ^Motion_View) {
	now := sdl.GetTicks()
	passed := f32(now - v.tick) / 1000
	v.tick = now
	if !v.playing {
		return
	}
	at := &v.seconds
	at^ += passed
	if end := motion_record_seconds(v); at^ >= end {
		at^ = end
		// While it is still being made, more is on its way.
		v.playing = v.making
	}
}

// The character's mesh, read by the worker: the view keeps the answer it is in.
motion_view_rig_take :: proc(v: ^Motion_View, ask: ^Motion_Ask) {
	old := v.rig_ask
	v.rig_ask, v.has_rig = ask, true
	view_build(&v.rig, &ask.rig)
	if old != nil {
		motion_ask_free(old)
	}
	motion_view_pose(v)
}

// Skins the character to every figure once; a drag then only moves the result.
@(private = "file")
motion_view_pose :: proc(v: ^Motion_View) {
	allocator := virtual.arena_allocator(&v.figure_arena)
	v.shown = make([]Motion_Figure, len(v.figures.list), allocator)
	for figure, i in v.figures.list {
		shown := &v.shown[i]
		shown.node = figure.node
		shown.joints = make([][3]f32, len(figure.bones), allocator)
		for bone, k in figure.bones {
			shown.joints[k] = bone.translation
		}
		if v.has_rig {
			shown.positions = make([][3]f32, len(v.rig.positions), allocator)
			shown.normals = make([][3]f32, len(v.rig.normals), allocator)
			motion_view_skin(v, figure.bones, shown.positions, shown.normals)
		}
	}
}

@(private = "file")
motion_view_skin :: proc(v: ^Motion_View, bones: []domain.Transform, positions, normals: [][3]f32) {
	for bone, i in v.rig.source.skeleton.bones {
		at := -1
		for b, k in v.figures.bones {
			if b.name == bone.name {
				at = k
				break
			}
		}
		if at >= 0 && at < len(bones) {
			v.rig.world[i] = motion_matrix(bones[at])
		} else {
			rest := motion_matrix(bone.rest)
			v.rig.world[i] = bone.parent >= 0 ? v.rig.world[bone.parent] * rest : rest
		}
	}
	view_skin(&v.rig)
	copy(positions, v.rig.positions)
	copy(normals, v.rig.normals)
}

@(private = "file")
motion_matrix :: proc(t: domain.Transform) -> matrix[4, 4]f32 {
	return linalg.matrix4_from_trs_f32(t.translation, t.rotation, t.scale)
}

// Where a node is in the scene.
@(private = "file")
motion_node_matrix :: proc(v: ^Motion_View, node: ^motion.Node) -> matrix[4, 4]f32 {
	turn := linalg.quaternion_angle_axis_f32(math.to_radians(node.yaw), {0, 0, 1})
	return motion_matrix(v.place) * linalg.matrix4_from_trs_f32(node.position * INCHES, turn, {1, 1, 1})
}

motion_point :: proc(m: matrix[4, 4]f32, p: [3]f32) -> [3]f32 {
	return (m * [4]f32{p.x, p.y, p.z, 1}).xyz
}

// The figures in the order of the shown sequence, each with its place in it.
motion_view_step :: proc(node: int) -> int {
	s := &app.motion
	for sequence in s.document.sequences {
		if sequence.id == s.sequence {
			for id, i in sequence.steps {
				if id == node {
					return i
				}
			}
		}
	}
	return -1
}

// ---- the camera -----------------------------------------------------------------------------------

motion_camera :: proc(v: ^Motion_View, box: clay.BoundingBox) -> (c: Camera3) {
	c.pos, c.fwd, c.left, c.up = motion.orbit_axes(v.camera)
	c.focal = motion.orbit_focal(box.height)
	c.center = {box.x + box.width / 2, box.y + box.height / 2}
	c.frame = box
	return
}

// All of the object and the figures in view.
motion_view_frame :: proc(v: ^Motion_View, box: clay.BoundingBox) {
	lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for mesh in v.scene.meshes {
		if mesh.own {
			m := motion_matrix(mesh.place)
			for p in mesh.positions {
				at := motion_point(m, p)
				lo, hi = linalg.min(lo, at), linalg.max(hi, at)
			}
		}
	}
	for figure in v.shown {
		if node := motion.node_find(app.motion.document, figure.node); node != nil {
			m := motion_node_matrix(v, node)
			for p in figure.joints {
				at := motion_point(m, p)
				lo, hi = linalg.min(lo, at - 6), linalg.max(hi, at + 6)
			}
		}
	}
	if lo.x > hi.x {
		lo, hi = v.place.translation, v.place.translation
	}
	if len(v.shown) == 0 {
		// Room for a person beside it.
		foot := v.scene.ground.? or_else v.place.translation.z
		lo = linalg.min(lo, [3]f32{v.place.translation.x - 40, v.place.translation.y - 40, foot})
		hi = linalg.max(hi, [3]f32{v.place.translation.x + 40, v.place.translation.y + 40, foot + 72})
	}
	// Where the played character comes from.
	if len(v.frames) > 0 && len(v.frames[0]) > 0 {
		at := motion_point(motion_matrix(v.record.anchor), v.frames[0][0].translation)
		lo, hi = linalg.min(lo, at - {12, 12, 36}), linalg.max(hi, at + {12, 12, 36})
	}
	motion.orbit_frame(&v.camera, lo, hi, {box.width, box.height})
}

// Whether the played character begins in view.
@(private = "file")
motion_start_seen :: proc(v: ^Motion_View, box: clay.BoundingBox) -> bool {
	if len(v.frames) == 0 || len(v.frames[0]) == 0 {
		return true
	}
	c := motion_camera(v, box)
	at := motion_point(motion_matrix(v.record.anchor), v.frames[0][0].translation)
	for corner in ([2][3]f32{at - {0, 0, 30}, at + {0, 0, 30}}) {
		p, _, visible := project3(c, corner)
		if !visible || p.x < box.x + px(30) || p.y < box.y || p.x > box.x + box.width - px(30) || p.y > box.y + box.height {
			return false
		}
	}
	return true
}

// ---- what is under the pointer --------------------------------------------------------------------

@(private = "file")
motion_segment :: proc(p, a, b: [2]f32) -> f32 {
	d := b - a
	l2 := linalg.dot(d, d)
	u := l2 > 0 ? clamp(linalg.dot(p - a, d) / l2, 0, 1) : 0
	return linalg.length(p - (a + d * u))
}

// The nearest figure whose body is under the pointer, and where it was hit.
@(private = "file")
motion_figure_hit :: proc(v: ^Motion_View, c: Camera3, p: [2]f32) -> (node: int, at: [3]f32, hit: bool) {
	nearest := max(f32)
	for figure in v.shown {
		of := motion.node_find(app.motion.document, figure.node)
		if of == nil || motion_view_step(figure.node) < 0 {
			continue
		}
		m := motion_node_matrix(v, of)
		for bone, i in v.figures.bones {
			if bone.parent < 0 || bone.parent >= len(figure.joints) {
				continue
			}
			a := motion_point(m, figure.joints[bone.parent])
			b := motion_point(m, figure.joints[i])
			// Helpers at the feet are no part of the body.
			if linalg.length(b - a) > 30 {
				continue
			}
			from, z, ok_a := project3(c, a)
			to, _, ok_b := project3(c, b)
			if ok_a && ok_b && z < nearest && motion_segment(p, from, to) < max(4 / z * c.focal, px(5)) {
				nearest, node, at, hit = z, figure.node, (a + b) / 2, true
			}
		}
	}
	return
}

// The chosen figure's ring and arrow, from the floor under it.
@(private = "file")
motion_handles :: proc(v: ^Motion_View) -> (center: [3]f32, shown: bool) {
	node := motion.node_find(app.motion.document, app.motion.node)
	if node == nil || app.motion.read_only || motion_view_step(node.id) < 0 || motion_shows_played(v) {
		return
	}
	return motion_point(motion_node_matrix(v, node), {}), true
}

// Where the chosen figure's parts are in the scene.
@(private = "file")
motion_parts :: proc(v: ^Motion_View) -> (at: [motion.Part][3]f32, shown: bool) {
	node := motion.node_find(app.motion.document, app.motion.node)
	if node == nil || app.motion.read_only || motion_view_step(node.id) < 0 || motion_shows_played(v) {
		return
	}
	for figure in v.shown {
		if figure.node == node.id {
			m := motion_node_matrix(v, node)
			for bone, part in v.figures.parts {
				if bone < 0 {
					return {}, false
				}
				at[part] = motion_point(m, figure.joints[bone])
			}
			return at, true
		}
	}
	return
}

@(private = "file")
motion_part_hit :: proc(v: ^Motion_View, c: Camera3, p: [2]f32) -> (part: motion.Part, hit: bool) {
	places, shown := motion_parts(v)
	if !shown {
		return
	}
	nearest := px(11)
	for place, of in places {
		if at, _, visible := project3(c, place); visible {
			if d := linalg.length(p - at); d < nearest {
				nearest, part, hit = d, of, true
			}
		}
	}
	return
}

// The object's surface under the pointer.
motion_surface_hit :: proc(v: ^Motion_View, ray: motion.Ray) -> (surface: Motion_Surface, hit: bool) {
	nearest := max(f32)
	for mesh in v.scene.meshes {
		if !mesh.own {
			continue
		}
		m := motion_matrix(mesh.place)
		for tri in mesh.triangles {
			a, b, d := motion_point(m, mesh.positions[tri[0]]), motion_point(m, mesh.positions[tri[1]]), motion_point(m, mesh.positions[tri[2]])
			if distance, met := motion.ray_triangle(ray, a, b, d); met && distance < nearest {
				n := linalg.normalize0(linalg.cross(b - a, d - a))
				if linalg.dot(n, ray.direction) > 0 {
					n = -n
				}
				nearest, hit = distance, true
				surface = {ray.from + ray.direction * distance, n}
			}
		}
	}
	return
}

// A place in the scene as the object has it, in metres.
@(private = "file")
motion_in_object :: proc(v: ^Motion_View, p: [3]f32) -> [3]f32 {
	return linalg.quaternion128_mul_vector3(conj(v.place.rotation), p - v.place.translation) / INCHES
}

// The part goes on with the pointer: over the object to its surface, else in
// the plane it was in, facing the eye.
@(private = "file")
motion_part_drag :: proc(v: ^Motion_View, c: Camera3, ray: motion.Ray, node: ^motion.Node, pose: ^motion.Pose) {
	v.surface = nil
	if v.part != .Hips {
		if surface, hit := motion_surface_hit(v, ray); hit {
			v.surface, v.part_at = surface, surface.at
			return
		}
	}
	at, met := motion.ray_plane(ray, v.grabbed, c.fwd)
	_, known := node.parts[v.part].?
	if !met || !known || linalg.length(at - v.grabbed) > DRAG_LIMIT {
		return
	}
	v.part_at = at
	for contact in pose.contacts {
		// A part on the object goes from point to point.
		if contact.part == v.part {
			return
		}
	}
	// A recording keeps its motion: a part of it can only be put on the object.
	if _, recorded := motion.recording_of(app.motion.document, node.id); recorded {
		return
	}
	turn := v.place.rotation * linalg.quaternion_angle_axis_f32(math.to_radians(node.yaw), {0, 0, 1})
	step := linalg.quaternion128_mul_vector3(conj(turn), at - v.grabbed) / (INCHES * v.figures.leg_ratio)
	v.moved = true
	motion_edit(fmt.tprintf("Move %s", motion.PART_NAMES[v.part]), {motion_op("set_pose_override", {"nodeId", motion_number(node.id)}, {"effector", motion.PART_KEYS[v.part]}, {"position", motion_vector(v.from + step)})}, fmt.tprintf("view-%d", v.drags))
}

// Let go on the object, the part stays on that point.
@(private = "file")
motion_part_drop :: proc(v: ^Motion_View, node: ^motion.Node, pose: ^motion.Pose) {
	surface, on := v.surface.?
	v.surface = nil
	if !on {
		return
	}
	ops := make([dynamic]jsondoc.Value, context.temp_allocator)
	normal := linalg.quaternion128_mul_vector3(conj(v.place.rotation), surface.normal)
	point := jsondoc.Value(string("$point"))
	has := false
	for contact in pose.contacts {
		if contact.part == v.part {
			point, has = motion_number(contact.point), true
		}
	}
	if !has {
		if v.moved || v.part in pose.moved {
			append(&ops, motion_op("clear_pose_override", {"nodeId", motion_number(node.id)}, {"effector", motion.PART_KEYS[v.part]}))
		}
		root := app.motion.document.nodes[0].id
		append(&ops, motion_op("add_node", {"parentId", motion_number(root)}, {"name", motion.free_name(app.motion.document, "Contact", context.temp_allocator)}, {"ref", point}))
		append(&ops, motion_op("add_component", {"nodeId", point}, {"type", string("contact_point")}))
	}
	append(&ops, motion_op("set_transform", {"nodeId", point}, {"position", motion_vector(motion_in_object(v, surface.at))}, {"yaw", motion_number(0)}, {"space", string("object")}))
	append(&ops, motion_op("set_field", {"nodeId", point}, {"type", string("contact_point")}, {"field", string("normal")}, {"value", motion_vector(normal)}))
	if !has {
		contacts := make([dynamic]motion.Contact, context.temp_allocator)
		append(&contacts, ..pose.contacts)
		hand := v.part == .Left_Hand || v.part == .Right_Hand
		// To the next mark can be all of a recording: it touches and lets go.
		_, recorded := motion.recording_of(app.motion.document, node.id)
		append(&contacts, motion.Contact{part = v.part, hold = recorded ? .At_Pose : .Until_Next, weight = 1, fingers = hand ? .Flat : .Open})
		value := motion.contacts_write(contacts[:], context.temp_allocator)
		// The point is made in the same step, so it has no number yet.
		if list, is_list := value.(jsondoc.Array); is_list {
			last, _ := list[len(list) - 1].(jsondoc.Object)
			jsondoc.set(&last, "point", string("$point"))
			list[len(list) - 1] = last
		}
		append(&ops, motion_op("set_field", {"nodeId", motion_number(node.id)}, {"type", string("target_pose")}, {"field", string("contacts")}, {"value", value}))
	}
	// One step to undo with the drag before it, but after it.
	motion_edit(fmt.tprintf("Place %s", motion.PART_NAMES[v.part]), ops[:], fmt.tprintf("view-%d", v.drags), false)
}

@(private = "file")
motion_handle_hit :: proc(v: ^Motion_View, c: Camera3, p: [2]f32) -> Motion_Drag {
	center, shown := motion_handles(v)
	if !shown {
		return .None
	}
	reach := px(8)
	from, _, ok_a := project3(c, center)
	to, _, ok_b := project3(c, center + {0, 0, LIFT_LENGTH})
	if ok_a && ok_b && motion_segment(p, from + (to - from) * 0.3, to) < reach {
		return .Lift
	}
	last: [2]f32
	seen := false
	for i in 0 ..= RING_POINTS_3D {
		angle := f32(i) / RING_POINTS_3D * math.TAU
		at, _, visible := project3(c, center + [3]f32{math.cos(angle), math.sin(angle), 0} * RING_RADIUS)
		if visible && seen && motion_segment(p, last, at) < reach {
			return .Turn
		}
		last, seen = at, visible
	}
	return .None
}

// ---- dragging -------------------------------------------------------------------------------------

@(private = "file")
motion_view_input :: proc(v: ^Motion_View, c: Camera3, over: bool) {
	s := &app.motion
	pointer := ui.pointer - c.center
	ray := motion.orbit_ray(v.camera, pointer, c.focal)
	if over && ui.wheel.y != 0 {
		v.camera.distance = clamp(v.camera.distance * math.pow(0.87, ui.wheel.y), 12, 2000)
		ui.wheel = {}
	}
	if ui.pressed && over {
		v.last, v.press = ui.pointer, ui.pointer
		v.drag = .LSHIFT in sdl.GetModState() || .RSHIFT in sdl.GetModState() ? .Pan : .Orbit
		held := motion_handle_hit(v, c, ui.pointer)
		id, at, hit := motion_figure_hit(v, c, ui.pointer)
		if motion_shows_played(v) {
			// Only looking around, or a click back to the poses.
		} else if part, on := motion_part_hit(v, c, ui.pointer); on {
			places, _ := motion_parts(v)
			v.drag, v.part, v.moved, v.surface = .Part, part, false, nil
			v.grabbed, v.part_at = places[part], places[part]
		} else if held != .None {
			v.drag = held
			v.grabbed, _ = motion_handles(v)
		} else if hit {
			if s.node != id {
				motion_pick(id)
			}
			v.drag = s.read_only ? .None : .Move
			v.grabbed = at
		}
		if node := motion.node_find(s.document, s.node); node != nil && v.drag >= .Move {
			v.drags += 1
			v.from, v.from_yaw = node.position, node.yaw
			#partial switch v.drag {
			case .Part:
				v.from = node.parts[v.part].? or_else {}
			case .Move:
				if start, met := motion.ray_plane(ray, v.grabbed, {0, 0, 1}); met {
					v.grabbed = start
				} else {
					v.drag = .None
				}
			case .Turn:
				if angle, met := motion.ray_yaw(ray, v.grabbed); met {
					v.from_angle = angle
				} else {
					v.drag = .None
				}
			case .Lift:
				if along, met := motion.ray_along(ray, {v.grabbed, {0, 0, 1}}); met {
					v.from_angle = along
				} else {
					v.drag = .None
				}
			}
		}
	}
	if v.drag == .None {
		return
	}
	if !ui.down {
		if v.drag == .Orbit && linalg.length(ui.pointer - v.press) < px(4) {
			if motion_shows_played(v) {
				motion_show_poses(v)
				if id, _, hit := motion_figure_hit(v, c, ui.pointer); hit {
					motion_pick(id)
				}
			} else if s.node != 0 {
				// A click beside the figures chooses none.
				motion_pick(0)
			}
		}
		if node := motion.node_find(s.document, s.node); v.drag == .Part && node != nil && linalg.length(ui.pointer - v.press) >= px(4) {
			if pose, has := &node.pose.?; has {
				motion_part_drop(v, node, pose)
			}
		}
		v.drag = .None
		return
	}
	move := ui.pointer - v.last
	v.last = ui.pointer
	#partial switch v.drag {
	case .Orbit:
		v.camera.yaw -= move.x * 0.008
		v.camera.pitch = clamp(v.camera.pitch + move.y * 0.008, -motion.ORBIT_PITCH_LIMIT, motion.ORBIT_PITCH_LIMIT)
		return
	case .Pan:
		motion.orbit_pan(&v.camera, move, c.focal)
		return
	}
	node := motion.node_find(s.document, s.node)
	if node == nil || move == {} {
		return
	}
	if v.drag == .Part {
		if pose, has := &node.pose.?; has && linalg.length(ui.pointer - v.press) >= px(4) {
			motion_part_drag(v, c, ray, node, pose)
		}
		return
	}
	label := "Move pose"
	before, before_yaw := node.position, node.yaw
	#partial switch v.drag {
	case .Move:
		at, met := motion.ray_plane(ray, v.grabbed, {0, 0, 1})
		step := at - v.grabbed
		if !met || linalg.length(step) > DRAG_LIMIT {
			return
		}
		node.position = v.from + linalg.quaternion128_mul_vector3(conj(v.place.rotation), step) / INCHES
	case .Lift:
		along, met := motion.ray_along(ray, {v.grabbed, {0, 0, 1}})
		if !met || abs(along - v.from_angle) > DRAG_LIMIT {
			return
		}
		node.position = v.from + {0, 0, (along - v.from_angle) / INCHES}
		label = "Lift pose"
	case .Turn:
		angle, met := motion.ray_yaw(ray, v.grabbed)
		if !met {
			return
		}
		node.yaw = math.remainder(v.from_yaw + angle - v.from_angle, 360)
		label = "Turn pose"
	}
	motion_moved_edit(node, before, before_yaw, label, fmt.tprintf("view-%d", v.drags))
}

// ---- the panel ------------------------------------------------------------------------------------

motion_canvas :: proc() {
	s := &app.motion
	v := &s.view
	t := ui.theme
	id := clay.ID("motion-canvas")
	data := clay.GetElementData(id)
	before := v.playing
	motion_record_step(v)
	if before && !v.playing {
		motion_show_poses(v)
	}
	if data.found && data.boundingBox.width > 1 && data.boundingBox.height > 1 {
		// Everything is framed once it is all there.
		if (!v.framed || !v.peopled && len(v.shown) > 0) && v.placed && v.scene.hash != "" && (len(v.shown) > 0 || len(s.document.nodes) < 2) {
			motion_view_frame(v, data.boundingBox)
			v.framed, v.peopled = true, len(v.shown) > 0
		}
		// Played for the first time, it is seen from its first step.
		if v.arriving && len(v.frames) > 0 {
			v.arriving = false
			if !motion_start_seen(v, data.boundingBox) {
				motion_view_frame(v, data.boundingBox)
			}
		}
		motion_view_input(v, motion_camera(v, data.boundingBox), hovered(id))
		if !ui.text_field && key_pressed(sdl.K_F) {
			motion_view_frame(v, data.boundingBox)
		}
	}
	draw := new(Custom_Draw, context.temp_allocator)
	draw^ = Motion_View_Draw{}
	if clay.UI(clay.ID("motion-viewport"))({layout = {sizing = {grow(), grow()}}, backgroundColor = t.viewport, clip = {horizontal = true, vertical = true}}) {
		if clay.UI(id)({layout = {sizing = {grow(), grow()}}, custom = {customData = draw}}) {
			if clay.UI()({
				layout = {sizing = {fit(), fit()}},
				floating = {attachTo = .Parent, attachment = {element = .LeftTop, parent = .LeftTop}, offset = {px(SPACE_2), px(SPACE_2)}},
			}) {
				motion_who()
			}
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, childGap = pxu(SPACE_3), padding = pad(SPACE_2, SPACE_1)},
				floating = {attachTo = .Parent, attachment = {element = .RightTop, parent = .RightTop}, offset = {-px(SPACE_2), px(SPACE_2)}},
				backgroundColor = t.raised,
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				front := math.to_radians(f32(0))
				if link("motion-look-front", "Front", size = SIZE_SMALL) {
					v.camera.yaw, v.camera.pitch = front, 0.05
				}
				if link("motion-look-side", "Side", size = SIZE_SMALL) {
					v.camera.yaw, v.camera.pitch = front + math.PI / 2, 0.05
				}
				if link("motion-look-top", "Top", size = SIZE_SMALL) {
					v.camera.yaw, v.camera.pitch = front, motion.ORBIT_PITCH_LIMIT
				}
				if link("motion-look-all", "Show all", size = SIZE_SMALL) && data.found {
					motion_view_frame(v, data.boundingBox)
				}
			}
			if clay.UI()({
				layout = {sizing = {fit(), fit()}, padding = pad(SPACE_2, SPACE_1)},
				floating = {attachTo = .Parent, attachment = {element = .LeftBottom, parent = .LeftBottom}, offset = {px(SPACE_2), -px(SPACE_2)}, pointerCaptureMode = .Passthrough},
				backgroundColor = t.raised,
				cornerRadius = clay.CornerRadiusAll(px(CORNER)),
			}) {
				hint := "Drag a figure to move it · drag elsewhere to look around · Shift+drag to slide · wheel to zoom"
				if motion_shows_played(v) {
					hint = "Click to go back to the poses · drag to look around"
				}
				#partial switch v.drag {
				case .Turn:
					hint = "Turning the figure"
				case .Lift:
					hint = "Lifting the figure"
				case .Move:
					hint = "Moving the figure over the floor"
				case .Part:
					name := motion.PART_NAMES[v.part]
					hint = v.surface != nil ? fmt.tprintf("Let go to keep the %s here", strings.to_lower(name, context.temp_allocator)) : fmt.tprintf("Moving the %s", strings.to_lower(name, context.temp_allocator))
				}
				label(v.outdated ? "Update MotionBricks in this project to see the motion here." : hint, t.text_muted, SIZE_SMALL, wrap = .None)
			}
		}
	}
}

// ---- drawing --------------------------------------------------------------------------------------

@(private = "file")
motion_tint :: proc(color: clay.Color) -> [4]f32 {
	return {srgb_to_linear(color.r / 255), srgb_to_linear(color.g / 255), srgb_to_linear(color.b / 255), color.a / 255}
}

// Solid, and seen through: a figure that is not what is looked at.
MOTION_MATERIALS :: [2]raster.Material{{two_sided = true}, {blend = .Blend}}

// Whether the played character shows, not only the poses: a handle would seem
// to be its own then.
motion_shows_played :: proc(v: ^Motion_View) -> bool {
	return len(v.frames) > 0 && (v.playing || v.making || v.seconds > 0)
}

// Back to the poses, to change them.
motion_show_poses :: proc(v: ^Motion_View) {
	v.playing, v.seconds = false, 0
}

// The character of the played motion where the playhead is.
motion_played :: proc(v: ^Motion_View) -> (figure: Motion_Figure, m: matrix[4, 4]f32, shown: bool) {
	if !motion_shows_played(v) {
		return
	}
	at := clamp(int(v.seconds * v.record.fps), 0, len(v.frames) - 1)
	bones := v.frames[at]
	figure.joints = make([][3]f32, len(bones), context.temp_allocator)
	for bone, i in bones {
		figure.joints[i] = bone.translation
	}
	if v.has_rig && len(bones) == len(v.figures.bones) {
		figure.positions = make([][3]f32, len(v.rig.positions), context.temp_allocator)
		figure.normals = make([][3]f32, len(v.rig.normals), context.temp_allocator)
		motion_view_skin(v, bones, figure.positions, figure.normals)
	}
	return figure, motion_matrix(v.record.anchor), true
}

// Everything solid in the view, as triangles on the screen.
motion_batch :: proc(v: ^Motion_View, c: Camera3) -> (b: Batch) {
	b.screen.allocator = context.temp_allocator
	b.uv.allocator = context.temp_allocator
	b.color.allocator = context.temp_allocator
	b.triangles.allocator = context.temp_allocator
	b.material.allocator = context.temp_allocator
	grey := motion_tint(ui.theme.mesh)
	for &mesh in v.scene.meshes {
		tint := mesh.tint * [4]f32{grey.r, grey.g, grey.b, 1}
		if !mesh.own {
			tint.rgb *= 0.55
		}
		tint.a = 1
		motion_draw_mesh(v, &b, c, &mesh, tint)
	}
	played, stand, playing := motion_played(v)
	if playing {
		motion_draw_shadow(v, &b, c, &v.rig, played, stand)
		motion_draw_figure(&b, c, &v.rig, played, stand, {0.8, 0.76, 0.7, 1}, 0)
	}
	for figure in v.shown {
		step := motion_view_step(figure.node)
		node := motion.node_find(app.motion.document, figure.node)
		if step < 0 || node == nil {
			continue
		}
		tint := motion_tint(motion_pose_color(step))
		m := motion_node_matrix(v, node)
		switch {
		case playing:
			tint.a = 0.22
		case app.motion.node != 0 && app.motion.node != figure.node:
			// In front of the chosen one it must not hide its colour.
			tint.a = 0.18
		case:
			motion_draw_shadow(v, &b, c, &v.rig, figure, m)
		}
		motion_draw_figure(&b, c, &v.rig, figure, m, tint, tint.a < 1 ? 1 : 0)
	}
	return
}

motion_view_draw :: proc(box: clay.BoundingBox) {
	s := &app.motion
	v := &s.view
	if box.width <= 1 || box.height <= 1 {
		return
	}
	c := motion_camera(v, box)
	motion_draw_floor(v, c)
	b := motion_batch(v, c)
	materials := MOTION_MATERIALS
	motion_rasterize(v, box, &b, materials[:])
	for figure in v.shown {
		if node := motion.node_find(s.document, figure.node); node != nil && motion_view_step(figure.node) >= 0 {
			if len(figure.positions) == 0 {
				motion_draw_bones(v, c, figure, motion_node_matrix(v, node), to_fcolor(motion_pose_color(motion_view_step(figure.node))))
			}
		}
	}
	motion_draw_handles(v, c)
	motion_draw_marks(v, c)
}

// The figure's shadow straight under it: where it stands, or how high it is.
motion_draw_shadow :: proc(v: ^Motion_View, b: ^Batch, c: Camera3, rig: ^Rig_View, figure: Motion_Figure, m: matrix[4, 4]f32) {
	ground := (v.scene.ground.? or_else v.place.translation.z) + 0.05
	if len(figure.positions) == 0 || c.pos.z <= ground {
		return
	}
	color := motion_tint(ui.theme.viewport)
	color.rgb *= 0.55
	first := i32(len(b.screen))
	for position in figure.positions {
		at := motion_point(m, position)
		screen, _, visible := project3(c, {at.x, at.y, ground})
		// Behind all else: it lies on the ground, and a foot a little in it is
		// not cut.
		append(&b.screen, [3]f32{screen.x - c.frame.x, screen.y - c.frame.y, visible ? 1e-6 : -1})
		append(&b.uv, [2]f32{})
		append(&b.color, color)
	}
	for tri in rig.triangles {
		if b.screen[first + tri[0]].z > 0 && b.screen[first + tri[1]].z > 0 && b.screen[first + tri[2]].z > 0 {
			append(&b.triangles, [3]i32{tri[0] + first, tri[1] + first, tri[2] + first})
			append(&b.material, 0)
		}
	}
}

motion_draw_figure :: proc(b: ^Batch, c: Camera3, rig: ^Rig_View, figure: Motion_Figure, m: matrix[4, 4]f32, tint: [4]f32, material: u16) {
	first := i32(len(b.screen))
	for position, i in figure.positions {
		screen, z, visible := project3(c, motion_point(m, position))
		n := figure.normals[i]
		normal := (m * [4]f32{n.x, n.y, n.z, 0}).xyz
		append(&b.screen, [3]f32{screen.x - c.frame.x, screen.y - c.frame.y, visible ? 1 / z : -1})
		append(&b.uv, [2]f32{})
		append(&b.color, studio_two_sided(normal, c.left, c.up, c.fwd, tint))
	}
	if len(figure.positions) == 0 {
		return
	}
	for tri in rig.triangles {
		if b.screen[first + tri[0]].z < 0 || b.screen[first + tri[1]].z < 0 || b.screen[first + tri[2]].z < 0 {
			continue
		}
		append(&b.triangles, [3]i32{tri[0] + first, tri[1] + first, tri[2] + first})
		append(&b.material, material)
	}
}

// A piece of the scene, flat shaded. A floor reaches behind the eye, so its
// triangles are cut to what the camera sees; the ground itself is left to the
// grid.
@(private = "file")
motion_draw_mesh :: proc(v: ^Motion_View, b: ^Batch, c: Camera3, mesh: ^motion.Scene_Mesh, tint: [4]f32) {
	m := motion_matrix(mesh.place)
	seen := make([][3]f32, len(mesh.positions), context.temp_allocator)
	level := make([]bool, len(mesh.positions), context.temp_allocator)
	ground, has_ground := v.scene.ground.?
	for p, i in mesh.positions {
		at := motion_point(m, p)
		level[i] = has_ground && !mesh.own && abs(at.z - ground) < 0.5
		d := at - c.pos
		seen[i] = {-linalg.dot(d, c.left), linalg.dot(d, c.up), linalg.dot(d, c.fwd)}
	}
	slope := [2]f32{c.frame.width, c.frame.height} / c.focal
	planes := [5][4]f32{{0, 0, 1, -NEAR_PLANE}, {1, 0, slope.x, 0}, {-1, 0, slope.x, 0}, {0, 1, slope.y, 0}, {0, -1, slope.y, 0}}
	for tri in mesh.triangles {
		if level[tri[0]] && level[tri[1]] && level[tri[2]] {
			continue
		}
		polygon, cut: [10][3]f32
		count := 3
		for corner, k in tri {
			polygon[k] = seen[corner]
		}
		n := linalg.normalize0(linalg.cross(polygon[1] - polygon[0], polygon[2] - polygon[0]))
		for plane in planes {
			kept := 0
			for k in 0 ..< count {
				from, to := polygon[k], polygon[(k + 1) % count]
				a := linalg.dot(plane.xyz, from) + plane.w
				z := linalg.dot(plane.xyz, to) + plane.w
				if a >= 0 {
					cut[kept] = from
					kept += 1
				}
				if (a >= 0) != (z >= 0) {
					cut[kept] = from + (to - from) * (a / (a - z))
					kept += 1
				}
			}
			polygon, count = cut, kept
			if count < 3 {
				break
			}
		}
		if count < 3 {
			continue
		}
		facing := [3]f32{n.x, n.y, -n.z}
		color := studio_light(facing.z < 0 ? -facing : facing, tint)
		first := i32(len(b.screen))
		for p in polygon[:count] {
			append(&b.screen, [3]f32{c.center.x - c.frame.x + p.x / p.z * c.focal, c.center.y - c.frame.y - p.y / p.z * c.focal, 1 / p.z})
			append(&b.uv, [2]f32{})
			append(&b.color, color)
		}
		for k in 1 ..< i32(count) - 1 {
			append(&b.triangles, [3]i32{first, first + k, first + k + 1})
			append(&b.material, 0)
		}
	}
}

motion_rasterize :: proc(v: ^Motion_View, box: clay.BoundingBox, b: ^Batch, materials: []raster.Material) {
	width, height := int(math.ceil(box.width)), int(math.ceil(box.height))
	if len(b.triangles) == 0 {
		return
	}
	if v.texture == nil || v.target.width != width || v.target.height != height {
		if v.texture != nil {
			sdl.DestroyTexture(v.texture)
		}
		v.texture = sdl.CreateTexture(ui.renderer, .RGBA32, .STREAMING, i32(width), i32(height))
		if v.texture == nil {
			return
		}
		_ = sdl.SetTextureBlendMode(v.texture, sdl.BLENDMODE_BLEND_PREMULTIPLIED)
		delete(v.target.color, ui.ctx.allocator)
		delete(v.target.depth, ui.ctx.allocator)
		v.target = {width = width, height = height, color = make([]u32, width * height, ui.ctx.allocator), depth = make([]f32, width * height, ui.ctx.allocator)}
	}
	shared_raster_start()
	raster.draw(&raster_pool.pool, v.target, {screen = b.screen[:], uv = b.uv[:], color = b.color[:], triangles = b.triangles[:], material = b.material[:], materials = materials})
	_ = sdl.UpdateTexture(v.texture, nil, raw_data(v.target.color), i32(width * 4))
	destination := sdl.FRect{box.x, box.y, f32(width), f32(height)}
	_ = sdl.RenderTexture(ui.renderer, v.texture, nil, &destination)
}

motion_line :: proc(c: Camera3, a, b: [3]f32, width: f32, color: sdl.FColor) {
	a, b := a, b
	near_a, near_b := linalg.dot(a - c.pos, c.fwd) - NEAR_PLANE, linalg.dot(b - c.pos, c.fwd) - NEAR_PLANE
	if near_a < 0 && near_b < 0 {
		return
	}
	if near_a < 0 {
		a += (b - a) * (near_a / (near_a - near_b))
	} else if near_b < 0 {
		b += (a - b) * (near_b / (near_b - near_a))
	}
	from, _, _ := project3(c, a)
	to, _, _ := project3(c, b)
	stroke(from, to, width, color)
}

// A grid on the ground, half a metre a square.
motion_draw_floor :: proc(v: ^Motion_View, c: Camera3) {
	LINES :: 12
	step := INCHES / 2
	ground := v.scene.ground.? or_else v.place.translation.z
	color := to_fcolor(ui.theme.border)
	middle := [2]f32{math.round(v.place.translation.x / step), math.round(v.place.translation.y / step)} * step
	reach := step * LINES
	for i in -LINES ..= LINES {
		at := f32(i) * step
		motion_line(c, {middle.x + at, middle.y - reach, ground}, {middle.x + at, middle.y + reach, ground}, 1, color)
		motion_line(c, {middle.x - reach, middle.y + at, ground}, {middle.x + reach, middle.y + at, ground}, 1, color)
	}
}

// A figure without its character's mesh.
@(private = "file")
motion_draw_bones :: proc(v: ^Motion_View, c: Camera3, figure: Motion_Figure, m: matrix[4, 4]f32, color: sdl.FColor) {
	for bone, i in v.figures.bones {
		if bone.parent < 0 || bone.parent >= len(figure.joints) || linalg.length(figure.joints[i] - figure.joints[bone.parent]) > 30 {
			continue
		}
		motion_line(c, motion_point(m, figure.joints[bone.parent]), motion_point(m, figure.joints[i]), max(2, px(3)), color)
	}
}

@(private = "file")
motion_draw_handles :: proc(v: ^Motion_View, c: Camera3) {
	center, shown := motion_handles(v)
	if !shown {
		return
	}
	over := v.drag == .None ? motion_handle_hit(v, c, ui.pointer) : v.drag
	thick := max(2, px(2.5))
	ring := to_fcolor(over == .Turn ? ui.theme.text : ui.theme.accent_text)
	last := center + {RING_RADIUS, 0, 0}
	for i in 1 ..= RING_POINTS_3D {
		angle := f32(i) / RING_POINTS_3D * math.TAU
		at := center + [3]f32{math.cos(angle), math.sin(angle), 0} * RING_RADIUS
		motion_line(c, last, at, over == .Turn ? thick * 1.5 : thick, ring)
		last = at
	}
	arrow := to_fcolor(over == .Lift ? ui.theme.text : ui.theme.info)
	top := center + {0, 0, LIFT_LENGTH}
	motion_line(c, center, top, over == .Lift ? thick * 1.5 : thick, arrow)
	if tip, _, visible := project3(c, top); visible {
		disc(tip, thick * 2, arrow)
	}
	places, has_parts := motion_parts(v)
	if !has_parts {
		return
	}
	under, on := motion_part_hit(v, c, ui.pointer)
	for place, part in places {
		at, _, visible := project3(c, v.drag == .Part && v.part == part ? v.part_at : place)
		if !visible {
			continue
		}
		lit := v.drag == .Part ? v.part == part : on && under == part
		disc(at, px(lit ? 7 : 5), to_fcolor(ui.theme.background))
		disc(at, px(lit ? 5.5 : 3.5), to_fcolor(lit ? ui.theme.text : ui.theme.warning))
	}
}

// The points hands and feet are kept on, and where characters can start.
@(private = "file")
motion_draw_marks :: proc(v: ^Motion_View, c: Camera3) {
	for &node in app.motion.document.nodes {
		if box, has := node.box.?; has {
			m := motion_node_matrix(v, &node)
			half := box * INCHES / 2
			color := to_fcolor(ui.theme.success)
			color.a = 0.6
			corners := [4][3]f32{{-half.x, -half.y, -half.z}, {half.x, -half.y, -half.z}, {half.x, half.y, -half.z}, {-half.x, half.y, -half.z}}
			for corner, i in corners {
				motion_line(c, motion_point(m, corner), motion_point(m, corners[(i + 1) % 4]), max(1, px(1.5)), color)
			}
		}
		if node.contact {
			if at, _, visible := project3(c, motion_point(motion_node_matrix(v, &node), {})); visible {
				ring(at, px(6), max(1.5, px(2)), to_fcolor(ui.theme.warning))
			}
		}
	}
	if surface, on := v.surface.?; on && v.drag == .Part {
		motion_line(c, surface.at, surface.at + surface.normal * 5, max(2, px(2.5)), to_fcolor(ui.theme.warning))
	}
}
