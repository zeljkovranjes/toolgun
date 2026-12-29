package tests

import "core:math"
import "core:math/linalg"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/vmdl"
import "../src/presenters"
import "../src/usecases"

// A trunk with a head and two arms held out, in inches, facing X with its left
// at Y: every bone a round bar of skin, the right arm's bone turned about its
// length and pointing in, its skin behind it.
@(private = "file")
two_armed :: proc(path := "") -> (session: usecases.Ragdoll_Session) {
	turn :: proc(degrees: f32, axis: [3]f32) -> quaternion128 {
		return linalg.quaternion_angle_axis_f32(degrees * math.RAD_PER_DEG, axis)
	}
	bones := make([]domain.Bone, 6)
	bones[0] = {name = "pelvis", parent = -1, rest = {translation = {0, 0, 40}, rotation = 1, scale = 1}}
	bones[1] = {name = "head", parent = 0, rest = {translation = {0, 0, 22}, rotation = 1, scale = 1}}
	bones[2] = {name = "arm_L", parent = 0, rest = {translation = {0, 8, 18}, rotation = turn(-90, {1, 0, 0}), scale = 1}}
	bones[3] = {name = "arm_R", parent = 0, rest = {translation = {0, -8, 18}, rotation = turn(-90, {1, 0, 0}) * turn(70, {0, 0, 1}), scale = 1}}
	bones[4] = {name = "leg_L", parent = 0, rest = {translation = {0, 4, 0}, rotation = turn(180, {1, 0, 0}), scale = 1}}
	bones[5] = {name = "leg_R", parent = 0, rest = {translation = {0, -4, 0}, rotation = turn(180, {1, 0, 0}), scale = 1}}
	skeleton := domain.Skeleton{bones = bones, up_axis = .Z, unit_meters = domain.INCH_METERS}
	rig := domain.analyze(skeleton)
	RINGS, SIDES :: 24, 12
	count := len(bones) * RINGS * SIDES
	mesh := domain.Mesh{positions = make([][3]f32, count), joints = make([][4]u16, count), weights = make([][4]f32, count)}
	indices := make([dynamic]u32)
	lengths := [6]f32{20, 8, 20, -20, 36, 36}
	for b in 0 ..< len(bones) {
		first := b * RINGS * SIDES
		for v in 0 ..< RINGS * SIDES {
			ring, side := v / SIDES, v % SIDES
			a := f32(side) * math.TAU / SIDES
			radius: f32 = b == 0 ? 6 : 3
			local := [3]f32{radius * math.cos(a), radius * math.sin(a), lengths[b] * f32(ring) / (RINGS - 1)}
			mesh.positions[first + v] = domain.ragdoll_point(rig.world[b], local)
			mesh.joints[first + v][0], mesh.weights[first + v][0] = u16(b), 1
			if ring + 1 < RINGS {
				next := (side + 1) % SIDES
				append(&indices, u32(first + v), u32(first + ring * SIDES + next), u32(first + v + SIDES))
				append(&indices, u32(first + ring * SIDES + next), u32(first + (ring + 1) * SIDES + next), u32(first + v + SIDES))
			}
		}
	}
	mesh.indices = indices[:]
	meshes := make([]domain.Mesh, 1)
	meshes[0] = mesh
	return {
		source      = {kind = .VMDL, path = path, skeleton = skeleton, meshes = meshes},
		mapping     = domain.mapping_empty(),
		reference   = domain.ragdoll_reference_default(),
		unit_meters = domain.INCH_METERS,
		node_scale  = 1,
		rig         = rig,
		axes        = {rig.forward, rig.left, rig.up},
	}
}

@(private = "file")
hitbox_on :: proc(r: domain.Ragdoll, key: string) -> (h: domain.Ragdoll_Hitbox, ok: bool) {
	for x in r.hitboxes {
		if x.key == key {
			return x, true
		}
	}
	return
}

// A hitbox's ends in the model, the character at rest.
@(private = "file")
hitbox_ends :: proc(s: usecases.Ragdoll_Session, h: domain.Ragdoll_Hitbox) -> (a, b: [3]f32) {
	return domain.ragdoll_point(s.rig.world[h.bone], h.a), domain.ragdoll_point(s.rig.world[h.bone], h.b)
}

