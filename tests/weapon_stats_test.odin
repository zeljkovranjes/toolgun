package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strconv"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/jsondoc"
import "../src/domain/weapon"
import "../src/formats/texture"
import "../src/presenters"
import "../src/usecases"

@(private = "file")
CC0 :: "/tmp/toolgun-fixtures/weapons/cc0/"

// A stat set by hand outlives a saved setup and a change of type; the rest
// follow the type.
@(test)
stats_set_by_hand_survive_the_setup_and_a_new_type :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	setup := weapon.Weapon_Setup{type = .Rifle, name = "gun"}
	weapon.stat_set(&setup, .Damage, 41.5)
	weapon.stat_set(&setup, .Automatic, 0)
	read, error, ok := weapon.setup_from_json(weapon.setup_to_json(&setup))
	testing.expectf(t, ok, "%s", error)
	testing.expect_value(t, read.stats_set, bit_set[weapon.Weapon_Stat]{.Damage, .Automatic})
	read.type = .Shotgun
	stats := weapon.setup_stats(&read)
	testing.expect_value(t, stats[.Damage], 41.5)
	testing.expect_value(t, stats[.Automatic], 0)
	testing.expect_value(t, stats[.Pellets], 8)
	testing.expect_value(t, stats[.Clip], 6)
}

@(test)
stats_on_the_command_line_are_checked :: proc(t: ^testing.T) {
	values, set, error := weapon.stats_parse("damage=20, automatic=off,clip=7.6")
	testing.expect_value(t, error, "")
	testing.expect_value(t, set, bit_set[weapon.Weapon_Stat]{.Damage, .Automatic, .Clip})
	testing.expect_value(t, values[.Damage], 20)
	testing.expect_value(t, values[.Automatic], 0)
	testing.expect_value(t, values[.Clip], 8)
	for wrong in ([]string{"damage", "damge=3", "damage=lots", "damage=-1", "delay=0", "automatic=maybe"}) {
		_, _, problem := weapon.stats_parse(wrong)
		testing.expectf(t, problem != "", "%s was taken", wrong)
	}
}

@(private = "file")
run :: proc(r: ^weapon.Range_Test, type: weapon.Weapon_Type, s: weapon.Weapon_Stats, seconds, frame: f32, held: bool, press := false, reload := false) {
	press, reload := press, reload
	until := r.time + seconds
	for r.time < until - 1e-4 {
		weapon.range_step(r, type, s, frame, {1, 0, 0}, held, press, reload)
		press, reload = false, false
	}
}

// Held for two seconds an automatic keeps its rate whatever the frames are,
// a semi-automatic fires once a press, and an edited stat counts from the
// next moment on.
@(test)
the_test_range_fires_as_the_stats_say :: proc(t: ^testing.T) {
	s := weapon.stats_stock(.Rifle)
	s[.Clip], s[.Deploy] = 100, 0
	for frame in ([]f32{1.0 / 240, 1.0 / 60}) {
		r := weapon.range_start(s, 200)
		run(&r, .Rifle, s, 2, frame, true)
		testing.expectf(t, r.attacks >= 20 && r.attacks <= 21, "%v shots in two seconds at %v s frames", r.attacks, frame)
	}
	r := weapon.range_start(s, 200)
	run(&r, .Rifle, s, 0.35, 1.0 / 240, true)
	before := r.damage
	testing.expect_value(t, before, 4 * 16)
	s[.Damage], s[.Delay] = 40, 0.5
	run(&r, .Rifle, s, 0.4, 1.0 / 240, true)
	testing.expect_value(t, r.last_damage, 40)
	testing.expect_value(t, r.attacks, 5)
	testing.expect(t, r.down, "104 damage leaves a target of 100 health standing")

	s = weapon.stats_stock(.Pistol)
	s[.Deploy] = 0
	r = weapon.range_start(s, 200)
	run(&r, .Pistol, s, 1, 1.0 / 240, true, press = true)
	testing.expect_value(t, r.attacks, 1)
}

