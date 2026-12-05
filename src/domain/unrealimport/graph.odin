package unrealimport

import "base:runtime"
import "core:fmt"
import "core:mem/virtual"
import "core:math"
import "core:slice"
import "core:strings"

import mat "../material"
import "../../formats/model"
import "../../formats/texture"
import "../../formats/unreal"

// Unreal's material graphs baked into textures: what an editor material
// computes per pixel from its textures (a mask's channels choosing between
// parameter colours, a tint, a roughness blend) is computed here over the
// material's UV space, at the size of the largest texture it samples, so
// s&box gets plain colour, normal, roughness, metalness, occlusion, emissive
// and opacity maps. An input that comes out the same everywhere stays a
// factor. Nodes that depend on the view, the world or time are taken at a
// neutral value (no fresnel, no camera fade, time 0, white vertex colour);
// the bake says which.

// The textures a bake reads, by package path.
Texture_Loader :: struct {
	procedure: proc(data: rawptr, path: string) -> (t: Bake_Texture, ok: bool),
	data:      rawptr,
}

// A material function's graph, by package path.
Function_Loader :: struct {
	procedure: proc(data: rawptr, path: string) -> ^unreal.Graph,
	data:      rawptr,
}

Bake_Texture :: struct {
	image:   model.Image,
	srgb:    bool,
	// A normal map (TC_Normalmap): its blue is rebuilt from red and green.
	normal:  bool,
	// How u and v outside 0..1 read the texture (the texture asset's own).
	address: [2]Texture_Address,
}

Texture_Address :: enum u8 {
	Wrap,
	Clamp,
	Mirror,
}

// A texture's AddressX or AddressY (TA_Wrap when empty).
texture_address :: proc(s: string) -> Texture_Address {
	switch s {
	case "TA_Clamp":
		return .Clamp
	case "TA_Mirror":
		return .Mirror
	}
	return .Wrap
}

// One material input's result: a constant, or an image (RGBA8, sRGB for
// colour, linear for the rest).
Baked :: struct {
	constant: [4]f32,
	image:    model.Image,
	// An image's largest linear value: an emissive brighter than 1 is stored
	// divided by it, and it becomes the material's emissive strength.
	peak:     f32,
	// It is a texture file as it is (a normal map wired straight in).
	file:     string,
	wired:    bool,
}

Bake_Result :: struct {
	base_color: Baked,
	metallic:   Baked,
	specular:   Baked,
	roughness:  Baked,
	normal:     Baked,
	emissive:   Baked,
	opacity:    Baked,
	mask:       Baked,
	occlusion:  Baked,
	// WorldPosition was read across a world tile (a world-aligned bake).
	world_aligned: bool,
	notes:      [dynamic]string,
}

// The longest side a bake is made at.
BAKE_LIMIT :: 2048

// The size a graph made from UVs alone (no texture) is baked at.
BAKE_PROCEDURAL :: 1024

// A world-aligned bake (a terrain's) spans one terrain tile, in Unreal's
// centimetres: the tile s&box's terrain repeats the baked image over.
WORLD_TILE_CM :: f32(mat.TERRAIN_TILE_UNITS * 2.54)

// Where the bake's camera stands: this high above the surface, in cm.
CAMERA_HEIGHT_CM :: f32(1000)

// Pixels a band of rows holds: the graph is evaluated a band at a time, so a
// node's per-pixel value takes 2 MB however large the bake.
BAKE_BAND_PIXELS :: 1 << 17

// A value flowing along a wire: count components (1 to 4), the same
// everywhere (pixels nil) or one per pixel.
@(private)
Value :: struct {
	count:    int,
	constant: [4]f32,
	pixels:   [][4]f32,
}

@(private)
Function_Frame :: struct {
	graph:  ^unreal.Graph,
	// The call's inputs as values in its own order, each one's FunctionInput
	// Id (see function_entry) and whether it was given (else its preview
	// applies).
	inputs: []Value,
	ids:    []string,
	given:  []bool,
	memo:   map[string]Value,
}

@(private)
Baker :: struct {
	chain:     []^unreal.Material,
	textures:  Texture_Loader,
	functions: Function_Loader,
	width:     int,
	height:    int,
	// The band of rows being evaluated.
	y0:        int,
	rows:      int,
	// What outlives a band: textures read, notes.
	allocator: runtime.Allocator,
	cache:     map[string]Bake_Texture,
	missing:   map[string]bool,
	notes:     ^[dynamic]string,
	noted:     map[string]bool,
	depth:     int,
	// A used input reads the UVs.
	uses_uv:   bool,
	// WorldPosition reads a point across one world tile (from the UVs), not 0.
	world:     bool,
	world_read: bool,
}

// Bakes a material: chain is the instance and its parents, child first, the
// last being the material whose graph this is. The graph is evaluated a band
// of rows at a time, each band's values freed before the next. world bakes
// WorldPosition across one world tile (a terrain's material), else it is 0.
bake_material :: proc(graph: ^unreal.Graph, chain: []^unreal.Material, textures: Texture_Loader, functions: Function_Loader, allocator := context.allocator, world := false) -> (result: Bake_Result) {
	context.allocator = allocator
	result.notes = make([dynamic]string)
	b := Baker {
		chain     = chain,
		textures  = textures,
		functions = functions,
		allocator = allocator,
		cache     = make(map[string]Bake_Texture, 8, context.temp_allocator),
		missing   = make(map[string]bool, 8, context.temp_allocator),
		notes     = &result.notes,
		noted     = make(map[string]bool, 8, context.temp_allocator),
		world     = world,
	}
	// The size: the largest texture the used inputs reach.
	visited := make(map[string]bool, 64, context.temp_allocator)
	for key in OUTPUT_KEYS {
		if input, ok := graph.inputs[key]; ok {
			measure(&b, graph, input.node, &visited)
		}
	}
	if b.width == 0 {
		// Made from UVs alone (a decal's dashes or circle): baked at a size
		// that keeps its shapes' edges.
		b.width, b.height = 1, 1
		if b.uses_uv {
			b.width, b.height = BAKE_PROCEDURAL, BAKE_PROCEDURAL
		}
	}
	outputs := [?]Bake_Output {
		{"BaseColor", .Color, &result.base_color},
		{"Metallic", .Grey, &result.metallic},
		{"Specular", .Grey, &result.specular},
		{"Roughness", .Grey, &result.roughness},
		{"EmissiveColor", .Color, &result.emissive},
		{"Opacity", .Grey, &result.opacity},
		{"OpacityMask", .Grey, &result.mask},
		{"AmbientOcclusion", .Grey, &result.occlusion},
		{"Normal", .Normal, &result.normal},
	}
	// A normal map wired straight in stays the file it is.
	if input, ok := graph.inputs["Normal"]; ok {
		node, has := graph.nodes[input.node]
		if has && is_sample(node.class) && input.output == 0 && !has_wire(node, "Coordinates") {
			if path := sample_texture(&b, node); path != "" {
				result.normal = {wired = true, file = path}
			}
		}
	}
	bake_bands(&b, graph, outputs[:], 1)
	// An emissive brighter than 1 (UE's HDR glow) would clip to white: it is
	// baked again divided by its peak, which becomes the strength.
	if e := &result.emissive; e.image.pixels != nil && e.peak > 1 {
		bake_bands(&b, graph, outputs[4:5], 1 / e.peak)
	}
	result.world_aligned = b.world_read
	return
}

