package unrealimport

import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:strings"

import mat "../material"
import "../../domain/importer"
import "../../formats/unreal"
import "../../jsondoc"

// A level as an s&box scene: an object per placed component, at its world
// transform mirrored into s&box's space, under an object per actor.
//
// Light brightness: Unreal's local lights are in candelas (unitless values
// are 1/625 cd, lumens 1/4pi cd per steradian, EV100 2^(EV-3) cd), the sun in
// lux. s&box lights have no physical unit, so the default of each lands on
// s&box's default brightness of 1: UE4's default point light (5000 unitless,
// 8 cd) and its default sun (pi lux). A level lit at physical scale (a sun
// over 1000 lux, as the SunSky's 120 000 lux) is exposed as a camera would
// expose it: its sun lands on 2.5 and every light scales with it. The colour
// is sRGB, taken to linear and multiplied by the brightness (s&box's
// LightColor is HDR).

LIGHT_CANDELA_AT_ONE :: f32(8)
SUN_LUX_AT_ONE :: f32(math.PI)
PHYSICAL_SUN_LUX :: f32(1000)
PHYSICAL_SUN_BRIGHTNESS :: f32(2.5)

// What the importer made of the level's assets: each mesh's .vmdl, each
// material's .vmat (or .decal for a decal material), by package path.
Level_Assets :: struct {
	models:    map[string]string,
	materials: map[string]string,
	// Materials that draw nothing (translucent, clear everywhere).
	clear:     map[string]bool,
}

// A landscape on its way to a .terrain: a square heightmap (0..65535 over
// height inches), the splat map of its layers, and its object in the tree.
Level_Terrain :: struct {
	name:       string,
	object:     int,
	resolution: int,
	size:       f32,
	height:     f32,
	heights:    []u16,
	splat:      []u32,
	layers:     []string,
	material:   string,
}

Level_Result :: struct {
	tree:        importer.Scene_Tree,
	terrains:    [dynamic]Level_Terrain,
	renderers:   int,
	lights:      int,
	cameras:     int,
	decals:      int,
	// What every light's brightness was scaled by (1 unless physical scale).
	exposure:    f32,
	// Components left out, with why.
	left_out:    [dynamic]string,
}

// A quarter turn back about X (-90 degrees): an Unreal decal's frame as
// s&box's (see convert_level's DecalComponent).
DECAL_TURN :: quaternion128(quaternion(w = 0.70710678, x = -0.70710678, y = 0, z = 0))

