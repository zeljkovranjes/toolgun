package tests

import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/usecases"

// What every rig among the fixtures is, checked by eye (its name, and a look
// in the retargeter where that was not enough): its body plan and how many
// legs it stands on. Files without a skeleton are fixture_check_test's.
@(private = "file")
Body_Case :: struct {
	file: string,
	kind: domain.Rig_Kind,
	legs: int,
}

@(private = "file")
BODIES := [?]Body_Case {
	{"assimp/Boxing_Toes.bvh", .Humanoid, 2},
	{"assimp/animation_with_skeleton.fbx", .Other, 0},
	{"assimp/anims_with_full_rotations_between_keys.fbx", .Other, 0},
	{"assimp/huesitos.fbx", .Other, 0},
	{"assimp/multiple_animations_test.fbx", .Other, 0},
	{"assimp/pyramob_ascii.fbx", .Other, 0},
	{"assimp/pyramob_binary.fbx", .Other, 0},
	{"gears-iceage/Mammoth.glb", .Quadruped, 4},
	{"gears-iceage/SabreTooth.glb", .Quadruped, 4},
	{"gears-iceage/Sloth.glb", .Quadruped, 4},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/ant/package_proxy_punch_ali.cba", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/bvh/bvhpython_test_freebvh.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/bvh/cmu_01_01.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/Citizen@Dab.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/Citizen@Run_N.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/Citizen@Walk_N.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/Lead Jab.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/ThirdPersonWalk.FBX", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/Zombie Crawl.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/catwalk-loop-378982.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/gen_inherit.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/mut_strip-prerotation.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/probe_ascii.fbx", .Other, 0},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/prod_fix7400.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/fbx/synthetic_two_takes.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/gltf/freebvh.glb", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/renderware/7FEA6AEBBEB5C5F3.an5", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/renderware/BACK0098_CATCH.anm", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/renderware/BACK0098_IDLE_1.anm", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/renderware/FE450CFBB1F2A8CA.an5", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/renderware/TWN_ABACK0016_FIX.anm", .Humanoid, 2},
	{"humanoid-retargeter/dev/HumanoidRetargeter.Tests/fixtures/renderware/f_upper_b01.dff", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/actorcore/catwalk-end-378898.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/actorcore/catwalk-loop-378982.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/actorcore/catwalk-start-378915.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/actorcore/dual_gun_muzdn_end_pose_279349.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/bvh/bvhpython_test_freebvh.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/bvh/bvhpython_test_mocapbank.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/bvh/cmu_01_01.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/bvh/cmu_01_14.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/bvh/pymo_AV_8Walk_Meredith_HVHA_Rep1.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/mixamo/Surprised.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/renderware/7FEA6AEBBEB5C5F3.an5", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/renderware/BACK0098_CATCH.anm", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/renderware/BACK0098_IDLE_1.anm", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/renderware/FE450CFBB1F2A8CA.an5", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/renderware/TWN_ABACK0016_FIX.anm", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/renderware/f_upper_b01.dff", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/todo/47_01.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/todo/Armchair1.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/todo/Defenses.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/todo/Neutral_throw_ball_001__A057.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/ue_mannequin/SK_Mannequin.FBX", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/ue_mannequin/ThirdPersonIdle.FBX", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/ue_mannequin/ThirdPersonRun.FBX", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/ue_mannequin/ThirdPersonWalk.FBX", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/unknown_rigs/bandainamco_dataset-1_bow_active_001.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/unknown_rigs/makehuman_cmu_03_03_dazNames.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/unknown_rigs/mocapnet_headerAndOneMotion.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/catgirl/source/Catgirl_2.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/catgirl/source/Catgirl_2_bindfix.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/catgirl/source/Catgirl_2_joined.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/catgirl/source/Catgirl_2_lim4.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/die/source/DieExported.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/human/source/humanMesh6.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/simpson/source/C8V7NUC53TF8TTF3BXDMVGQIQ.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/corpus/user_rigs/sonic/source/Mobile - Sonic Dream Team - Sonic (1)/Sonic.fbx", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/demo_pfnn_to_amy.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/freebvh_to_sbox_core_apose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/pfnn_to_sbox_core_apose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/pfnn_to_sbox_core_tpose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/pfnn_to_sbox_full_apose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/pfnn_to_sbox_full_tpose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/sbox_core_apose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/sbox_core_tpose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/sbox_full_apose.bvh", .Humanoid, 2},
	{"humanoid-retargeter/dev/m10/out/sbox_full_tpose.bvh", .Humanoid, 2},
	{"kaykit/knight.glb", .Humanoid, 2},
	{"kaykit/skeleton_minion.glb", .Humanoid, 2},
	{"kenney/astroFemaleA.glb", .Humanoid, 2},
	{"kenney/character_medium.glb", .Humanoid, 2},
	{"khronos/BrainStem.glb", .Humanoid, 2},
	{"khronos/CesiumMan.glb", .Humanoid, 2},
	{"khronos/Fox.glb", .Quadruped, 4},
	{"khronos/RecursiveSkeletons.glb", .Other, 0},
	{"khronos/RiggedFigure.glb", .Humanoid, 2},
	{"khronos/RiggedSimple.glb", .Other, 0},
	{"khronos/SimpleSkin/SimpleSkin.gltf", .Other, 0},
	{"khronos/VirtualCity.glb", .Other, 0},
	{"kimodo/ue5-anims/manny_cmu_02_08_walk.fbx", .Humanoid, 2},
	{"kimodo/ue5-anims/manny_cmu_02_08_walk.glb", .Humanoid, 2},
	{"kimodo/ue5-anims/manny_cmu_62_07.fbx", .Humanoid, 2},
	{"kimodo/ue5-anims/manny_cmu_62_07.glb", .Humanoid, 2},
	{"kimodo/ue5-manny.glb", .Humanoid, 2},
	{"kimodo/ue5-quinn.glb", .Humanoid, 2},
	{"mmd/YumemiNemu/YumemiNemu_mmd.pmx", .Humanoid, 2},
	{"mmd/animasa/miku.pmx", .Humanoid, 2},
	{"mmd/vmd/2.vmd", .Humanoid, 2},
	{"mmd/vmd/walk.vmd", .Humanoid, 2},
	{"mmd/vmd/world-is-mine.vmd", .Humanoid, 2},
	{"quaternius/Cat.glb", .Quadruped, 4},
	{"quaternius/Dog.glb", .Quadruped, 4},
	{"quaternius/Eagle.glb", .Other, 2},
	{"quaternius/Horse.glb", .Quadruped, 4},
	{"quaternius/Pug.glb", .Quadruped, 4},
	{"quaternius/Rat.glb", .Quadruped, 4},
	{"quaternius/Snake.glb", .Other, 0},
	{"quaternius/Spider.glb", .Multiped, 8},
	{"quaternius/Wolf.glb", .Quadruped, 4},
	{"quaternius/animatedmech/george.glb", .Humanoid, 2},
	{"quaternius/cute-monsters/Bat.glb", .Other, 0},
	{"quaternius/cute-monsters/Crab.glb", .Other, 0},
	{"quaternius/cute-monsters/Cthulhu.glb", .Other, 0},
	{"quaternius/cute-monsters/Cyclops.glb", .Other, 0},
	{"quaternius/ual/AnimationLibrary_Godot_Standard.gltf", .Humanoid, 2},
	{"quaternius/ual/UAL1_Standard.fbx", .Humanoid, 2},
	{"quaternius/ultimateanimatedanimals/deer.glb", .Quadruped, 4},
	{"quaternius/ultimateanimatedanimals/horse.glb", .Quadruped, 4},
	{"quaternius/ultimateanimatedanimals/husky.glb", .Quadruped, 4},
	{"quaternius/ultimateanimatedanimals/wolf.glb", .Quadruped, 4},
	{"quaternius/ultimatedanimatedcharacter/base_character.glb", .Humanoid, 2},
	{"quaternius/ultimatedanimatedcharacter/casual_female.glb", .Humanoid, 2},
	{"quaternius/ultimatedanimatedcharacter/goblin_male.glb", .Humanoid, 2},
	{"threejs/bvh/pirouette.bvh", .Humanoid, 2},
	{"threejs/fbx/Samba Dancing.fbx", .Humanoid, 2},
	{"threejs/fbx/archer/ArcherRi01.fbx", .Humanoid, 2},
	{"threejs/fbx/ball_anims_asc_2018.fbx", .Other, 0},
	{"threejs/fbx/mixamo.fbx", .Humanoid, 2},
	{"threejs/fbx/warrior/Warrior.fbx", .Humanoid, 2},
	{"threejs/gltf/Flamingo.glb", .Other, 0},
	{"threejs/gltf/Horse.glb", .Other, 0},
	{"threejs/gltf/Michelle.glb", .Humanoid, 2},
	{"threejs/gltf/Parrot.glb", .Other, 0},
	{"threejs/gltf/RobotExpressive/RobotExpressive.glb", .Humanoid, 2},
	{"threejs/gltf/Soldier.glb", .Humanoid, 2},
	{"threejs/gltf/Stork.glb", .Other, 0},
	{"threejs/gltf/Xbot.glb", .Humanoid, 2},
	{"threejs/gltf/facecap.glb", .Other, 0},
	{"threejs/gltf/kira.glb", .Humanoid, 0},
	{"threejs/gltf/readyplayer.me.glb", .Humanoid, 2},
	{"truebones-zoo/AnacondaALL-Attack.bvh", .Other, 0},
	{"truebones-zoo/BIRD-Attack.bvh", .Other, 2},
	{"truebones-zoo/Bat-AttackBite.bvh", .Other, 2},
	{"truebones-zoo/Cat-IdlePurr.bvh", .Quadruped, 4},
	{"truebones-zoo/Centipede-Attack.bvh", .Multiped, 12},
	{"truebones-zoo/Chicken-Walk.bvh", .Other, 2},
	{"truebones-zoo/Crab-Attack1.bvh", .Multiped, 6},
	{"truebones-zoo/Dog-Idle.bvh", .Quadruped, 4},
	{"truebones-zoo/Flamingo-BendIdle.bvh", .Other, 2},
	{"truebones-zoo/HorseALL-FeetUp.bvh", .Quadruped, 4},
	{"truebones-zoo/Pteranodon-ArcLeft.bvh", .Other, 2},
	{"truebones-zoo/Shark-BiteLeft.bvh", .Other, 0},
	{"truebones-zoo/Wyvern-Attack.bvh", .Other, 2},
	{"truebones-zoo/atk_1.bvh", .Quadruped, 4},
	{"unitychan/C86unitychan_001_SAK01_Final.fbx", .Humanoid, 2},
	{"unitychan/CandyRockStar.fbx", .Humanoid, 2},
	{"unitychan/Hand_expression.fbx", .Humanoid, 2},
	{"valve/combine_soldier.mdl", .Humanoid, 2},
	{"valve/kleiner.mdl", .Humanoid, 2},
	{"vm/datasets/100style/Aeroplane_FW.bvh", .Humanoid, 2},
	{"vm/datasets/100style/DragLeftLeg_FW.bvh", .Humanoid, 2},
	{"vm/datasets/100style/Robot_FW.bvh", .Humanoid, 2},
	{"vm/datasets/100style/Zombie_FW.bvh", .Humanoid, 2},
	{"vm/datasets/100style/bvh/Cat/Cat_BR.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/02_01.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/13_29.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/143_01.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/49_02.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/60_08.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/86_01.bvh", .Humanoid, 2},
	{"vm/datasets/cmu/repo/data/016/16_01.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/bvh/aiming1_subject1.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/dance1_subject1.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/fallAndGetUp1_subject1.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/fight1_subject2.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/ground1_subject1.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/jumps1_subject1.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/pushAndFall1_subject1.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/run1_subject2.bvh", .Humanoid, 2},
	{"vm/datasets/lafan1/walk1_subject1.bvh", .Humanoid, 2},
	{"vm/state/library/0067149f45d2e9fe/rigged.glb", .Quadruped, 4},
	{"vm/state/library/07605b5268693181/char_m_01.fbx", .Humanoid, 2},
	{"vm/state/library/1053a5b7d7466772/rigged.glb", .Humanoid, 2},
	{"vm/state/library/338cfce63255c7db/export-glb-def3419c.glb", .Humanoid, 2},
	{"vm/state/library/41f2f9161e15886f/rigged.glb", .Humanoid, 2},
	{"vm/state/library/58212d28ad0e57d5/char_m_01_Bat_Swing.fbx", .Humanoid, 2},
	{"vm/state/library/669c01ce44d9e5f4/export-fbx-b8235cc3.fbx", .Humanoid, 2},
	{"vm/state/library/7039563083438d72/kneesoup_char_m_01.glb", .Humanoid, 2},
	{"vm/state/library/8ada0e81bca00339/rigged.glb", .Humanoid, 2},
	{"vm/state/library/9ee4f6fec2a9cb18/motion.bvh", .Humanoid, 2},
	{"vm/state/library/9ee4f6fec2a9cb18/motion.fbx", .Humanoid, 2},
	{"vm/state/library/ae41a6552a1552d6/rigged.glb", .Humanoid, 2},
	{"vm/state/library/af3f7c4af8b70ba5/char_f_01.fbx", .Humanoid, 2},
	{"vm/state/library/b295832e22aa3602/picasso_citizen.fbx", .Humanoid, 2},
	{"vm/state/library/b540dda70c98435e/soma_character.fbx", .Humanoid, 2},
	{"vm/state/library/b75ae0dd37955d0b/mixamo_Reload.fbx", .Humanoid, 2},
	{"vm/state/library/dcc742f50afd7893/citizen_human_male_REF.fbx", .Humanoid, 2},
	{"vm/state/library/eb68530b996f6c47/rigged.glb", .Humanoid, 2},
	{"vm/state/library/ec6ee8e1cd3c6d75/rigged.glb", .Quadruped, 4},
	{"vm/state/library/f2b8a95b1779b1b3/char_m_02.fbx", .Humanoid, 2},
	{"vm/state/library/f77540906c849e3d/rigged.glb", .Humanoid, 2},
	{"vrm/VRM1_Constraint_Twist_Sample.glb", .Humanoid, 2},
	{"vrm/VRM1_Constraint_Twist_Sample.vrm", .Humanoid, 2},
}

