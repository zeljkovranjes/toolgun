package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/formats/dmx"
import "../src/formats/kv3"
import "../src/formats/model"
import "../src/formats/vmdl"
import "../src/usecases"

@(private = "file")
part_child :: proc(parent: kv3.Value, kind: string, name := "") -> kv3.Value {
	for child in kv3.get_array(parent, "children") {
		if kv3.get_string(child, "_class") == kind && (name == "" || kv3.get_string(child, "name") == name) {
			return child
		}
	}
	return nil
}

// The two Shells collide after ModelDoc sanitizes names. Both must still be
// selectable, sharing a face control with independent deltas. The default
// view must draw the base and just one Shell, without the optional badge.
@(test)
export_parts_keep_base_variants_and_visemes :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	folder := temp_folder(t)
	defer os.remove_all(folder)
	s := adapters.os_services()
	input, output := join(folder, "source.dmx"), join(folder, "actor.vmdl")
	skeleton := model.Skeleton {
		bones = {{name = "root", parent = -1, rest = model.TRANSFORM_IDENTITY}, {name = "rig:tip", parent = 0, rest = model.TRANSFORM_IDENTITY}},
		up_axis = .Z,
	}
	meshes := make([]model.Mesh, 4)
	morphs := [4]string{"ih", "a.a", "a.a", "ou"}
	for name, i in ([4]string{"Base", "Shell.a", "Shell-a", "Badge"}) {
		mesh := &meshes[i]
		mesh.name = name
		mesh.positions = {{0, 0, 0}, {1, 0, 0}, {0, 1, 0}}
		mesh.indices = {0, 1, 2}
		mesh.parts = make([]model.Mesh_Part, 1)
		mesh.parts[0] = {count = 3, material = i % 2}
		mesh.morphs = make([]model.Morph, 1)
		mesh.morphs[0].name = morphs[i]
		mesh.morphs[0].deltas = make([][3]f32, 3)
		mesh.morphs[0].deltas[0].z = f32(i + 1)
	}
	put_file(t, input, string(dmx.write_model(skeleton, meshes, {"Fabric", "Steel"}, "actor", .Binary)))
	for spec in ([?]string{"Fabric=../coat.vmat", "Fabric=missing.vmat", "NoSlot=coat.vmat"}) {
		_, problem := usecases.retarget_export(s, input, output, {material_overrides = {spec}})
		testing.expectf(t, problem != "" && !os.exists(output), "bad material %s produced output", spec)
	}
	coat := join(folder, "materials", "winter.vmat")
	put_file(t, coat, "Layer0\n{\n\tshader \"shaders/complex.shader\"\n}\n")
	reuse := join(folder, "reuse.vmdl")
	_, reuse_error := usecases.retarget_export(s, input, reuse, {material_overrides = {"Fabric=materials/winter.vmat"}, material_groups = {"rust=Steel:Fabric"}})
	testing.expect_value(t, reuse_error, "")
	testing.expect(t, strings.contains(read_text(reuse), "materials/winter.vmat"))
	testing.expect(t, !os.exists(join(folder, "reuse", "materials", "fabric.vmat")))
	_, dry_error := usecases.retarget_export(s, input, output, {dry_run = true, bodygroups = {"style=Shell.a,Missing"}})
	testing.expect(t, strings.contains(dry_error, "Missing"), dry_error)
	testing.expect(t, !os.exists(join(folder, "actor")))
	_, error := usecases.retarget_export(s, input, output, {
		attachments = {"pivot:root", "marker:rig:tip"},
		bodygroups = {"style=Shell.a,Shell-a", "badge=-,Badge"},
		material_groups = {"swap=Fabric:Steel,Steel:Fabric", "plain=Steel:Fabric"},
	})
	if !testing.expect_value(t, error, "") {
		return
	}
	back, open_error := usecases.retarget_open(s, output)
	if !testing.expect_value(t, open_error, "") || !testing.expect_value(t, len(back.meshes), 2) {
		return
	}
	testing.expect_value(t, back.meshes[0].name, "Base")
	testing.expect_value(t, back.meshes[1].name, "Shell_a")
	testing.expect_value(t, len(back.attachments), 2)
	text := read_text(output)
	doc, parse_error := kv3.parse(text)
	if !testing.expect_value(t, parse_error, "") {
		return
	}
	root := kv3.get(doc, "rootNode")
	marker := part_child(part_child(root, "AttachmentList"), "Attachment", "marker")
	testing.expect_value(t, kv3.get_string(marker, "parent_bone"), "rig_tip")
	aa := part_child(part_child(root, "AnimationList"), "MorphFrame", "viseme_AA")
	weights := kv3.get_array(aa, "morph_weights")
	if testing.expect_value(t, len(weights), 1) {
		testing.expect_value(t, kv3.get_string(weights[0], "morph"), "a_a")
	}
	groups := part_child(root, "BodyGroupList")
	style := kv3.get_array(part_child(groups, "BodyGroup", "style"), "children")
	badge := kv3.get_array(part_child(groups, "BodyGroup", "badge"), "children")
	if !testing.expect_value(t, len(style), 2) || !testing.expect_value(t, len(badge), 2) {
		return
	}
	testing.expect_value(t, kv3.get_string(badge[0], "name"), "off")
	testing.expect_value(t, len(kv3.get_array(badge[0], "meshes")), 0)
	files := kv3.get_array(part_child(root, "RenderMeshList"), "children")
	if !testing.expect_value(t, len(files), 4) {
		return
	}
	file := kv3.get_string(files[0], "filename")
	all, read_error := usecases.retarget_open(s, join(folder, file))
	if !testing.expect_value(t, read_error, "") || !testing.expect_value(t, len(all.meshes), 4) {
		return
	}
	compiled := [4]string{"ih", "a_a", "a_a", "ou"}
	for mesh, i in all.meshes {
		testing.expect_value(t, kv3.get_string(files[i], "filename"), file)
		testing.expect_value(t, kv3.get_string(files[i], "name"), mesh.name)
		filter := kv3.get(files[i], "import_filter")
		testing.expect(t, kv3.get_bool(filter, "exclude_by_default"))
		list := kv3.get_array(filter, "exception_list")
		if testing.expect_value(t, len(list), 1) {
			testing.expect_value(t, list[0].(string), mesh.name)
		}
		if i > 0 {
			choice := badge[1]
			if i <= 2 {
				choice = style[i - 1]
			}
			selected := kv3.get_array(choice, "meshes")
			if testing.expect_value(t, len(selected), 1) {
				testing.expect_value(t, selected[0].(string), mesh.name)
			}
		}
		if testing.expect_value(t, len(mesh.morphs), 1) {
			testing.expect_value(t, mesh.morphs[0].name, compiled[i])
			testing.expect_value(t, mesh.morphs[0].deltas[0].z, f32(i + 1))
		}
	}
	testing.expect(t, all.meshes[1].name != all.meshes[2].name)
	materials := part_child(root, "MaterialGroupList")
	base := kv3.get_array(part_child(materials, "DefaultMaterialGroup"), "remaps")
	swap := kv3.get_array(part_child(materials, "MaterialGroup", "swap"), "remaps")
	plain := kv3.get_array(part_child(materials, "MaterialGroup", "plain"), "remaps")
	if !testing.expect_value(t, len(base), 2) || !testing.expect_value(t, len(swap), 2) || !testing.expect_value(t, len(plain), 1) {
		return
	}
	testing.expect(t, kv3.get_string(base[0], "to") != kv3.get_string(base[1], "to"))
	for r, i in base {
		asset := kv3.get_string(r, "to")
		testing.expect(t, os.exists(join(folder, asset)), asset)
		testing.expect_value(t, kv3.get_string(swap[i], "from"), asset)
		testing.expect_value(t, kv3.get_string(swap[1 - i], "to"), asset)
	}
	testing.expect_value(t, kv3.get_string(plain[0], "from"), kv3.get_string(base[1], "to"))
}