@(private)
Bake_Output :: struct {
	key:  string,
	kind: Output_Kind,
	to:   ^Baked,
}

// Evaluates outputs over the image a band of rows at a time; colour images
// are multiplied by scale before they are stored.
@(private)
bake_bands :: proc(b: ^Baker, graph: ^unreal.Graph, outputs: []Bake_Output, scale: f32) {
	allocator := b.allocator
	band: virtual.Arena
	if virtual.arena_init_growing(&band) != nil {
		return
	}
	defer virtual.arena_destroy(&band)
	b.rows = max(1, BAKE_BAND_PIXELS / b.width)
	for b.y0 = 0; b.y0 < b.height; b.y0 += b.rows {
		b.rows = min(b.rows, b.height - b.y0)
		context.allocator = virtual.arena_allocator(&band)
		frame := Function_Frame{graph = graph, memo = make(map[string]Value, 64)}
		for o in outputs {
			input, ok := graph.inputs[o.key]
			if !ok || o.to.file != "" {
				continue
			}
			// The first band says whether it is the same everywhere: a value
			// is per pixel by what it is made of, not by its numbers.
			if b.y0 > 0 && o.to.image.pixels == nil {
				continue
			}
			v := evaluate_input(b, &frame, input)
			o.to.wired = true
			if v.pixels == nil {
				o.to.constant = widen(v)
				continue
			}
			if o.to.image.pixels == nil {
				o.to.image = {width = b.width, height = b.height, pixels = make([]u8, b.width * b.height * 4, allocator)}
			}
			o.to.peak = max(o.to.peak, encode(b, v, o.kind, scale, &o.to.image))
		}
		context.allocator = allocator
		virtual.arena_free_all(&band)
	}
}

@(private)
OUTPUT_KEYS := [?]string{"BaseColor", "Metallic", "Specular", "Roughness", "Normal", "EmissiveColor", "Opacity", "OpacityMask", "AmbientOcclusion"}

@(private)
Output_Kind :: enum u8 {
	Color,
	Grey,
	Normal,
}

// Turns a bake into a material for the Material converter: baked images go
// into embedded (by key), textures used as they are by their file.
material_from_bake :: proc(name, source: string, m: ^unreal.Material, r: ^Bake_Result, key_prefix: string, embedded: ^map[string][]byte, texture_file: proc(data: rawptr, path: string) -> string, data: rawptr, allocator := context.allocator) -> mat.Material {
	context.allocator = allocator
	out := mat.MATERIAL_DEFAULT
	out.notes = make([dynamic]string)
	out.name = name
	out.source = source
	out.format = .Unreal
	out.origin = strings.concatenate({"Unreal ", m.class, " (graph baked)"})
	out.normal_convention = .DirectX
	put :: proc(key_prefix, suffix: string, img: model.Image, grey: bool, embedded: ^map[string][]byte) -> string {
		key := strings.concatenate({"embedded:", key_prefix, "_", suffix, ".png"})
		// Read back once by the converter, which writes the final file.
		embedded[key] = texture.encode_png(img, grey = grey, fast = true)
		return key
	}
	if r.base_color.image.pixels != nil {
		out.color = mat.map_of(put(key_prefix, "color", r.base_color.image, false, embedded))
	} else if r.base_color.wired {
		c := r.base_color.constant
		out.color_factor = {c.r, c.g, c.b, 1}
	}
	if r.metallic.image.pixels != nil {
		out.metalness = mat.map_of(put(key_prefix, "metal", r.metallic.image, true, embedded), .R)
		out.metalness_factor = 1
	} else {
		out.metalness_factor = clamp(r.metallic.constant.r, 0, 1)
	}
	if r.roughness.image.pixels != nil {
		out.roughness = mat.map_of(put(key_prefix, "rough", r.roughness.image, true, embedded), .R)
		out.roughness_factor = 1
	} else {
		out.roughness_factor = r.roughness.wired ? clamp(r.roughness.constant.r, 0, 1) : 0.5
	}
	if r.occlusion.image.pixels != nil {
		out.occlusion = mat.map_of(put(key_prefix, "ao", r.occlusion.image, true, embedded), .R)
	}
	if r.normal.file != "" {
		out.normal = mat.map_of(texture_file(data, r.normal.file))
	} else if r.normal.image.pixels != nil {
		out.normal = mat.map_of(put(key_prefix, "normal", r.normal.image, false, embedded))
	}
	if r.emissive.image.pixels != nil && r.emissive.peak > 0 {
		out.emissive = mat.map_of(put(key_prefix, "emissive", r.emissive.image, false, embedded))
		out.emissive_color = {1, 1, 1}
		out.emissive_strength = max(1, r.emissive.peak)
	} else if c := r.emissive.constant; r.emissive.wired && (c.r > 0.001 || c.g > 0.001 || c.b > 0.001) {
		out.emissive_color = c.rgb
	}
	switch m.blend_mode {
	case "BLEND_Masked":
		if r.mask.image.pixels != nil {
			out.blend = .Mask
			out.alpha_cutoff = m.opacity_mask_clip
			out.opacity = mat.map_of(put(key_prefix, "mask", r.mask.image, true, embedded), .R)
		} else if r.mask.wired && r.mask.constant.r < m.opacity_mask_clip {
			append(&out.notes, "its opacity mask is under the clip value everywhere: it would not draw; kept opaque")
		}
	case "BLEND_Translucent", "BLEND_AlphaComposite", "BLEND_AlphaHoldout":
		out.blend = .Translucent
		// An opacity image clear everywhere (a fade that shows only close
		// up, seen from the bake's camera) is a constant 0: nothing draws.
		if r.opacity.image.pixels != nil && r.opacity.peak > 0.5 / 255 {
			out.opacity = mat.map_of(put(key_prefix, "opacity", r.opacity.image, true, embedded), .R)
		} else if r.opacity.wired {
			out.color_factor.a = r.opacity.image.pixels != nil ? 0 : clamp(r.opacity.constant.r, 0, 1)
		}
	case "BLEND_Additive":
		out.blend = .Additive
	}
	out.double_sided = m.two_sided
	if strings.contains(m.domain, "Decal") {
		out.hint = .Decal
	}
	if strings.contains(m.shading, "Unlit") {
		out.hint = .Unlit
		out.unlit = true
	}
	for n in r.notes {
		append(&out.notes, strings.clone(n))
	}
	if r.world_aligned {
		out.world_aligned = true
		append(&out.notes, "its world-aligned pattern is baked over one 2 m terrain tile")
	}
	return out
}

