// Rig validation: every joint bent through the stress poses, folds, tears
// and collapsed surfaces measured (Validation/RigValidator.cs,
// ValidationGeometry.cs, BindTriangle.cs, SurfaceOrientation.cs). Poses run
// on several threads; the report keeps the library's order and arithmetic.
package domain

import "base:runtime"
import "core:fmt"
import "core:math"
import "core:sync"

// A triangle's bind-pose measurements (BindTriangle). face is its index in
// its mesh, which a subset of faces keeps.
Rig_Bind_Triangle :: struct {
	a, b, c:    i32,
	face:       i32,
	normal:     [3]f32,
	area:       f32,
	ab, bc, ca: f32,
}

rig_bind_triangle_edge :: #force_inline proc "contextless" (t: Rig_Bind_Triangle, index: int) -> (a, b: i32, length: f32) {
	switch index {
	case 0:
		return t.a, t.b, t.ab
	case 1:
		return t.b, t.c, t.bc
	}
	return t.c, t.a, t.ca
}

rig_bind_triangles_measure :: proc(mesh: Rig_Mesh_Part, allocator := context.allocator) -> []Rig_Bind_Triangle {
	result := make([]Rig_Bind_Triangle, len(mesh.triangles) / 3, allocator)
	for t := 0; t + 2 < len(mesh.triangles); t += 3 {
		a, b, c := mesh.triangles[t], mesh.triangles[t + 1], mesh.triangles[t + 2]
		p, q, r := mesh.vertices[a], mesh.vertices[b], mesh.vertices[c]
		normal := rig_cross(q - p, r - p)
		result[t / 3] = {a, b, c, i32(t / 3), normal, rig_length(normal), rig_distance(p, q), rig_distance(q, r), rig_distance(r, p)}
	}
	return result
}

// The triangles touching each vertex, ascending (compressed rows).
Rig_Touching :: struct {
	start: []i32,
	faces: []i32,
}

rig_touching_of :: #force_inline proc "contextless" (t: Rig_Touching, v: int) -> []i32 {
	return t.faces[t.start[v]:t.start[v + 1]]
}

// ---- what a character's validation reuses ---------------------------------------------
// The library rebuilds these for each ValidationGeometry and caches the
// patch map per character; the port measures each once per character, on the
// heap, until rig_validation_release.

@(private)
Character_Cache :: struct {
	mutex:           sync.Mutex,
	// rig_character_fingerprint when measured: a character freed without
	// rig_validation_release and a new one at its address are told apart.
	fingerprint:     u64,
	height:          f32,
	// The face area a joint probe's largest fold is counted in
	// (rig_validation_fold_unit), 0 until measured.
	fold_unit:       f32,
	body:            [][3]f32,
	faces:           [][]Rig_Bind_Triangle,
	neighbors:       []Rig_Adjacency,
	touching:        []Rig_Touching,
	fine_known:      bool,
	fine:            bool,
	// Most faces finer than the patch, whatever the mean edge says.
	fine_dense:      bool,
	patches:         [][]i32,
	patch_count:     int,
	joint_distances: map[[3]f32]f32,
}

@(private = "file")
caches_mutex: sync.Mutex
@(private = "file")
caches: map[^Rig_Character]^Character_Cache

@(private)
character_cache :: proc(character: ^Rig_Character) -> ^Character_Cache {
	sync.mutex_lock(&caches_mutex)
	defer sync.mutex_unlock(&caches_mutex)
	context.allocator = runtime.heap_allocator()
	fingerprint := rig_character_fingerprint(character)
	if c, ok := caches[character]; ok {
		if c.fingerprint == fingerprint {
			return c
		}
		delete_key(&caches, character)
		character_cache_free(c)
	}
	c := new(Character_Cache)
	c.fingerprint = fingerprint
	c.height = rig_character_anatomical_height(character)
	caches[character] = c
	return c
}

// Frees what validation measured on a character; call before the character
// is freed or changed.
rig_validation_release :: proc(character: ^Rig_Character) {
	sync.mutex_lock(&caches_mutex)
	defer sync.mutex_unlock(&caches_mutex)
	c, ok := caches[character]
	if !ok {
		return
	}
	delete_key(&caches, character)
	character_cache_free(c)
}

@(private = "file")
character_cache_free :: proc(c: ^Character_Cache) {
	context.allocator = runtime.heap_allocator()
	for f in c.faces {
		delete(f)
	}
	delete(c.faces)
	for &n in c.neighbors {
		delete(n.offsets)
		delete(n.items)
	}
	delete(c.neighbors)
	for t in c.touching {
		delete(t.start)
		delete(t.faces)
	}
	delete(c.touching)
	for p in c.patches {
		delete(p)
	}
	delete(c.patches)
	delete(c.body)
	delete(c.joint_distances)
	free(c)
}

@(private)
cache_faces :: proc(character: ^Rig_Character, c: ^Character_Cache) -> [][]Rig_Bind_Triangle {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.faces == nil {
		context.allocator = runtime.heap_allocator()
		c.faces = make([][]Rig_Bind_Triangle, len(character.meshes))
		for m, p in character.meshes {
			c.faces[p] = rig_bind_triangles_measure(m)
		}
	}
	return c.faces
}