// Unused variants have no DMX slot. Source material indices can also differ
// from the first-use order of the default remaps.
@(test)
export_parts_allow_unused_replacements_not_unused_sources :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	source := usecases.Retarget_Source {
		materials = {{name = "Alternate"}, {name = "Body"}},
		meshes = {{parts = {{material = 1, count = 3}}}},
	}
	bindings := []vmdl.Material_Remap{{"Alternate", "alt.vmat"}, {"Body", "base.vmat"}}
	parts, error := usecases.export_parts(source, bindings, nil, nil, {"night = body : Alternate"})
	if !testing.expect_value(t, error, "") {
		return
	}
	text := vmdl.write_model({mesh_name = "actor", mesh_file = "actor.dmx", parts = parts, graph = "models/run.ag", remaps = {{"body.vmat", "base.vmat"}}})
	model_doc, problem := vmdl.read(text, {})
	testing.expect_value(t, problem, "")
	testing.expect_value(t, model_doc.animation_graph, "models/run.ag")
	testing.expect(t, len(model_doc.meshes) == 1 && !model_doc.meshes[0].exclude_by_default)
	testing.expect_value(t, parts.skins[0].remaps[0], vmdl.Material_Remap{"base.vmat", "alt.vmat"})
	_, invalid := usecases.export_parts(source, bindings, nil, nil, {"night=Alternate:Body"})
	testing.expect(t, strings.contains(invalid, "Alternate"), invalid)
}