// Flesh unless something says otherwise: a hitbox's own choice before its
// body's, that before the whole ragdoll's, and what the model has before flesh.
@(test)
ragdoll_surfaces_go_by_the_nearest_choice :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session := two_armed()
	surface_of :: proc(r: domain.Ragdoll, bone: string) -> string {
		for b in r.bodies {
			if b.name == bone {
				return b.surface
			}
		}
		return "no body"
	}
	r, _, error := usecases.ragdoll_fit(session, {mode = .Chain})
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(r.bodies), 6)
	for b in r.bodies {
		testing.expect_value(t, b.surface, "flesh")
	}
	for h in r.hitboxes {
		testing.expect_value(t, h.surface, "flesh")
	}

	// The arm's mass is set apart from its surface: that stays wood.
	edits := []usecases.Ragdoll_Body_Edit{{"arm_L", {surface = "wood"}}, {"arm_L", {radius_scale = 1}}}
	changes := []usecases.Ragdoll_Hitbox_Change{{hitbox = "HB_head", edit = {surface = "glass"}}}
	r, _, error = usecases.ragdoll_fit(session, {mode = .Chain, surface = "metal"}, edits, changes)
	testing.expect_value(t, error, "")
	head, _ := hitbox_on(r, "HB_head")
	arm, _ := hitbox_on(r, "HB_arm_L")
	other, _ := hitbox_on(r, "HB_arm_R")
	testing.expect_value(t, surface_of(r, "head"), "metal")
	testing.expect_value(t, head.surface, "glass")
	testing.expect_value(t, surface_of(r, "arm_L"), "wood")
	testing.expect_value(t, arm.surface, "wood")
	testing.expect_value(t, other.surface, "metal")
	// It is what the model gets, and weighs nothing.
	plain, _, _ := usecases.ragdoll_fit(session, {mode = .Chain})
	testing.expect_value(t, r.total_mass, plain.total_mass)
	nodes := domain.ragdoll_modeldoc(r, session.source.skeleton, 1)
	text, splice_error := vmdl.splice_physics(`{rootNode = {children = []}}`, nodes, usecases.RAGDOLL_ALL_LISTS)
	testing.expect_value(t, splice_error, "")
	doc, _ := vmdl.read(text, {})
	for shape in doc.physics.shapes {
		testing.expect_value(t, shape.surface, shape.bone == "arm_L" ? "wood" : "metal")
	}

	// Fitted again, the model keeps the surfaces it has.
	session.own_hitboxes, _ = domain.ragdoll_own_hitboxes(doc.physics.hitboxes, session.source.skeleton, 1)
	own_surfaces := make([]usecases.Ragdoll_Surface, len(doc.physics.shapes))
	for shape, i in doc.physics.shapes {
		own_surfaces[i] = {shape.bone, shape.surface}
	}
	session.own_surfaces = own_surfaces
	r, _, _ = usecases.ragdoll_fit(session, {mode = .Chain})
	head, _ = hitbox_on(r, "HB_head")
	testing.expect_value(t, surface_of(r, "arm_L"), "wood")
	testing.expect_value(t, surface_of(r, "leg_R"), "metal")
	testing.expect_value(t, head.surface, "glass")
}