// The magazine and the spare rounds: an empty one reloads itself, a shotgun
// takes a round at a time and stops for a shot, and nothing is made up when
// the spare rounds run out.
@(test)
the_test_range_reloads_as_the_stats_say :: proc(t: ^testing.T) {
	s := weapon.stats_stock(.Rifle)
	s[.Clip], s[.Reserve], s[.Deploy], s[.Reload] = 5, 7, 0, 1
	r := weapon.range_start(s, 200)
	run(&r, .Rifle, s, 0.7, 1.0 / 240, true)
	testing.expect(t, r.reloading, "an empty magazine does not reload")
	run(&r, .Rifle, s, 1, 1.0 / 240, false)
	testing.expect_value(t, [2]int{r.clip, r.spare}, [2]int{5, 2})
	run(&r, .Rifle, s, 4, 1.0 / 240, true)
	testing.expect_value(t, r.attacks, 12)
	testing.expect_value(t, [2]int{r.clip, r.spare}, [2]int{0, 0})

	s = weapon.stats_stock(.Shotgun)
	s[.Deploy] = 0
	r = weapon.range_start(s, 100)
	r.clip = 1
	run(&r, .Shotgun, s, 1.1, 1.0 / 240, false, reload = true)
	testing.expect_value(t, [2]int{r.clip, r.spare}, [2]int{3, 16})
	run(&r, .Shotgun, s, 0.05, 1.0 / 240, true, press = true)
	testing.expect_value(t, r.attacks, 1)
	testing.expect_value(t, r.bullets, 8)
	testing.expect(t, !r.reloading, "a shot does not stop loading by hand")
}

// A swing uses no rounds and lands only within its reach.
@(test)
the_test_range_swings_within_reach :: proc(t: ^testing.T) {
	s := weapon.stats_stock(.Melee)
	s[.Deploy] = 0
	r := weapon.range_start(s, 100)
	run(&r, .Melee, s, 1, 1.0 / 240, true)
	testing.expect_value(t, r.attacks, 3)
	testing.expect_value(t, r.landed, 3)
	testing.expect_value(t, r.damage, 36)
	r = weapon.range_start(s, 200)
	run(&r, .Melee, s, 1, 1.0 / 240, true)
	testing.expect_value(t, r.attacks, 3)
	testing.expect_value(t, r.landed, 0)
}

@(test)
weapon_sounds_go_to_their_action :: proc(t: ^testing.T) {
	Case :: struct {
		name:   string,
		gun:    bool,
		action: weapon.Sound_Action,
		ok:     bool,
	}
	for c in ([]Case{
		{"ak47_fire_01", true, .Fire, true},
		{"mp5_shot_02", true, .Fire, true},
		{"GunShot", true, .Fire, true},
		{"rifle_reload", true, .Reload, true},
		{"MagOut", true, .Magazine_Out, true},
		{"clip_insert", true, .Magazine_In, true},
		{"bolt_pull", true, .Bolt, true},
		{"shell_insert_3", true, .Round_In, true},
		{"dry_fire", true, .Dry, true},
		{"sword_whoosh2", false, .Swing, true},
		{"ak47_fire_distant", true, .Fire, false},
		{"m4_silenced_shot", true, .Fire, false},
		{"bullet_impact", true, .Fire, false},
		{"shell_casing_drop", true, .Fire, false},
		{"music", true, .Fire, false},
		{"sword_hit", false, .Swing, false},
	}) {
		action, reason, ok := weapon.sound_action(c.name, c.gun ? .Rifle : .Melee)
		testing.expectf(t, ok == c.ok, "%s: %v (%s)", c.name, ok, reason)
		testing.expectf(t, !ok || action == c.action, "%s: %v, want %v", c.name, action, c.action)
		testing.expectf(t, ok || reason != "", "%s is left out without a reason", c.name)
	}
}

// Sounds are found beside the weapon and in a sounds folder next to its own;
// in a folder of several weapons only those named after this one.
@(test)
weapon_sounds_are_found_beside_the_weapon :: proc(t: ^testing.T) {
	folder := temp_folder(t)
	defer os.remove_all(folder)
	for name in ([]string{"mp5/models/mp5.fbx", "mp5/sounds/shot_1.wav", "mp5/sounds/shot_2.ogg", "mp5/sounds/shot_1.vsnd_c", "mp5/sounds/old.aiff", "pack/ak.fbx", "pack/m4.fbx", "pack/ak_fire.wav", "pack/m4_fire.wav", "pack/ak_reload.wav"}) {
		put_file(t, fmt.tprintf("%s/%s", folder, name), "x")
	}
	s := adapters.os_services()
	own := usecases.weapon_sounds(s, fmt.tprintf("%s/mp5/models/mp5.fbx", folder), .Smg, context.temp_allocator)
	testing.expect_value(t, len(own.sounds), 2)
	testing.expect_value(t, len(own.skipped), 1)
	shared := usecases.weapon_sounds(s, fmt.tprintf("%s/pack/ak.fbx", folder), .Rifle, context.temp_allocator)
	testing.expect_value(t, len(shared.sounds), 2)
	for sound in shared.sounds {
		testing.expectf(t, strings.contains(sound.path, "ak_"), "%s is another weapon's", sound.path)
	}
}

