package unreal

import "core:encoding/json"
import "core:strings"

// A level the helper wrote (<id>.map.json and its .bin): placed components
// with world transforms in Unreal's space, and landscapes as grids.

Map_Transform :: struct {
	position: [3]f32,
	rotation: [4]f32,
	scale:    [3]f32,
}

Map_Component :: struct {
	name:            string,
	class:           string,
	actor:           string,
	actor_class:     string,
	using transform: Map_Transform,
	// Static meshes: the mesh, its override materials ("" keeps the slot's)
	// and, for instanced ones, each instance relative to the component.
	mesh:            string,
	materials:       []string,
	instances:       []Map_Transform,
	shadows:         bool,
	// Lights: intensity in its units (Unitless, Candelas, Lumens or EV for
	// local lights, lux for the sun), sRGB colour 0..255, attenuation radius
	// and source size in centimetres, cone half angles in degrees.
	intensity:       f32,
	units:           string,
	color:           [3]f32,
	use_temperature: bool,
	temperature:     f32,
	radius:          f32,
	inner_cone:      f32,
	outer_cone:      f32,
	width:           f32,
	height:          f32,
	// Cameras: the horizontal field of view in degrees.
	fov:             f32,
	aspect:          f32,
	orthographic:    bool,
	ortho_width:     f32,
	// Decals: the material and the box's half size (depth along X).
	material:        string,
	size:            [3]f32,
	// Height fog.
	density:         f32,
}

Map_Layer :: struct {
	name:    string,
	weights: []u8,
}

// A landscape's vertices, row by row (x fastest) in its own frame: a vertex
// steps one unit along X or Y before the transform's scale; heights are
// 32768 at zero, 128 a unit.
Map_Landscape :: struct {
	name:            string,
	material:        string,
	using transform: Map_Transform,
	width, height:   int,
	heights:         []u16,
	layers:          []Map_Layer,
}

Map_File :: struct {
	name:       string,
	path:       string,
	packages:   int,
	components: []Map_Component,
	landscapes: []Map_Landscape,
}

// Reads a map.json; with bin nil, the landscapes' grids are left out.
read_map :: proc(data: []byte, bin: []byte, allocator := context.allocator) -> (m: Map_File, error: string) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil {
		return {}, "the level's JSON does not parse"
	}
	o := object(value)
	m.name = strings.clone(text(o["name"]))
	m.path = strings.clone(text(o["path"]))
	m.packages = integer(o["packages"], 1)
	list := array(o["components"])
	m.components = make([]Map_Component, len(list))
	for v, i in list {
		e := object(v)
		c := &m.components[i]
		c.name = strings.clone(text(e["name"]))
		c.class = strings.clone(text(e["class"]))
		c.actor = strings.clone(text(e["actor"]))
		c.actor_class = strings.clone(text(e["actor_class"]))
		c.transform = read_transform(e)
		c.mesh = strings.clone(text(e["mesh"]))
		mats := array(e["materials"])
		c.materials = make([]string, len(mats))
		for mv, k in mats {
			c.materials[k] = strings.clone(text(mv))
		}
		inst := array(e["instances"])
		c.instances = make([]Map_Transform, len(inst))
		for iv, k in inst {
			c.instances[k] = read_transform(object(iv))
		}
		c.shadows = boolean(e["shadows"])
		c.intensity = number(e["intensity"], 0)
		c.units = strings.clone(text(e["units"]))
		c.color = vec3(e["color"], 255)
		c.use_temperature = boolean(e["use_temperature"])
		c.temperature = number(e["temperature"], 6500)
		c.radius = number(e["radius"], 1000)
		c.inner_cone = number(e["inner_cone"], 0)
		c.outer_cone = number(e["outer_cone"], 44)
		c.width = number(e["width"], 64)
		c.height = number(e["height"], 64)
		c.fov = number(e["fov"], 90)
		c.aspect = number(e["aspect"], 1.777778)
		c.orthographic = boolean(e["orthographic"])
		c.ortho_width = number(e["ortho_width"], 512)
		c.material = strings.clone(text(e["material"]))
		c.size = vec3(e["size"], 0)
		c.density = number(e["density"], 0)
	}
	lands := array(o["landscapes"])
	m.landscapes = make([]Map_Landscape, len(lands))
	for v, i in lands {
		e := object(v)
		l := &m.landscapes[i]
		l.name = strings.clone(text(e["name"]))
		l.material = strings.clone(text(e["material"]))
		l.transform = read_transform(e)
		size := array(e["size"])
		if len(size) == 2 {
			l.width, l.height = integer(size[0]), integer(size[1])
		}
		layers := array(e["layers"])
		l.layers = make([]Map_Layer, len(layers))
		for lv, k in layers {
			lo := object(lv)
			l.layers[k].name = strings.clone(text(lo["name"]))
		}
		if bin == nil {
			continue
		}
		ok: bool
		l.heights, ok = range_of(u16, bin, e["heights"])
		if !ok || len(l.heights) != l.width * l.height {
			return {}, "a landscape's heights do not fit the level's .bin"
		}
		for lv, k in layers {
			l.layers[k].weights, ok = range_of(u8, bin, object(lv)["weights"])
			if !ok || len(l.layers[k].weights) != l.width * l.height {
				return {}, "a landscape layer's weights do not fit the level's .bin"
			}
		}
	}
	return m, ""
}

@(private)
read_transform :: proc(o: json.Object) -> Map_Transform {
	return {vec3(o["position"], 0), vec4(o["rotation"], {0, 0, 0, 1}), vec3(o["scale"], 1)}
}