@(test)
ragdoll_hitboxes_change_by_hand :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	session := two_armed()
	near :: proc(a, b: [3]f32) -> bool {return linalg.length(a - b) < 0.01}
	fitted, _, error := usecases.ragdoll_fit(session, {mode = .Chain})
	testing.expect_value(t, error, "")
	before, _ := hitbox_on(fitted, "HB_arm_L")
	testing.expect_value(t, before.twin, "HB_arm_R")
	head, _ := hitbox_on(fitted, "HB_head")
	testing.expect_value(t, head.twin, "")

	// 2.54 cm are one unit: forward X, left Y, up Z, whatever the bone's turn.
	edit := domain.Ragdoll_Hitbox_Edit{radius_scale = 1.5, start = {2.54, 5.08, -2.54}, end = {2.54, 0, 0}, tags = "arm shield"}
	mirrored := domain.ragdoll_mirror_edit(edit, before.twin_turned, {tags = "right"})
	r, _, _ := usecases.ragdoll_fit(session, {mode = .Chain}, nil, {{hitbox = "HB_arm_L", edit = edit}, {hitbox = "HB_arm_R", edit = mirrored}})
	after, _ := hitbox_on(r, "HB_arm_L")
	a0, b0 := hitbox_ends(session, before)
	a1, b1 := hitbox_ends(session, after)
	testing.expectf(t, near(a1 - a0, {1, 2, -1}) && near(b1 - b0, {1, 0, 0}), "the ends moved %v and %v", a1 - a0, b1 - b0)
	testing.expectf(t, abs(after.radius - before.radius * 1.5) < 1e-4, "%v from %v", after.radius, before.radius)
	testing.expect_value(t, after.tags, "arm shield")
	// The other arm is its mirror image, though its bone runs the other way.
	twin, _ := hitbox_on(r, "HB_arm_R")
	testing.expect(t, before.twin_turned, "the right arm's bone points in")
	c, d := hitbox_ends(session, twin)
	testing.expectf(t, linalg.length(c - b1 * {1, -1, 1}) < 0.2 && linalg.length(d - a1 * {1, -1, 1}) < 0.2, "%v %v against %v %v", c, d, a1, b1)
	testing.expect_value(t, twin.tags, "right")

	// One taken out alone does not come back as the other changes.
	testing.expect(t, domain.ragdoll_mirror_edit({radius_scale = 2}, false, {removed = true}).removed)

	// Shorter about its own middle.
	r, _, _ = usecases.ragdoll_fit(session, {mode = .Chain}, nil, {{hitbox = "hb_ARM_l", edit = {length_scale = 0.5}}})
	after, _ = hitbox_on(r, "HB_arm_L")
	testing.expect(t, near((after.a + after.b) / 2, (before.a + before.b) / 2))
	testing.expect(t, abs(linalg.length(after.b - after.a) - linalg.length(before.b - before.a) / 2) < 0.01)

	// Two more on the head, one with a name, and one taken out. The first by
	// the bone's name is the fitted one.
	r, _, error = usecases.ragdoll_fit(session, {mode = .Chain}, nil, {
		{add_on = "head"},
		{add_on = "head", hitbox = "HB_helmet", edit = {surface = "metal", tags = "helmet"}},
		{hitbox = "leg_L", edit = {removed = true}},
	})
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(r.hitboxes), len(fitted.hitboxes) + 1)
	second, found := hitbox_on(r, "HB_head_2")
	testing.expect(t, found && second.tags == head.tags && abs(second.radius - 3) < 0.6, "a capsule around the head's skin")
	helmet, _ := hitbox_on(r, "HB_helmet")
	testing.expect(t, helmet.surface == "metal" && helmet.tags == "helmet" && helmet.name == "HB_helmet")
	_, found = hitbox_on(r, "HB_leg_L")
	testing.expect(t, !found)

	_, _, error = usecases.ragdoll_fit(session, {mode = .Chain}, nil, {{hitbox = "HB_wing", edit = {radius_scale = 2}}})
	testing.expect(t, strings.contains(error, "no hitbox HB_wing") && strings.contains(error, "HB_head"), error)
	_, _, error = usecases.ragdoll_fit(session, {mode = .Chain}, nil, {{add_on = "wing"}})
	testing.expect(t, strings.contains(error, "no bone wing"), error)
	// None wanted: nothing to change, and no error.
	r, _, error = usecases.ragdoll_fit(session, {mode = .Chain, no_hitboxes = true}, nil, {{hitbox = "HB_wing", edit = {radius_scale = 2}}})
	testing.expect(t, error == "" && len(r.hitboxes) == 0)
}

