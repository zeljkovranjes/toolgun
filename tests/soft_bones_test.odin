package tests

import "core:encoding/base64"
import "core:fmt"
import "core:math"
import "core:math/linalg"
import "core:mem/virtual"
import "core:os"
import "core:slice"
import "core:strings"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/dmx"
import "../src/presenters"
import "../src/usecases"

@(private = "file")
Soft_Joint :: struct {
	name:   string,
	parent: int,
	at:     [3]f32,
}

// A person without a bone in the chest, glTF's metres and Y up, facing +Z.
@(private = "file")
SOFT_JOINTS := [?]Soft_Joint {
	{"Hips", -1, {0, 1.0, 0}},
	{"Spine", 0, {0, 1.15, 0}},
	{"Head", 1, {0, 1.6, 0}},
	{"LeftArm", 1, {0.22, 1.45, 0}},
	{"LeftForeArm", 3, {0.5, 1.45, 0}},
	{"RightArm", 1, {-0.22, 1.45, 0}},
	{"RightForeArm", 5, {-0.5, 1.45, 0}},
	{"LeftUpLeg", 0, {0.1, 0.95, 0}},
	{"LeftLeg", 7, {0.1, 0.5, 0}},
	{"RightUpLeg", 0, {-0.1, 0.95, 0}},
	{"RightLeg", 9, {-0.1, 0.5, 0}},
}