@(test)
export_parts_reject_ambiguous_and_unusable_choices :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	source := usecases.Retarget_Source {
		skeleton = {bones = {{name = "root"}, {name = "rig.tip"}, {name = "rig-tip"}}},
		materials = {{name = "A"}, {name = "B"}, {name = "C"}, {name = "c"}},
		meshes = {{name = "Body", parts = {{material = 0, count = 3}}}, {name = "Cap"}, {name = "Gem"}, {name = "gem"}},
	}
	bindings := []vmdl.Material_Remap{{"A", "a.vmat"}, {"B", "b.vmat"}, {"C", "c.vmat"}, {"c", "c_2.vmat"}}
	Invalid :: struct {
		attachments, groups, skins: []string,
		needle: string,
	}
	for bad in ([]Invalid{
		{attachments = {"socket:Missing"}, needle = "Missing"},
		{attachments = {"socket:rig.tip"}, needle = "rig_tip"},
		{attachments = {"socket:root", "SOCKET:root"}, needle = "duplicate"},
		{attachments = {":root"}, needle = "attachment"},
		{groups = {"style="}, needle = "style"},
		{groups = {"style=Cap"}, needle = "choice"},
		{groups = {"style=Cap,"}, needle = "empty"},
		{groups = {"style=-,-"}, needle = "off"},
		{groups = {"style=-,Gem"}, needle = "ambiguous"},
		{groups = {"style=Cap,-", "STYLE=Body,-"}, needle = "duplicate"},
		{groups = {"style=Cap,-", "other=Body,Cap"}, needle = "Cap"},
		{groups = {strings.concatenate({"style=", strings.repeat("Cap,", 64), "-"})}, needle = "64"},
		{skins = {"shade=A:Missing"}, needle = "Missing"},
		{skins = {"shade=A:C"}, needle = "ambiguous"},
		{skins = {"shade=A:B,a:B"}, needle = "repeated"},
		{skins = {"shade=A:B", "Shade=A:B"}, needle = "duplicate"},
		{skins = {"shade=A:"}, needle = "replacement"},
		{skins = {"shade=A:A"}, needle = "same"},
		{skins = {"default=A:B"}, needle = "default"},
	}) {
		_, error := usecases.export_parts(source, bindings, bad.attachments, bad.groups, bad.skins)
		testing.expectf(t, strings.contains(error, bad.needle), "%v: got '%s'", bad, error)
	}
}