@(private)
cache_neighbors :: proc(character: ^Rig_Character, c: ^Character_Cache) -> []Rig_Adjacency {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.neighbors == nil {
		context.allocator = runtime.heap_allocator()
		c.neighbors = make([]Rig_Adjacency, len(character.meshes))
		for m, p in character.meshes {
			c.neighbors[p] = rig_neighbors(m)
		}
	}
	return c.neighbors
}

@(private)
cache_touching :: proc(character: ^Rig_Character, c: ^Character_Cache) -> []Rig_Touching {
	faces := cache_faces(character, c)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.touching == nil {
		context.allocator = runtime.heap_allocator()
		c.touching = make([]Rig_Touching, len(character.meshes))
		for m, p in character.meshes {
			start := make([]i32, len(m.vertices) + 1)
			for f in faces[p] {
				start[f.a + 1] += 1
				start[f.b + 1] += 1
				start[f.c + 1] += 1
			}
			for v in 0 ..< len(m.vertices) {
				start[v + 1] += start[v]
			}
			items := make([]i32, start[len(m.vertices)])
			fill := make([]i32, len(m.vertices), context.temp_allocator)
			for f, t in faces[p] {
				for v in ([3]i32{f.a, f.b, f.c}) {
					items[start[v] + fill[v]] = i32(t)
					fill[v] += 1
				}
			}
			c.touching[p] = {start, items}
		}
	}
	return c.touching
}

@(private)
cache_body :: proc(character: ^Rig_Character, c: ^Character_Cache) -> [][3]f32 {
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.body == nil {
		c.body = rig_body_vertices(character, runtime.heap_allocator())
	}
	return c.body
}

// The bind face area a joint probe's largest fold is counted in
// (Rig_Stress_Result.largest_fold): the character's median face, or what
// rig_validation_fold_unit_set gave it.
rig_validation_fold_unit :: proc(character: ^Rig_Character) -> f32 {
	c := character_cache(character)
	faces := cache_faces(character, c)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.fold_unit == 0 {
		total := 0
		for part in faces {
			total += len(part)
		}
		areas := make([dynamic]f32, 0, total, context.temp_allocator)
		for part in faces {
			for f in part {
				if rig_finite_f(f.area) && f.area > 0 {
					append(&areas, f.area)
				}
			}
		}
		c.fold_unit = len(areas) > 0 ? rig_quantile_sorted(areas[:], .5) : 1
	}
	return c.fold_unit
}

// Counts a character's probe folds in another mesh's faces: a dense
// character rigged through a proxy in the proxy's, so that its fine faces
// do not shrink the limit to nothing.
rig_validation_fold_unit_set :: proc(character: ^Rig_Character, unit: f32) {
	c := character_cache(character)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	c.fold_unit = unit
}

// RigValidator.Fine: whether the character's mean edge is finer than the
// patch. Off the library-exact path, a character most of whose faces are
// finer than the patch is fine too: subdividing a model leaves its mean edge
// above the library's bar while its creases fold face by face, which the
// library then fails as unsafe stretch nobody could see (Xbot subdivided to
// 155k vertices fails its finger curls while the 28k original passes).
rig_validator_fine :: proc(character: ^Rig_Character, height: f32) -> bool {
	c := character_cache(character)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if !c.fine_known {
		total: f64
		count, small: i64
		cell := height * RIG_PATCH_SCALE
		for mesh in character.meshes {
			for t := 0; t + 2 < len(mesh.triangles); t += 3 {
				a, b, d := mesh.vertices[mesh.triangles[t]], mesh.vertices[mesh.triangles[t + 1]], mesh.vertices[mesh.triangles[t + 2]]
				length := rig_distance(a, b)
				if rig_finite_f(length) {
					total += f64(length)
					count += 1
					if max(length, rig_distance(b, d), rig_distance(d, a)) < cell {
						small += 1
					}
				}
			}
		}
		c.fine = count > 0 && total / f64(count) < f64(height * RIG_PATCH_SCALE * .4)
		c.fine_dense = c.fine || count > 0 && f64(small) >= f64(count) * RIG_FINE_FACE_SHARE
		c.fine_known = true
	}
	return rig_exact_active ? c.fine : c.fine_dense
}

// The share of faces under the patch cell from which a character is judged
// patch by patch off the exact path. Subdivided and scanned characters reach
// 83 to 100%; the coarse fixtures stay near or below half.
RIG_FINE_FACE_SHARE :: .75

// The scale a deformation is judged at, in heights (RigValidator.PatchScale).
RIG_PATCH_SCALE :: f32(.006)

// The patch each bind face belongs to, by its centroid's cell and the axis
// its normal faces most (RigValidator.Patches).
@(private)
cache_patches :: proc(character: ^Rig_Character, c: ^Character_Cache) -> (index: [][]i32, count: int) {
	faces := cache_faces(character, c)
	sync.mutex_lock(&c.mutex)
	defer sync.mutex_unlock(&c.mutex)
	if c.patches != nil {
		return c.patches, c.patch_count
	}
	context.allocator = runtime.heap_allocator()
	cell := c.height * RIG_PATCH_SCALE
	ids := make(map[[4]i64]i32, 1024, context.temp_allocator)
	c.patches = make([][]i32, len(faces))
	for p in 0 ..< len(faces) {
		src := character.meshes[p].vertices
		c.patches[p] = make([]i32, len(faces[p]))
		for face, f in faces[p] {
			center := (src[face.a] + src[face.b] + src[face.c]) / 3
			n := face.normal
			ax, ay, az := abs(n.x), abs(n.y), abs(n.z)
			facing: i64 = ax >= ay && ax >= az ? (n.x < 0 ? 0 : 1) : ay >= az ? (n.y < 0 ? 2 : 3) : (n.z < 0 ? 4 : 5)
			key := [4]i64{i64(math.floor(center.x / cell)), i64(math.floor(center.y / cell)), i64(math.floor(center.z / cell)), facing}
			id, found := ids[key]
			if !found {
				id = i32(len(ids))
				ids[key] = id
			}
			c.patches[p][f] = id
		}
	}
	c.patch_count = len(ids)
	return c.patches, c.patch_count
}