@(private = "file")
soft_person :: proc() -> string {
	positions: [dynamic][3]f32
	normals: [dynamic][3]f32
	joints: [dynamic][4]u8
	weights: [dynamic][4]f32
	indices: [dynamic]u16
	ball :: proc(positions, normals: ^[dynamic][3]f32, joints: ^[dynamic][4]u8, weights: ^[dynamic][4]f32, indices: ^[dynamic]u16, centre, size: [3]f32, joint: u8) {
		ROWS, SIDES :: 24, 32
		base := u16(len(positions))
		for r in 0 ..= ROWS {
			for s in 0 ..= SIDES {
				a, b := f32(r) / ROWS * math.PI, f32(s) / SIDES * math.TAU
				n := [3]f32{math.sin(a) * math.sin(b), math.cos(a), math.sin(a) * math.cos(b)}
				append(positions, centre + n * size)
				append(normals, linalg.normalize(n / size))
				append(joints, [4]u8{joint, 0, 0, 0})
				// The trunk's lower half goes over to the hips.
				hips: f32 = joint == 1 ? clamp((1.25 - centre.y - n.y * size.y) / 0.2, 0, 1) : 0
				append(weights, [4]f32{1 - hips, hips, 0, 0})
				if r < ROWS && s < SIDES {
					i := base + u16(r * (SIDES + 1) + s)
					append(indices, i, i + SIDES + 1, i + 1, i + 1, i + SIDES + 1, i + SIDES + 2)
				}
			}
		}
	}
	ball(&positions, &normals, &joints, &weights, &indices, {0, 1.25, 0}, {0.2, 0.33, 0.13}, 1)
	ball(&positions, &normals, &joints, &weights, &indices, {0, 1.7, 0}, {0.1, 0.13, 0.1}, 2)
	ball(&positions, &normals, &joints, &weights, &indices, {0.5, 1.45, 0}, {0.32, 0.05, 0.05}, 3)
	ball(&positions, &normals, &joints, &weights, &indices, {-0.5, 1.45, 0}, {0.32, 0.05, 0.05}, 5)
	ball(&positions, &normals, &joints, &weights, &indices, {0.1, 0.5, 0}, {0.08, 0.5, 0.08}, 7)
	ball(&positions, &normals, &joints, &weights, &indices, {-0.1, 0.5, 0}, {0.08, 0.5, 0.08}, 9)
	n := len(positions)
	bytes: [dynamic]u8
	append(&bytes, ..slice.to_bytes(positions[:]))
	append(&bytes, ..slice.to_bytes(normals[:]))
	append(&bytes, ..slice.to_bytes(weights[:]))
	append(&bytes, ..slice.to_bytes(joints[:]))
	append(&bytes, ..slice.to_bytes(indices[:]))
	for len(bytes) % 4 != 0 {
		append(&bytes, 0)
	}
	bind := len(bytes)
	for j in SOFT_JOINTS {
		m := [16]f32{1, 0, 0, 0, 0, 1, 0, 0, 0, 0, 1, 0, -j.at.x, -j.at.y, -j.at.z, 1}
		append(&bytes, ..slice.to_bytes(m[:]))
	}
	encoded, _ := base64.encode(bytes[:])
	b := strings.builder_make()
	strings.write_string(&b, `{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[0,`)
	fmt.sbprintf(&b, "%d]}],", len(SOFT_JOINTS))
	strings.write_string(&b, `"nodes":[`)
	for j, i in SOFT_JOINTS {
		at := j.parent >= 0 ? j.at - SOFT_JOINTS[j.parent].at : j.at
		strings.write_string(&b, `{"name":"`)
		strings.write_string(&b, j.name)
		strings.write_string(&b, `","translation":[`)
		fmt.sbprintf(&b, "%g,%g,%g]", at.x, at.y, at.z)
		first := true
		for other, k in SOFT_JOINTS {
			if other.parent == i {
				strings.write_string(&b, first ? `,"children":[` : ",")
				fmt.sbprintf(&b, "%d", k)
				first = false
			}
		}
		strings.write_string(&b, first ? "}," : "]},")
	}
	strings.write_string(&b, `{"name":"body","mesh":0,"skin":0}],"skins":[{"inverseBindMatrices":5,"joints":[0,1,2,3,4,5,6,7,8,9,10]}],"materials":[{"name":"skin"}],"meshes":[{"primitives":[{"attributes":{"POSITION":0,"NORMAL":1,"WEIGHTS_0":2,"JOINTS_0":3},"indices":4,"material":0}]}],"buffers":[{"byteLength":`)
	fmt.sbprintf(&b, "%d", len(bytes))
	strings.write_string(&b, `,"uri":"data:application/octet-stream;base64,`)
	strings.write_string(&b, encoded)
	strings.write_string(&b, `"}],"bufferViews":[`)
	at := 0
	for size, i in ([5]int{12 * n, 12 * n, 16 * n, 4 * n, 2 * len(indices)}) {
		strings.write_string(&b, i > 0 ? `,{"buffer":0,"byteOffset":` : `{"buffer":0,"byteOffset":`)
		fmt.sbprintf(&b, "%d", at)
		strings.write_string(&b, `,"byteLength":`)
		fmt.sbprintf(&b, "%d", size)
		strings.write_string(&b, "}")
		at += size
	}
	strings.write_string(&b, `,{"buffer":0,"byteOffset":`)
	fmt.sbprintf(&b, "%d", bind)
	strings.write_string(&b, `,"byteLength":704}],"accessors":[`)
	for type, i in ([5]string{`5126,"type":"VEC3","min":[-1,0,-1],"max":[1,2,1]`, `5126,"type":"VEC3"`, `5126,"type":"VEC4"`, `5121,"type":"VEC4"`, `5123,"type":"SCALAR"`}) {
		strings.write_string(&b, i > 0 ? `,{"bufferView":` : `{"bufferView":`)
		fmt.sbprintf(&b, "%d", i)
		strings.write_string(&b, `,"count":`)
		fmt.sbprintf(&b, "%d", i == 4 ? len(indices) : n)
		strings.write_string(&b, `,"componentType":`)
		strings.write_string(&b, type)
		strings.write_string(&b, "}")
	}
	strings.write_string(&b, `,{"bufferView":5,"count":11,"componentType":5126,"type":"MAT4"}]}`)
	return strings.to_string(b)
}

// Each point's bones by name with their weights, whatever numbers they have.
@(private = "file")
soft_skin :: proc(session: usecases.Sway_Session) -> []map[string]f32 {
	out := make([dynamic]map[string]f32)
	for m in session.source.meshes {
		for joints, v in m.joints {
			held := make(map[string]f32)
			for j, k in joints {
				if m.weights[v][k] > 0 {
					held[session.source.skeleton.bones[j].name] += m.weights[v][k]
				}
			}
			append(&out, held)
		}
	}
	return out[:]
}

