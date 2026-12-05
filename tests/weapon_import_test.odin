package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:testing"

import "../src/adapters"
import "../src/domain/weapon"
import "../src/usecases"

@(private = "file")
SWB :: "/tmp/toolgun-fixtures/weapons/swb/"

// The library's Editor/Core on the same files (its parity run): the type,
// the length in inches and the clips it recognises.
@(private = "file")
Expected :: struct {
	file:   string,
	type:   weapon.Weapon_Type,
	length: f32,
	roles:  int,
}

// Each Simple Weapon Base weapon reads, analyses as the library does and
// bakes a model, an action graph (remington has no idle clip: it rests on
// its shoot clip's end) and a first-person viewmodel.
@(test)
the_swb_weapons_import_as_the_library_does :: proc(t: ^testing.T) {
	if !os.exists(SWB) {
		return
	}
	project := "/tmp/toolgun-weapon-test"
	_ = os.make_directory_all("/tmp/toolgun-weapon-test/Assets")
	defer os.remove_all(project)
	cases := []Expected{
		{"colt/models/colt.fbx", .Revolver, 13.1, 4},
		{"remington/models/remington.fbx", .Shotgun, 48.93, 6},
		{"scarh/models/scar.fbx", .Rifle, 29.26, 6},
	}
	s := adapters.os_services()
	for c in cases {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		allocator := virtual.arena_allocator(&arena)
		session, error := usecases.weapon_open(s, {path = fmt.tprint(SWB, c.file, sep = "")}, allocator)
		if !testing.expectf(t, error == "", "%s: %s", c.file, error) {
			continue
		}
		testing.expectf(t, session.setup.type == c.type, "%s: type %v, want %v", c.file, session.setup.type, c.type)
		length := weapon.analysis_length(session.analysis)
		testing.expectf(t, abs(length - c.length) < 0.05, "%s: %.2f in, want %.2f", c.file, length, c.length)
		testing.expectf(t, len(session.setup.weapon_animations) == c.roles, "%s: %d roles, want %d", c.file, len(session.setup.weapon_animations), c.roles)
		bake, bake_error := usecases.weapon_bake(s, session, {project = project, dry_run = true}, allocator)
		testing.expectf(t, bake_error == "", "%s: %s", c.file, bake_error)
		testing.expectf(t, bake.graph != "", "%s: no action graph", c.file)
		testing.expectf(t, bake.fp_model != "", "%s: no first-person viewmodel", c.file)
		free_all(context.temp_allocator)
	}
}

// A weapon read again from its own setup (a second character's bake, a
// grip moved in the window) is read in the same pose: remington's automatic
// pose is its reload's last frame, and reading frame 0 instead moved the
// shared model under the first character's prefab.
@(test)
a_reread_keeps_the_reference_pose :: proc(t: ^testing.T) {
	file := SWB + "remington/models/remington.fbx"
	if !os.exists(file) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	s := adapters.os_services()
	first, error := usecases.weapon_open(s, {path = file}, allocator)
	if !testing.expect(t, error == "", error) {
		return
	}
	text := weapon.setup_to_json(&first.setup, allocator)
	again, again_error := usecases.weapon_open(s, {path = file, character = .Human, setup_text = text}, allocator)
	if !testing.expect(t, again_error == "", again_error) {
		return
	}
	testing.expectf(t, again.analysis.reference_frame == first.analysis.reference_frame, "frame %d, first read %d", again.analysis.reference_frame, first.analysis.reference_frame)
	a, b := first.analysis.weapon_bounds, again.analysis.weapon_bounds
	testing.expectf(t, weapon.length(a.min - b.min) < 1e-3 && weapon.length(a.max - b.max) < 1e-3, "bounds %v, first read %v", b, a)
	free_all(context.temp_allocator)
}