// A bare gun gets the arms with fingers of both hands on it and clips for
// what its file has none; --arms off leaves it alone, and a gun that comes
// with arms keeps its own.
@(test)
a_bare_gun_gets_hands_and_basic_animations :: proc(t: ^testing.T) {
	if !os.exists(CC0) {
		return
	}
	s := adapters.os_services()
	for file in ([]string{"GreaseGun/Grease_Gun.fbx", "quaternius_fps/Pistol.fbx"}) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		allocator := virtual.arena_allocator(&arena)
		path := fmt.tprint(CC0, file, sep = "")
		session, error := usecases.weapon_open(s, {path = path}, allocator)
		testing.expectf(t, error == "" && session.arms != nil, "%s: no arms: %s%s", file, error, session.arms_error)
		if session.arms == nil {
			continue
		}
		g := &session.arms.grip
		testing.expectf(t, g.right_quality.touching_fingers >= 3, "%s: %d right fingers touch", file, g.right_quality.touching_fingers)
		left, two := g.left_quality.?
		testing.expectf(t, two && left.touching_fingers >= 3, "%s: %d left fingers touch", file, left.touching_fingers)
		for role in ([]weapon.Animation_Role{.Idle, .Fire, .Reload}) {
			binding := session.arms.animations[role]
			clip := weapon.find_clip(&session.arms.rig.asset, binding.clip)
			testing.expectf(t, clip != nil && weapon.frame_count(clip^) > 1, "%s: nothing plays %v", file, role)
		}
		off, off_error := usecases.weapon_open(s, {path = path, arms = false}, allocator)
		testing.expectf(t, off_error == "" && off.arms == nil, "%s: arms with --arms off", file)
		free_all(context.temp_allocator)
	}
	armed := "/tmp/toolgun-fixtures/weapons/swb/scarh/models/scar.fbx"
	if os.exists(armed) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		session, _ := usecases.weapon_open(s, {path = armed}, virtual.arena_allocator(&arena))
		testing.expect(t, session.arms == nil, "a gun with its own arms got another pair")
	}
}

// The baked weapon is s&box's own component with the sheet's numbers: a gun
// with its magazine and ammunition, a melee weapon with neither.
@(test)
a_bake_carries_the_stats :: proc(t: ^testing.T) {
	if !os.exists(CC0) {
		return
	}
	project := temp_folder(t)
	_ = os.make_directory_all(fmt.tprintf("%s/Assets", project))
	defer os.remove_all(project)
	s := adapters.os_services()
	Case :: struct {
		file: string,
		gun:  bool,
	}
	for c in ([]Case{{"quaternius_fps/Pistol.fbx", true}, {"Katana/Katana.fbx", false}}) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		request := usecases.Weapon_Open_Request{path = fmt.tprint(CC0, c.file, sep = ""), stats_set = {.Damage}}
		request.stats[.Damage] = 33
		session, error := usecases.weapon_open(s, request)
		testing.expectf(t, error == "", "%s: %s", c.file, error)
		bake, bake_error := usecases.weapon_bake(s, session, {project = project})
		testing.expectf(t, bake_error == "", "%s: %s", c.file, bake_error)
		data, read_error := os.read_entire_file(fmt.tprintf("%s/Assets/%s", project, bake.weapon_prefab), context.allocator)
		testing.expectf(t, read_error == nil, "%s: no weapon prefab", c.file)
		value, _, parsed := jsondoc.parse(string(data))
		testing.expectf(t, parsed, "%s: the prefab does not parse", c.file)
		document, _ := value.(jsondoc.Object)
		root, _ := jsondoc.get(document, "RootObject")
		components, _ := jsondoc.get(root.(jsondoc.Object), "Components")
		component := components.(jsondoc.Array)[0].(jsondoc.Object)
		type, _ := jsondoc.get(component, "__type")
		testing.expect_value(t, type.(string), c.gun ? "ToolgunWeapon" : "ToolgunMeleeWeapon")
		ballistics, _ := jsondoc.get(component, "Ballistics")
		damage, _ := jsondoc.get(ballistics.(jsondoc.Object), "Damage")
		testing.expect_value(t, string(damage.(jsondoc.Number)), "33")
		clip, has_clip := jsondoc.get(component, "ClipMaxSize")
		testing.expect_value(t, has_clip, c.gun)
		testing.expect_value(t, bake.ammo != "", c.gun)
		if has_clip {
			testing.expect_value(t, string(clip.(jsondoc.Number)), "17")
		}
		free_all(context.temp_allocator)
	}
}