@(private = "file")
soft_same_skin :: proc(t: ^testing.T, a, b: []map[string]f32, what: string) {
	if !testing.expectf(t, len(a) == len(b), "%s: %d points, not %d", what, len(b), len(a)) {
		return
	}
	worst: f32
	for held, i in a {
		for name, w in held {
			worst = max(worst, abs(w - (b[i][name] or_else 0)))
		}
	}
	testing.expectf(t, worst < 2e-3, "%s: a weight is off by %g", what, worst)
}

@(private = "file")
soft_opened :: proc(t: ^testing.T, s: usecases.Services, path: string) -> (session: usecases.Sway_Session, ok: bool) {
	problem: string
	session, problem = usecases.sway_open(s, path, "")
	return session, testing.expect_value(t, problem, "")
}

@(private = "file")
SOFT_CHEST :: domain.Soft_Spot {
	name   = "soft_1",
	at     = {0.08, 1.38, 0.105},
	normal = {0.2, 0.2, 1},
	radius = 0.09,
}

@(test)
soft_bones_go_in_on_both_sides_and_come_out_again :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	put_file(t, join(folder, "person.gltf"), soft_person())
	s := adapters.os_services()
	before, opened := soft_opened(t, s, join(folder, "person.gltf"))
	if !opened {
		return
	}
	count := len(before.source.skeleton.bones)
	made := usecases.soft_session(before, {spots = {SOFT_CHEST}})
	bones := made.source.skeleton.bones
	if !testing.expect_value(t, len(bones), count + 2) {
		return
	}
	testing.expect_value(t, bones[count].name, "soft_1_l")
	testing.expect_value(t, bones[count + 1].name, "soft_1_r")
	testing.expect_value(t, bones[bones[count].parent].name, "Spine")
	l, r := bones[count].rest.translation, bones[count + 1].rest.translation
	testing.expectf(t, linalg.length(l - r * [3]f32{-1, 1, 1}) < 1e-3, "%v is no mirror of %v", r, l)

	// The most at the spot, nothing past its size, none from the arms.
	most: f32
	for held, i in soft_skin(made) {
		share := held["soft_1_l"] or_else 0
		p := made.source.meshes[0].positions[i]
		most = max(most, share)
		testing.expectf(t, share == 0 || linalg.length(p - SOFT_CHEST.at) < SOFT_CHEST.radius, "a point %v away gives by %v", linalg.length(p - SOFT_CHEST.at), share)
		testing.expect(t, share == 0 || !("LeftArm" in held), "the arm gives as well")
	}
	testing.expectf(t, most > 0.7, "the spot itself gives by %v", most)
	testing.expect_value(t, len(before.source.skeleton.bones), count)

	// It bounces, and a click in the middle makes one bone.
	chains, _ := usecases.sway_chains(made)
	testing.expect_value(t, len(chains), 2)
	for c in chains {
		testing.expect_value(t, c.preset, domain.Sway_Preset.Bounce)
	}
	belly := usecases.soft_session(before, {spots = {{name = "soft_1", at = {0.01, 1.2, 0.13}, normal = {0, 0, 1}, radius = 0.1}}})
	testing.expect_value(t, len(belly.source.skeleton.bones), count + 1)
	testing.expect_value(t, belly.source.skeleton.bones[count].name, "soft_1")

	out := usecases.soft_session(made, {out = {"soft_1_l", "soft_1_r"}})
	testing.expect_value(t, len(out.source.skeleton.bones), count)
	soft_same_skin(t, soft_skin(before), soft_skin(out), "taken out")
}

