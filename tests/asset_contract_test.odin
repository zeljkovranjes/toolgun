package tests

import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:testing"

import "../src/adapters"
import ac "../src/domain/assetcheck"
import "../src/formats/dmx"
import "../src/formats/model"
import "../src/jsondoc"
import "../src/presenters"
import "../src/usecases"

// A real source mesh supplies the attachment's bone and render bounds. The
// material, shader and graph use content-relative names, not OS paths.
@(test)
asset_contract_reads_model_sources :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	context.temp_allocator = context.allocator
	dir := temp_folder(t)
	defer os.remove_all(dir)
	path := join(dir, "models", "robot.vmdl")
	contract := join(dir, "rules.json")
	put_file(t, contract, `{
		"parameters":{"required":{"thrust":"float","mode":["int","id"]},"optional":{"hover":"bool"}},
		"attachments":{"required":["socket"],"optional":["lamp"]},
		"attributes":{"required":["Coat","Pattern"],"optional":["Glow"]},
		"bounds":true,"collision":true,"materials":true,"obsolete_nodes":true
	}`)
	put_file(t, path, `{rootNode={_class="RootNode" animation_graph_name="graphs/robot.ag" children=[
		{_class="Prefab" target_file="models/kit.vmdl_prefab"},
		{_class="RenderMeshFile" filename="models/robot.dmx"},
		{_class="DefaultMaterialGroup" remaps=[{from="metal.vmat" to="materials/metal.vmat"}]},
		{_class="PhysicsShapeHull" hull_vertices=[[0,0,0],[1,0,0],[0,1,0],[0,0,1]]},
		{_class="Folder" disabled=true children=[{_class="JiggleBoneList"},{_class="PhysicsShapeSphere" radius=0}]}
	]}}`)
	put_file(t, join(dir, "models", "kit.vmdl_prefab"), `{rootNode={_class="RootNode" children=[{_class="AttachmentList" children=[
		{_class="Attachment" name="socket" parent_bone="arm"},
		{_class="Attachment" name="other" parent_bone="unrelated"}
	]}]}}`)
	skeleton := model.Skeleton{bones = {{name = "arm", parent = -1, rest = model.TRANSFORM_IDENTITY}}, up_axis = .Z}
	mesh := model.Mesh{name = "panel", positions = {{0,0,0},{1,0,0},{0,1,1}}, indices = {0,1,2}, parts = {{count = 3, material = 0}}}
	put_file(t, join(dir, "models", "robot.dmx"), string(dmx.write_model(skeleton, {mesh}, {"metal"}, "robot", .Binary)))
	put_file(t, join(dir, "graphs", "robot.ag"), `{"parameters":[{"Name":"thrust","Type":"Float"},{"Name":"mode","Type":"ID"}]}`)
	put_file(t, join(dir, "materials", "metal.vmat"), `Layer0 { shader "shaders/metal.shader" TextureColor "[1 1 1 1]" }`)
	put_file(t, join(dir, "kit.sbproj"), `{"Title":"Kit","Type":"addon","Org":"local","Ident":"kit"}`)
	library := join(dir, "Libraries", "Coats", "Assets", "shaders")
	put_file(t, join(library, "metal.shader"), `#include "shared.hlsl"
	float4 Albedo < Attribute( "Coat" ); >;`)
	put_file(t, join(library, "shared.hlsl"), `[Attribute("Pattern")] Texture2D Detail;`)
	report, err := usecases.asset_check(adapters.os_services(), {path = path, contract = contract})
	defer usecases.asset_check_free(&report)
	testing.expect_value(t, err, "")
	testing.expect(t, len(report.findings) == 0, presenters.asset_check_text(&report))
	testing.expect(t, strings.contains(presenters.asset_check_text(&report), "Coat, Pattern"))
}