// ---- validation geometry ----------------------------------------------------------------

// Pose transforms the editor measured with s&box's own constraint evaluator
// (RigPoseSample).
Rig_Pose_Sample :: struct {
	pose:      Rig_Stress_Pose,
	positions: [][3]f32,
	rotations: []quaternion128,
}

// Whether bone may hold weight on a vertex (ValidationGeometry.InfluenceAllowed).
Rig_Influence_Allowed :: proc(data: rawptr, part, vertex, bone: int) -> bool

// What one validation and repair run shares (ValidationGeometry): the mesh
// measurements, the poses tested, the trunk ownership and an influence rule.
Rig_Validation_Geometry :: struct {
	character:    ^Rig_Character,
	cache:        ^Character_Cache,
	height:       f32,
	poses:        []Rig_Stress_Pose,
	trunk:        ^Rig_Trunk_Region,
	allowed:      Rig_Influence_Allowed,
	allowed_data: rawptr,
	sampled:      map[string]Rig_Pose_Sample,
}

rig_validation_geometry_make :: proc(character: ^Rig_Character, poses: []Rig_Stress_Pose = nil, trunk: ^Rig_Trunk_Region = nil, allowed: Rig_Influence_Allowed = nil, allowed_data: rawptr = nil, allocator := context.allocator) -> ^Rig_Validation_Geometry {
	g := new(Rig_Validation_Geometry, allocator)
	g.character = character
	g.cache = character_cache(character)
	g.height = g.cache.height
	g.poses = poses != nil ? poses : rig_deformation_poses()
	g.trunk = trunk
	g.allowed = allowed
	g.allowed_data = allowed_data
	return g
}

rig_validation_faces :: proc(g: ^Rig_Validation_Geometry) -> [][]Rig_Bind_Triangle {
	return cache_faces(g.character, g.cache)
}

rig_validation_neighbors :: proc(g: ^Rig_Validation_Geometry) -> []Rig_Adjacency {
	return cache_neighbors(g.character, g.cache)
}

rig_validation_touching :: proc(g: ^Rig_Validation_Geometry) -> []Rig_Touching {
	return cache_touching(g.character, g.cache)
}

rig_validation_body :: proc(g: ^Rig_Validation_Geometry) -> [][3]f32 {
	return cache_body(g.character, g.cache)
}

// A pose's bone transforms: the editor's sample when there is one.
rig_validation_transforms :: proc(g: ^Rig_Validation_Geometry, rig: ^Rig_Generated, pose: Rig_Stress_Pose, allocator := context.allocator) -> Rig_Bone_Transforms {
	if g != nil && g.sampled != nil {
		if s, ok := g.sampled[pose.name]; ok {
			return {s.positions, s.rotations}
		}
	}
	return rig_deformation_pose_transforms(rig, pose, allocator)
}

rig_validation_influence_allowed :: #force_inline proc(g: ^Rig_Validation_Geometry, part, vertex, bone: int) -> bool {
	return g.allowed == nil || g.allowed(g.allowed_data, part, vertex, bone)
}

// ValidationGeometry.Allows: the trunk keeps its ownership and every weight
// passes the influence rule.
rig_validation_allows :: proc(g: ^Rig_Validation_Geometry, part, vertex: int, point: [3]f32, weights: []Rig_Influence) -> bool {
	if g.trunk != nil && !rig_trunk_region_allows(g.trunk, part, vertex, point, weights) {
		return false
	}
	if g.allowed != nil {
		for w in weights {
			if w.weight > 1e-6 && !g.allowed(g.allowed_data, part, vertex, int(w.bone)) {
				return false
			}
		}
	}
	return true
}

// The squared distance from a joint to the nearest body vertex, measured
// once per point.
rig_validation_joint_distance_sq :: proc(g: ^Rig_Validation_Geometry, point: [3]f32) -> f32 {
	body := rig_validation_body(g)
	c := g.cache
	sync.mutex_lock(&c.mutex)
	if d, ok := c.joint_distances[point]; ok {
		sync.mutex_unlock(&c.mutex)
		return d
	}
	sync.mutex_unlock(&c.mutex)
	best := max(f32)
	for p in body {
		best = min(best, rig_distance_sq(p, point))
	}
	sync.mutex_lock(&c.mutex)
	context.allocator = runtime.heap_allocator()
	c.joint_distances[point] = best
	sync.mutex_unlock(&c.mutex)
	return best
}

// ---- surface orientation ------------------------------------------------------------------

// SurfaceOrientation.ReversalLimit: a face whose posed normal points this far
// from its skin-carried bind normal has turned inside out.
RIG_REVERSAL_LIMIT :: f32(-.2)