// ---- sizing -----------------------------------------------------------------------------------

@(private)
measure :: proc(b: ^Baker, g: ^unreal.Graph, name: string, visited: ^map[string]bool) {
	if visited[name] {
		return
	}
	visited[name] = true
	node, ok := g.nodes[name]
	if !ok {
		return
	}
	if node.class == "TextureCoordinate" || b.world && node.class == "WorldPosition" {
		b.uses_uv = true
	}
	if is_sample(node.class) {
		if path := sample_texture(b, node); path != "" {
			if t, has := load_texture(b, path); has {
				b.width = max(b.width, min(t.image.width, BAKE_LIMIT))
				b.height = max(b.height, min(t.image.height, BAKE_LIMIT))
			}
		}
	}
	if node.class == "NamedRerouteUsage" {
		measure(b, g, declaration_name(node), visited)
	}
	if node.class == "MaterialFunctionCall" {
		if fg := function_graph(b, node); fg != nil {
			sub := make(map[string]bool, 16, context.temp_allocator)
			for n in fg.nodes {
				measure(b, fg, n, &sub)
			}
		}
	}
	for _, v in node.properties {
		if input, wired := unreal.read_input(v); wired {
			measure(b, g, input.node, visited)
		}
	}
	wires, wired := unreal.node_function_inputs(node, context.temp_allocator)
	for w, i in wires {
		if wired[i] {
			measure(b, g, w.node, visited)
		}
	}
}

// ---- evaluation -------------------------------------------------------------------------------

@(private)
evaluate_input :: proc(b: ^Baker, frame: ^Function_Frame, input: unreal.Graph_Input) -> Value {
	v := evaluate_node(b, frame, input.node, input.output)
	if !input.masked {
		return v
	}
	// The channels the wire takes, in order.
	picks: [4]int
	n := 0
	for on, c in input.mask {
		if on && c < max(v.count, 1) {
			picks[n] = c
			n += 1
		}
	}
	if n == 0 || n == v.count && picks == {0, 1, 2, 3} {
		return v
	}
	return swizzle(v, picks[:n])
}

@(private)
evaluate_node :: proc(b: ^Baker, frame: ^Function_Frame, name: string, output: int) -> Value {
	key := fmt.tprintf("%s#%d", name, output)
	if v, ok := frame.memo[key]; ok {
		return v
	}
	node, ok := frame.graph.nodes[name]
	if !ok {
		return scalar(0)
	}
	b.depth += 1
	defer b.depth -= 1
	if b.depth > 256 {
		note(b, "the graph is too deep to bake (a loop?)")
		return scalar(0)
	}
	v := compute(b, frame, name, node, output)
	frame.memo[key] = v
	return v
}

// The value wired into a node's input, or fallback when nothing is.
@(private)
wire :: proc(b: ^Baker, frame: ^Function_Frame, node: unreal.Graph_Node, key: string, fallback: Value) -> Value {
	input, ok := unreal.node_input(node, key)
	if !ok {
		return fallback
	}
	return evaluate_input(b, frame, input)
}

@(private)
has_wire :: proc(node: unreal.Graph_Node, key: string) -> bool {
	_, ok := unreal.node_input(node, key)
	return ok
}