// remington's shell: the file's own left hand carries it in the reload,
// which the character's hand does not follow; the baked reload keeps it
// with the gun.
@(test)
a_carried_shell_stays_with_the_gun :: proc(t: ^testing.T) {
	file := SWB + "remington/models/remington.fbx"
	if !os.exists(file) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	session, error := usecases.weapon_open(adapters.os_services(), {path = file}, allocator)
	if !testing.expect(t, error == "", error) {
		return
	}
	a := session.analysis
	reloads := make([dynamic]string, allocator)
	for role, binding in session.setup.weapon_animations {
		if role == .Reload || role == .Reload_Start || role == .Reload_Insert || role == .Reload_End {
			append(&reloads, binding.clip)
		}
	}
	if !testing.expectf(t, len(reloads) > 0, "reloads %v", reloads) {
		return
	}
	rig := weapon.export_rig_build(a, {"Shell"}, reloads[:], allocator)
	s := rig.asset.skeleton
	m := rig.asset.mesh
	root := weapon.index_of(s, rig.root_name)
	shell := weapon.index_of(s, "Shell")
	// The shell's centre and the body's points, at rest.
	centre: weapon.Vec3
	corners: int
	body := make([dynamic]weapon.Vec3, allocator)
	for tri in rig.triangles {
		for k in 0 ..< 3 {
			v := m.indices[tri * 3 + k]
			switch int(m.joints[v][0]) {
			case shell:
				centre += m.positions[v]
				corners += 1
			case root:
				append(&body, m.positions[v])
			}
		}
	}
	if !testing.expectf(t, corners > 0 && len(body) > 0, "shell bone %d with %d corners, %d body points", shell, corners, len(body)) {
		return
	}
	centre /= f32(corners)
	world := make([]weapon.XForm, len(s.bones), allocator)
	for c in rig.asset.clips {
		if !slice_has(reloads[:], c.name) {
			continue
		}
		for f in 0 ..< weapon.frame_count(c) {
			weapon.pose_world(s, weapon.frame(c, f), world)
			on_root := weapon.compose(weapon.inverse(world[root]), weapon.compose(world[shell], weapon.inverse(s.rest_world[shell])))
			p := weapon.transform_point(weapon.compose(s.rest_world[root], on_root), centre)
			nearest := max(f32)
			for q in body {
				nearest = min(nearest, weapon.length(q - p))
			}
			if !testing.expectf(t, nearest < 2, "%s frame %d: the shell is %.1f in from the gun", c.name, f, nearest) {
				break
			}
		}
	}
	free_all(context.temp_allocator)
}

@(private = "file")
slice_has :: proc(list: []string, s: string) -> bool {
	for x in list {
		if x == s {
			return true
		}
	}
	return false
}

// remington's shell: the gun's set is taken through its mesh name, and its
// .vmat lists the same images again; the shell material must get the one
// set left (the shell's), not the gun's again by the file's name.
@(test)
a_set_listed_twice_is_taken_once :: proc(t: ^testing.T) {
	set :: proc(name, color: string, listed: bool) -> weapon.Texture_Set {
		s := weapon.Texture_Set{name = name, tokens = weapon.set_tokens(name), listed = listed}
		s.maps[.Color] = color
		return s
	}
	sets := []weapon.Texture_Set {
		set("remington", "remington_col.png", false),
		set("shell", "shell_col.png", false),
		set("gloves", "gloves_col.png", false),
		set("remington", "remington_col.png", true),
		set("shell", "shell_col.png", true),
	}
	needs := []weapon.Texture_Set_Need {
		{keys = {"glove_hardknuckle"}, triangles = 900},
		{keys = {"Material.001"}, meshes = {"Remington870"}, triangles = 5000},
		{keys = {"Material.005"}, meshes = {"Remington870"}, triangles = 300},
		{keys = {"v_l_skin"}},
	}
	matched := weapon.match_texture_sets(needs, sets, "remington", context.temp_allocator)
	testing.expect_value(t, matched[0].set, 2)
	testing.expect(t, matched[1].set == 0 || matched[1].set == 3, "the gun takes its own set")
	testing.expect(t, matched[2].set == 1 || matched[2].set == 4, "the shell takes the shell's set")
	testing.expect_value(t, matched[3].set, -1)
}

@(private = "file")
CC0 :: "/tmp/toolgun-fixtures/weapons/cc0/"

