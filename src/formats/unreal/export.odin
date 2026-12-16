// What toolgun's Unreal reader (unreal/, the toolgun-unreal helper) writes:
// its catalog of a source, the report line it prints per asset, and the
// files of an export (unreal/Output.cs). Everything stays in Unreal's own
// space (centimetres, Z up, X forward, Y right); the importer converts.
package unreal

import "core:encoding/json"
import "core:mem"
import "core:strconv"
import "core:strings"

Catalog_Asset :: struct {
	// The package path (/Game/Props/SM_Chair).
	path:       string,
	class:      string,
	size:       i64,
	triangles:  int,
	vertices:   int,
	lods:       int,
	nanite:     bool,
	bones:      int,
	width:      int,
	height:     int,
	format:     string,
	frames:     int,
	seconds:    f32,
	// The thumbnail the editor stored, relative to the --thumbs folder; "" for none.
	thumb:      string,
}

Catalog_File :: struct {
	source:         string,
	// Unreal project, content folder, IoStore game, pak game.
	kind:           string,
	cooked:         bool,
	engine:         string,
	root:           string,
	needs_mappings: bool,
	missing_keys:   []string,
	notes:          []string,
	seconds:        f32,
	assets:         []Catalog_Asset,
}

read_catalog :: proc(data: []byte, allocator := context.allocator) -> (c: Catalog_File, error: string) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true)
	if err != nil {
		return {}, "the catalog does not parse"
	}
	o := object(value)
	c.source = text(o["source"])
	c.kind = text(o["kind"])
	c.cooked = boolean(o["cooked"])
	c.engine = text(o["engine"])
	c.root = text(o["root"])
	c.needs_mappings = boolean(o["needs_mappings"])
	c.missing_keys = strings_of(o["missing_keys"])
	c.notes = strings_of(o["notes"])
	c.seconds = number(o["seconds"], 0)
	list, valid := o["assets"].(json.Array)
	if !valid {
		return {}, "the catalog has no asset list"
	}
	assets := make([]Catalog_Asset, len(list))
	for v, i in list {
		a := object(v)
		if text(a["path"]) == "" {
			return {}, "the catalog has an asset without a package path"
		}
		w, h := dimensions(text(a["dimensions"]))
		assets[i] = {
			path      = text(a["path"]),
			class     = text(a["class"]),
			size      = i64(integer(a["size"])),
			triangles = integer(a["tris"], -1),
			vertices  = integer(a["verts"]),
			lods      = integer(a["lods"]),
			nanite    = flag(a["nanite"]),
			bones     = integer(a["bones"]),
			width     = w,
			height    = h,
			format    = text(a["format"]),
			frames    = integer(a["frames"]),
			seconds   = number_text(a["seconds"]),
			thumb     = text(a["thumb"]),
		}
	}
	c.assets = assets
	return c, ""
}

// One line the helper prints per asset written (or failed).
Report_Line :: struct {
	path:     string,
	asked:    bool,
	class:    string,
	error:    string,
	files:    []string,
	uses:     []string,
	warnings: []string,
}

read_report_line :: proc(line: string, allocator := context.allocator) -> (r: Report_Line, ok: bool) {
	context.allocator = allocator
	if !strings.has_prefix(line, "{") {
		return {}, false
	}
	value, err := json.parse(transmute([]byte)line, json.DEFAULT_SPECIFICATION, true)
	if err != nil {
		return {}, false
	}
	o := object(value)
	r.path = text(o["path"])
	r.asked = boolean(o["asked"])
	r.class = text(o["class"])
	r.error = text(o["error"])
	r.files = strings_of(o["files"])
	r.uses = strings_of(o["uses"])
	r.warnings = strings_of(o["warnings"])
	return r, r.path != ""
}

// ---- meshes -----------------------------------------------------------------------------------

Mesh_Section :: struct {
	material: int,
	// First triangle and triangle count.
	first:    int,
	count:    int,
}