// Colours and further texture coordinates come through a new mesh file, and
// face controls that cannot are named.
@(test)
soft_bones_keep_what_a_mesh_has :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	skeleton := domain.Skeleton {
		up_axis = .Z,
		bones   = {{name = "a", parent = -1, rest = {rotation = 1, scale = {1, 1, 1}}}, {name = "b", parent = 0, rest = {translation = {0, 0, 1}, rotation = 1, scale = {1, 1, 1}}}},
	}
	mesh := domain.Mesh {
		name      = "body",
		positions = {{0, 0, 0}, {1, 0, 0}, {0, 0, 1}},
		normals   = {{0, -1, 0}, {0, -1, 0}, {0, -1, 0}},
		uvs       = {{0, 0}, {1, 0}, {0, 1}},
		extra_uvs = {{{0.5, 0}, {0.25, 0}, {0, 0.75}}},
		colors    = {{1, 0, 0, 1}, {0, 1, 0, 1}, {0, 0, 1, 0.5}},
		joints    = {{1, 0, 0, 0}, {1, 0, 0, 0}, {0, 1, 0, 0}},
		weights   = {{1, 0, 0, 0}, {1, 0, 0, 0}, {0.75, 0.25, 0, 0}},
		indices   = {0, 1, 2},
		parts     = {{count = 3}},
	}
	data := dmx.write_model(skeleton, {mesh}, {"skin"}, "body")
	scene, problem := dmx.read(data)
	testing.expect_value(t, problem, "")
	if !testing.expect_value(t, len(scene.meshes), 1) {
		return
	}
	back := scene.meshes[0]
	testing.expect(t, slice.equal(back.colors, mesh.colors))
	testing.expect(t, len(back.extra_uvs) == 1 && slice.equal(back.extra_uvs[0], mesh.extra_uvs[0]))
	testing.expect_value(t, dmx.kept_out(data), "")
	// Data painted in another program is named, unless there is nothing in it.
	for value in ([2]string{"0", "1"}) {
		painted, _ := strings.replace(string(data), `"color$0"`, `"cloth_enable$0"`, 1)
		painted, _ = strings.replace(painted, `"position$0" "vector3_array"`, fmt.tprintf("\"cloth_enable$0\" \"float_array\" [ \"%s\" ]\n\"position$0\" \"vector3_array\"", value), 1)
		if testing.expect(t, strings.contains(painted, `"cloth_enable$0" "float_array"`), "the file is written otherwise now") {
			testing.expect_value(t, strings.contains(dmx.kept_out(transmute([]byte)painted), "cloth_enable"), value == "1")
		}
	}
	stereo, _ := strings.replace_all(string(data), `"stereo" "bool" "0"`, `"stereo" "bool" "1"`)
	testing.expect(t, stereo == string(data) || dmx.kept_out(transmute([]byte)stereo) != "")
}

@(test)
soft_spots_read_back :: proc(t: ^testing.T) {
	spot := SOFT_CHEST
	spot.name, spot.alone = "soft_7", true
	text := presenters.soft_command({spots = {spot}})
	back, problem := presenters.parse_soft_spot(strings.trim_prefix(text, " --soft "))
	testing.expect_value(t, problem, "")
	testing.expect_value(t, back.name, "soft_7")
	testing.expect(t, back.alone && linalg.length(back.at - spot.at) < 1e-3 && abs(back.radius - spot.radius) < 1e-3)
	_, problem = presenters.parse_soft_spot("1,2,3,0,0,1,0")
	testing.expect(t, problem != "")
}