@(private)
compute :: proc(b: ^Baker, frame: ^Function_Frame, name: string, node: unreal.Graph_Node, output: int) -> Value {
	n := node
	switch n.class {
	case "Constant":
		return scalar(unreal.node_number(n, "R"))
	case "Constant2Vector":
		return vector(2, {unreal.node_number(n, "R"), unreal.node_number(n, "G"), 0, 0})
	case "Constant3Vector":
		return channel_out(vector(3, unreal.node_color(n, "Constant", {0, 0, 0, 1})), output)
	case "Constant4Vector":
		return channel_out(vector(4, unreal.node_color(n, "Constant", {0, 0, 0, 1})), output)
	case "ScalarParameter":
		v := unreal.node_number(n, "DefaultValue")
		if p, found := scalar_parameter(b, unreal.node_text(n, "ParameterName")); found {
			v = p
		}
		return scalar(v)
	case "VectorParameter":
		c := unreal.node_color(n, "DefaultValue", {0, 0, 0, 1})
		if p, found := vector_parameter(b, unreal.node_text(n, "ParameterName")); found {
			c = p
		}
		v := vector(4, c)
		if output == 0 {
			return vector(3, c)
		}
		return channel_out(v, output)
	case "StaticSwitchParameter", "StaticSwitch":
		on := unreal.node_bool(n, "DefaultValue")
		if n.class == "StaticSwitchParameter" {
			if p, found := switch_parameter(b, unreal.node_text(n, "ParameterName")); found {
				on = p
			}
		} else if has_wire(n, "Value") {
			on = wire(b, frame, n, "Value", scalar(0)).constant.r != 0
		}
		return wire(b, frame, n, on ? "A" : "B", scalar(0))
	case "StaticBool", "StaticBoolParameter":
		v := unreal.node_bool(n, "Value") || unreal.node_bool(n, "DefaultValue")
		if n.class == "StaticBoolParameter" {
			if p, found := switch_parameter(b, unreal.node_text(n, "ParameterName")); found {
				v = p
			}
		}
		return scalar(v ? 1 : 0)
	case "Reroute", "NamedRerouteDeclaration":
		return wire(b, frame, n, "Input", scalar(0))
	case "NamedRerouteUsage":
		return evaluate_node(b, frame, declaration_name(n), 0)
	case "TextureSample", "TextureSampleParameter2D", "TextureSampleParameter":
		return sample(b, frame, n, output)
	case "TextureCoordinate":
		return texcoord(b, n)
	case "Multiply":
		return binary(b, wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA"))), wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 1))), .Mul)
	case "Add":
		return binary(b, wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA"))), wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 1))), .Add)
	case "Subtract":
		return binary(b, wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA", 1))), wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 1))), .Sub)
	case "Divide":
		return binary(b, wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA", 1))), wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 2))), .Div)
	case "Min":
		return binary(b, wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA"))), wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 1))), .Min)
	case "Max":
		return binary(b, wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA"))), wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 1))), .Max)
	case "Power":
		return binary(b, wire(b, frame, n, "Base", scalar(0)), wire(b, frame, n, "Exponent", scalar(unreal.node_number(n, "ConstExponent", 2))), .Pow)
	case "LinearInterpolate":
		a := wire(b, frame, n, "A", scalar(unreal.node_number(n, "ConstA")))
		c := wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB", 1)))
		t := wire(b, frame, n, "Alpha", scalar(unreal.node_number(n, "ConstAlpha", 0.5)))
		return lerp_values(b, a, c, t)
	case "OneMinus":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return 1 - x})
	case "Saturate":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return clamp(x, 0, 1)})
	case "Abs":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return abs(x)})
	case "Floor":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return math.floor(x)})
	case "Ceil":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return math.ceil(x)})
	case "Frac":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return x - math.floor(x)})
	case "Sign":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return x > 0 ? 1 : x < 0 ? -1 : 0})
	case "SquareRoot":
		return unary(b, wire(b, frame, n, "Input", scalar(0)), proc(x: f32) -> f32 {return math.sqrt(max(x, 0))})
	case "Clamp":
		x := wire(b, frame, n, "Input", scalar(0))
		lo := wire(b, frame, n, "Min", scalar(unreal.node_number(n, "MinDefault", 0)))
		hi := wire(b, frame, n, "Max", scalar(unreal.node_number(n, "MaxDefault", 1)))
		return binary(b, binary(b, x, lo, .Max), hi, .Min)
	case "ComponentMask":
		v := wire(b, frame, n, "Input", scalar(0))
		picks: [4]int
		k := 0
		for key, c in ([4]string{"R", "G", "B", "A"}) {
			if unreal.node_bool(n, key) && c < v.count {
				picks[k] = c
				k += 1
			}
		}
		if k == 0 {
			return scalar(0)
		}
		return swizzle(v, picks[:k])
	case "AppendVector":
		return append_values(b, wire(b, frame, n, "A", scalar(0)), wire(b, frame, n, "B", scalar(0)))
	case "Desaturation":
		v := wire(b, frame, n, "Input", scalar(0))
		f := wire(b, frame, n, "Fraction", scalar(1))
		lum := unreal.node_color(n, "LuminanceFactors", {0.3, 0.59, 0.11, 0})
		grey := dot_const(b, v, lum.rgb)
		return lerp_values(b, v, broadcast(grey, v.count), f)
	case "DotProduct":
		return dot_values(b, wire(b, frame, n, "A", scalar(0)), wire(b, frame, n, "B", scalar(0)))
	case "Length":
		v := wire(b, frame, n, "Input", scalar(0))
		return unary(b, dot_values(b, v, v), proc(x: f32) -> f32 {return math.sqrt(max(x, 0))})
	case "Distance":
		d := binary(b, wire(b, frame, n, "A", scalar(0)), wire(b, frame, n, "B", scalar(0)), .Sub)
		return unary(b, dot_values(b, d, d), proc(x: f32) -> f32 {return math.sqrt(max(x, 0))})
	case "ConstantBiasScale":
		v := wire(b, frame, n, "Input", scalar(0))
		v = binary(b, v, scalar(unreal.node_number(n, "Bias", 1)), .Add)
		return binary(b, v, scalar(unreal.node_number(n, "Scale", 0.5)), .Mul)
	case "Normalize":
		v := wire(b, frame, n, "VectorInput", scalar(0))
		len_v := unary(b, dot_values(b, v, v), proc(x: f32) -> f32 {return x > 1e-12 ? 1 / math.sqrt(x) : 0})
		return binary(b, v, len_v, .Mul)
	case "Sine", "Cosine":
		period := unreal.node_number(n, "Period", 1)
		v := wire(b, frame, n, "Input", scalar(0))
		scale := period > 0 ? 2 * math.PI / period : 1
		v = binary(b, v, scalar(scale), .Mul)
		if n.class == "Sine" {
			return unary(b, v, proc(x: f32) -> f32 {return math.sin(x)})
		}
		return unary(b, v, proc(x: f32) -> f32 {return math.cos(x)})
	case "If":
		a := wire(b, frame, n, "A", scalar(0))
		c := wire(b, frame, n, "B", scalar(unreal.node_number(n, "ConstB")))
		greater := wire(b, frame, n, "AGreaterThanB", scalar(0))
		less := wire(b, frame, n, "ALessThanB", scalar(0))
		equal := wire(b, frame, n, "AEqualsB", greater)
		return if_values(b, a, c, greater, equal, less, unreal.node_number(n, "EqualsThreshold", 0.00001))
	case "Panner":
		note(b, "a Panner is baked at time 0")
		return wire(b, frame, n, "Coordinate", texcoord(b, {}))
	case "VertexColor":
		note(b, "vertex colour is taken as white")
		return channel_out(vector(4, {1, 1, 1, 1}), output == 0 ? 6 : output)
	case "Fresnel":
		note(b, "fresnel is taken as 0 (seen face on)")
		return scalar(0)
	case "WorldPosition":
		if b.world {
			return world_position(b)
		}
		note(b, "WorldPosition is taken as 0")
		return scalar(0)
	case "CameraPositionWS":
		// The camera 10 m above the surface: a fade by distance shows as it
		// does from where a player stands, not from inside the surface.
		note(b, "the camera is taken as 10 m above the surface")
		return vector(3, {0, 0, CAMERA_HEIGHT_CM, 0})
	case "Time", "ObjectPositionWS", "ActorPositionWS", "PixelDepth", "SceneDepth", "IsFirstPerson", "PerInstanceRandom", "ObjectRadius", "DistanceToNearestSurface", "DepthFade":
		note(b, fmt.tprintf("%s is taken as 0", n.class))
		return scalar(0)
	case "CameraVectorWS", "VertexNormalWS", "PixelNormalWS", "PreSkinnedNormal":
		return vector(3, {0, 0, 1, 0})
	case "Transform", "TransformPosition":
		// Between world, local and tangent space: the same on a flat,
		// unmoved surface (a terrain), which is what the bake is.
		return wire(b, frame, n, "Input", scalar(0))
	case "VertexInterpolator":
		return wire(b, frame, n, "Input", scalar(0))
	case "SceneTexture":
		// A decal reads the surface under it: taken as a floor.
		if unreal.node_text(n, "SceneTextureId") == "PPI_WorldNormal" {
			note(b, "the scene's world normal is taken as up (a decal on a floor)")
			return channel_out(vector(4, {0, 0, 1, 0}), output == 0 ? 6 : output)
		}
		note(b, fmt.tprintf("the scene texture %s is taken as 0", unreal.node_text(n, "SceneTextureId")))
		return scalar(0)
	case "MaterialFunctionCall":
		return call_function(b, frame, n, output)
	case "FunctionInput":
		return function_input(b, frame, name, n)
	case "FunctionOutput":
		return wire(b, frame, n, "A", scalar(0))
	case "Comment":
		return scalar(0)
	}
	note(b, fmt.tprintf("%s nodes are not baked (taken as 0)", n.class))
	return scalar(0)
}

