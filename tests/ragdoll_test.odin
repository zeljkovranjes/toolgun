package tests

import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/vmdl"
import "../src/presenters"
import "../src/usecases"

// A model with a mesh, an old ragdoll shape and animations around it.
@(private = "file")
RAGDOLL_MODEL :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc30:version{8c2d7a91-9c42-4bf0-883a-5a3b1762d4f1} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "RenderMeshList"
				children = 
				[
					{
						_class = "RenderMeshFile"
						filename = "models/guy/guy.fbx"
						import_scale = 1.0
					},
				]
			},
			{
				_class = "PhysicsShapeList"
				children = 
				[
					{
						_class = "PhysicsShapeSphere"
						parent_bone = "old_bone"
						surface_prop = "default"
						radius = 3.0
						center = [ 0.0, 0.0, 0.0 ]
					},
				]
			},
			{
				_class = "AnimationList"
				children = 
				[
					{
						_class = "AnimFile"
						name = "idle"
						source_filename = "models/guy/idle.fbx"
					},
				]
			},
		]
		model_archetype = ""
		primary_associated_entity = ""
		anim_graph_name = ""
		base_model_name = ""
	}
}
`

@(private = "file")
ragdoll_physics :: proc() -> vmdl.Physics {
	shapes := make([]vmdl.Physics_Shape, 2)
	shapes[0] = {class = .Capsule, bone = "pelvis", radius = 5.5, point0 = {-2, 0, -6.5}, point1 = {-2, 0, 6.5}, folder = "Body"}
	shapes[1] = {class = .Box, bone = "ankle_L", origin = {4, 0, 1}, angles = {0, 10, 0}, dimensions = {12, 4, 5}, folder = "Legs"}
	joints := make([]vmdl.Physics_Joint, 1)
	joints[0] = {class = .Conical, parent = "pelvis", child = "ankle_L", origin = {1, 2, 3}, angles = {0, 90, 0}, friction = 2.5, swing_limited = true, swing = 30, twist_limited = true, twist_min = -18, twist_max = 18, folder = "Legs"}
	markups := make([]vmdl.Body_Markup, 2)
	markups[0] = {body = "pelvis", mass = 15.8}
	markups[1] = {body = "ankle_L", mass = 1.4}
	hitboxes := make([]vmdl.Hitbox, 1)
	hitboxes[0] = {name = "HB_pelvis", bone = "pelvis", tags = "stomach pelvis", radius = 6, point0 = {0, 0, -4}, point1 = {0, 0, 4}}
	return {shapes = shapes, joints = joints, markups = markups, hitboxes = hitboxes}
}

// The bytes before the first and after the last that differ between a and b.
@(private = "file")
common_ends :: proc(a, b: string) -> (prefix, suffix: int) {
	for prefix < len(a) && prefix < len(b) && a[prefix] == b[prefix] {
		prefix += 1
	}
	for suffix < len(a) - prefix && suffix < len(b) - prefix && a[len(a) - 1 - suffix] == b[len(b) - 1 - suffix] {
		suffix += 1
	}
	return
}

@(test)
splicing_a_ragdoll_changes_only_its_lists :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	text := RAGDOLL_MODEL
	physics := ragdoll_physics()

	// Only the shapes: every byte outside the old PhysicsShapeList stays.
	shapes_only, error := vmdl.splice_physics(text, physics, {.Shapes})
	testing.expect_value(t, error, "")
	old_start := strings.index(text, "\t\t\t{\n\t\t\t\t_class = \"PhysicsShapeList\"")
	old_end := strings.index(text, "\t\t\t{\n\t\t\t\t_class = \"AnimationList\"")
	testing.expect(t, old_start > 0 && old_end > old_start)
	prefix, suffix := common_ends(text, shapes_only)
	testing.expectf(t, prefix >= old_start, "a byte before the shape list changed at %d", prefix)
	testing.expectf(t, len(text) - suffix <= old_end, "a byte after the shape list changed at %d", len(text) - suffix)

	// Every list: read back as written, the mesh and animations kept.
	all, all_error := vmdl.splice_physics(text, physics, {.Shapes, .Joints, .Markups, .Hitboxes})
	testing.expect_value(t, all_error, "")
	model, read_error := vmdl.read(all, {})
	testing.expect_value(t, read_error, "")
	p := model.physics
	if !testing.expect_value(t, len(p.shapes), 2) || !testing.expect_value(t, len(p.joints), 1) || !testing.expect_value(t, len(p.markups), 2) || !testing.expect_value(t, len(p.hitboxes), 1) {
		return
	}
	testing.expect_value(t, p.shapes[0].class, vmdl.Physics_Shape_Class.Capsule)
	testing.expect_value(t, p.shapes[0].bone, "pelvis")
	testing.expect_value(t, p.shapes[0].radius, 5.5)
	testing.expect_value(t, p.shapes[0].point0, [3]f32{-2, 0, -6.5})
	testing.expect_value(t, p.shapes[1].class, vmdl.Physics_Shape_Class.Box)
	testing.expect_value(t, p.shapes[1].dimensions, [3]f32{12, 4, 5})
	testing.expect_value(t, p.shapes[1].angles, [3]f32{0, 10, 0})
	j := p.joints[0]
	testing.expect_value(t, j.class, vmdl.Physics_Joint_Class.Conical)
	testing.expect(t, j.parent == "pelvis" && j.child == "ankle_L")
	testing.expect(t, j.swing_limited && j.swing == 30 && j.twist_limited && j.twist_min == -18 && j.twist_max == 18)
	testing.expect_value(t, j.origin, [3]f32{1, 2, 3})
	testing.expect_value(t, p.markups[0].mass, 15.8)
	testing.expect_value(t, p.hitboxes[0].tags, "stomach pelvis")
	testing.expect_value(t, len(model.meshes), 1)
	testing.expect(t, strings.has_prefix(all, text[:old_start]))
	testing.expect(t, strings.contains(all, text[old_end:strings.index(text, "\t\t]\n\t\tmodel_archetype")]))
	testing.expect(t, strings.has_suffix(all, text[strings.index(text, "\t\t]\n\t\tmodel_archetype"):]))

	// Splicing again with the same ragdoll changes nothing.
	again, _ := vmdl.splice_physics(all, physics, {.Shapes, .Joints, .Markups, .Hitboxes})
	testing.expect(t, again == all, "a second splice changed the text")

	// Windows line ends stay Windows line ends.
	crlf, _ := strings.replace_all(text, "\n", "\r\n")
	spliced, crlf_error := vmdl.splice_physics(crlf, physics, {.Shapes, .Joints, .Markups, .Hitboxes})
	testing.expect_value(t, crlf_error, "")
	for c, i in transmute([]u8)spliced {
		if c == '\n' && (i == 0 || spliced[i - 1] != '\r') {
			testing.expectf(t, false, "a bare line feed at byte %d", i)
			break
		}
	}
}

@(test)
qangle_round_trips_and_follows_modeldoc :: proc(t: ^testing.T) {
	// Pitch turns the forward axis down, yaw to the left, roll the side axis up.
	near :: proc(a, b: [3]f32) -> bool {return linalg.length(a - b) < 1e-4}
	testing.expect(t, near(domain.ragdoll_direction(domain.qangle_rotation({30, 0, 0}), {1, 0, 0}), {math.cos(f32(math.PI / 6)), 0, -0.5}))
	testing.expect(t, near(domain.ragdoll_direction(domain.qangle_rotation({0, 90, 0}), {1, 0, 0}), {0, 1, 0}))
	testing.expect(t, near(domain.ragdoll_direction(domain.qangle_rotation({0, 0, 90}), {0, 1, 0}), {0, 0, 1}))
	for angles in ([?][3]f32{{0, 0, 0}, {10, 20, 30}, {-45, 170, -60}, {80, -100, 5}, {-89, 45, 179}}) {
		q := domain.qangle_rotation(angles)
		back := domain.qangle_rotation(domain.qangle(q))
		// The same turn, whatever the quaternion's sign.
		testing.expectf(t, abs(linalg.dot(q, back)) > 1 - 1e-5, "%v came back as %v", angles, domain.qangle(q))
		testing.expectf(t, linalg.length(domain.qangle(q) - angles) < 0.01, "%v read back as %v", angles, domain.qangle(q))
	}
}

// The fit on the stock Human lands near the Human's own ragdoll: its limbs'
// radii, its joint limits and a person's mass.
@(test)
ragdoll_fit_on_the_human_matches_its_own :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine := ""
	for e in usecases.every_engine(s) {
		if os.exists(join(e.path, "addons/citizen/Assets/models/citizen_human/human.vmdl")) {
			engine = e.path
		}
	}
	if engine == "" {
		return
	}
	session, error := usecases.ragdoll_open(s, join(engine, "addons/citizen/Assets/models/citizen_human/human.vmdl"), engine)
	if !testing.expect_value(t, error, "") {
		return
	}
	ragdoll, _, fit_error := usecases.ragdoll_fit(session, {})
	if !testing.expect_value(t, fit_error, "") {
		return
	}
	testing.expect(t, ragdoll.humanoid)
	testing.expect_value(t, len(ragdoll.bodies), 16)
	testing.expect_value(t, len(ragdoll.joints), 15)
	testing.expectf(t, ragdoll.total_mass > 80 && ragdoll.total_mass < 115, "the Human weighs %.1f kg", ragdoll.total_mass)
	LIMBS :: [?]string{"arm_upper_L", "arm_upper_R", "arm_lower_L", "arm_lower_R", "leg_upper_L", "leg_upper_R", "leg_lower_L", "leg_lower_R"}
	found := 0
	for c in domain.ragdoll_compare(ragdoll, session.source.physics, session.node_scale) {
		limb := false
		for name in LIMBS {
			limb ||= c.bone == name
		}
		if !limb {
			continue
		}
		found += 1
		testing.expectf(t, abs(c.ours_radius / c.own_radius - 1) < 0.2, "%s: radius %.2f, the Human's %.2f", c.bone, c.ours_radius, c.own_radius)
		testing.expectf(t, c.ours_limit == c.own_limit || (strings.has_prefix(c.ours_limit, "hinge") && c.bone[4:9] == "lower"), "%s: limits %s, the Human's %s", c.bone, c.ours_limit, c.own_limit)
	}
	testing.expect_value(t, found, len(LIMBS))
}

@(test)
ragdoll_box_edits_preserve_the_original_length_axis :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	r := domain.Ragdoll {
		unit_meters = 1,
		bodies = {{shape = .Box, half = {4, 3, 2}, volume = 192, mass = 16}},
	}
	domain.ragdoll_edit(&r, 0, {radius_scale = 1.5, length_scale = 0.5})
	testing.expect_value(t, r.bodies[0].half, [3]f32{2, 4.5, 3})
	testing.expect_value(t, r.bodies[0].volume, 216)
	testing.expect_value(t, r.total_mass, 18)
}

@(test)
ragdoll_missing_requested_hitboxes_leave_model_untouched :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := temp_folder(t)
	defer os.remove_all(dir)
	path := join(dir, "body.vmdl")
	put_file(t, path, `{rootNode = {children = []}}`)
	session := usecases.Ragdoll_Session{source = {kind = .VMDL, path = path}}
	result, err := usecases.ragdoll_write(adapters.os_services(), session, {}, {lists = {.Hitboxes}}, "")
	testing.expect(t, strings.contains(err, "hitboxes") && !result.written, "the requested list was not fitted")
	testing.expect_value(t, read_text(path), `{rootNode = {children = []}}`)
}

// A Mixamo bone's own ":" stays in the bone an --edit names.
@(test)
ragdoll_edit_keeps_a_colon_in_the_bone :: proc(t: ^testing.T) {
	e, problem := presenters.parse_ragdoll_edit("mixamorig:LeftUpLeg:radius=0.8,mass=7")
	testing.expect_value(t, problem, "")
	testing.expect_value(t, e.bone, "mixamorig:LeftUpLeg")
	testing.expect_value(t, e.edit.radius_scale, 0.8)
	testing.expect_value(t, e.edit.mass, 7)
	_, problem = presenters.parse_ragdoll_edit("mixamorig:LeftUpLeg")
	testing.expect(t, problem != "")
}

// Chains on rigs that broke the ragdoll apart in s&box: the Quaternius horse's
// hooves hang from its root bone beside the trunk (each must hang from its
// lower leg, the trunk the one root), and the Mammoth has bodies on thin
// strips of skin far lighter than the bodies jointed to them.
@(test)
ragdoll_chains_have_one_root_and_near_masses :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	HORSE :: "/tmp/toolgun-fixtures/quaternius/Horse.glb"
	MAMMOTH :: "/tmp/toolgun-fixtures/gears-iceage/Mammoth.glb"
	if !os.exists(HORSE) || !os.exists(MAMMOTH) {
		return
	}
	s := adapters.os_services()
	for path in ([2]string{HORSE, MAMMOTH}) {
		session, error := usecases.ragdoll_open(s, path, "")
		if !testing.expect_value(t, error, "") {
			continue
		}
		ragdoll, _, fit_error := usecases.ragdoll_fit(session, {})
		if !testing.expect_value(t, fit_error, "") {
			continue
		}
		roots := 0
		for b, i in ragdoll.bodies {
			if b.parent < 0 {
				roots += 1
				continue
			}
			p := ragdoll.bodies[b.parent]
			testing.expectf(t, b.parent < i, "%s: %s comes after its child %s", path, p.name, b.name)
			testing.expectf(t, max(b.mass, p.mass) <= min(b.mass, p.mass) * (domain.RAGDOLL_MASS_RATIO + 0.01), "%s: %s weighs %.3f kg, its parent %s %.3f kg", path, b.name, b.mass, p.name, p.mass)
			if path == HORSE && strings.contains(b.name, "Foot") {
				leg, _ := strings.replace(b.name, "Foot", "LowLeg", 1)
				testing.expectf(t, p.name == leg, "%s hangs from %s, not %s", b.name, p.name, leg)
			}
		}
		testing.expect_value(t, roots, 1)
		if path == HORSE {
			testing.expect_value(t, ragdoll.bodies[0].name, "Body")
		}
	}
}