// Profiles the fixtures under a folder as toolgun does (presets, the first
// frame for a rest that does not stand) and expects each table row. Skipped
// for files missing from /tmp/toolgun-fixtures.
@(private = "file")
expect_bodies :: proc(t: ^testing.T, folder: string) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)

	s := adapters.os_services()
	presets := usecases.retarget_presets(s)
	for body in BODIES {
		if !strings.has_prefix(body.file, folder) {
			continue
		}
		path := fmt.aprintf("/tmp/toolgun-fixtures/%s", body.file)
		if !os.exists(path) {
			continue
		}
		source, error := usecases.retarget_open(s, path, images = false)
		if !testing.expectf(t, error == "", "%s: %s", body.file, error) {
			continue
		}
		mapping, _ := usecases.retarget_detect(s, source.skeleton, presets)
		profile := usecases.retarget_profile(source, mapping)
		legs := domain.leg_count(profile)
		testing.expectf(t, profile.kind == body.kind && legs == body.legs, "%s: %v with %d legs, expected %v with %d", body.file, profile.kind, legs, body.kind, body.legs)
		free_all(context.temp_allocator)
	}
}

@(test)
bodies_of_assorted_rigs :: proc(t: ^testing.T) {
	for folder in ([]string{"assimp/", "gears-iceage/", "kaykit/", "kenney/", "khronos/", "kimodo/", "valve/", "vrm/"}) {
		expect_bodies(t, folder)
	}
}