convert_level :: proc(m: ^unreal.Map_File, assets: Level_Assets, allocator := context.allocator) -> (out: Level_Result) {
	context.allocator = allocator
	out.terrains = make([dynamic]Level_Terrain)
	out.left_out = make([dynamic]string)
	t := &out.tree
	actors := make(map[string]int, 64, context.temp_allocator)
	sky := false
	main_camera := false
	exposure := f32(1)
	for c in m.components {
		if c.class == "DirectionalLightComponent" && c.intensity > PHYSICAL_SUN_LUX {
			exposure = min(exposure, PHYSICAL_SUN_BRIGHTNESS * SUN_LUX_AT_ONE / c.intensity)
		}
	}
	out.exposure = exposure
	for &c in m.components {
		parent := -1
		if c.actor != "" {
			if a, ok := actors[c.actor]; ok {
				parent = a
			} else {
				parent = importer.add_object(t, c.actor, -1)
				actors[c.actor] = parent
			}
		}
		add :: proc(t: ^importer.Scene_Tree, parent: int, name: string, tr: unreal.Map_Transform) -> int {
			o := importer.add_object(t, name, parent)
			t.objects[o].position = to_sbox_position(tr.position)
			t.objects[o].rotation = to_sbox_rotation(tr.rotation)
			t.objects[o].scale = tr.scale
			return o
		}
		switch c.class {
		case "StaticMeshComponent", "InstancedStaticMeshComponent", "HierarchicalInstancedStaticMeshComponent", "FoliageInstancedStaticMeshComponent":
			model, has := assets.models[c.mesh]
			if c.mesh == "" {
				append(&out.left_out, fmt.aprintf("%s: %s has no mesh in the level or its blueprint (a construction script sets it, which is not run)", c.actor, c.name))
				continue
			}
			if !has || model == "" {
				append(&out.left_out, fmt.aprintf("%s: its mesh %s was not imported", c.actor, c.mesh))
				continue
			}
			// A sky dome (EngineSky's SM_SkySphere, SkySphere_*) encloses the
			// level; in s&box its unlit inside draws over everything in it. The
			// scene's sky is the SkyBox2D written for the level instead.
			if strings.contains(strings.to_lower(c.mesh, context.temp_allocator), "skysphere") {
				append(&out.left_out, fmt.aprintf("%s: the sky dome %s, left out: the scene has an s&box sky", c.actor, c.mesh))
				continue
			}
			// Every slot overridden with a material that draws nothing (UE's
			// intro room's "Blocking Volume": a cube whose M_Blocker fades in
			// only within 3 m of the camera, a warning on an invisible wall).
			if level_draws_nothing(c.materials, assets) {
				append(&out.left_out, fmt.aprintf("%s: its material %s draws nothing seen from 10 m (it fades in close up), left out", c.actor, c.materials[0]))
				continue
			}
			o := add(t, parent, c.name, c.transform)
			shadows := c.shadows
			if len(c.instances) == 0 {
				level_renderer(t, o, model, c.materials, assets, shadows)
				out.renderers += 1
				continue
			}
			// Each instance a child at its transform relative to the component.
			for inst, k in c.instances {
				child := importer.add_object(t, fmt.tprintf("%s_%d", c.name, k), o)
				t.objects[child].position = to_sbox_position(inst.position)
				t.objects[child].rotation = to_sbox_rotation(inst.rotation)
				t.objects[child].scale = inst.scale
				level_renderer(t, child, model, c.materials, assets, shadows)
				out.renderers += 1
			}
		case "PointLightComponent", "SpotLightComponent", "RectLightComponent":
			o := add(t, parent, c.name, c.transform)
			kind := importer.Light_Kind.Point
			inner, outer := c.inner_cone, c.outer_cone
			switch c.class {
			case "SpotLightComponent":
				kind = .Spot
			case "RectLightComponent":
				// s&box has no area light: a wide spot facing the same way.
				kind = .Spot
				inner, outer = 0, 80
				append(&out.left_out, fmt.aprintf("%s: a rect light, written as a spot light with an 80 degree cone", c.actor))
			}
			brightness := light_candelas(c.intensity, c.units) / LIGHT_CANDELA_AT_ONE * exposure
			type, props := importer.light(kind, light_linear(c.color) * brightness, c.radius * INCHES_PER_CENTIMETRE, inner, max(outer, inner), c.shadows)
			if c.use_temperature {
				jsondoc.set(&props, "Temperature", jsondoc.Number(importer.num(c.temperature)))
			}
			importer.add_component(t, o, type, props)
			out.lights += 1
		case "DirectionalLightComponent":
			o := add(t, parent, c.name, c.transform)
			type, props := importer.light(.Directional, light_linear(c.color) * (c.intensity / SUN_LUX_AT_ONE * exposure), 0, 0, 0, c.shadows)
			if c.use_temperature {
				jsondoc.set(&props, "Temperature", jsondoc.Number(importer.num(c.temperature)))
			}
			importer.add_component(t, o, type, props)
			out.lights += 1
		case "SkyLightComponent", "SkyAtmosphereComponent":
			if sky {
				continue
			}
			sky = true
			o := add(t, parent, "Sky", c.transform)
			props := make(jsondoc.Object)
			jsondoc.set(&props, "SkyIndirectLighting", true)
			jsondoc.set(&props, "Tint", string("1,1,1,1"))
			importer.add_component(t, o, "Sandbox.SkyBox2D", props)
		case "CameraComponent", "CineCameraComponent":
			o := add(t, parent, c.name, c.transform)
			ortho_height := c.ortho_width / max(c.aspect, 0.01) * INCHES_PER_CENTIMETRE
			type, props := importer.camera(c.fov, false, 1, 40000, c.orthographic, ortho_height, {0.1, 0.1, 0.1, 1}, !main_camera)
			main_camera = true
			importer.add_component(t, o, type, props)
			out.cameras += 1
		case "DecalComponent":
			decal, has := assets.materials[c.material]
			if !has || !strings.has_suffix(decal, ".decal") {
				append(&out.left_out, fmt.aprintf("%s: its decal material %s was not converted to a decal", c.actor, c.material))
				continue
			}
			o := add(t, parent, c.name, c.transform)
			// Unreal's DeferredDecal.usf takes a decal's UV from its box's
			// local position mapped to 0..1 and swizzled: U = z, V = y, so U
			// runs along +Z and V along +Y. Unreal's +Y is s&box's local -Y
			// (the mirror), so in s&box's frame V runs along -Y. s&box's
			// decals.slangh samples at 0.5 - position.yz: U along -Y, V
			// along -Z. The frame turned a quarter turn back about X makes
			// the new -Y the old +Z and the new -Z the old -Y: the same
			// picture the same way up, X (the projection) unchanged, and Y
			// and Z swapped (their scales and sizes too).
			t.objects[o].rotation = t.objects[o].rotation * DECAL_TURN
			s := t.objects[o].scale
			t.objects[o].scale = {s.x, s.z, s.y}
			props := make(jsondoc.Object)
			list := make(jsondoc.Array)
			append(&list, decal)
			jsondoc.set(&props, "Decals", list)
			// Unreal's DecalSize is the box's half size, its depth along X. s&box
			// multiplies Size by the .decal's own Width and Height.
			size := c.size * 2 * INCHES_PER_CENTIMETRE
			jsondoc.set(&props, "Size", strings.concatenate({importer.num(size.z / mat.DECAL_SIZE), ",", importer.num(size.y / mat.DECAL_SIZE)}))
			jsondoc.set(&props, "Depth", jsondoc.Number(importer.num(c.size.x * 2 * INCHES_PER_CENTIMETRE)))
			// Unreal draws a decal on whatever its box holds, facing either
			// way; s&box fades a surface that does not face back along the
			// decal's +X unless the attenuation is 0 (the intro room's path
			// decals point +X up, away from the floor they mark).
			jsondoc.set(&props, "AttenuationAngle", jsondoc.Number("0"))
			jsondoc.set(&props, "Rotation", jsondoc.Number("0"))
			jsondoc.set(&props, "Looped", false)
			jsondoc.set(&props, "Transient", false)
			jsondoc.set(&props, "LifeTime", jsondoc.Number("0"))
			importer.add_component(t, o, "Sandbox.Decal", props)
			out.decals += 1
		case "PlayerStartComponent", "CapsuleComponent":
			o := add(t, parent, "Spawn Point", c.transform)
			importer.add_component(t, o, "Sandbox.SpawnPoint", make(jsondoc.Object))
		case:
			append(&out.left_out, fmt.aprintf("%s: %s is not carried over", c.actor, c.class))
		}
	}
	for &l in m.landscapes {
		if terrain, ok := convert_landscape(&l, t); ok {
			terrain.material = l.material
			append(&out.terrains, terrain)
		} else {
			append(&out.left_out, fmt.aprintf("%s: the landscape has no heights", l.name))
		}
	}
	return
}