@(test)
soft_bones_are_written_beside_the_models_own_mesh :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	folder := temp_folder(t)
	defer os.remove_all(folder)
	put_file(t, join(folder, "source", "person.gltf"), soft_person())
	s := adapters.os_services()
	out := join(folder, "Assets", "models", "person.vmdl")
	exported, problem := usecases.retarget_export(s, join(folder, "source", "person.gltf"), out, {})
	_ = exported
	if !testing.expect_value(t, problem, "") {
		return
	}
	mesh := join(folder, "Assets", "models", "person", "person.dmx")
	own := read_text(mesh)
	first, opened := soft_opened(t, s, out)
	if !opened {
		return
	}
	// The same point of the mesh, in the model's own units and axes.
	source, read := soft_opened(t, s, join(folder, "source", "person.gltf"))
	if !read || !testing.expect_value(t, len(first.source.meshes[0].positions), len(source.source.meshes[0].positions)) {
		return
	}
	spot := SOFT_CHEST
	near := max(f32)
	for p, i in source.source.meshes[0].positions {
		if d := linalg.length(p - SOFT_CHEST.at); d < near {
			near, spot.at, spot.normal = d, first.source.meshes[0].positions[i], first.source.meshes[0].normals[i]
		}
	}
	spot.radius = SOFT_CHEST.radius / first.unit_meters
	write :: proc(s: usecases.Services, before: ^usecases.Sway_Session, soft: usecases.Soft_Request) -> string {
		session := usecases.soft_session(before^, soft)
		chains, height := usecases.sway_chains(session)
		result, problem := usecases.sway_write(s, session, chains[:], height, {soft = soft, before = before}, "")
		return problem != "" ? problem : result.written ? "" : "not written"
	}
	testing.expect_value(t, write(s, &first, {spots = {spot}}), "")
	testing.expect(t, read_text(mesh) == own, "the model's own mesh file stays as it is")
	text := read_text(out)
	testing.expect(t, strings.contains(text, "models/person/person_soft.dmx") && !strings.contains(text, "models/person/person.dmx"))
	testing.expect(t, strings.contains(text, "soft_1_l") && strings.contains(text, "soft_1_r"), "they have bodies to bounce with")

	second, again := soft_opened(t, s, out)
	if !again {
		return
	}
	testing.expect_value(t, len(second.source.skeleton.bones), len(first.source.skeleton.bones) + 2)
	soft_same_skin(t, soft_skin(usecases.soft_session(first, {spots = {spot}})), soft_skin(second), "written and read")
	chains, _ := usecases.sway_chains(second)
	testing.expect_value(t, len(chains), 2)

	testing.expect_value(t, write(s, &second, {out = {"soft_1_l", "soft_1_r"}}), "")
	third, last := soft_opened(t, s, out)
	if !last {
		return
	}
	testing.expect_value(t, len(third.source.skeleton.bones), len(first.source.skeleton.bones))
	soft_same_skin(t, soft_skin(first), soft_skin(third), "taken out of the model")
	testing.expect(t, !strings.contains(read_text(out), "soft_1"), "nothing of them is left in the model")

	// Another model that draws the same mesh keeps its own.
	other := join(folder, "Assets", "models", "other.vmdl")
	put_file(t, other, text)
	fourth, read_it := soft_opened(t, s, other)
	if !read_it {
		return
	}
	shared := join(folder, "Assets", "models", "person", "person_soft.dmx")
	kept := read_text(shared)
	belly := spot
	belly.name = "soft_9"
	testing.expect_value(t, write(s, &fourth, {spots = {belly}}), "")
	testing.expect(t, read_text(shared) == kept, "the other model's mesh was written over")
	testing.expect(t, strings.contains(read_text(other), "other_soft.dmx"))

	// So does a copy with the model's own name in another folder, which then
	// writes over its own file and makes no more of them.
	copied := join(folder, "Assets", "models", "copy", "person.vmdl")
	put_file(t, copied, text)
	for name in ([2]string{"soft_7", "soft_8"}) {
		session, was_read := soft_opened(t, s, copied)
		if !was_read {
			return
		}
		belly.name = name
		testing.expect_value(t, write(s, &session, {spots = {belly}}), "")
		testing.expect(t, read_text(shared) == kept, "the copied model's mesh was written over")
		testing.expect(t, strings.contains(read_text(copied), "/person_soft_2.dmx"))
	}
}

// The same command run twice must not put a second bone of a name in, and one
// that takes a bone out may use its name again.
@(test)
soft_names_are_taken_once :: proc(t: ^testing.T) {
	skeleton := domain.Skeleton{bones = {{name = "Hips", parent = -1}, {name = "soft_1_l", parent = 0}, {name = "soft_1_r", parent = 0}, {name = "Soft_2", parent = 0}}}
	testing.expect(t, domain.soft_taken(skeleton, "soft_1"))
	testing.expect(t, domain.soft_taken(skeleton, "soft_1_l"))
	testing.expect(t, domain.soft_taken(skeleton, "soft_2"))
	testing.expect(t, !domain.soft_taken(skeleton, "soft_3"))
	testing.expect(t, domain.soft_taken(skeleton, "soft_1", {"soft_1_l"}), "its other side stays")
	testing.expect(t, !domain.soft_taken(skeleton, "soft_1", {"soft_1_l", "soft_1_r"}))
	testing.expect_value(t, domain.soft_name(skeleton, {{name = "soft_3"}}, context.temp_allocator), "soft_4")
}