// The CC0 set reads with the right type, size, hold and hands: a gun whose
// receiver mesh is named 'Body' (Grease Gun), a sword standing up in its
// file (Katana), a long-handled hammer lying head first (Sledgehammer), a
// launcher laid at a slant and drawn 2.54 times too big (RPG7, 92 in: its
// tube is 37 in) and a short bullpup (P90).
@(test)
the_cc0_weapons_read_with_their_holds :: proc(t: ^testing.T) {
	if !os.exists(CC0) {
		return
	}
	Case :: struct {
		file:        string,
		type:        weapon.Weapon_Type,
		lo, hi:      f32,
		hold:        int,
		two_handed:  bool,
	}
	cases := []Case{
		{"GreaseGun/Grease_Gun.fbx", .Smg, 20, 30, 2, true},
		{"Katana/Katana.fbx", .Melee, 38, 46, 6, true},
		{"Sledgehammer/SledgeHammer.fbx", .Melee, 25, 31, 6, true},
		{"RPG7/RPG7.fbx", .Launcher, 33, 40, 7, true},
		{"quaternius_fps/P90.fbx", .Smg, 15, 20, 2, true},
		{"Machete/Machete.fbx", .Melee, 18, 23, 6, false},
	}
	s := adapters.os_services()
	for c in cases {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		allocator := virtual.arena_allocator(&arena)
		session, error := usecases.weapon_open(s, {path = fmt.tprint(CC0, c.file, sep = "")}, allocator)
		if !testing.expectf(t, error == "", "%s: %s", c.file, error) {
			continue
		}
		testing.expectf(t, session.setup.type == c.type, "%s: type %v, want %v", c.file, session.setup.type, c.type)
		length := weapon.analysis_length(session.analysis)
		testing.expectf(t, length >= c.lo && length <= c.hi, "%s: %.1f in, want %.0f to %.0f", c.file, length, c.lo, c.hi)
		hold := weapon.effective_hold_type(&session.setup)
		testing.expectf(t, hold == c.hold, "%s: hold %d, want %d", c.file, hold, c.hold)
		testing.expectf(t, session.has_grip && (session.grip.left != nil) == c.two_handed, "%s: left hand %v, want %v", c.file, session.grip.left != nil, c.two_handed)
		if muzzle, has := session.analysis.muzzle.?; has && c.type != .Melee {
			if sup, ok := session.setup.support.?; ok {
				testing.expectf(t, muzzle.model.pos.x - sup.contact.x > 2, "%s: the left hand is %.1f in from the muzzle", c.file, muzzle.model.pos.x - sup.contact.x)
			}
		}
		// Upright: a gun's trigger hangs below its bore. The P90, skinned whole to one
		// bone with its magazine on top, read upside down, held by its sight.
		if trigger := weapon.analysis_part(session.analysis, .Trigger); trigger != nil {
			testing.expectf(t, trigger.center.z < session.analysis.bore_start.z, "%s: the trigger is %.1f in above the bore", c.file, trigger.center.z - session.analysis.bore_start.z)
			if p, has := session.analysis.primary.?; has {
				testing.expectf(t, p.surface.center.x < trigger.center.x + 0.5, "%s: the grip is %.1f in ahead of the trigger", c.file, p.surface.center.x - trigger.center.x)
			}
		}
		// A shouldered gun's stock reaches the shoulder (the P90, a short
		// bullpup, stopped short of it), and a compact SMG is raised to it:
		// the P90 was held at the belly.
		if session.has_grip && (c.type == .Smg || c.type == .Rifle) {
			a := session.analysis
			world := weapon.pose_world_of(&session.grip.posed)
			held := weapon.compose(world[session.rig.hold_bone], session.grip.weapon_in_hold)
			butt := weapon.transform_point(held, weapon.Vec3{a.weapon_bounds.min.x, a.bore_start.y, a.bore_start.z})
			shoulder := world[session.rig.right.upper_arm].pos
			ahead := weapon.dot(butt - shoulder, weapon.rotate(held.rot, weapon.UNIT_X))
			testing.expectf(t, ahead < 4, "%s: the stock ends %.1f in in front of the shoulder", c.file, ahead)
			if c.type == .Smg && weapon.analysis_length(a) < weapon.COMPACT_SMG {
				testing.expectf(t, butt.z > shoulder.z - 3, "%s: the rear end is %.1f in below the shoulder", c.file, shoulder.z - butt.z)
			}
		}
		// A launcher's tube rests on the right shoulder (the RPG7 was held out
		// in front of the chest).
		if session.has_grip && c.type == .Launcher {
			a := session.analysis
			world := weapon.pose_world_of(&session.grip.posed)
			held := weapon.compose(world[session.rig.hold_bone], session.grip.weapon_in_hold)
			bore := weapon.transform_point(held, a.bore_start)
			forward := weapon.rotate(held.rot, weapon.UNIT_X)
			shoulder := world[session.rig.right.upper_arm].pos
			v := shoulder - bore
			across := v - forward * weapon.dot(v, forward)
			testing.expectf(t, weapon.length(across) < 6 && -across.z > 1, "%s: the tube passes %.1f in from the shoulder, %.1f in above it", c.file, weapon.length(across), -across.z)
			testing.expectf(t, session.grip.right_bend < weapon.MAX_WRIST_BEND, "%s: the firing wrist bends %.0f°", c.file, session.grip.right_bend)
		}
		free_all(context.temp_allocator)
	}
}