// SurfaceOrientation.Transported: the bind normal carried by the face's own
// skin, rotated once per bone the corners share.
rig_surface_transported :: proc "contextless" (bind_normal: [3]f32, a, b, c: []Rig_Influence, rotations: []quaternion128) -> [3]f32 {
	CAPACITY :: 16
	bones: [CAPACITY]i32
	carried: [CAPACITY][3]f32
	known := 0
	transported: [3]f32
	corners := [3][]Rig_Influence{a, b, c}
	for corner in corners {
		for w in corner {
			at := 0
			for at < known && bones[at] != w.bone {
				at += 1
			}
			normal: [3]f32
			if at < known {
				normal = carried[at]
			} else {
				normal = rig_rotate(rotations[w.bone], bind_normal)
				if known < CAPACITY {
					bones[known] = w.bone
					carried[known] = normal
					known += 1
				}
			}
			transported += normal * (w.weight / 3)
		}
	}
	return transported
}

// SurfaceOrientation.Measure: the alignment of the posed normal with the
// transported one, and the signed volume ratio of the face's prism.
rig_surface_measure :: proc "contextless" (bind_normal, posed_normal: [3]f32, a, b, c: []Rig_Influence, rotations: []quaternion128) -> (alignment, volume_ratio: f32) {
	transported := rig_surface_transported(bind_normal, a, b, c, rotations)
	denominator := rig_length(posed_normal) * rig_length(transported)
	dot := rig_dot(posed_normal, transported)
	alignment = denominator > 0 && rig_finite_f(denominator) ? rig_clamp(dot / denominator, -1, 1) : math.nan_f32()
	return alignment, dot / rig_length_sq(bind_normal)
}

rig_surface_alignment :: proc "contextless" (bind_normal, posed_normal: [3]f32, a, b, c: []Rig_Influence, rotations: []quaternion128) -> f32 {
	alignment, _ := rig_surface_measure(bind_normal, posed_normal, a, b, c, rotations)
	return alignment
}

// ---- the validator -------------------------------------------------------------------

@(private)
add_issue :: proc(r: ^Rig_Validation_Report, code, message: string, error: bool, role := "") {
	append(&r.issues, Rig_Validation_Issue{code = code, message = message, error = error, role = role})
}

@(private)
has_error :: proc(r: Rig_Validation_Report) -> bool {
	for i in r.issues {
		if i.error {
			return true
		}
	}
	return false
}

@(private)
has_error_except :: proc(r: Rig_Validation_Report, code: string) -> bool {
	for i in r.issues {
		if i.error && i.code != code {
			return true
		}
	}
	return false
}

@(private)
slices_equal :: proc(a, b: []Rig_Influence) -> bool {
	if len(a) != len(b) {
		return false
	}
	for x, i in a {
		if x != b[i] {
			return false
		}
	}
	return true
}

// RigValidator.ValidateAndRepair: clean up every weight row, validate, then
// smooth and repair surfaces while the measured stress improves.
rig_validator_validate_and_repair :: proc(character: ^Rig_Character, rig: ^Rig_Generated, validation: ^Rig_Validation_Geometry = nil) -> Rig_Validation_Report {
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	repairs := 0
	maximum := rig.profile.maximum_influences
	for part in rig.weights {
		for &row, v in part {
			if v & 4095 == 0 && rig_cancelled() {
				break
			}
			cleaned := rig_skinning_cleanup(row, len(rig.bones), maximum)
			if !slices_equal(cleaned, row) {
				row = cleaned
				repairs += 1
			}
		}
	}
	rig_progress_stage(.Validation, len(geometry.poses))
	report := rig_validator_validate(character, rig, nil, geometry)
	report.repairs = repairs
	rig_progress_stage(.Repair)
	return rig_surface_repair_improve(character, rig, rig_weight_repair_improve(character, rig, report, geometry), geometry)
}

@(private = "file")
Measure_Job :: struct {
	character: ^Rig_Character,
	rig:       ^Rig_Generated,
	geometry:  ^Rig_Validation_Geometry,
	poses:     []Rig_Stress_Pose,
	roles:     map[string]bool,
	faces:     [][]Rig_Bind_Triangle,
	height:    f32,
	buffers:   [][][][3]f32,
	tests:     []Maybe(Rig_Stress_Result),
	sampled:   []Rig_Bone_Transforms,
}