// A model's own hitboxes, a sphere and a box among them, are kept with what
// was changed, and nothing of the others is.
@(test)
ragdoll_keeps_a_models_own_hitboxes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := temp_folder(t)
	defer os.remove_all(dir)
	path := join(dir, "Assets", "models", "guard.vmdl")
	OWN :: `{
	rootNode = {
		children = [
			{
				_class = "HitboxSetList"
				children = [
					{
						_class = "HitboxSet"
						name = "default"
						children = [
							{ _class = "HitboxSphere" name = "skull" parent_bone = "head" surface_property = "metal" translation_only = true tags = "head" radius = 2.5 center = [ 0.0, 0.0, 2.0 ] },
							{ _class = "Hitbox" name = "vest" parent_bone = "pelvis" surface_property = "fabric" translation_only = false tags = "chest" hitbox_mins = [ -3.0, -4.0, 1.0 ] hitbox_maxs = [ 3.0, 4.0, 11.0 ] },
							{ _class = "HitboxCapsule" name = "vest" parent_bone = "arm_L" surface_property = "" translation_only = false tags = "arm left" radius = 1.5 point0 = [ 0.0, 0.0, 1.0 ] point1 = [ 0.0, 0.0, 9.0 ] },
						]
					},
				]
			},
		]
	}
}
`
	put_file(t, path, OWN)
	doc, read_error := vmdl.read(OWN, {})
	testing.expect_value(t, read_error, "")
	session := two_armed(path)
	// The mesh file is in units of half an inch.
	session.node_scale = 2
	session.source.model_scale = 2
	missed: int
	session.own_hitboxes, missed = domain.ragdoll_own_hitboxes(vmdl.own_hitboxes(OWN, {}), session.source.skeleton, 2)
	testing.expect_value(t, missed, 0)

	// Two are named vest: the second goes by vest_2 and keeps its name.
	r, _, error := usecases.ragdoll_fit(session, {mode = .Chain, own_hitboxes = true}, nil, {{hitbox = "vest", edit = {length_scale = 1.2, radius_scale = 0.5, start = {5.08, 0, 0}, end = {5.08, 0, 0}}}, {hitbox = "vest_2", edit = {tags = ""}}, {add_on = "arm_R"}})
	testing.expect_value(t, error, "")
	result, write_error := usecases.ragdoll_write(adapters.os_services(), session, r, {no_backup = true}, "")
	testing.expect(t, write_error == "" && result.written, write_error)
	doc, _ = vmdl.read(read_text(path), {})
	own := doc.physics.hitboxes
	if !testing.expect_value(t, len(own), 4) {
		return
	}
	skull, vest, arm, added := own[0], own[1], own[2], own[3]
	testing.expect(t, skull.class == .Sphere && skull.name == "skull" && skull.surface == "metal" && skull.tags == "head" && skull.translation_only)
	testing.expect_value(t, skull.radius, 2.5)
	testing.expect_value(t, skull.point0, [3]f32{0, 0, 2})
	testing.expect(t, vest.class == .Box && vest.surface == "fabric" && !vest.translation_only)
	// 10 long and 1.2 times that, 6 and 8 wide and half of it, two units
	// (one of the file's) forward.
	testing.expectf(t, linalg.length(vest.point0 - {-0.5, -2, 0}) < 1e-3 && linalg.length(vest.point1 - {2.5, 2, 12}) < 1e-3, "%v %v", vest.point0, vest.point1)
	testing.expect(t, arm.class == .Capsule && arm.name == "vest" && arm.tags == "" && arm.surface == "flesh")
	testing.expect_value(t, arm.point1, [3]f32{0, 0, 9})
	testing.expect(t, added.bone == "arm_R" && added.set == "default", "a new one is in the model's own list")

	// All of them taken out: the model has none left, and its list stays empty.
	r, _, error = usecases.ragdoll_fit(session, {mode = .Chain, own_hitboxes = true}, nil, {{hitbox = "skull", edit = {removed = true}}, {hitbox = "vest", edit = {removed = true}}, {hitbox = "vest_2", edit = {removed = true}}})
	testing.expect_value(t, error, "")
	// Not in a new model that pulls this one in: it would bring them all.
	put_file(t, path, OWN)
	_, write_error = usecases.ragdoll_write(adapters.os_services(), session, r, {to = join(dir, "Assets", "models", "new.vmdl")}, "")
	testing.expect(t, strings.contains(write_error, "HitboxSetList"), write_error)
	_, write_error = usecases.ragdoll_write(adapters.os_services(), session, r, {no_backup = true}, "")
	testing.expect_value(t, write_error, "")
	doc, _ = vmdl.read(read_text(path), {})
	testing.expect_value(t, len(doc.physics.hitboxes), 0)
	testing.expect_value(t, len(doc.physics.shapes), 6)
	put_file(t, path, `{rootNode = {children = []}}`)
	_, write_error = usecases.ragdoll_write(adapters.os_services(), session, r, {lists = {.Hitboxes}}, "")
	testing.expect(t, strings.contains(write_error, "nothing to write"), write_error)

	// Without any of its own there is nothing to keep.
	session.own_hitboxes = nil
	_, _, error = usecases.ragdoll_fit(session, {mode = .Chain, own_hitboxes = true})
	testing.expect(t, strings.contains(error, "no hitboxes of its own"), error)
}

