package tests

// The Arm Retargeter on content s&box does not ship (fixtures in
// /tmp/toolgun-fixtures/armret/custom, sources in armret/SOURCES.md):
// bitkiln's PSX pistol, a gun animated on its own FPS arms (an FBX turned for
// Unity, its origin the eye, the gun a mesh of its own beside the arms), and
// Drillimpact's PSX arms, FPS arms with their own skeleton in metres whose
// upper arm is 8 cm longer than the forearm.

import "core:math"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

@(private = "file")
PISTOL :: "/tmp/toolgun-fixtures/armret/custom/bitkiln_pistol/pistol.fbx"
@(private = "file")
PSX_ARMS :: "/tmp/toolgun-fixtures/armret/custom/drillimpact_arms/arms_rig.fbx"
@(private = "file")
MP5 :: "/tmp/toolgun-fixtures/armret/mp5_bind/Assets/weapons/mp5/v_mp5.vmdl"

// A viewmodel made to hang under the camera has its eye at its origin, its
// shoulders below: the weapon space goes there, not above the shoulders,
// which put the gun 13 cm behind and below where the pistol was held.
@(test)
arm_viewmodel_file_sees_from_its_origin :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	source, e := usecases.arm_open_source(adapters.os_services(), PISTOL)
	if !testing.expect_value(t, e, "") {
		return
	}
	right, found := domain.hand_of(source.mapping, .Right)
	if !testing.expect(t, found) {
		return
	}
	shoulder := source.rig.rest_world[right.upper_arm].pos
	testing.expectf(t, shoulder.z < -20, "the right shoulder sits at %v, not below the eye", shoulder)
	eye := domain.source_eye({source.rig, source.mapping, source.axes, source.is_model})
	testing.expectf(t, domain.arm_length(eye) < 0.01, "the eye is at %v, not the origin", eye)
}

// The pistol converted onto the PSX arms is a weapon: an owner rendering the
// gun alone (not the pistol's own arms), playing a generated graph with the
// pack's Draw as the deploy, seen from the file's origin.
@(test)
arm_custom_gun_becomes_a_weapon_on_custom_arms :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	assets := join(folder, "Assets")
	_ = os.make_directory_all(assets)
	s := adapters.os_services()
	request := usecases.arm_default_request()
	request.target = PSX_ARMS
	request.assets = assets
	request.output_model = "models/custom/pistol_psx.vmdl"
	request.sources = {{path = PISTOL}}
	result, failure := usecases.arm_convert(s, request)
	if !testing.expectf(t, failure.code == "", "%v", failure.message) || !testing.expect_value(t, len(result.bundles), 1) {
		return
	}
	b := result.bundles[0]
	testing.expect_value(t, b.kind, usecases.Arm_Bundle_Kind.Generated_Graph)
	for action in ([]string{"Idle", "Fire", "Reload", "ReloadEmpty", "Deploy", "Holster"}) {
		testing.expectf(t, slice.contains(b.actions, action), "no %s in %v", action, b.actions)
	}
	testing.expectf(t, domain.arm_length(b.view_origin) < 0.01, "view origin %v", b.view_origin)
	owner := read_text(join(assets, b.model))
	mesh := b.model[:strings.last_index_byte(b.model, '/')]
	testing.expectf(t, strings.contains(owner, strings.concatenate({mesh, "/weapon_mesh.dmx"})), "the owner renders no weapon mesh:\n%s", owner)

	// The gun's vertices only, each on a bone of the gun.
	pistol, e := usecases.retarget_open(s, PISTOL, images = false)
	written, written_error := usecases.retarget_open(s, join(assets, mesh, "weapon_mesh.dmx"), images = false)
	if !testing.expect_value(t, e, "") || !testing.expect_value(t, written_error, "") {
		return
	}
	gun := -1
	for m, i in pistol.meshes {
		if m.name == "Pistol" {
			gun = i
		}
	}
	if !testing.expect(t, gun >= 0) {
		return
	}
	vertices := 0
	for m in written.meshes {
		vertices += len(m.positions)
		for joints, v in m.joints {
			for j, k in joints {
				if m.weights[v][k] > 0 {
					name := written.skeleton.bones[j].name
					testing.expectf(t, slice.contains([]string{"Weapon", "Slide", "Mag", "Trigger", "Hammer", "Muzzle", "Eject"}, name), "a weapon vertex on %s", name)
				}
			}
		}
	}
	testing.expect_value(t, vertices, len(pistol.meshes[gun].positions))
}

// The MP5 onto the PSX arms. Its holster brings the right grip within 8 cm
// of the shoulder, nearer than the PSX arm can fold (its upper arm 32 cm, its
// forearm 24): the shoulder end backs off rather than the bake failing or
// either segment stretching (it also follows the grip down as the gun leaves
// the view).
@(test)
arm_custom_arms_reach_a_grip_at_the_shoulder :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	source, e := usecases.arm_open_source(s, MP5)
	target, target_error := usecases.arm_open_target(s, PSX_ARMS)
	if !testing.expect_value(t, e, "") || !testing.expect_value(t, target_error, "") {
		return
	}
	clip := -1
	for c, i in source.clips {
		if c.name == "Holster_Slide" {
			clip = i
		}
	}
	profile, calibrate_error := usecases.arm_calibrate(source, target)
	if !testing.expect(t, clip >= 0) || !testing.expect_value(t, calibrate_error, "") {
		return
	}
	baked, bake_error := usecases.arm_bake(s, source, clip, target, &profile, usecases.arm_default_request().motion)
	if !testing.expect_value(t, bake_error, "") {
		return
	}
	rig := target.rig
	// Each upper arm and forearm points along its X, as s&box's arms do:
	// the MP5 graph's two-bone IK twisted the Blender bones (along +Y) through
	// their sleeves.
	for h in target.mapping.hands {
		for child in ([]int{h.forearm, h.wrist}) {
			along := domain.arm_normalize(rig.bones[child].rest.pos)
			testing.expectf(t, along.x > 0.999, "%s lies along %v of its parent", rig.bones[child].name, along)
		}
	}
	n := len(rig.bones)
	moved: f32 = 0
	for f in 0 ..< baked.baked.frames {
		locals := baked.baked.locals[f * n:(f + 1) * n]
		for h in target.mapping.hands {
			for bone in ([]int{h.forearm, h.wrist}) {
				testing.expectf(t, math.abs(domain.arm_length(locals[bone].pos) - domain.arm_length(rig.bones[bone].rest.pos)) < 0.01, "frame %d: %s stretched", f, rig.bones[bone].name)
			}
			moved = max(moved, domain.arm_distance(locals[h.upper_arm].pos, rig.bones[h.upper_arm].rest.pos))
		}
	}
	testing.expectf(t, moved > 0.1 && moved < 15, "the shoulder end moved %v cm at most", moved)
}
