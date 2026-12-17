package tests

// The Arm Retargeter's stock arms in an install that ships compiled models
// only, as Steam's does on Linux: the Human arms are there as
// v_first_person_arms_human.vmdl_c alone, the Citizen arms' FBX is not
// (fixture armret/steam_stock, such an install's arms in its layout).

import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/formats/model"
import "../src/usecases"

@(private = "file")
STOCK_ARMS :: "addons/content/Assets/weapons/shared/first_person/v_first_person_arms_human.vmdl_c"
@(private = "file")
STEAM_STOCK :: "/tmp/toolgun-fixtures/armret/steam_stock"

// The compiled Human arms are the Human target, whatever the disk's case for
// the install's folders; their source is, when the install has it. The
// Citizen arms it lacks are named by their file.
@(test)
arm_stock_human_arms_are_found_compiled :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	engine := temp_folder(t)
	defer os.remove_all(engine)
	s := adapters.os_services()
	compiled := join(engine, STOCK_ARMS)
	put_file(t, compiled, "")
	stock := usecases.arm_stock_targets(s, engine)
	testing.expectf(t, strings.has_suffix(stock.human, "v_first_person_arms_human.vmdl_c"), "the Human arms are %q: %s", stock.human, stock.human_missing)
	testing.expect_value(t, stock.citizen, "")
	testing.expectf(t, strings.contains(stock.citizen_missing, "v_first_person_arms_citizen.fbx"), "%q does not name the Citizen arms' file", stock.citizen_missing)
	put_file(t, compiled[:len(compiled) - 2], "")
	stock = usecases.arm_stock_targets(s, engine)
	testing.expectf(t, strings.has_suffix(stock.human, "v_first_person_arms_human.vmdl"), "the Human arms are %q, not their source", stock.human)
	other := temp_folder(t)
	defer os.remove_all(other)
	put_file(t, join(other, "Addons/Content/assets/Weapons/shared/first_person/V_First_Person_Arms_Human.VMDL_C"), "")
	stock = usecases.arm_stock_targets(s, other)
	testing.expectf(t, strings.has_suffix(strings.to_lower(stock.human), "v_first_person_arms_human.vmdl_c") && os.exists(stock.human), "the Human arms are %q: %s", stock.human, stock.human_missing)
}

// The compiled Human arms alone open as a target with both hands mapped, and
// are drawn: the arms' mesh without the debug and shadow meshes its other
// body groups hold, each vertex by the bone that carries it.
@(test)
arm_stock_compiled_human_arms_open_and_are_drawn :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	s := adapters.os_services()
	engine :: STEAM_STOCK
	stock := usecases.arm_stock_targets(s, engine)
	target, target_error := usecases.arm_open_target(s, stock.human, engine)
	if !testing.expect_value(t, target_error, "") {
		return
	}
	testing.expect_value(t, len(target.mapping.hands), 2)
	testing.expect(t, !target.mapping.needs_review, "the compiled arms' hands need review")
	reading, reading_error := usecases.arm_model_reading(s, target.path, engine)
	if !testing.expect_value(t, reading_error, "") || !testing.expect_value(t, len(reading.meshes), 1) {
		return
	}
	mesh := reading.meshes[0]
	world := make([]model.Transform, len(reading.skeleton.bones))
	model.rest_world(reading.skeleton, world)
	if !testing.expect(t, len(mesh.positions) > 0 && len(mesh.joints) == len(mesh.positions) && len(mesh.indices) > 0) {
		return
	}
	// Inches: skin lies within a few of its bone, the other arm 50 away.
	away: f32
	for p, v in mesh.positions {
		strongest := 0
		for k in 1 ..< 4 {
			if mesh.weights[v][k] > mesh.weights[v][strongest] {
				strongest = k
			}
		}
		away += linalg.length(p - world[mesh.joints[v][strongest]].translation)
	}
	away /= f32(len(mesh.positions))
	testing.expectf(t, away < 4, "the arms' vertices are %v inches from their bones on average", away)
	for index in mesh.indices {
		if !testing.expect(t, int(index) < len(mesh.positions), "a triangle names a vertex the mesh lacks") {
			break
		}
	}
}