Mesh_Lod :: struct {
	screen_size: f32,
	positions:   [][3]f32,
	normals:     [][3]f32,
	// xyz and the bitangent's sign.
	tangents:    [][4]f32,
	uvs:         [][][2]f32,
	// RGBA bytes, sRGB; empty for none.
	colors:      [][4]u8,
	// Eight influences per vertex, strongest first; empty for a static mesh.
	joints:      [][8]u16,
	weights:     [][8]f32,
	indices:     []u32,
	sections:    []Mesh_Section,
}

Mesh_Material :: struct {
	slot:     string,
	// Its package path; "" when the slot is empty.
	material: string,
}

Mesh_Reduction :: struct {
	lod:         int,
	// The share of triangles kept, 0..100.
	percent:     f32,
	screen_size: f32,
}

Mesh_Bone :: struct {
	name:     string,
	parent:   int,
	// Local to the parent.
	position: [3]f32,
	rotation: [4]f32,
	scale:    [3]f32,
}

Mesh_Socket :: struct {
	name:     string,
	bone:     string,
	position: [3]f32,
	rotation: [4]f32,
	scale:    [3]f32,
}

Collision_Box :: struct {
	center:   [3]f32,
	rotation: [4]f32,
	size:     [3]f32,
}

Collision_Sphere :: struct {
	center: [3]f32,
	radius: f32,
}

// Along its local Z: length is the straight part, between the caps.
Collision_Capsule :: struct {
	center:   [3]f32,
	rotation: [4]f32,
	radius:   f32,
	length:   f32,
}

Mesh_Collision :: struct {
	boxes:    []Collision_Box,
	spheres:  []Collision_Sphere,
	capsules: []Collision_Capsule,
	convex:   [][][3]f32,
}

Mesh_File :: struct {
	name:             string,
	path:             string,
	// static or skeletal.
	kind:             string,
	// description (an editor mesh's source), render or nanite.
	geometry:         string,
	nanite:           bool,
	source_triangles: int,
	materials:        []Mesh_Material,
	lods:             []Mesh_Lod,
	reductions:       []Mesh_Reduction,
	bones:            []Mesh_Bone,
	sockets:          []Mesh_Socket,
	collision:        Mesh_Collision,
	skeleton:         string,
	physics_asset:    string,
	// The physics asset's bodies and constraints (skeletal meshes).
	physics:          Physics_Asset,
}

// One body of a physics asset: its shapes in its bone's frame (Unreal's
// space, centimetres).
Physics_Body :: struct {
	bone:      string,
	kinematic: bool,
	shapes:    Mesh_Collision,
}

// A constraint's frame in a body's bone: its origin and twist (x) and swing
// (y) axes.
Constraint_Frame :: struct {
	position: [3]f32,
	x, y:     [3]f32,
}

Constraint_Motion :: enum u8 {
	Free,
	Limited,
	Locked,
}

// A constraint between a child body and its parent: Unreal's swing1 turns
// about the frame's Z, swing2 about its Y, the twist about its X (degrees,
// either way from the rest pose).
Physics_Constraint :: struct {
	child, parent:                              string,
	child_frame, parent_frame:                  Constraint_Frame,
	swing1, swing2, twist:                      f32,
	swing1_motion, swing2_motion, twist_motion: Constraint_Motion,
	collision:                                  bool,
}

Physics_Asset :: struct {
	bodies:      []Physics_Body,
	constraints: []Physics_Constraint,
}