@(private)
level_renderer :: proc(t: ^importer.Scene_Tree, o: int, model: string, overrides: []string, assets: Level_Assets, shadows: bool) {
	type, props := importer.model_renderer(model, cast_shadows = shadows)
	indexed := make(jsondoc.Object)
	for path, slot in overrides {
		if path == "" {
			continue
		}
		if vmat, has := assets.materials[path]; has && vmat != "" {
			jsondoc.set(&indexed, fmt.aprint(slot), vmat)
		}
	}
	if len(indexed) > 0 {
		materials := make(jsondoc.Object)
		jsondoc.set(&materials, "indexed", indexed)
		jsondoc.set(&props, "Materials", materials)
	}
	importer.add_component(t, o, type, props)
}

// Whether every slot is overridden with a material that draws nothing.
@(private)
level_draws_nothing :: proc(overrides: []string, assets: Level_Assets) -> bool {
	if len(overrides) == 0 {
		return false
	}
	for path in overrides {
		if path == "" || !assets.clear[path] {
			return false
		}
	}
	return true
}

// An sRGB colour (0..255) as linear.
light_linear :: proc(c: [3]f32) -> [3]f32 {
	out: [3]f32
	for k in 0 ..< 3 {
		v := c[k] / 255
		out[k] = v <= 0.04045 ? v / 12.92 : math.pow((v + 0.055) / 1.055, 2.4)
	}
	return out
}

// A local light's intensity in candelas from Unreal's units.
light_candelas :: proc(intensity: f32, units: string) -> f32 {
	switch units {
	case "Candelas":
		return intensity
	case "Lumens":
		return intensity / (4 * math.PI)
	case "EV":
		return math.pow(2, intensity - 3)
	}
	return intensity / 625
}

