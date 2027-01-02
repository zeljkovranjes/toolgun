package model

import "core:math"

// An unrigged character as the rigger imports it (the humanoid-rigger
// library's ImportedCharacter): every mesh in one canonical space, X left,
// Y up, Z forward, in centimetres, keeping the file's own points and
// connectivity, with normals, UVs and colours per triangle corner so seams and
// hard edges survive. The domain calls it Rig_Character.
Imported_Character :: struct {
	name:              string,
	meshes:            []Corner_Mesh,
	// Authored face poses, indexed into these meshes and their morphs.
	expressions:       []Expression,
	existing_bones:    []Source_Bone,
	// Authored control-point weights, indexed by mesh then vertex, when available.
	existing_skin:     [][]Source_Influence,
	has_existing_skin: bool,
	source_path:       string,
	import_warnings:   []string,
	materials:         []Source_Material,
	embedded_textures: []Embedded_Texture,
	variants:          Source_Variants,
	// The file's up axis: 0 X, 1 Y, 2 Z.
	source_up_axis:    int,
	// Where the file's X, Y and Z point after the character was turned; all
	// zero when it was not.
	file_axes:         [3][3]f32,
	// Centimetres per file unit.
	source_unit_cm:    f32,
	// The file says so itself, or its format leaves no doubt.
	source_unit_stated: bool,
}

Source_Variants :: struct {
	groups: []Source_Body_Group,
	// Material indices by skin and slot. Row zero is the default.
	skins: [][]int,
}

Source_Body_Group :: struct {
	name: string,
	choices: []int, // mesh indices in selection order; -1 is blank
}

// What a mesh is, by its name (ModelImporter.Classify).
Mesh_Kind :: enum u8 {
	Body,
	Clothing,
	Hair,
	Shoe,
	Accessory,
}

// In file order, including maps used only by a shader. FBX also names them.
UV_Set :: struct {
	name:   string,
	values: [][2]f32,
}

// One mesh of an Imported_Character (MeshPart).
Corner_Mesh :: struct {
	name:               string,
	vertices:           [][3]f32,
	// Deltas in the same space as vertices, indexed by control point.
	morphs:             []Morph,
	triangles:          []i32,
	kind:               Mesh_Kind,
	// The file hides it (an outfit's other top, say): it is rigged with the
	// rest and kept switched off where a format can.
	hidden:             bool,
	// Each empty, or one per triangle corner.
	corner_normals:     [][3]f32,
	// Lower-left origin (v up); native rendering and DMX invert v.
	uv_sets:            []UV_Set,
	corner_colors:      [][4]f32,
	// Index into Imported_Character.materials per triangle, -1 for none;
	// empty when the mesh has no materials.
	triangle_materials: []i32,
}

Source_Influence :: struct {
	joints:  [4]u16,
	weights: [4]f32,
}

// Keep the four strongest, strongest first. Skin formats can supply more
// influences than the exported vertex can carry.
add_influence :: proc(influence: ^Source_Influence, joint: u16, weight: f32) {
	for k in 0 ..< 4 {
		if weight > influence.weights[k] {
			for j := 3; j > k; j -= 1 {
				influence.weights[j] = influence.weights[j - 1]
				influence.joints[j] = influence.joints[j - 1]
			}
			influence.weights[k] = weight
			influence.joints[k] = joint
			return
		}
	}
}

// Seed weighted vertices with their own index, bare vertices with -1.
// Propagate only over shared triangles: disconnected shells must never
// inherit weights from a nearby limb.
skin_donors :: proc(donors: []int, indices: []$I) {
	for changed := true; changed; {
		changed = false
		for t := 0; t + 2 < len(indices); t += 3 {
			for c in 0 ..< 3 {
				v := int(indices[t + c])
				if v < 0 || v >= len(donors) || donors[v] >= 0 {
					continue
				}
				for o in 1 ..< 3 {
					u := int(indices[t + (c + o) % 3])
					if u >= 0 && u < len(donors) && donors[u] >= 0 {
						donors[v] = donors[u]
						changed = true
						break
					}
				}
			}
		}
	}
}

// A bone the file already had (SourceBone).
Source_Bone :: struct {
	name:     string,
	parent:   int,
	position: [3]f32,
	// How the joint is turned at rest, in the character's space: clips made for
	// the file are keyed against it.
	rotation: quaternion128,
}

// Authored glTF specular/glossiness inputs (SpecularGlossinessMaterial).
Spec_Gloss_Material :: struct {
	diffuse_factor:              [4]f32,
	specular_factor:             [3]f32,
	glossiness_factor:           f32,
	diffuse_texture:             string,
	specular_glossiness_texture: string,
}

SPEC_GLOSS_DEFAULT :: Spec_Gloss_Material {
	diffuse_factor    = {1, 1, 1, 1},
	specular_factor   = {1, 1, 1},
	glossiness_factor = 1,
}

Texture_Slot :: enum {
	Color,
	Normal,
	Roughness,
	Metalness,
	Occlusion,
	Emission,
	Opacity,
}