// A prefab in the model's own list brings hitboxes the list's writing
// replaces; one beside it keeps its own, which are not the model's to change.
@(test)
own_hitboxes_are_those_in_the_models_list :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	prefab :: proc(data: rawptr, path: string) -> (text: string, ok: bool) {
		inside :: `{ rootNode = { children = [ { _class = "HitboxSet" name = "default" children = [ { _class = "HitboxCapsule" name = "inside" parent_bone = "head" } ] } ] } }`
		beside :: `{ rootNode = { children = [ { _class = "HitboxSetList" children = [ { _class = "HitboxSet" name = "default" children = [ { _class = "HitboxCapsule" name = "beside" parent_bone = "head" } ] } ] } ] } }`
		return path == "inside.vmdl_prefab" ? inside : beside, true
	}
	text := `{ rootNode = { children = [ { _class = "Prefab" target_file = "beside.vmdl" }, { _class = "HitboxSetList" children = [ { _class = "Prefab" target_file = "inside.vmdl_prefab" } ] } ] } }`
	own := vmdl.own_hitboxes(text, {procedure = prefab})
	testing.expect(t, len(own) == 1 && own[0].name == "inside" && own[0].set == "default")
	doc, _ := vmdl.read(text, {procedure = prefab})
	testing.expect_value(t, len(doc.physics.hitboxes), 2)
}

// The command the window shows does what the window did.
@(test)
ragdoll_command_carries_the_hitbox_changes :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	changes := []usecases.Ragdoll_Hitbox_Change {
		{hitbox = "HB_mixamorig:Head", edit = {radius_scale = 1.25, start = {1, 0, -2.5}, end = {1, 0, -2.5}, surface = "metal.sheet", tags = "head helmet"}},
		{hitbox = "HB_arm_L", edit = {length_scale = 0.8, end = {0, 3, 0}, tags = ""}},
		{hitbox = "HB_extra", add_on = "mixamorig:Head"},
		{hitbox = "HB_leg_L", edit = {removed = true}},
	}
	edits := []usecases.Ragdoll_Body_Edit{{"mixamorig:Head", {radius_scale = 0.9, surface = "metal"}}}
	command := presenters.ragdoll_command({model = "guard.vmdl", hitboxes = true, own = true, surface = "wood", edits = edits, changes = changes})
	testing.expect_value(t, command, "toolgun ragdoll guard.vmdl --keep-hitboxes --surface wood --edit mixamorig:Head:radius=0.9,surface=metal --hitbox 'HB_mixamorig:Head:radius=1.25,move=1/0/-2.5,surface=metal.sheet,tags=head helmet' --hitbox HB_arm_L:length=0.8,end=0/3/0,tags= --add-hitbox mixamorig:Head:name=HB_extra --remove-hitbox HB_leg_L")
	parsed, problem := presenters.parse_ragdoll_hitbox("HB_mixamorig:Head:radius=1.25,move=1/0/-2.5,surface=metal.sheet,tags=head helmet")
	testing.expect(t, problem == "" && parsed == changes[0], problem)
	parsed, problem = presenters.parse_ragdoll_hitbox("HB_arm_L:length=0.8,end=0/3/0,tags=")
	testing.expect(t, problem == "" && parsed == changes[1], problem)
	parsed, problem = presenters.parse_ragdoll_hitbox("mixamorig:Head:name=HB_extra", add = true)
	testing.expect(t, problem == "" && parsed == changes[2], problem)
	parsed, problem = presenters.parse_ragdoll_hitbox("mixamorig:Head", add = true)
	testing.expect(t, problem == "" && parsed.add_on == "mixamorig:Head", problem)
	edit, edit_problem := presenters.parse_ragdoll_edit("mixamorig:Head:radius=0.9,surface=metal")
	testing.expect(t, edit_problem == "" && edit == edits[0], edit_problem)
	for wrong in ([?]string{"HB_head", "HB_head:radius=0", "HB_head:radius=nan", "HB_head:move=1/2", "HB_head:move=1/x/2", "HB_head:surface=", "HB_head:colour=red", "HB_head:name=x"}) {
		_, problem = presenters.parse_ragdoll_hitbox(wrong)
		testing.expectf(t, problem != "", "%s was taken", wrong)
	}
}

// The surfaces offered are the ones s&box ships with and the project's own.
@(test)
ragdoll_offers_the_projects_surfaces :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	dir := temp_folder(t)
	defer os.remove_all(dir)
	put_file(t, join(dir, "Assets", "surfaces", "slime.surface"), "{}")
	found := 0
	for name in usecases.ragdoll_surfaces(adapters.os_services(), {"", join(dir, "Assets", "models", "guard.vmdl")}, "") {
		found += int(name == "slime" || name == "flesh")
	}
	testing.expect_value(t, found, 2)
}