// A mesh.json with its .bin (read by the caller: bin names it).
read_mesh :: proc(data: []byte, bin: []byte, allocator := context.allocator) -> (m: Mesh_File, error: string) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil {
		return {}, "the mesh's JSON does not parse"
	}
	o := object(value)
	m.name = strings.clone(text(o["name"]))
	m.path = strings.clone(text(o["path"]))
	m.kind = strings.clone(text(o["kind"]))
	m.geometry = strings.clone(text(o["geometry"]))
	nanite := object(o["nanite"])
	m.nanite = boolean(nanite["enabled"])
	m.source_triangles = integer(nanite["source_triangles"])
	m.skeleton = strings.clone(text(o["skeleton"]))
	m.physics_asset = strings.clone(text(o["physics_asset"]))
	mats := array(o["materials"])
	m.materials = make([]Mesh_Material, len(mats))
	for v, i in mats {
		e := object(v)
		m.materials[i] = {strings.clone(text(e["slot"])), strings.clone(text(e["material"]))}
	}
	lods := array(o["lods"])
	m.lods = make([]Mesh_Lod, len(lods))
	for v, i in lods {
		e := object(v)
		l := &m.lods[i]
		l.screen_size = number(e["screen_size"], 1)
		// Without its .bin only the mesh's description is read.
		if bin == nil {
			continue
		}
		ok := true
		l.positions, ok = range_of([3]f32, bin, e["position"])
		if !ok {
			return {}, "the mesh's positions are outside its .bin"
		}
		l.normals, _ = range_of([3]f32, bin, e["normal"])
		l.tangents, _ = range_of([4]f32, bin, e["tangent"])
		uvs := array(e["uv"])
		l.uvs = make([][][2]f32, len(uvs))
		for u, k in uvs {
			l.uvs[k], _ = range_of([2]f32, bin, u)
		}
		l.colors, _ = range_of([4]u8, bin, e["color"])
		l.joints, _ = range_of([8]u16, bin, e["joints"])
		l.weights, _ = range_of([8]f32, bin, e["weights"])
		l.indices, ok = range_of(u32, bin, e["indices"])
		if !ok {
			return {}, "the mesh's triangles are outside its .bin"
		}
		if len(l.indices) % 3 != 0 {
			return {}, "the mesh's last triangle is incomplete"
		}
		n := len(l.positions)
		for idx in l.indices {
			if int(idx) >= n {
				return {}, "a triangle names a vertex the mesh does not have"
			}
		}
		sections := array(e["sections"])
		l.sections = make([]Mesh_Section, len(sections))
		for s, k in sections {
			so := object(s)
			l.sections[k] = {integer(so["material"]), integer(so["first"]), integer(so["count"])}
		}
	}
	reductions := array(o["reductions"])
	m.reductions = make([]Mesh_Reduction, len(reductions))
	for v, i in reductions {
		e := object(v)
		m.reductions[i] = {integer(e["lod"]), number(e["percent"], 100), number(e["screen_size"], 0)}
	}
	bones := array(o["bones"])
	m.bones = make([]Mesh_Bone, len(bones))
	for v, i in bones {
		e := object(v)
		m.bones[i] = {
			name     = strings.clone(text(e["name"])),
			parent   = integer(e["parent"], -1),
			position = vec3(e["position"], 0),
			rotation = vec4(e["rotation"], {0, 0, 0, 1}),
			scale    = vec3(e["scale"], 1),
		}
	}
	sockets := array(o["sockets"])
	m.sockets = make([]Mesh_Socket, len(sockets))
	for v, i in sockets {
		e := object(v)
		m.sockets[i] = {
			name     = strings.clone(text(e["name"])),
			bone     = strings.clone(text(e["bone"])),
			position = vec3(e["position"], 0),
			rotation = vec4(e["rotation"], {0, 0, 0, 1}),
			scale    = vec3(e["scale"], 1),
		}
	}
	m.collision = read_collision(object(o["collision"]), bin)
	if p, has := o["physics"]; has {
		po := object(p)
		bodies := array(po["bodies"])
		m.physics.bodies = make([]Physics_Body, len(bodies))
		for v, i in bodies {
			e := object(v)
			m.physics.bodies[i] = {strings.clone(text(e["bone"])), boolean(e["kinematic"]), read_collision(object(e["collision"]), bin)}
		}
		constraints := array(po["constraints"])
		m.physics.constraints = make([]Physics_Constraint, len(constraints))
		for v, i in constraints {
			e := object(v)
			m.physics.constraints[i] = {
				child         = strings.clone(text(e["child"])),
				parent        = strings.clone(text(e["parent"])),
				child_frame   = read_frame(object(e["child_frame"])),
				parent_frame  = read_frame(object(e["parent_frame"])),
				swing1        = number(e["swing1"], 45),
				swing2        = number(e["swing2"], 45),
				twist         = number(e["twist"], 45),
				swing1_motion = read_motion(text(e["swing1_motion"])),
				swing2_motion = read_motion(text(e["swing2_motion"])),
				twist_motion  = read_motion(text(e["twist_motion"])),
				collision     = boolean(e["collision"]),
			}
		}
	}
	return m, ""
}

