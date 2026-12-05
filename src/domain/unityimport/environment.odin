package unityimport

import "core:fmt"
import "core:math"

import "../../jsondoc"
import uf "../../formats/unity"
import "../importer"

// The scene's skybox material as the use case read it: its shader and the
// colour it tints the sky with (Skybox/Procedural's _SkyTint, the cubemap
// and 6-sided skyboxes' _Tint), gamma encoded as Unity keeps colours.
Skybox :: struct {
	shader: string,
	tint:   [4]f32,
	found:  bool,
}

// s&box's own sky, which every skybox becomes, tinted.
SBOX_SKY :: "materials/skybox/skybox_day_01.vmat"

// A scene's RenderSettings (class 104) as s&box components on one
// "Environment" object: the skybox as a tinted SkyBox2D lighting the scene,
// the ambient light (flat, or Trilight's three colours) as an AmbientLight,
// and fog as a GradientFog. Colours are gamma encoded in Unity; linear in
// s&box. Returns what was left out or approximated.
convert_environment :: proc(t: ^importer.Scene_Tree, settings: ^uf.Node, sky: Skybox, allocator := context.allocator) -> (notes: [dynamic]string) {
	context.allocator = allocator
	notes = make([dynamic]string)
	if settings == nil {
		return
	}
	linear :: proc(c: [4]f32) -> [3]f32 {
		return {uf.srgb_to_linear(c.r), uf.srgb_to_linear(c.g), uf.srgb_to_linear(c.b)}
	}
	o := importer.add_object(t, "Environment", -1)
	sky_ref := uf.ref_of(settings, "m_SkyboxMaterial")
	if sky_ref.file_id != 0 {
		tint := [3]f32{1, 1, 1}
		if sky.found {
			tint = linear(sky.tint)
			peak := max(tint.r, tint.g, tint.b, 0.001)
			tint /= peak
			append(&notes, fmt.aprintf("the skybox (%s) is s&box's default sky, tinted", sky.shader != "" ? sky.shader : "a material"))
		} else {
			append(&notes, "the skybox material is not in the source: s&box's default sky")
		}
		props := make(jsondoc.Object)
		jsondoc.set(&props, "SkyIndirectLighting", uf.int_of(settings, "m_AmbientMode", 0) == 0)
		jsondoc.set(&props, "SkyMaterial", string(SBOX_SKY))
		jsondoc.set(&props, "Tint", importer.color_text({tint.r, tint.g, tint.b, 1}))
		importer.add_component(t, o, "Sandbox.SkyBox2D", props)
	}
	// Ambient: 0 skybox (the sky lights the scene), 1 trilight, 3 flat,
	// 4 custom (a cubemap: the sky's).
	intensity := uf.f32_of(settings, "m_AmbientIntensity", 1)
	ambient: [3]f32
	switch uf.int_of(settings, "m_AmbientMode", 0) {
	case 1:
		// Trilight: sky above, equator at the sides, ground below; their
		// mean over a sphere weighs the equator double.
		top := linear(uf.color_of(settings, "m_AmbientSkyColor"))
		side := linear(uf.color_of(settings, "m_AmbientEquatorColor"))
		bottom := linear(uf.color_of(settings, "m_AmbientGroundColor"))
		ambient = (top + 2 * side + bottom) * 0.25 * intensity
		append(&notes, "the trilight ambient is one colour, the mean of its three")
	case 3:
		ambient = linear(uf.color_of(settings, "m_AmbientSkyColor")) * intensity
	}
	if ambient != {} {
		props := make(jsondoc.Object)
		jsondoc.set(&props, "Color", importer.color_text({ambient.r, ambient.g, ambient.b, 1}))
		importer.add_component(t, o, "Sandbox.AmbientLight", props)
	}
	if uf.bool_of(settings, "m_Fog") {
		color := linear(uf.color_of(settings, "m_FogColor"))
		start, end: f32
		density := max(uf.f32_of(settings, "m_FogDensity", 0.01), 0.0001)
		switch uf.int_of(settings, "m_FogMode", 3) {
		case 1:
			start = uf.f32_of(settings, "m_LinearFogStart", 0)
			end = uf.f32_of(settings, "m_LinearFogEnd", 300)
		case 2:
			// exp(-d x): 95% at 3 / d.
			end = 3 / density
		case:
			// exp(-(d x)^2): 95% at sqrt(3) / d.
			end = math.sqrt(f32(3)) / density
		}
		props := make(jsondoc.Object)
		jsondoc.set(&props, "Color", importer.color_text({color.r, color.g, color.b, 1}))
		jsondoc.set(&props, "EndDistance", jsondoc.Number(importer.num(end * INCHES_PER_METRE)))
		jsondoc.set(&props, "FalloffExponent", jsondoc.Number("1"))
		jsondoc.set(&props, "Height", jsondoc.Number(importer.num(1000 * INCHES_PER_METRE)))
		jsondoc.set(&props, "StartDistance", jsondoc.Number(importer.num(start * INCHES_PER_METRE)))
		jsondoc.set(&props, "VerticalFalloffExponent", jsondoc.Number("1"))
		importer.add_component(t, o, "Sandbox.GradientFog", props)
	}
	return
}