// Melee weapons are held from the butt of the handle, never by the head or
// blade (the Sledgehammer's right hand sat under its head): one hand on a
// short handle near its butt, two hands fist over fist from the butt, the
// left hand lowest, and each fist round the handle's axis.
@(test)
melee_weapons_are_held_from_the_butt_of_the_handle :: proc(t: ^testing.T) {
	if !os.exists(CC0) {
		return
	}
	Case :: struct {
		file:       string,
		two_handed: bool,
	}
	cases := []Case{{"Sledgehammer/SledgeHammer.fbx", true}, {"Katana/Katana.fbx", true}, {"Machete/Machete.fbx", false}}
	s := adapters.os_services()
	for c in cases {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		allocator := virtual.arena_allocator(&arena)
		session, error := usecases.weapon_open(s, {path = fmt.tprint(CC0, c.file, sep = "")}, allocator)
		if !testing.expectf(t, error == "", "%s: %s", c.file, error) {
			continue
		}
		a := session.analysis
		// Head or blade forward (+X): the butt is the rear end.
		butt := a.weapon_bounds.min.x
		p, has_primary := a.primary.?
		if !testing.expectf(t, has_primary, "%s: no grip", c.file) {
			continue
		}
		right := p.surface.center.x - butt
		testing.expectf(t, right > 0.5 && right < 7, "%s: the right hand is %.1f in from the butt", c.file, right)
		if sup, has_support := a.support.?; c.two_handed && testing.expectf(t, has_support, "%s: one hand on a long handle", c.file) {
			left := sup.surface.center.x - butt
			testing.expectf(t, left < right && left < 3, "%s: the left hand is %.1f in from the butt, the right %.1f", c.file, left, right)
		}
		testing.expectf(t, session.has_grip, "%s: no grip solved", c.file)
		offset := weapon.fist_axis_offset(&session.rig.right, &session.grip.right, session.grip.right_request.surface)
		testing.expectf(t, offset < 0.5, "%s: the fist's hole is %.2f in off the handle's axis", c.file, offset)
		if left, has_left := session.grip.left.?; has_left && c.two_handed {
			l := left
			req, _ := session.grip.left_request.?
			left_offset := weapon.fist_axis_offset(&session.rig.left, &l, req.surface)
			testing.expectf(t, left_offset < 0.5, "%s: the left fist's hole is %.2f in off the handle's axis", c.file, left_offset)
		}
		free_all(context.temp_allocator)
	}
}

// A weapon whose takes ship as separate animation-only files beside it
// (the P90 split into P90.fbx and P90_Fire.fbx, P90_Reload.fbx, ...) gets
// those clips, named after the files, and assigns them their roles.
@(test)
separate_animation_files_add_their_clips :: proc(t: ^testing.T) {
	file := CC0 + "p90_split/P90.fbx"
	if !os.exists(file) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	session, error := usecases.weapon_open(adapters.os_services(), {path = file}, allocator)
	if !testing.expect(t, error == "", error) {
		return
	}
	names := make([dynamic]string, context.temp_allocator)
	for c in session.analysis.asset.clips {
		append(&names, c.name)
	}
	testing.expectf(t, slice_has(names[:], "Fire") && slice_has(names[:], "Reload"), "clips %v", names[:])
	for role in ([]weapon.Animation_Role{.Fire, .Reload}) {
		testing.expectf(t, role in session.setup.weapon_animations, "no %v animation (clips %v)", role, names[:])
	}
}