@(private)
read_collision :: proc(c: json.Object, bin: []byte) -> (out: Mesh_Collision) {
	boxes := array(c["boxes"])
	out.boxes = make([]Collision_Box, len(boxes))
	for v, i in boxes {
		e := object(v)
		out.boxes[i] = {vec3(e["center"], 0), vec4(e["rotation"], {0, 0, 0, 1}), vec3(e["size"], 0)}
	}
	spheres := array(c["spheres"])
	out.spheres = make([]Collision_Sphere, len(spheres))
	for v, i in spheres {
		e := object(v)
		out.spheres[i] = {vec3(e["center"], 0), number(e["radius"], 0)}
	}
	capsules := array(c["capsules"])
	out.capsules = make([]Collision_Capsule, len(capsules))
	for v, i in capsules {
		e := object(v)
		out.capsules[i] = {vec3(e["center"], 0), vec4(e["rotation"], {0, 0, 0, 1}), number(e["radius"], 0), number(e["length"], 0)}
	}
	convex := array(c["convex"])
	out.convex = make([][][3]f32, len(convex))
	for v, i in convex {
		out.convex[i], _ = range_of([3]f32, bin, object(v)["points"])
	}
	return
}

@(private)
read_frame :: proc(o: json.Object) -> Constraint_Frame {
	return {vec3(o["position"], 0), vec3(o["x"], 0), vec3(o["y"], 0)}
}

@(private)
read_motion :: proc(s: string) -> Constraint_Motion {
	switch s {
	case "limited":
		return .Limited
	case "locked":
		return .Locked
	}
	return .Free
}

// ---- textures ---------------------------------------------------------------------------------

Texture_Info :: struct {
	name:        string,
	path:        string,
	// The PNG beside the .tex.json.
	image:       string,
	width:       int,
	height:      int,
	srgb:        bool,
	// TC_Default, TC_Normalmap, TC_Masks, TC_Grayscale, ...
	compression: string,
	lod_group:   string,
	flip_green:  bool,
	// TA_Wrap, TA_Clamp or TA_Mirror, per axis.
	address:     [2]string,
}

read_texture_info :: proc(data: []byte, allocator := context.allocator) -> (t: Texture_Info, ok: bool) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil {
		return {}, false
	}
	o := object(value)
	t = {
		name        = strings.clone(text(o["name"])),
		path        = strings.clone(text(o["path"])),
		image       = strings.clone(text(o["image"])),
		width       = integer(o["width"]),
		height      = integer(o["height"]),
		srgb        = boolean(o["srgb"]),
		compression = strings.clone(text(o["compression"])),
		lod_group   = strings.clone(text(o["lod_group"])),
		flip_green  = boolean(o["flip_green"]),
		address     = {strings.clone(text(o["address_x"])), strings.clone(text(o["address_y"]))},
	}
	return t, t.image != ""
}

// ---- reading helpers --------------------------------------------------------------------------

// A [offset, length] range of the .bin as values of T, without copying.
@(private)
range_of :: proc($T: typeid, bin: []byte, v: json.Value) -> (out: []T, ok: bool) {
	r := array(v)
	if len(r) != 2 {
		return nil, false
	}
	offset, length := integer(r[0]), integer(r[1])
	if offset < 0 || length < 0 || offset > len(bin) - length || length % size_of(T) != 0 {
		return nil, false
	}
	if length == 0 {
		return nil, true
	}
	if uintptr(raw_data(bin[offset:])) % uintptr(align_of(T)) != 0 {
		copied := make([]T, length / size_of(T))
		mem.copy(raw_data(copied), raw_data(bin[offset:]), length)
		return copied, true
	}
	return mem.slice_data_cast([]T, bin[offset:offset + length]), true
}