@(private)
declaration_name :: proc(n: unreal.Graph_Node) -> string {
	return unreal.node_reference_name(n, "Declaration")
}

// ---- parameters -------------------------------------------------------------------------------

@(private)
scalar_parameter :: proc(b: ^Baker, name: string) -> (f32, bool) {
	for m in b.chain {
		if v, ok := m.scalars[name]; ok {
			return v, true
		}
	}
	return 0, false
}

@(private)
vector_parameter :: proc(b: ^Baker, name: string) -> ([4]f32, bool) {
	for m in b.chain {
		if v, ok := m.vectors[name]; ok {
			return v, true
		}
	}
	return {}, false
}

@(private)
switch_parameter :: proc(b: ^Baker, name: string) -> (bool, bool) {
	for m in b.chain {
		if v, ok := m.switches[name]; ok {
			return v, true
		}
	}
	return false, false
}

@(private)
texture_parameter :: proc(b: ^Baker, name: string) -> (string, bool) {
	for m in b.chain {
		for t in m.textures {
			if t.name == name && t.path != "" {
				return t.path, true
			}
		}
	}
	return "", false
}

// ---- textures ---------------------------------------------------------------------------------

@(private)
is_sample :: proc(class: string) -> bool {
	return class == "TextureSample" || class == "TextureSampleParameter2D" || class == "TextureSampleParameter"
}

// The texture a sample node reads: its parameter's value or its own.
@(private)
sample_texture :: proc(b: ^Baker, n: unreal.Graph_Node) -> string {
	if name := unreal.node_text(n, "ParameterName"); name != "" {
		if p, ok := texture_parameter(b, name); ok {
			return p
		}
	}
	return unreal.node_object(n, "Texture")
}

@(private)
load_texture :: proc(b: ^Baker, path: string) -> (Bake_Texture, bool) {
	if t, ok := b.cache[path]; ok {
		return t, true
	}
	if b.missing[path] {
		return {}, false
	}
	// Textures outlive the band that reads them first.
	keep := context.allocator
	context.allocator = b.allocator
	t, ok := b.textures.procedure(b.textures.data, path)
	context.allocator = keep
	if !ok {
		b.missing[path] = true
		note(b, fmt.tprintf("%s could not be read (taken as black)", path))
		return {}, false
	}
	b.cache[path] = t
	return t, true
}

@(private)
sample :: proc(b: ^Baker, frame: ^Function_Frame, n: unreal.Graph_Node, output: int) -> Value {
	path := sample_texture(b, n)
	t, ok := load_texture(b, path)
	if !ok {
		return channel_out(vector(4, {0, 0, 0, 1}), output)
	}
	normal := t.normal || unreal.node_text(n, "SamplerType") == "SAMPLERTYPE_Normal"
	uv: Value
	has_uv := has_wire(n, "Coordinates")
	if has_uv {
		uv = wire(b, frame, n, "Coordinates", texcoord(b, {}))
	}
	w, h := b.width, b.height
	out := Value {
		count  = 4,
		pixels = make([][4]f32, w * b.rows),
	}
	img := t.image
	// Same size and the mesh's own UVs: each pixel is its texel.
	direct := !has_uv && img.width == w && img.height == h
	// The sample node's sampler overrides the texture's own addressing.
	address := t.address
	switch unreal.node_text(n, "SamplerSource") {
	case "SSM_Wrap_WorldGroupSettings":
		address = {.Wrap, .Wrap}
	case "SSM_Clamp_WorldGroupSettings", "SSM_TerrainWeightmapGroupSettings":
		address = {.Clamp, .Clamp}
	}
	table := t.srgb && !normal ? &SRGB_TO_LINEAR : &UNIT_OF_BYTE
	for y in 0 ..< b.rows {
		for x in 0 ..< w {
			i := y * w + x
			s: [4]f32
			if direct {
				p := img.pixels[((b.y0 + y) * w + x) * 4:]
				s = {table[p[0]], table[p[1]], table[p[2]], f32(p[3]) / 255}
			} else {
				u, v: f32
				if has_uv {
					c := uv.pixels != nil ? uv.pixels[i] : uv.constant
					u, v = c.x, c.y
				} else {
					u, v = (f32(x) + 0.5) / f32(w), (f32(b.y0 + y) + 0.5) / f32(h)
				}
				// Texels to linear before they are blended, as a GPU's
				// sRGB sampler does.
				s = bilinear(img, u, v, address, table)
			}
			if normal {
				nx, ny := s.r * 2 - 1, s.g * 2 - 1
				nz := math.sqrt(max(0, 1 - nx * nx - ny * ny))
				s = {nx, ny, nz, s.a}
			}
			out.pixels[i] = s
		}
	}
	switch output {
	case 0:
		return Value{count = 3, pixels = out.pixels}
	case 1, 2, 3, 4:
		return swizzle(out, {output - 1})
	}
	return out
}