// RigValidator.Validate: structure, weights and locality first; then every
// applicable stress pose, measured. faces may be a subset of each mesh's
// triangles; nil measures them all.
rig_validator_validate :: proc(character: ^Rig_Character, rig: ^Rig_Generated, faces: [][]Rig_Bind_Triangle = nil, validation: ^Rig_Validation_Geometry = nil) -> (r: Rig_Validation_Report) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	if rig_cancelled() {
		add_issue(&r, "cancelled", RIG_CANCELLED, true)
		return
	}
	geometry := validation != nil ? validation : rig_validation_geometry_make(character)
	height := geometry.height
	if message := rig_profile_validate(rig.profile); message != "" {
		add_issue(&r, "profile", message, true)
		return
	}
	roles := make(map[string]bool, len(rig.bones), context.temp_allocator)
	names := make(map[string]bool, len(rig.bones), context.temp_allocator)
	body_count := 0
	for m in character.meshes {
		if m.kind == .Body {
			body_count += len(m.vertices)
		}
	}
	for b, i in rig.bones {
		if b.role in roles || b.name in names {
			add_issue(&r, "duplicate", "Duplicate bone assignment.", true, b.role)
		}
		roles[b.role] = true
		names[b.name] = true
		valid_parent := b.parent < i && b.parent >= -1
		if !valid_parent {
			add_issue(&r, "hierarchy", "Invalid skeleton hierarchy.", true, b.role)
		}
		length_sq := rig_q_length_sq(b.rotation)
		if !rig_finite(b.position) || !rig_finite_f(length_sq) || abs(length_sq - 1) > .001 {
			add_issue(&r, "frame", "Invalid bone orientation or position.", true, b.role)
		}
		if b.deform && body_count > 0 && rig_validation_joint_distance_sq(geometry, b.position) > height * height * .15 * .15 {
			add_issue(&r, "joint-placement", fmt.aprintf("%s is too far from the character. Check its landmark.", b.role), true, b.role)
		}
		definition: ^Rig_Bone_Definition
		for &d in rig.profile.bones {
			if d.role == b.role {
				definition = &d
				break
			}
		}
		parent_role := ""
		if valid_parent && b.parent >= 0 {
			parent_role = rig.bones[b.parent].role
		}
		if definition == nil || definition.name != b.name || !valid_parent || parent_role != definition.parent {
			add_issue(&r, "mapping", "Skeleton differs from the selected profile.", true, b.role)
		}
	}
	for d in rig.profile.bones {
		if d.required && !(d.role in roles) {
			add_issue(&r, "required", fmt.aprintf("Missing %s.", d.role), true, d.role)
		}
	}
	if len(rig.weights) != len(character.meshes) {
		add_issue(&r, "weights", "Missing mesh skinning.", true)
		return
	}
	// The library adds an issue per vertex; one of each kind says the same.
	seen: bit_set[0 ..< 3]
	for part, p in rig.weights {
		if len(part) != len(character.meshes[p].vertices) {
			add_issue(&r, "weights", "Skinning vertex count mismatch.", true)
			continue
		}
		for row in part {
			if (len(row) == 0 || len(row) > rig.profile.maximum_influences) && !(0 in seen) {
				add_issue(&r, "influences", "Invalid influence count.", true)
				seen += {0}
			}
			// LINQ's Sum of floats accumulates in double.
			sum_64: f64
			bad := false
			for w in row {
				if w.bone < 0 || int(w.bone) >= len(rig.bones) || !rig_finite_f(w.weight) || w.weight <= 0 {
					bad = true
				}
				sum_64 += f64(w.weight)
			}
			sum := f32(sum_64)
			if bad && !(1 in seen) {
				add_issue(&r, "influences", "Invalid weight or bone index.", true)
				seen += {1}
			}
			if abs(sum - 1) > .0001 && !(2 in seen) {
				add_issue(&r, "normalization", "Weights do not sum to one.", true)
				seen += {2}
			}
		}
	}
	if has_error(r) {
		return
	}
	rig_validate_helper_placement(character, rig, height, &r)
	if geometry.allowed != nil {
		for part, p in rig.weights {
			for row, v in part {
				for w in row {
					if w.weight > 1e-6 && !geometry.allowed(geometry.allowed_data, p, v, int(w.bone)) {
						add_issue(&r, "weight-ownership", "A weight repair crossed a confirmed anatomical boundary.", true, rig.bones[w.bone].role)
						return
					}
				}
			}
		}
	}
	if geometry.trunk != nil && rig_trunk_region_has_bleeding(geometry.trunk, character, rig) {
		add_issue(&r, "weight-bleeding", "A weight repair reintroduced a remote torso attachment.", true)
		return
	}
	ends := rig_geometry_segment_ends(rig, context.temp_allocator)
	locality := rig_skinning_locality_make(character, rig, ends)
	for mesh, p in character.meshes {
		if mesh.kind == .Accessory {
			continue
		}
		// The first vertex with a bad influence, found on every core.
		v := first_far_vertex(mesh.vertices, rig.weights[p], rig, ends, &locality)
		if v < 0 {
			continue
		}
		point := mesh.vertices[v]
		for w in rig.weights[p][v] {
			bone := rig.bones[w.bone]
			if !bone.deform {
				add_issue(&r, "nondeforming-influence", "Skinning references a non-deforming bone.", true, bone.role)
				break
			}
			if w.weight > .05 && rig_distance(point, rig_closest_on_segment(point, bone.position, ends[w.bone])) > rig_skinning_locality_limit(&locality, int(w.bone), point) {
				add_issue(&r, "weight-region", fmt.aprintf("Mesh '%s' is influenced by a distant anatomical region (%s).", mesh.name, bone.role), true, bone.role)
				break
			}
		}
	}
	if has_error(r) {
		return
	}
	measured := faces != nil ? faces : rig_validation_faces(geometry)
	specifications := geometry.poses
	tests := make([]Maybe(Rig_Stress_Result), len(specifications), context.temp_allocator)
	total := 0
	for m in character.meshes {
		total += len(m.vertices)
	}
	workers := min(rig_work_workers(total), len(specifications))
	job := Measure_Job {
		character = character,
		rig       = rig,
		geometry  = geometry,
		poses     = specifications,
		roles     = roles,
		faces     = measured,
		height    = height,
		buffers   = make([][][][3]f32, max(workers, 1), context.temp_allocator),
		tests     = tests,
	}
	for w in 0 ..< max(workers, 1) {
		job.buffers[w] = make_pose_buffers(character, context.temp_allocator)
	}
	// Known before the threads start: the fineness and patches are measured
	// under a lock, and the sampled poses are read only.
	if rig_validator_fine(character, height) {
		cache_patches(character, geometry.cache)
	}
	rig_parallel_for(len(specifications), workers, &job, proc(raw: rawptr, worker, item: int) {
		job := (^Measure_Job)(raw)
		pose := job.poses[item]
		defer rig_progress_advance()
		if !rig_deformation_is_applicable(pose, job.roles) || rig_cancelled() {
			return
		}
		arena: runtime.Arena
		context.allocator = runtime.arena_allocator(&arena)
		defer runtime.arena_destroy(&arena)
		transforms := rig_validation_transforms(job.geometry, job.rig, pose)
		buffer := job.buffers[worker]
		still := still_bones(job.rig, transforms, job.height)
		skin_measured(job.character, job.rig, transforms.positions, transforms.rotations, still, job.faces, buffer)
		result := rig_validator_measure_deformed(job.character, job.rig, pose.name, job.faces, buffer, transforms.rotations, job.height, still)
		result.role = pose.role
		job.tests[item] = result
	})
	if rig_cancelled() {
		add_issue(&r, "cancelled", RIG_CANCELLED, true)
		return
	}
	for pose, i in specifications {
		test, ok := tests[i].?
		if !ok {
			add_issue(&r, "optional-pose", fmt.aprintf("%s: optional joints absent.", pose.name), false, pose.role)
			continue
		}
		append(&r.stress_tests, test)
		if test.reversed_triangles > 0 {
			add_issue(&r, "surface-reversal", fmt.aprintf("%s: %d surface triangles reverse orientation.", pose.name, test.reversed_triangles), false, pose.role)
		}
		if test.non_finite_vertices > 0 || test.non_finite_measurements > 0 {
			add_issue(&r, "deformation", fmt.aprintf("%s: deformation produced non-finite coordinates or measurements.", pose.name), true, pose.role)
		} else if test.maximum_stretch > 4 || test.minimum_area_ratio < .025 {
			add_issue(&r, "deformation", fmt.aprintf("%s: unsafe deformation (stretch %.2f, area ratio %.3f).", pose.name, test.maximum_stretch, test.minimum_area_ratio), true, pose.role)
		}
	}
	return
}