// --length gives the weapon that length; its muzzle and ejection port move
// with it; the size is saved in its setup apart from its orientation and
// kept by a re-read until --scale-auto takes it back.
@(test)
a_length_set_by_hand_sizes_the_weapon_and_its_attachments :: proc(t: ^testing.T) {
	file := SWB + "scarh/models/scar.fbx"
	if !os.exists(file) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	s := adapters.os_services()
	auto, error := usecases.weapon_open(s, {path = file}, allocator)
	if !testing.expect(t, error == "", error) {
		return
	}
	length := weapon.analysis_length(auto.analysis)
	want := length * 1.3
	sized, sized_error := usecases.weapon_open(s, {path = file, length = want}, allocator)
	if !testing.expect(t, sized_error == "", sized_error) {
		return
	}
	got := weapon.analysis_length(sized.analysis)
	testing.expectf(t, abs(got - want) < 0.05, "%.2f in long, want %.2f", got, want)
	testing.expectf(t, sized.setup.scale_manual && !sized.setup.orientation_manual, "scale by hand %v, orientation by hand %v", sized.setup.scale_manual, sized.setup.orientation_manual)
	ratio := sized.analysis.scale / auto.analysis.scale
	testing.expectf(t, abs(ratio - 1.3) < 0.01, "scale %.4f against %.4f", sized.analysis.scale, auto.analysis.scale)
	points := [2]Maybe(weapon.Point_Detection){auto.analysis.muzzle, auto.analysis.eject}
	scaled := [2]Maybe(weapon.Point_Detection){sized.analysis.muzzle, sized.analysis.eject}
	names := [2]string{"muzzle", "eject"}
	for p, k in points {
		before, had := p.?
		after, has := scaled[k].?
		if !testing.expectf(t, had && has, "%s: found %v, then %v", names[k], had, has) {
			continue
		}
		off := weapon.length(after.model.pos - before.model.pos * ratio)
		testing.expectf(t, off < 0.3, "%s at %v, %.2f in from %v scaled", names[k], after.model.pos, off, before.model.pos * ratio)
	}
	text := weapon.setup_to_json(&sized.setup, allocator)
	again, again_error := usecases.weapon_open(s, {path = file, setup_text = text}, allocator)
	if testing.expect(t, again_error == "", again_error) {
		testing.expectf(t, abs(weapon.analysis_length(again.analysis) - want) < 0.05, "re-read %.2f in long, want %.2f", weapon.analysis_length(again.analysis), want)
	}
	back, back_error := usecases.weapon_open(s, {path = file, setup_text = text, scale_auto = true}, allocator)
	if testing.expect(t, back_error == "", back_error) {
		testing.expectf(t, abs(weapon.analysis_length(back.analysis) - length) < 0.05 && !back.setup.scale_manual, "--scale-auto: %.2f in long, want %.2f", weapon.analysis_length(back.analysis), length)
	}
}

// "Fit to character" grows the automatic size by how much bigger the
// character's hands are than the Human's (1 for the Human), and the fist
// stays round the handle at 1.3 times the size.
@(test)
a_weapon_fitted_to_the_citizen_grows_with_its_hands :: proc(t: ^testing.T) {
	file := CC0 + "Machete/Machete.fbx"
	if !os.exists(file) {
		return
	}
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	allocator := virtual.arena_allocator(&arena)
	citizen, _ := weapon.character_load(.Citizen, allocator)
	human, _ := weapon.character_load(.Human, allocator)
	fit := weapon.character_hand_fit(&citizen)
	testing.expectf(t, fit > 1.05 && fit < 2 && weapon.character_hand_fit(&human) == 1, "the Citizen's hands are %.3f times the Human's", fit)
	s := adapters.os_services()
	real, error := usecases.weapon_open(s, {path = file}, allocator)
	if !testing.expect(t, error == "", error) {
		return
	}
	fitted, fit_error := usecases.weapon_open(s, {path = file, scale_fit = .Character}, allocator)
	if !testing.expect(t, fit_error == "", fit_error) {
		return
	}
	testing.expectf(t, abs(fitted.analysis.scale - real.analysis.scale * fit) < 1e-3 && fitted.setup.scale_fit == .Character, "fitted scale %.4f, real-world %.4f times %.3f", fitted.analysis.scale, real.analysis.scale, fit)
	big, big_error := usecases.weapon_open(s, {path = file, scale = real.analysis.scale * 1.3}, allocator)
	if !testing.expect(t, big_error == "", big_error) || !testing.expect(t, big.has_grip, "no grip at 1.3") {
		return
	}
	offset := weapon.fist_axis_offset(&big.rig.right, &big.grip.right, big.grip.right_request.surface)
	testing.expectf(t, offset < 0.5, "at 1.3 the fist's hole is %.2f in off the handle's axis", offset)
	// The type is the shape's at its real size: the Grease Gun made 1.3
	// times bigger (32 in) stays an SMG.
	grease := CC0 + "GreaseGun/Grease_Gun.fbx"
	if gun, gun_error := usecases.weapon_open(s, {path = grease, scale = 1.3}, allocator); testing.expect(t, gun_error == "", gun_error) {
		testing.expectf(t, gun.setup.type == .Smg, "the Grease Gun at 1.3 reads as %v, %.1f in", gun.setup.type, weapon.analysis_length(gun.analysis))
	}
}