@(test)
bodies_of_retargeter_test_fixtures :: proc(t: ^testing.T) {
	expect_bodies(t, "humanoid-retargeter/dev/HumanoidRetargeter.Tests/")
}

@(test)
bodies_of_retargeter_corpus :: proc(t: ^testing.T) {
	expect_bodies(t, "humanoid-retargeter/dev/corpus/")
	expect_bodies(t, "humanoid-retargeter/dev/m10/")
}

@(test)
bodies_of_mmd_and_unity_chan :: proc(t: ^testing.T) {
	expect_bodies(t, "mmd/")
	expect_bodies(t, "unitychan/")
}

@(test)
bodies_of_quaternius :: proc(t: ^testing.T) {
	expect_bodies(t, "quaternius/")
}

@(test)
bodies_of_threejs :: proc(t: ^testing.T) {
	expect_bodies(t, "threejs/")
}

@(test)
bodies_of_truebones_zoo :: proc(t: ^testing.T) {
	expect_bodies(t, "truebones-zoo/")
}

@(test)
bodies_of_motion_datasets :: proc(t: ^testing.T) {
	expect_bodies(t, "vm/datasets/")
}

@(test)
bodies_of_library_items :: proc(t: ^testing.T) {
	expect_bodies(t, "vm/state/")
}
