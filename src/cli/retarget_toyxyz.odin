package main

import "core:fmt"
import "core:strings"

import "../domain"
import "../usecases"

// toolgun retarget mapping-export SRC TGT --to FILE.json [--preset NAME]
// [--target-preset NAME] [--engine DIR]: writes both rigs' mappings as a
// Toyxyz Blender Retargeter bone mapping file.
retarget_mapping_export_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"to", "preset", "target-preset", "engine"}, 2)
	if !ok {
		return usage_error(error)
	}
	to := parsed.flags["to"]
	if len(parsed.positional) < 2 || to == "" {
		return usage_error("retarget mapping-export needs a SOURCE, a TARGET and --to FILE.json")
	}
	engine := engine_for(s, parsed)
	presets := usecases.retarget_presets(s, context.temp_allocator)
	rigs: [2]usecases.Retarget_Rig
	for side in 0 ..< 2 {
		source, open_error := usecases.retarget_open(s, parsed.positional[side], context.allocator, engine, images = false)
		if open_error != "" {
			return failure(open_error)
		}
		rig, rig_error := usecases.retarget_rig(source, presets, parsed.flags[side == 0 ? "preset" : "target-preset"])
		if rig_error != "" {
			return failure(rig_error)
		}
		rigs[side] = rig
	}
	if write_error := usecases.retarget_write_toyxyz(s, to, rigs[0].source.skeleton, rigs[0].mapping, rigs[1].source.skeleton, rigs[1].mapping); write_error != "" {
		return failure(write_error)
	}
	fmt.printfln("wrote    %s: source %d roles, target %d roles", to, domain.core_mapped(rigs[0].mapping), domain.core_mapped(rigs[1].mapping))
	return EXIT_OK
}

// toolgun retarget mapping-import FILE.json SRC TGT --save NAME [--engine DIR]:
// reads a Toyxyz Blender Retargeter bone mapping onto both rigs and saves each
// as a user preset, "NAME source" and "NAME target".
retarget_mapping_import_command :: proc(s: usecases.Services, args: []string) -> int {
	parsed, error, ok := parse_arguments(args, {"save", "engine"}, 3)
	if !ok {
		return usage_error(error)
	}
	name := parsed.flags["save"]
	if len(parsed.positional) < 3 || name == "" {
		return usage_error("retarget mapping-import needs FILE.json, a SOURCE, a TARGET and --save NAME")
	}
	file, read_error := usecases.retarget_read_toyxyz(s, parsed.positional[0])
	if read_error != "" {
		return failure(read_error)
	}
	engine := engine_for(s, parsed)
	sides := [2]domain.Toyxyz_Side{file.source, file.target}
	labels := [2]string{"source", "target"}
	// Opening the second rig can fail. Don't overwrite the user's first
	// preset until both rigs have been read.
	skeletons: [2]domain.Skeleton
	for side in 0 ..< 2 {
		source, open_error := usecases.retarget_open(s, parsed.positional[side + 1], context.allocator, engine, images = false)
		if open_error != "" {
			return failure(open_error)
		}
		skeletons[side] = source.skeleton
	}
	for skeleton, side in skeletons {
		mapping, missing := domain.mapping_from_toyxyz(skeleton, sides[side])
		preset := fmt.tprintf("%s %s", name, labels[side])
		if save_error := usecases.retarget_save_preset(s, preset, skeleton, mapping); save_error != "" {
			return failure(save_error)
		}
		fmt.printfln("saved    preset %s (%d core roles) for %s", preset, domain.core_mapped(mapping), parsed.positional[side + 1])
		if len(missing) > 0 {
			fmt.printfln("         not in the rig: %s", strings.join(missing, ", ", context.temp_allocator))
		}
	}
	return EXIT_OK
}