// A number written as a number or as text.
@(private)
integer :: proc(v: json.Value, fallback := 0) -> int {
	#partial switch n in v {
	case json.Integer:
		return int(n)
	case json.Float:
		return int(n)
	case json.String:
		if i, ok := strconv.parse_int(string(n)); ok {
			return i
		}
	}
	return fallback
}

@(private)
number_text :: proc(v: json.Value) -> f32 {
	if s, ok := v.(json.String); ok {
		f, _ := strconv.parse_f32(string(s))
		return f
	}
	return number(v, 0)
}

@(private)
flag :: proc(v: json.Value) -> bool {
	#partial switch b in v {
	case json.Boolean:
		return bool(b)
	case json.String:
		return strings.equal_fold(string(b), "true")
	}
	return false
}

@(private)
dimensions :: proc(s: string) -> (w, h: int) {
	x := strings.index_any(s, "xX")
	if x < 0 {
		return 0, 0
	}
	w, _ = strconv.parse_int(strings.trim_space(s[:x]))
	h, _ = strconv.parse_int(strings.trim_space(s[x + 1:]))
	return
}

@(private)
strings_of :: proc(v: json.Value) -> []string {
	list := array(v)
	out := make([]string, len(list))
	for e, i in list {
		out[i] = text(e)
	}
	return out
}

@(private)
vec3 :: proc(v: json.Value, fallback: f32) -> [3]f32 {
	a := array(v)
	if len(a) < 3 {
		return fallback
	}
	return {number(a[0], fallback), number(a[1], fallback), number(a[2], fallback)}
}

@(private)
vec4 :: proc(v: json.Value, fallback: [4]f32) -> [4]f32 {
	a := array(v)
	if len(a) < 4 {
		return fallback
	}
	return {number(a[0], 0), number(a[1], 0), number(a[2], 0), number(a[3], 1)}
}

// ---- animations -------------------------------------------------------------------------------

// A sequence sampled per frame per skeleton bone: pose of bone b at frame f
// at f * len(bones) + b, local to the parent.
Anim_File :: struct {
	name:      string,
	path:      string,
	// control rig (an editor package's keys) or cooked.
	source:    string,
	skeleton:  string,
	fps:       f32,
	frames:    int,
	additive:  bool,
	bones:     []Mesh_Bone,
	positions: [][3]f32,
	rotations: [][4]f32,
	scales:    [][3]f32,
}

read_anim :: proc(data: []byte, bin: []byte, allocator := context.allocator) -> (a: Anim_File, error: string) {
	context.allocator = allocator
	value, err := json.parse(data, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil {
		return {}, "the animation's JSON does not parse"
	}
	o := object(value)
	a.name = strings.clone(text(o["name"]))
	a.path = strings.clone(text(o["path"]))
	a.source = strings.clone(text(o["source"]))
	a.skeleton = strings.clone(text(o["skeleton"]))
	a.fps = number(o["fps"], 30)
	a.frames = integer(o["frames"])
	a.additive = boolean(o["additive"])
	bones := array(o["bones"])
	a.bones = make([]Mesh_Bone, len(bones))
	for v, i in bones {
		e := object(v)
		a.bones[i] = {
			name     = strings.clone(text(e["name"])),
			parent   = integer(e["parent"], -1),
			position = vec3(e["position"], 0),
			rotation = vec4(e["rotation"], {0, 0, 0, 1}),
			scale    = vec3(e["scale"], 1),
		}
	}
	ok: bool
	count := a.frames * len(a.bones)
	a.positions, ok = range_of([3]f32, bin, o["position"])
	if !ok || len(a.positions) != count {
		return {}, "the animation's positions do not fit its .bin"
	}
	a.rotations, ok = range_of([4]f32, bin, o["rotation"])
	if !ok || len(a.rotations) != count {
		return {}, "the animation's rotations do not fit its .bin"
	}
	a.scales, ok = range_of([3]f32, bin, o["scale"])
	if !ok || len(a.scales) != count {
		return {}, "the animation's scales do not fit its .bin"
	}
	return a, ""
}