// One buffer per mesh, as large as its vertices.
make_pose_buffers :: proc(character: ^Rig_Character, allocator := context.allocator) -> [][][3]f32 {
	out := make([][][3]f32, len(character.meshes), allocator)
	for m, i in character.meshes {
		out[i] = make([][3]f32, len(m.vertices), allocator)
	}
	return out
}

// RigValidator.Still: bones the pose leaves at their bind transform.
still_bones :: proc(rig: ^Rig_Generated, transforms: Rig_Bone_Transforms, height: f32, allocator := context.allocator) -> []bool {
	still := make([]bool, len(rig.bones), allocator)
	for b, i in rig.bones {
		still[i] = transforms.rotations[i] == 1 && rig_distance(transforms.positions[i], b.position) <= height * 1e-6
	}
	return still
}

// The first vertex an influence of a non-deforming bone, or a strong one of
// a bone past its locality limit, reaches; -1 for none.
@(private = "file")
first_far_vertex :: proc(vertices: [][3]f32, weights: [][]Rig_Influence, rig: ^Rig_Generated, ends: [][3]f32, locality: ^Rig_Skinning_Locality) -> int {
	Job :: struct {
		vertices: [][3]f32,
		weights:  [][]Rig_Influence,
		rig:      ^Rig_Generated,
		ends:     [][3]f32,
		locality: ^Rig_Skinning_Locality,
		first:    int,
	}
	job := Job{vertices, weights, rig, ends, locality, len(vertices)}
	CHUNK :: 4096
	rig_parallel_for((len(vertices) + CHUNK - 1) / CHUNK, rig_work_workers(len(vertices)), &job, proc(data: rawptr, worker, item: int) {
		job := (^Job)(data)
		for v in item * CHUNK ..< min((item + 1) * CHUNK, len(job.vertices)) {
			if v >= sync.atomic_load(&job.first) {
				return
			}
			point := job.vertices[v]
			for w in job.weights[v] {
				bone := job.rig.bones[w.bone]
				if !bone.deform || w.weight > .05 && rig_distance(point, rig_closest_on_segment(point, bone.position, job.ends[w.bone])) > rig_skinning_locality_limit(job.locality, int(w.bone), point) {
					for {
						seen := sync.atomic_load(&job.first)
						if v >= seen {
							return
						}
						if _, swapped := sync.atomic_compare_exchange_strong(&job.first, seen, v); swapped {
							return
						}
					}
				}
			}
		}
	})
	return job.first < len(vertices) ? job.first : -1
}