// A material as the file authored it (SourceMaterial). Empty texture strings
// mean none; a texture is a path (absolute once resolved, or as the file
// wrote it) or the name of an Embedded_Texture.
Source_Material :: struct {
	name:                       string,
	texture_uv:                 [Texture_Slot]int,
	color_texture:              string,
	color_factor:               Maybe([3]f32),
	vertex_colors:              bool,
	authored_pbr:               bool,
	specular_glossiness:        Maybe(Spec_Gloss_Material),
	unlit:                      bool,
	metallic_roughness_texture: string,
	metallic_factor:            f32,
	roughness_factor:           f32,
	opacity_factor:             f32,
	emissive_factor:            [3]f32,
	authored_emission:          bool,
	emissive_strength:          f32,
	normal_texture:             string,
	normal_scale:               f32,
	roughness_texture:          string,
	metalness_texture:          string,
	occlusion_texture:          string,
	occlusion_strength:         f32,
	emissive_texture:           string,
	opacity_texture:            string,
	alpha_test:                 bool,
	translucent:                bool,
	double_sided:               bool,
	alpha_cutoff:               f32,
}

SOURCE_MATERIAL_DEFAULT :: Source_Material {
	metallic_factor    = 1,
	roughness_factor   = 1,
	opacity_factor     = 1,
	emissive_factor    = {1, 1, 1},
	emissive_strength  = 1,
	normal_scale       = 1,
	occlusion_strength = 1,
	alpha_cutoff       = 0.5,
}

// A texture the file embeds, by the name materials use for it (compared
// without case).
Embedded_Texture :: struct {
	name: string,
	data: []byte,
}

// ModelImporter.Classify: accessories, hair, shoes and clothing by name,
// everything else body.
classify_mesh :: proc(name: string) -> Mesh_Kind {
	has :: proc(s: string, words: []string) -> bool {
		for w in words {
			if contains_fold(s, w) {
				return true
			}
		}
		return false
	}
	switch {
	case has(name, {"weapon", "sword", "backpack", "hat", "prop"}):
		return .Accessory
	case has(name, {"hair", "beard"}):
		return .Hair
	case has(name, {"boot", "shoe"}):
		return .Shoe
	case has(name, {"coat", "cloth", "shirt", "pants", "jacket"}):
		return .Clothing
	}
	return .Body
}

// ASCII case-insensitive substring test; word is lower case.
contains_fold :: proc(s, word: string) -> bool {
	if len(word) == 0 {
		return true
	}
	outer: for i := 0; i + len(word) <= len(s); i += 1 {
		for j in 0 ..< len(word) {
			c := s[i + j]
			if c >= 'A' && c <= 'Z' {
				c += 'a' - 'A'
			}
			if c != word[j] {
				continue outer
			}
		}
		return true
	}
	return false
}

// SpecularGlossinessMaterial.Evaluate: the Khronos conversion of
// specular/glossiness samples to a metallic/roughness colour, opacity,
// metalness and roughness.
spec_gloss_evaluate :: proc(m: Spec_Gloss_Material, diffuse_sample, specular_sample: [4]f32) -> (color: [3]f32, opacity, metallic, roughness: f32) {
	d := m.diffuse_factor * diffuse_sample
	diffuse := d.xyz
	specular := m.specular_factor * specular_sample.xyz
	strength := 1 - max(specular.x, max(specular.y, specular.z))
	brightness :: proc(v: [3]f32) -> f32 {
		w := v * v
		return math.sqrt(w.x * 0.299 + w.y * 0.587 + w.z * 0.114)
	}
	DIELECTRIC :: f32(0.04)
	EPSILON :: f32(1e-6)
	reflectance := brightness(specular)
	if reflectance > DIELECTRIC {
		b := brightness(diffuse) * strength / (1 - DIELECTRIC) + reflectance - 2 * DIELECTRIC
		metallic = clamp((math.sqrt(max(0, b * b - 4 * DIELECTRIC * (DIELECTRIC - reflectance))) - b) / (2 * DIELECTRIC), 0, 1)
	}
	from_diffuse := diffuse * (strength / ((1 - DIELECTRIC) * max(1 - metallic, EPSILON)))
	from_specular := (specular - DIELECTRIC * (1 - metallic)) / max(metallic, EPSILON)
	t := metallic * metallic
	mixed := from_diffuse + (from_specular - from_diffuse) * t
	color = {clamp(mixed.x, 0, 1), clamp(mixed.y, 0, 1), clamp(mixed.z, 0, 1)}
	return color, d.w, metallic, 1 - m.glossiness_factor * specular_sample.w
}

// The skin of a reference model as its file stores it: every geometry's
// points and polygon corners, and every cluster with the bone it moves, the
// points it weights and the bone's bind position. Read by fbx.read_skin_clusters.
Skin_Data :: struct {
	geometries: []Skin_Geometry,
	clusters:   []Skin_Cluster,
}

Skin_Geometry :: struct {
	points:   [][3]f32,
	// FBX PolygonVertexIndex: the last corner of each polygon is ~index.
	polygons: []i32,
}

Skin_Cluster :: struct {
	// The model the cluster moves, "" for none.
	bone:      string,
	// The bone is a Model object connected object-to-object.
	is_model:  bool,
	// Into geometries, -1 when the cluster's skin has none.
	geometry:  int,
	indexes:   []i32,
	weights:   []f64,
	link:      [3]f32,
	has_link:  bool,
}