// Bilinear sample, 0..1 per channel (colour through table), addressed per
// axis; v grows down the image, as Unreal's does.
@(private)
bilinear :: proc(img: model.Image, u, v: f32, address: [2]Texture_Address, table: ^[256]f32) -> [4]f32 {
	fx := u * f32(img.width) - 0.5
	fy := v * f32(img.height) - 0.5
	x0 := int(math.floor(fx))
	y0 := int(math.floor(fy))
	tx, ty := fx - f32(x0), fy - f32(y0)
	texel :: #force_inline proc(i, n: int, mode: Texture_Address) -> int {
		switch mode {
		case .Clamp:
			return clamp(i, 0, n - 1)
		case .Mirror:
			m := ((i % (2 * n)) + 2 * n) % (2 * n)
			return m < n ? m : 2 * n - 1 - m
		case .Wrap:
		}
		return ((i % n) + n) % n
	}
	at :: #force_inline proc(img: model.Image, x, y: int, address: [2]Texture_Address, table: ^[256]f32) -> [4]f32 {
		xx := texel(x, img.width, address[0])
		yy := texel(y, img.height, address[1])
		p := img.pixels[(yy * img.width + xx) * 4:]
		return {table[p[0]], table[p[1]], table[p[2]], f32(p[3]) / 255}
	}
	a := at(img, x0, y0, address, table)
	c := at(img, x0 + 1, y0, address, table)
	d := at(img, x0, y0 + 1, address, table)
	e := at(img, x0 + 1, y0 + 1, address, table)
	return (a * (1 - tx) + c * tx) * (1 - ty) + (d * (1 - tx) + e * tx) * ty
}

// A byte as 0..1, and an sRGB byte as linear 0..1.
@(private)
UNIT_OF_BYTE: [256]f32
@(private)
SRGB_TO_LINEAR: [256]f32

// Linear 0..1 in SRGB_STEPS steps to its sRGB byte: a colour bake's pixels
// written without a power each.
@(private)
SRGB_STEPS :: 16384
@(private)
LINEAR_TO_SRGB_BYTE: [SRGB_STEPS]u8

@(private, init)
make_srgb_tables :: proc "contextless" () {
	for k in 0 ..< 256 {
		UNIT_OF_BYTE[k] = f32(k) / 255
		c := f32(k) / 255
		SRGB_TO_LINEAR[k] = c <= 0.04045 ? c / 12.92 : math.pow((c + 0.055) / 1.055, 2.4)
	}
	for k in 0 ..< SRGB_STEPS {
		v := f32(k) / (SRGB_STEPS - 1)
		s := v <= 0.0031308 ? v * 12.92 : 1.055 * math.pow(v, 1 / 2.4) - 0.055
		LINEAR_TO_SRGB_BYTE[k] = u8(clamp(s, 0, 1) * 255 + 0.5)
	}
}

// Linear to an sRGB byte; NaN and under 0 are 0.
@(private)
srgb_byte :: #force_inline proc(linear: f32) -> u8 {
	if !(linear > 0) {
		return 0
	}
	return LINEAR_TO_SRGB_BYTE[int(min(linear, 1) * (SRGB_STEPS - 1) + 0.5)]
}

@(private)
texcoord :: proc(b: ^Baker, n: unreal.Graph_Node) -> Value {
	ut := unreal.node_has(n, "UTiling") ? unreal.node_number(n, "UTiling", 1) : 1
	vt := unreal.node_has(n, "VTiling") ? unreal.node_number(n, "VTiling", 1) : 1
	if unreal.node_number(n, "CoordinateIndex") != 0 {
		note(b, "a second UV set is read as the first")
	}
	w, h := b.width, b.height
	out := Value {
		count  = 2,
		pixels = make([][4]f32, w * b.rows),
	}
	for y in 0 ..< b.rows {
		for x in 0 ..< w {
			out.pixels[y * w + x] = {(f32(x) + 0.5) / f32(w) * ut, (f32(b.y0 + y) + 0.5) / f32(h) * vt, 0, 0}
		}
	}
	return out
}

// WorldPosition across one world tile, from the UVs: the tile's X along U,
// Y along V, at height 0.
@(private)
world_position :: proc(b: ^Baker) -> Value {
	b.world_read = true
	w, h := b.width, b.height
	out := Value {
		count  = 3,
		pixels = make([][4]f32, w * b.rows),
	}
	for y in 0 ..< b.rows {
		for x in 0 ..< w {
			out.pixels[y * w + x] = {(f32(x) + 0.5) / f32(w) * WORLD_TILE_CM, (f32(b.y0 + y) + 0.5) / f32(h) * WORLD_TILE_CM, 0, 0}
		}
	}
	return out
}

// ---- material functions -----------------------------------------------------------------------

@(private)
function_graph :: proc(b: ^Baker, n: unreal.Graph_Node) -> ^unreal.Graph {
	path := unreal.node_object(n, "MaterialFunction")
	if path == "" || b.functions.procedure == nil {
		return nil
	}
	return b.functions.procedure(b.functions.data, path)
}

// The function's FunctionInput nodes in their order (SortPriority, then name).
@(private)
function_nodes :: proc(g: ^unreal.Graph, class: string) -> []string {
	names := make([dynamic]string, context.temp_allocator)
	for name, node in g.nodes {
		if node.class == class {
			append(&names, name)
		}
	}
	context.user_ptr = g
	slice.sort_by(names[:], proc(a, b: string) -> bool {
		g := (^unreal.Graph)(context.user_ptr)
		pa := unreal.node_number(g.nodes[a], "SortPriority")
		pb := unreal.node_number(g.nodes[b], "SortPriority")
		if pa != pb {
			return pa < pb
		}
		return a < b
	})
	return names[:]
}