@(test)
asset_contract_reports_violations_including_present_optional_entries :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	path, contract := join(dir, "drone.vmdl"), join(dir, "rules.json")
	put_file(t, contract, `{
		"parameters":{"required":{"rpm":"float"},"optional":{"active":"bool","brake":"float"}},
		"attachments":{"required":["front"],"optional":["port","rear"]},
		"attributes":{"required":["Color"],"optional":["Tint"]},
		"bounds":true,"collision":true,"materials":true,"obsolete_nodes":true
	}`)
	put_file(t, path, `{rootNode={_class="RootNode" animation_graph_name="drive.ag" children=[
		{_class="Bone" name="root"},
		{_class="Attachment" name="front" parent_bone="root" disabled=true},
		{_class="Attachment" name="port" parent_bone="root" children=[{_class="AttachmentInfluence" parent_bone="missing"}]},
		{_class="RenderPrimitiveBox" dimensions=[1,0,1] material_name="frame.vmat"},
		{_class="PhysicsShapeList" children=[{_class="PhysicsShapeHull" hull_vertices=[[0,0,0],[1,0,0],[0,1,0],[1,1,0]]}]},
		{_class="MaterialGroup" remaps=[{from="frame.vmat" to="absent.vmat"}]},
		{_class="Softbody"}
	]}}`)
	put_file(t, join(dir, "drive.ag"), `{"parameters":[{"Name":"active","Type":"Float"}],"virtualParameters":[{"Name":"rpm","Type":"Float"}],"nodes":[{"ParameterName":"rpm"}]}`)
	put_file(t, join(dir, "frame.vmat"), `Layer0 { shader "frame.shader" TextureNormal "lost.png" }`)
	put_file(t, join(dir, "frame.shader"), `// Attribute("Color")
	float4 Color < Default4(1,1,1,1); >;`)
	report, err := usecases.asset_check(adapters.os_services(), {path = path, contract = contract})
	defer usecases.asset_check_free(&report)
	testing.expect_value(t, err, "")
	expected := [?]struct{kind: ac.Kind, ref: string}{
		{.Contract_Parameter, "rpm"}, {.Contract_Parameter, "active"},
		{.Contract_Attachment, "front"}, {.Contract_Attachment, "port"},
		{.Contract_Attribute, "Color"}, {.Contract_Bounds, "RenderPrimitiveBox"},
		{.Contract_Collision, "PhysicsShapeHull"}, {.Contract_Material, "absent.vmat"},
		{.Contract_Material, "lost.png"}, {.Obsolete_Node, "Softbody"},
	}
	testing.expect_value(t, len(report.findings), len(expected))
	for want in expected {
		matched := false
		for f in report.findings {
			matched ||= f.kind == want.kind && f.ref == want.ref && f.severity == .Error
		}
		testing.expect(t, matched, want.ref)
	}
	text := presenters.asset_check_json(&report)
	value, why, ok := jsondoc.parse(text)
	if !testing.expect(t, ok, why) {
		return
	}
	root := value.(jsondoc.Object)
	result, _ := jsondoc.get(root, "findings")
	testing.expect_value(t, len(result.(jsondoc.Array)), len(expected))
	testing.expect(t, strings.contains(text, "expected bool"))
	testing.expect(t, strings.contains(text, "missing bone 'missing'"))
}

@(test)
asset_contract_ignores_unrequested_checks_and_unexposed_options :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	dir := temp_folder(t)
	defer os.remove_all(dir)
	path, contract := join(dir, "bot.vmdl"), join(dir, "only.json")
	put_file(t, path, `{rootNode={_class="RootNode" children=[{_class="Prefab" target_file="unrelated.vmdl_prefab"},{_class="JiggleBoneList"}]}}`)
	put_file(t, contract, `{"parameters":{"optional":{"lights":"bool"}},"materials":false}`)
	s := adapters.os_services()
	report, err := usecases.asset_check(s, {path = path, contract = contract})
	defer usecases.asset_check_free(&report)
	testing.expect_value(t, err, "")
	testing.expect_value(t, len(report.findings), 0)
	put_file(t, contract, `{"parameters":{"required":{"lights":"bool"}}}`)
	missing, error := usecases.asset_check(s, {path = path, contract = contract})
	defer usecases.asset_check_free(&missing)
	testing.expect_value(t, error, "")
	if testing.expect_value(t, len(missing.findings), 1) {
		testing.expect_value(t, missing.findings[0].ref, "lights")
	}
}

@(test)
asset_contract_rejects_invalid_declarations_and_unreadable_graphs :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	for text in ([?]string{`{`, `{}`, `{"bounds":"true"}`, `{"collision":true,"collison":true}`, `{"parameters":{"required":{"x":[]}}}`, `{"parameters":{"required":{"x":"floaat"}}}`, `{"attributes":{"optional":"x"}}`, `{"attachments":{"required":["hook"],"optional":["hook"]}}`}) {
		_, why := ac.parse_contract(text)
		testing.expect(t, why != "", text)
	}
	dir := temp_folder(t)
	defer os.remove_all(dir)
	path, contract := join(dir, "bot.vmdl"), join(dir, "rules.json")
	put_file(t, path, `{rootNode={_class="RootNode" animation_graph_name="broken.ag"}}`)
	put_file(t, contract, `{"parameters":{"required":{"rpm":"float"}}}`)
	for kind in ([2]ac.Kind{.Missing_Reference, .Parse_Error}) {
		if kind == .Parse_Error {
			put_file(t, join(dir, "broken.ag"), `{"parameters":{}}`)
		}
		report, why := usecases.asset_check(adapters.os_services(), {path = path, contract = contract})
		defer usecases.asset_check_free(&report)
		testing.expect_value(t, why, "")
		if testing.expect_value(t, len(report.findings), 1) {
			testing.expect_value(t, report.findings[0].kind, kind)
		}
	}
}
