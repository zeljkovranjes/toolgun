package unityimport

import "core:fmt"
import "core:math"

import "../../jsondoc"
import uf "../../formats/unity"
import "../importer"

// The scene's skybox material as the use case read it: its name, whether it
// is Skybox/Procedural, and the colour and exposure it gives the sky
// (Skybox/Procedural's _SkyTint, _Exposure and _AtmosphereThickness; the
// cubemap, 6-sided and panoramic skyboxes' _Tint and _Exposure), colours
// gamma encoded as Unity keeps them.
Skybox :: struct {
	name:       string,
	procedural: bool,
	tint:       [4]f32,
	exposure:   f32,
	thickness:  f32,
	found:      bool,
}

// s&box's own sky, which every skybox becomes, tinted.
SBOX_SKY :: "materials/skybox/skybox_day_01.vmat"

// Skybox/Procedural's defaults: the sky s&box's default sky stands in for.
PROCEDURAL_DEFAULT_TINT :: [3]f32{0.5, 0.5, 0.5}
PROCEDURAL_DEFAULT_EXPOSURE :: 1.3

// Unity's procedural sky (Skybox-Procedural.shader's vertex stage, two
// samples through the atmosphere) seen 20° above the horizon with the sun
// 45° up, in linear colour, without the Rayleigh phase every sky shares.
// The tint picks the scattering wavelengths: 0.5 keeps Earth's (650, 570
// and 475 nm), less lengthens them, which scatters less and less blue.
procedural_sky :: proc(tint: [3]f32, exposure, thickness: f32) -> [3]f32 {
	OUTER :: 1.025
	CAMERA :: 0.0001
	MIE :: 0.0010
	SUN :: 20.0
	SCALE :: 1 / (OUTER - 1)
	SCALE_OVER_DEPTH :: SCALE / 0.25
	SAMPLES :: 2
	wavelength := [3]f32{0.65, 0.57, 0.475}
	scale :: proc(cosine: f32) -> f32 {
		x := 1 - cosine
		return 0.25 * math.exp(-0.00287 + x * (0.459 + x * (3.83 + x * (-6.80 + x * 5.25))))
	}
	rayleigh := 0.0025 * math.pow(max(thickness, 0), 2.5)
	inv_wavelength: [3]f32
	for i in 0 ..< 3 {
		w := wavelength[i] - 0.15 + 0.3 * (1 - clamp(tint[i], 0, 1))
		inv_wavelength[i] = 1 / (w * w * w * w)
	}
	up := math.sin(f32(math.PI / 9))
	eye := [3]f32{math.cos(f32(math.PI / 9)), up, 0}
	light := [3]f32{1 / math.SQRT_TWO, 1 / math.SQRT_TWO, 0}
	camera := [3]f32{0, 1 + CAMERA, 0}
	far := math.sqrt(OUTER * OUTER + up * up - 1) - up
	start_offset := math.exp(f32(SCALE_OVER_DEPTH * -CAMERA)) * scale(up)
	step := far / SAMPLES
	ray := eye * step
	at := camera + ray * 0.5
	front: [3]f32
	for _ in 0 ..< SAMPLES {
		height := math.sqrt(at.x * at.x + at.y * at.y + at.z * at.z)
		depth := math.exp(SCALE_OVER_DEPTH * (1 - height))
		light_angle := (light.x * at.x + light.y * at.y) / height
		eye_angle := (eye.x * at.x + eye.y * at.y) / height
		scatter: f32 = clamp(start_offset + depth * (scale(light_angle) - scale(eye_angle)), 0, 50)
		for i in 0 ..< 3 {
			front[i] += math.exp(-scatter * (inv_wavelength[i] * rayleigh + MIE) * 4 * math.PI) * depth * step * SCALE
		}
		at += ray
	}
	return exposure * front * inv_wavelength * rayleigh * SUN
}

// The tint that turns s&box's default sky into the skybox: for
// Skybox/Procedural, its sky against the default procedural sky's; for the
// textured skyboxes, _Tint (0.5 leaves the texture as it is) times _Exposure.
sky_tint :: proc(sky: Skybox) -> [3]f32 {
	t := [3]f32{sky.tint.r, sky.tint.g, sky.tint.b}
	if sky.procedural {
		reference := procedural_sky(PROCEDURAL_DEFAULT_TINT, PROCEDURAL_DEFAULT_EXPOSURE, 1)
		tinted := procedural_sky(t, sky.exposure, sky.thickness)
		return {clamp(tinted.r / reference.r, 0, 4), clamp(tinted.g / reference.g, 0, 4), clamp(tinted.b / reference.b, 0, 4)}
	}
	gain := sky.exposure / uf.srgb_to_linear(0.5)
	return {uf.srgb_to_linear(t.r) * gain, uf.srgb_to_linear(t.g) * gain, uf.srgb_to_linear(t.b) * gain}
}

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
			tint = sky_tint(sky)
			append(&notes, fmt.aprintf("the skybox (%s) is s&box's default sky, tinted (%.2f, %.2f, %.2f)", sky.name != "" ? sky.name : "a material", tint.r, tint.g, tint.b))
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