// A landscape's grid as a square s&box terrain: the grid resampled to a
// power of two covering it (the rest of the square at the lowest height), the
// terrain object at the grid's corner. s&box's terrain runs +X and +Y from
// its object; the mirror turns Unreal's +Y rows into s&box's -Y, so rows are
// read from the far edge and the object sits at that edge.
convert_landscape :: proc(l: ^unreal.Map_Landscape, t: ^importer.Scene_Tree) -> (out: Level_Terrain, ok: bool) {
	if l.width < 2 || l.height < 2 || len(l.heights) != l.width * l.height {
		return {}, false
	}
	low, high := u16(65535), u16(0)
	for h in l.heights {
		low = min(low, h)
		high = max(high, h)
	}
	if high <= low {
		high = low + 1
	}
	quads := max(l.width, l.height) - 1
	resolution := 1
	for resolution < quads + 1 {
		resolution *= 2
	}
	// Unreal: a vertex a unit apart before scale; height units 1/128 before scale.
	cell := l.scale.x * INCHES_PER_CENTIMETRE * f32(quads) / f32(resolution - 1)
	out.resolution = resolution
	out.size = cell * f32(resolution)
	out.height = f32(high - low) / 128 * l.scale.z * INCHES_PER_CENTIMETRE
	out.heights = make([]u16, resolution * resolution)
	span := f32(high - low)
	sample :: proc(l: ^unreal.Map_Landscape, x, y: f32) -> f32 {
		x0 := clamp(int(x), 0, l.width - 1)
		y0 := clamp(int(y), 0, l.height - 1)
		x1, y1 := min(x0 + 1, l.width - 1), min(y0 + 1, l.height - 1)
		fx, fy := x - f32(x0), y - f32(y0)
		a := math.lerp(f32(l.heights[y0 * l.width + x0]), f32(l.heights[y0 * l.width + x1]), fx)
		b := math.lerp(f32(l.heights[y1 * l.width + x0]), f32(l.heights[y1 * l.width + x1]), fx)
		return math.lerp(a, b, fy)
	}
	// s&box's row r runs at local y = r cells; Unreal's row (height - 1 - y).
	step := f32(quads) / f32(resolution - 1)
	top := f32(l.height - 1)
	for r in 0 ..< resolution {
		uy := top - f32(r) * step
		for x in 0 ..< resolution {
			ux := f32(x) * step
			v := f32(low)
			if ux <= f32(l.width - 1) && uy >= 0 {
				v = sample(l, ux, uy)
			}
			out.heights[r * resolution + x] = u16(clamp((v - f32(low)) / span * 65535, 0, 65535))
		}
	}
	// Layers: the strongest as the base texture, the next as the overlay,
	// blended by their share (s&box keeps two per texel).
	out.layers = make([]string, min(len(l.layers), 32))
	for layer, k in l.layers[:len(out.layers)] {
		out.layers[k] = layer.name
	}
	out.splat = make([]u32, resolution * resolution)
	if len(out.layers) > 0 {
		for r in 0 ..< resolution {
			uy := int(math.round(top - f32(r) * step))
			for x in 0 ..< resolution {
				ux := int(math.round(f32(x) * step))
				if ux >= l.width || uy < 0 || uy >= l.height {
					continue
				}
				first, second := -1, -1
				for layer, k in l.layers[:len(out.layers)] {
					w := layer.weights[uy * l.width + ux]
					if first < 0 || w > l.layers[first].weights[uy * l.width + ux] {
						second = first
						first = k
					} else if second < 0 || w > l.layers[second].weights[uy * l.width + ux] {
						second = k
					}
				}
				packed := u32(first)
				if second >= 0 {
					a := f32(l.layers[first].weights[uy * l.width + ux])
					b := f32(l.layers[second].weights[uy * l.width + ux])
					blend := a + b > 0 ? b / (a + b) : 0
					packed |= u32(second) << 5 | u32(math.round(blend * 255)) << 10
				}
				out.splat[r * resolution + x] = packed
			}
		}
	}
	// The object at the grid's far (+Y in Unreal) corner at the lowest height.
	q := quaternion(w = l.rotation.w, x = l.rotation.x, y = l.rotation.y, z = l.rotation.z)
	corner := [3]f32{0, top * l.scale.y, (f32(low) - 32768) / 128 * l.scale.z}
	world := linalg.quaternion128_mul_vector3(q, corner) + l.position
	out.name = l.name
	out.object = importer.add_object(t, l.name, -1)
	t.objects[out.object].position = to_sbox_position(world)
	t.objects[out.object].rotation = to_sbox_rotation(l.rotation)
	return out, true
}