// A pack holds every weapon's clips and every move's: only those for the
// weapon play, the rest say why not.
@(test)
character_clips_go_to_the_weapon_they_are_for :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	names := []string{"Sword_Idle", "Idle_Loop", "2H_Melee_Attack_Chop", "1H_Melee_Attack_Stab", "Pistol_Shoot", "Hit_Chest", "Crouch_Idle", "Walk_Loop", "Dance", "Melee_Weapons_2H_Pose_Standing"}
	pack := []string{"p", "p", "p", "p", "p", "p", "p", "p", "p", "q"}
	clips := weapon.match_character_clips(names, pack, .Melee, true, "Katana")
	testing.expect_value(t, clips[0].role, weapon.Animation_Role.Idle)
	testing.expect_value(t, clips[2].role, weapon.Animation_Role.Fire)
	played := 0
	for clip in clips {
		played += clip.reason == "" ? 1 : 0
	}
	testing.expectf(t, played == 2, "%d clips play, not the sword's idle and the two-handed chop: %v", played, clips)
	// A pose is an idle though "melee" names a strike elsewhere.
	posed := weapon.match_character_clips({"Citizen@Melee_Weapons_2H_Pose_Standing_01", "Citizen@Melee_Weapons_2H_Attack_01"}, {"a", "b"}, .Melee, true, "Katana")
	testing.expect_value(t, posed[0].role, weapon.Animation_Role.Idle)
	testing.expect_value(t, posed[1].role, weapon.Animation_Role.Fire)
	gun := weapon.match_character_clips({"Rifle_Fire", "Rifle_Melee", "Sword_Attack"}, {"p", "p", "p"}, .Rifle, true, "AK")
	testing.expect(t, gun[0].reason == "" && gun[1].reason != "" && gun[2].reason != "")
}

@(test)
third_person_files_picture_and_category_stay_in_the_setup :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	setup := weapon.setup_default()
	setup.type = .Melee
	testing.expect_value(t, weapon.setup_category(&setup), "Weapon/Melee")
	setup.category = "Weapon/Utility"
	setup.character_files_use = .Files
	append(&setup.character_files, "/a/idle.fbx", "/a/swing.bvh")
	setup.thumbnail.image = "/a/icon.png"
	setup.thumbnail.views[.Menu][.Turn] = 40
	back, _, ok := weapon.setup_from_json(weapon.setup_to_json(&setup))
	testing.expect(t, ok)
	testing.expect_value(t, weapon.setup_category(&back), "Weapon/Utility")
	testing.expect_value(t, back.character_files_use, weapon.Character_Files.Files)
	testing.expect_value(t, len(back.character_files), 2)
	testing.expect_value(t, back.thumbnail, setup.thumbnail)
	command := presenters.weapon_command({path = "k.fbx", character_files_use = back.character_files_use, character_files = back.character_files[:], category = back.category, thumbnail = back.thumbnail})
	for part in ([]string{"--third-person /a/idle.fbx,/a/swing.bvh", "--category Weapon/Utility", "--thumbnail /a/icon.png", "turn=40"}) {
		testing.expectf(t, strings.contains(command, part), "%s is not in %s", part, command)
	}
	testing.expect(t, strings.contains(presenters.weapon_command({path = "k.fbx", character_files_use = .Off}), "--third-person off"))
}

