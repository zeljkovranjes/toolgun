package tests

import "core:testing"

import "../src/domain"
import "../src/presenters"
import "../src/usecases"

@(test)
model_export_accepts_unmapped_skins_not_props_or_clip_files :: proc(t: ^testing.T) {
	source := usecases.Retarget_Source{
		kind = .GLTF,
		skeleton = {bones = {{name = "root", parent = -1}}},
		meshes = {{positions = {{0, 0, 0}}}, {positions = {{0, 1, 0}}}},
	}
	testing.expect(t, !presenters.model_export_available(&source))
	source.meshes[1].joints = {{0, 0, 0, 0}}
	source.meshes[1].weights = {{1, 0, 0, 0}}
	testing.expect(t, presenters.model_export_available(&source))
	source.kind = .FBX
	testing.expect(t, presenters.model_export_available(&source))
	source.kind = .VMDL
	testing.expect(t, !presenters.model_export_available(&source))
	source.kind, source.meshes = .FBX, nil
	source.clips = []domain.Clip_Info{{name = "Walk"}}
	testing.expect(t, !presenters.model_export_available(&source))
}

@(test)
model_export_detaches_entries_without_splitting_variants_or_bone_names :: proc(t: ^testing.T) {
	text := " ; harness=Blue Strap,Red Strap,- ; ; skin=Base:Blue,Mark:White; grip:rig:Hand ; "
	buffer := make([]u8, len(text), context.temp_allocator)
	copy(buffer, transmute([]u8)text)
	entries := presenters.model_export_entries(string(buffer), context.temp_allocator)
	for &c in buffer {
		c = 'x'
	}
	if !testing.expect_value(t, len(entries), 3) {
		return
	}
	testing.expect_value(t, entries[0], "harness=Blue Strap,Red Strap,-")
	testing.expect_value(t, entries[1], "skin=Base:Blue,Mark:White")
	testing.expect_value(t, entries[2], "grip:rig:Hand")
}

@(test)
model_export_picker_replaces_one_override_and_completes_socket_names :: proc(t: ^testing.T) {
	text, _, at := presenters.model_export_assign("idle=Rest; walk=Slow; run=Sprint", "walk", "=", "Walk Forward", "slot")
	testing.expect_value(t, text, "idle=Rest; walk=Walk Forward; run=Sprint")
	testing.expect_value(t, text[at:], "; run=Sprint")
	socket, _, _ := presenters.model_export_assign("view:Head; grip:", "", ":", "rig:Hand", "socket")
	testing.expect_value(t, socket, "view:Head; grip:rig:Hand")
	added, start, end := presenters.model_export_assign(socket, "", ":", "Spine", "socket")
	testing.expect_value(t, added[start:end], "socket")
	testing.expect_value(t, added[:start], "view:Head; grip:rig:Hand; ")
	testing.expect_value(t, added[end:], ":Spine")
}