// Skins what a measurement with still bones reads: the vertices some moving
// bone carries and those of faces with one. The rest, which a still pose
// leaves in place, keep their bind position, finite where the full skin is.
@(private = "file")
skin_measured :: proc(character: ^Rig_Character, rig: ^Rig_Generated, positions: [][3]f32, rotations: []quaternion128, still: []bool, faces: [][]Rig_Bind_Triangle, destination: [][][3]f32) {
	runtime.DEFAULT_TEMP_ALLOCATOR_TEMP_GUARD()
	motions := rig_bone_motions(rig, positions, rotations)
	for mesh, p in character.meshes {
		weights := rig.weights[p]
		dst := destination[p]
		// 1: a moving bone carries it; 2: a face with such a vertex has it.
		marks := make([]u8, len(mesh.vertices), context.temp_allocator)
		for row, v in weights {
			marks[v] = moves(row, still) ? 1 : 0
		}
		for f in faces[p] {
			if (marks[f.a] | marks[f.b] | marks[f.c]) & 1 != 0 {
				marks[f.a] |= 2
				marks[f.b] |= 2
				marks[f.c] |= 2
			}
		}
		for point, v in mesh.vertices {
			dst[v] = marks[v] != 0 ? rig_skin_point(motions, point, weights[v]) : point
		}
	}
}

// RigValidator.MeasurePose: one pose into deformed, then measured.
rig_validator_measure_pose :: proc(character: ^Rig_Character, rig: ^Rig_Generated, pose: Rig_Stress_Pose, faces: [][]Rig_Bind_Triangle, deformed: [][][3]f32, height: f32) -> Rig_Stress_Result {
	transforms := rig_deformation_pose_transforms(rig, pose, context.temp_allocator)
	rig_deformation_apply_transforms(character, rig, transforms.positions, transforms.rotations, deformed)
	result := rig_validator_measure_deformed(character, rig, pose.name, faces, deformed, transforms.rotations, height)
	result.role = pose.role
	return result
}

@(private = "file")
moves :: #force_inline proc "contextless" (weights: []Rig_Influence, still: []bool) -> bool {
	for w in weights {
		if !still[w.bone] {
			return true
		}
	}
	return false
}

// RigValidator.MeasureDeformed: the worst stretch and area ratio and the
// reversed faces; a character finer than the patch is judged patch by patch.
rig_validator_measure_deformed :: proc(character: ^Rig_Character, rig: ^Rig_Generated, name: string, faces: [][]Rig_Bind_Triangle, deformed: [][][3]f32, rotations: []quaternion128, height: f32, still: []bool = nil) -> Rig_Stress_Result {
	if rig_validator_fine(character, height) {
		return measure_patches(character, rig, name, faces, deformed, rotations, height, still)
	}
	stretch, min_area: f32 = 1, 1
	source_edge, deformed_edge: f32
	non_finite, invalid, reversed := 0, 0, 0
	surface_area, reversed_area, folded_area: f64
	largest_fold: f32
	tiny_area := height * height * 1e-10
	tiny_edge := height * 1e-6
	for p in 0 ..< len(character.meshes) {
		dst := deformed[p]
		for v in dst {
			if !rig_finite(v) {
				non_finite += 1
			}
		}
		weights := rig.weights[p]
		for face in faces[p] {
			i, j, k := face.a, face.b, face.c
			if still != nil && !moves(weights[i], still) && !moves(weights[j], still) && !moves(weights[k], still) {
				if !rig_finite_f(face.area) {
					invalid += 1
				} else if face.area > tiny_area {
					surface_area += f64(face.area)
				}
				for e in 0 ..< 3 {
					_, _, length := rig_bind_triangle_edge(face, e)
					if !rig_finite_f(length) {
						invalid += 1
					}
				}
				continue
			}
			posed_normal := rig_cross(dst[j] - dst[i], dst[k] - dst[i])
			area, posed_area := face.area, rig_length(posed_normal)
			if !rig_finite_f(area) || !rig_finite_f(posed_area) {
				invalid += 1
			} else if area > tiny_area {
				ratio := posed_area / area
				if rig_finite_f(ratio) {
					min_area = min(min_area, ratio)
				} else {
					invalid += 1
				}
				surface_area += f64(area)
				alignment := rig_surface_alignment(face.normal, posed_normal, weights[i], weights[j], weights[k], rotations)
				if alignment < RIG_REVERSAL_LIMIT {
					reversed += 1
					reversed_area += f64(area)
				}
				if alignment < RIG_REVERSAL_LIMIT || ratio < .025 {
					folded_area += f64(area)
					largest_fold = max(largest_fold, area)
				}
			}
			for e in 0 ..< 3 {
				a, b, length := rig_bind_triangle_edge(face, e)
				posed_length := rig_distance(dst[a], dst[b])
				if !rig_finite_f(length) || !rig_finite_f(posed_length) {
					invalid += 1
					continue
				}
				if length <= tiny_edge {
					continue
				}
				ratio := posed_length / length
				if !rig_finite_f(ratio) {
					invalid += 1
					continue
				}
				if ratio > stretch {
					stretch, source_edge, deformed_edge = ratio, length, posed_length
				}
			}
		}
	}
	return {
		pose = name,
		maximum_stretch = stretch,
		minimum_area_ratio = min_area,
		non_finite_vertices = non_finite,
		source_edge_length = source_edge,
		deformed_edge_length = deformed_edge,
		non_finite_measurements = invalid,
		reversed_triangles = reversed,
		reversed_area_fraction = surface_area > 0 ? f32(reversed_area / surface_area) : 0,
		folded_area_fraction = surface_area > 0 ? f32(folded_area / surface_area) : 0,
		largest_fold = fold_size(character, largest_fold),
	}
}

@(private = "file")
Patch :: struct {
	posed, transported:       [3]f32,
	bind_area, posed_area:    f64,
	bind_edges, posed_edges:  f64,
}