// The menu's picture shows the whole weapon in its colours, muzzle up and to
// the left as s&box's own; in a player's hands a gun points where he looks.
@(test)
a_baked_gun_is_pictured_and_held_straight :: proc(t: ^testing.T) {
	if !os.exists(CC0) {
		return
	}
	project := temp_folder(t)
	_ = os.make_directory_all(fmt.tprintf("%s/Assets", project))
	defer os.remove_all(project)
	s := adapters.os_services()
	for file in ([]string{"quaternius_fps/Rifle.fbx", "quaternius_fps/P90.fbx"}) {
		arena: virtual.Arena
		_ = virtual.arena_init_growing(&arena)
		defer virtual.arena_destroy(&arena)
		context.allocator = virtual.arena_allocator(&arena)
		session, error := usecases.weapon_open(s, {path = fmt.tprint(CC0, file, sep = ""), character = .Human})
		testing.expectf(t, error == "", "%s: %s", file, error)
		bake, bake_error := usecases.weapon_bake(s, session, {project = project})
		testing.expectf(t, bake_error == "", "%s: %s", file, bake_error)
		data, _ := os.read_entire_file(fmt.tprintf("%s/Assets/%s", project, bake.prefab), context.allocator)
		value, _, parsed := jsondoc.parse(string(data))
		testing.expectf(t, parsed, "%s: the held prefab does not parse", file)
		root, _ := jsondoc.get(value.(jsondoc.Object), "RootObject")
		children, _ := jsondoc.get(root.(jsondoc.Object), "Children")
		turn, _ := jsondoc.get(children.(jsondoc.Array)[0].(jsondoc.Object), "Rotation")
		q: [4]f32
		for part, i in strings.split(turn.(string), ",") {
			q[i], _ = strconv.parse_f32(part)
		}
		// The hold bone points along the aim in the pose held.
		barrel := weapon.rotate(weapon.quat(q.x, q.y, q.z, q.w), {1, 0, 0})
		testing.expectf(t, barrel.x > 0.996, "%s: the barrel points %v", file, barrel)
		if file != "quaternius_fps/Rifle.fbx" {
			continue
		}
		png, read_error := os.read_entire_file(strings.concatenate({strings.trim_suffix(fmt.tprintf("%s/Assets/%s", project, bake.prefab), ".prefab"), ".sent_c.t.png"}), context.allocator)
		testing.expect(t, read_error == nil)
		image, decoded := texture.decode(png, "icon.png")
		testing.expect(t, decoded)
		left, right: struct {
			sum, count: f32,
		}
		wood, edge := 0, 0
		for y in 0 ..< image.height {
			for x in 0 ..< image.width {
				c := image.pixels[(y * image.width + x) * 4:][:4]
				if c[3] < 128 {
					continue
				}
				wood += int(c[0]) > int(c[2]) + 30 ? 1 : 0
				edge += x == 0 || y == 0 || x == image.width - 1 || y == image.height - 1 ? 1 : 0
				side := x < image.width / 2 ? &left : &right
				side.sum += f32(y)
				side.count += 1
			}
		}
		testing.expectf(t, wood > 1000, "%d pixels of wood", wood)
		testing.expectf(t, edge == 0, "%d pixels cut off at the edge", edge)
		testing.expect(t, left.sum / left.count < right.sum / right.count)
		free_all(context.temp_allocator)
	}
}

// A file with a weapon at several levels of detail is read at its finest.
@(test)
coarser_copies_of_a_mesh_are_left_out :: proc(t: ^testing.T) {
	names := []string{"M4A1_bolt_lod0", "M4A1_bolt_lod1", "M4A1_bolt_LOD2", "Stock_LOD1", "Stock_LOD2", "Barrel", "Barrel.LOD1", "Mag1", "Mag2", "Explod3", "LOD0", "LOD1"}
	want := []bool{false, true, true, false, true, false, true, false, false, false, false, true}
	got := weapon.coarser_copies(names, context.temp_allocator)
	for name, i in names {
		testing.expectf(t, got[i] == want[i], "%s: left out %v", name, got[i])
	}
	// Level 0 stays beside an unnamed mesh and beside a plain one.
	beside := []string{"", "LOD0", "LOD1", "Barrel", "Barrel_LOD0", "Barrel_LOD1"}
	copies := []bool{false, false, true, false, false, true}
	for left_out, i in weapon.coarser_copies(beside, context.temp_allocator) {
		testing.expectf(t, left_out == copies[i], "%q: left out %v", beside[i], left_out)
	}
}