// The function's FunctionInput or FunctionOutput node a call's entry stands
// for. The call keeps the function's entries in its own order (its
// OutputIndex counts in it) with each one's Id, which Unreal matches them by;
// an entry without an Id takes its place in the function's order.
@(private)
function_entry :: proc(g: ^unreal.Graph, class: string, ids: []string, index: int) -> string {
	if index < len(ids) && ids[index] != "" {
		for name, node in g.nodes {
			if node.class == class && unreal.node_text(node, "Id") == ids[index] {
				return name
			}
		}
		return ""
	}
	nodes := function_nodes(g, class)
	return index < len(nodes) ? nodes[index] : ""
}

@(private)
call_function :: proc(b: ^Baker, frame: ^Function_Frame, n: unreal.Graph_Node, output: int) -> Value {
	fg := function_graph(b, n)
	if fg == nil {
		note(b, fmt.tprintf("the function %s is not available (taken as 0)", unreal.node_object(n, "MaterialFunction")))
		return scalar(0)
	}
	wires, wired := unreal.node_function_inputs(n, context.temp_allocator)
	inputs := make([]Value, len(wires), context.temp_allocator)
	given := make([]bool, len(wires), context.temp_allocator)
	for w, i in wires {
		if wired[i] {
			inputs[i] = evaluate_input(b, frame, w)
			given[i] = true
		}
	}
	ids := unreal.node_list_texts(n, "FunctionInputs", "ExpressionInputId", context.temp_allocator)
	sub := Function_Frame{graph = fg, inputs = inputs, given = given, ids = ids, memo = make(map[string]Value, 32, context.temp_allocator)}
	target := function_entry(fg, "FunctionOutput", unreal.node_list_texts(n, "FunctionOutputs", "ExpressionOutputId", context.temp_allocator), output)
	if target == "" {
		return scalar(0)
	}
	return evaluate_node(b, &sub, target, 0)
}

@(private)
function_input :: proc(b: ^Baker, frame: ^Function_Frame, name: string, n: unreal.Graph_Node) -> Value {
	for i in 0 ..< len(frame.given) {
		if frame.given[i] && function_entry(frame.graph, "FunctionInput", frame.ids, i) == name {
			return frame.inputs[i]
		}
	}
	// Not given: its preview, else its default.
	if has_wire(n, "Preview") {
		return wire(b, frame, n, "Preview", scalar(0))
	}
	d := unreal.node_color(n, "PreviewValue", {0, 0, 0, 0})
	switch unreal.node_text(n, "InputType") {
	case "FunctionInput_Scalar":
		return scalar(d.r)
	case "FunctionInput_Vector2":
		return vector(2, d)
	case "FunctionInput_Vector3":
		return vector(3, d)
	}
	return vector(4, d)
}

// ---- values -----------------------------------------------------------------------------------

@(private)
scalar :: proc(v: f32) -> Value {
	return {count = 1, constant = {v, v, v, v}}
}

@(private)
vector :: proc(count: int, c: [4]f32) -> Value {
	return {count = count, constant = c}
}

// Unreal's output order on colour nodes: 0 all (RGB for 3), 1-4 R, G, B, A,
// 5 RGBA, 6 the whole value.
@(private)
channel_out :: proc(v: Value, output: int) -> Value {
	switch output {
	case 1, 2, 3, 4:
		if output - 1 < v.count {
			return swizzle(v, {output - 1})
		}
		return scalar(0)
	}
	return v
}

@(private)
widen :: proc(v: Value) -> [4]f32 {
	if v.count == 1 {
		return {v.constant.r, v.constant.r, v.constant.r, 1}
	}
	c := v.constant
	if v.count < 4 {
		c.a = 1
	}
	return c
}

@(private)
at :: #force_inline proc(v: Value, i: int) -> [4]f32 {
	if v.pixels == nil {
		return v.constant
	}
	return v.pixels[i]
}

@(private)
swizzle :: proc(v: Value, picks: []int) -> Value {
	out := Value {
		count = len(picks),
	}
	if v.pixels == nil {
		for p, k in picks {
			out.constant[k] = v.constant[p]
		}
		if out.count == 1 {
			out.constant = out.constant.r
		}
		return out
	}
	out.pixels = make([][4]f32, len(v.pixels))
	for s, i in v.pixels {
		d: [4]f32
		for p, k in picks {
			d[k] = s[p]
		}
		if out.count == 1 {
			d = d.r
		}
		out.pixels[i] = d
	}
	return out
}

// A one-channel value spread over count channels.
@(private)
broadcast :: proc(v: Value, count: int) -> Value {
	out := v
	out.count = count
	return out
}

@(private)
Op :: enum u8 {
	Add,
	Sub,
	Mul,
	Div,
	Min,
	Max,
	Pow,
}

@(private)
apply :: #force_inline proc(op: Op, a, b: [4]f32) -> [4]f32 {
	switch op {
	case .Add:
		return a + b
	case .Sub:
		return a - b
	case .Mul:
		return a * b
	case .Div:
		r: [4]f32
		for k in 0 ..< 4 {
			r[k] = b[k] != 0 ? a[k] / b[k] : 0
		}
		return r
	case .Min:
		return {min(a.x, b.x), min(a.y, b.y), min(a.z, b.z), min(a.w, b.w)}
	case .Max:
		return {max(a.x, b.x), max(a.y, b.y), max(a.z, b.z), max(a.w, b.w)}
	case .Pow:
		r: [4]f32
		for k in 0 ..< 4 {
			r[k] = math.pow(max(a[k], 0), b[k])
		}
		return r
	}
	return a
}

// A one-channel side is spread over the other's channels, as Unreal does.
@(private)
result_count :: proc(a, b: Value) -> int {
	if a.count == 1 {
		return b.count
	}
	if b.count == 1 {
		return a.count
	}
	return min(a.count, b.count)
}

@(private)
spread :: #force_inline proc(v: [4]f32, count: int) -> [4]f32 {
	return count == 1 ? v.r : v
}