@(private = "file")
measure_patches :: proc(character: ^Rig_Character, rig: ^Rig_Generated, name: string, faces: [][]Rig_Bind_Triangle, deformed: [][][3]f32, rotations: []quaternion128, height: f32, still: []bool) -> Rig_Stress_Result {
	non_finite, invalid := 0, 0
	surface_area: f64
	index, count := cache_patches(character, character_cache(character))
	patches := make([]Patch, count, context.temp_allocator)
	tiny_area := height * height * 1e-10
	tiny_edge := height * 1e-6
	for p in 0 ..< len(character.meshes) {
		dst := deformed[p]
		for v in dst {
			if !rig_finite(v) {
				non_finite += 1
			}
		}
		weights := rig.weights[p]
		own := index[p]
		for face in faces[p] {
			i, j, k := face.a, face.b, face.c
			if !rig_finite_f(face.area) {
				invalid += 1
				continue
			}
			if face.area <= tiny_area {
				continue
			}
			if still != nil && !moves(weights[i], still) && !moves(weights[j], still) && !moves(weights[k], still) {
				surface_area += f64(face.area)
				continue
			}
			posed_normal := rig_cross(dst[j] - dst[i], dst[k] - dst[i])
			posed_area := rig_length(posed_normal)
			if !rig_finite_f(posed_area) {
				invalid += 1
				continue
			}
			patch := &patches[own[face.face]]
			patch.posed += posed_normal
			patch.transported += rig_surface_transported(face.normal, weights[i], weights[j], weights[k], rotations)
			patch.bind_area += f64(face.area)
			patch.posed_area += f64(posed_area)
			surface_area += f64(face.area)
			for e in 0 ..< 3 {
				a, b, length := rig_bind_triangle_edge(face, e)
				posed_length := rig_distance(dst[a], dst[b])
				if !rig_finite_f(length) || !rig_finite_f(posed_length) {
					invalid += 1
					continue
				}
				if length <= tiny_edge {
					continue
				}
				patch.bind_edges += f64(length) * f64(length)
				patch.posed_edges += f64(posed_length) * f64(posed_length)
			}
		}
	}
	stretch, min_area: f32 = 1, 1
	source_edge, deformed_edge: f32
	reversed := 0
	reversed_area, folded_area: f64
	largest_fold: f32
	for patch in patches {
		if patch.bind_area <= 0 && patch.bind_edges <= 0 {
			continue
		}
		area_ratio: f32 = 1
		if patch.bind_area > 0 {
			ratio := f32(patch.posed_area / patch.bind_area)
			area_ratio = ratio
			if rig_finite_f(ratio) {
				min_area = min(min_area, ratio)
			} else {
				invalid += 1
			}
		}
		denominator := rig_length(patch.posed) * rig_length(patch.transported)
		alignment := denominator > 0 && rig_finite_f(denominator) ? rig_clamp(rig_dot(patch.posed, patch.transported) / denominator, -1, 1) : math.nan_f32()
		if math.is_nan(alignment) {
			invalid += 1
		} else if alignment < RIG_REVERSAL_LIMIT {
			reversed += 1
			reversed_area += patch.bind_area
		}
		if alignment < RIG_REVERSAL_LIMIT || area_ratio < .025 {
			folded_area += patch.bind_area
			largest_fold = max(largest_fold, f32(patch.bind_area))
		}
		if patch.bind_edges > 0 {
			ratio := f32(math.sqrt(patch.posed_edges / patch.bind_edges))
			if !rig_finite_f(ratio) {
				invalid += 1
			} else if ratio > stretch {
				stretch = ratio
				source_edge = f32(math.sqrt(patch.bind_edges))
				deformed_edge = f32(math.sqrt(patch.posed_edges))
			}
		}
	}
	return {
		pose = name,
		maximum_stretch = stretch,
		minimum_area_ratio = min_area,
		non_finite_vertices = non_finite,
		source_edge_length = source_edge,
		deformed_edge_length = deformed_edge,
		non_finite_measurements = invalid,
		reversed_triangles = reversed,
		reversed_area_fraction = surface_area > 0 ? f32(reversed_area / surface_area) : 0,
		folded_area_fraction = surface_area > 0 ? f32(folded_area / surface_area) : 0,
		largest_fold = fold_size(character, largest_fold),
	}
}

// A fold's bind area in the character's fold unit (rig_validation_fold_unit).
@(private)
fold_size :: proc(character: ^Rig_Character, area: f32) -> f32 {
	return area > 0 ? area / rig_validation_fold_unit(character) : 0
}

// The applicable poses' names, sorted ordinally (the library's .Order()).
rig_expected_poses :: proc(poses: []Rig_Stress_Pose, roles: map[string]bool, allocator := context.temp_allocator) -> []string {
	out := make([dynamic]string, 0, len(poses), allocator)
	for p in poses {
		if rig_deformation_is_applicable(p, roles) {
			append(&out, p.name)
		}
	}
	sort_strings(out[:])
	return out[:]
}

// Ordinal sort, as .NET's string Order() with the ordinal comparer the
// library's names compare equal under (ASCII names).
sort_strings :: proc(values: []string) {
	for i in 1 ..< len(values) {
		v := values[i]
		j := i
		for j > 0 && values[j - 1] > v {
			values[j] = values[j - 1]
			j -= 1
		}
		values[j] = v
	}
}