@(private)
binary :: proc(b: ^Baker, x, y: Value, op: Op) -> Value {
	count := result_count(x, y)
	if x.pixels == nil && y.pixels == nil {
		return {count = count, constant = apply(op, spread(x.constant, x.count), spread(y.constant, y.count))}
	}
	n := b.width * b.rows
	out := Value {
		count  = count,
		pixels = make([][4]f32, n),
	}
	for i in 0 ..< n {
		out.pixels[i] = apply(op, spread(at(x, i), x.count), spread(at(y, i), y.count))
	}
	return out
}

@(private)
unary :: proc(b: ^Baker, x: Value, f: proc(v: f32) -> f32) -> Value {
	if x.pixels == nil {
		return {count = x.count, constant = {f(x.constant.r), f(x.constant.g), f(x.constant.b), f(x.constant.a)}}
	}
	out := Value {
		count  = x.count,
		pixels = make([][4]f32, len(x.pixels)),
	}
	for s, i in x.pixels {
		out.pixels[i] = {f(s.r), f(s.g), f(s.b), f(s.a)}
	}
	return out
}

@(private)
lerp_values :: proc(b: ^Baker, x, y, t: Value) -> Value {
	count := result_count(x, y)
	if x.pixels == nil && y.pixels == nil && t.pixels == nil {
		tt := spread(t.constant, t.count)
		return {count = count, constant = spread(x.constant, x.count) * (1 - tt) + spread(y.constant, y.count) * tt}
	}
	n := b.width * b.rows
	out := Value {
		count  = count,
		pixels = make([][4]f32, n),
	}
	for i in 0 ..< n {
		tt := spread(at(t, i), t.count)
		out.pixels[i] = spread(at(x, i), x.count) * (1 - tt) + spread(at(y, i), y.count) * tt
	}
	return out
}

@(private)
dot_values :: proc(b: ^Baker, x, y: Value) -> Value {
	count := min(x.count, y.count)
	d :: #force_inline proc(a, c: [4]f32, count: int) -> f32 {
		s: f32
		for k in 0 ..< count {
			s += a[k] * c[k]
		}
		return s
	}
	if x.pixels == nil && y.pixels == nil {
		return scalar(d(spread(x.constant, x.count), spread(y.constant, y.count), max(count, 1)))
	}
	n := b.width * b.rows
	out := Value {
		count  = 1,
		pixels = make([][4]f32, n),
	}
	for i in 0 ..< n {
		out.pixels[i] = d(spread(at(x, i), x.count), spread(at(y, i), y.count), max(count, 1))
	}
	return out
}

@(private)
dot_const :: proc(b: ^Baker, x: Value, c: [3]f32) -> Value {
	return dot_values(b, x, vector(3, {c.r, c.g, c.b, 0}))
}

@(private)
append_values :: proc(b: ^Baker, x, y: Value) -> Value {
	count := min(x.count + y.count, 4)
	join :: #force_inline proc(a, c: [4]f32, na: int) -> [4]f32 {
		r := a
		for k in na ..< 4 {
			r[k] = c[k - na]
		}
		return r
	}
	if x.pixels == nil && y.pixels == nil {
		return {count = count, constant = join(x.constant, y.constant, x.count)}
	}
	n := b.width * b.rows
	out := Value {
		count  = count,
		pixels = make([][4]f32, n),
	}
	for i in 0 ..< n {
		out.pixels[i] = join(at(x, i), at(y, i), x.count)
	}
	return out
}

@(private)
if_values :: proc(b: ^Baker, a, c, greater, equal, less: Value, threshold: f32) -> Value {
	count := max(greater.count, max(equal.count, less.count))
	pick :: #force_inline proc(a, c: f32, g, e, l: [4]f32, threshold: f32) -> [4]f32 {
		if abs(a - c) <= threshold {
			return e
		}
		return a > c ? g : l
	}
	if a.pixels == nil && c.pixels == nil && greater.pixels == nil && equal.pixels == nil && less.pixels == nil {
		return {count = count, constant = pick(a.constant.r, c.constant.r, spread(greater.constant, greater.count), spread(equal.constant, equal.count), spread(less.constant, less.count), threshold)}
	}
	n := b.width * b.rows
	out := Value {
		count  = count,
		pixels = make([][4]f32, n),
	}
	for i in 0 ..< n {
		out.pixels[i] = pick(at(a, i).r, at(c, i).r, spread(at(greater, i), greater.count), spread(at(equal, i), equal.count), spread(at(less, i), less.count), threshold)
	}
	return out
}

// A band's per-pixel value into img as RGBA8: colour (times scale) back to
// sRGB, grey and normals linear. Returns the band's largest linear value.
@(private)
encode :: proc(b: ^Baker, v: Value, kind: Output_Kind, scale: f32, img: ^model.Image) -> (peak: f32) {
	n := b.width * b.rows
	to_byte :: #force_inline proc(x: f32) -> u8 {
		return u8(clamp(x, 0, 1) * 255 + 0.5)
	}
	for i in 0 ..< n {
		s := spread(at(v, i), v.count)
		p := img.pixels[(b.y0 * b.width + i) * 4:]
		switch kind {
		case .Color:
			peak = max(peak, s.r, s.g, s.b)
			c := s.rgb * scale
			p[0], p[1], p[2] = srgb_byte(c.r), srgb_byte(c.g), srgb_byte(c.b)
		case .Grey:
			peak = max(peak, s.r)
			p[0] = to_byte(s.r)
			p[1], p[2] = p[0], p[0]
		case .Normal:
			l := math.sqrt(s.x * s.x + s.y * s.y + s.z * s.z)
			if l < 1e-6 {
				s = {0, 0, 1, 1}
			} else {
				s.xyz /= l
			}
			p[0], p[1], p[2] = to_byte(s.x * 0.5 + 0.5), to_byte(s.y * 0.5 + 0.5), to_byte(s.z * 0.5 + 0.5)
		}
		p[3] = 255
	}
	return
}

@(private)
note :: proc(b: ^Baker, text: string) {
	if b.noted[text] {
		return
	}
	b.noted[strings.clone(text, context.temp_allocator)] = true
	append(b.notes, strings.clone(text, b.allocator))
}
