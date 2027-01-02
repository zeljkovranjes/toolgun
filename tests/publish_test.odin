package tests

import "base:runtime"
import "core:encoding/json"
import "core:fmt"
import "core:mem/virtual"
import "core:os"
import "core:strings"
import "core:sync"
import "core:testing"

import "../src/adapters"
import "../src/domain"
import "../src/formats/vmdl"
import "../src/formats/dotnet"
import "../src/presenters"
import "../src/usecases"

@(test)
crc64_matches_the_engine :: proc(t: ^testing.T) {
	// CRC-64/NVME's check value, which Sandbox.Utility.Crc64 is, and the
	// engine's own Crc64Test.
	check := domain.publish_crc64(transmute([]byte)string("123456789"))
	testing.expect_value(t, check, 0xAE8B14860A799888)
	testing.expect_value(t, domain.publish_crc64_text(check, context.temp_allocator), "ae8b14860a799888")
	testing.expect_value(t, domain.publish_crc64(transmute([]byte)string("hello world")), 0x8D29D5C3F6EA8EBE)
	testing.expect_value(t, domain.publish_crc64(nil), 0)
	// Read in pieces, as a large file is.
	data := make([]byte, 5000, context.temp_allocator)
	for &b, i in data {
		b = u8(i * 31 + i / 7)
	}
	whole := domain.publish_crc64(data)
	pieces := domain.publish_crc64(data[:1234])
	pieces = domain.publish_crc64(data[1234:], pieces)
	testing.expect_value(t, pieces, whole)
	// No padding: a hash with a leading zero digit loses it, as ToString("x") does.
	testing.expect_value(t, domain.publish_crc64_text(0x0abc, context.temp_allocator), "abc")
}

@(test)
idents_and_titles_follow_the_backend :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	testing.expect_value(t, domain.publish_ident_problem("dragon_egg-2"), "")
	testing.expect(t, domain.publish_ident_problem("a") != "")
	testing.expect(t, domain.publish_ident_problem("Egg") != "")
	testing.expect(t, domain.publish_ident_problem("egg.box") != "")
	testing.expect(t, domain.publish_ident_problem(strings.repeat("a", 64)) != "")
	testing.expect_value(t, domain.publish_ident_problem(strings.repeat("a", 63)), "")

	testing.expect_value(t, domain.publish_title_problem("Dragon Egg"), "")
	testing.expect(t, domain.publish_title_problem("") != "")
	testing.expect(t, domain.publish_title_problem(" Egg") != "")
	testing.expect(t, domain.publish_title_problem("Egg\tBox") != "")
	testing.expect(t, domain.publish_title_problem(strings.repeat("x", 65)) != "")

	testing.expect_value(t, domain.publish_ident_for("Dragon Egg", "models/dragon_egg.vmdl"), "dragon_egg")
	testing.expect_value(t, domain.publish_ident_for("Café-Model", "models/x.vmdl"), "cafe_model")
	long := domain.publish_ident_for(strings.repeat("word_", 20), "models/long.vmdl")
	testing.expect(t, len(long) <= 63 && domain.publish_ident_problem(long) == "", long)
	// Too short a stem gives the path's hash alone, five base-36 characters.
	short := domain.publish_ident_for("!", "models/a.vmdl")
	testing.expect_value(t, len(short), 5)
	testing.expect_value(t, short, domain.publish_ident_for("?", "models/a.vmdl"))
	testing.expect(t, short != domain.publish_ident_for("!", "models/b.vmdl"))

	testing.expect_value(t, domain.publish_title_for("crate_drop_q"), "Crate Drop Q")
	testing.expect_value(t, domain.publish_title_for("dragonEgg"), "Dragon Egg")
	testing.expect_value(t, domain.publish_title_for("HUD_icon"), "HUD Icon")
}

@(test)
login_and_manifest_bodies_read_back :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	engine := domain.Publish_Engine{api = 36, network = 1128, version = "26.12.15b", version_date = "2026-12-15T20:13:21Z"}
	login := domain.publish_login_body("00ff", engine, "2026-12-17T00:00:00Z")
	value, err := json.parse(transmute([]byte)login)
	testing.expect_value(t, err, nil)
	root := value.(json.Object)
	testing.expect_value(t, root["st"].(json.String), "00ff")
	d := root["d"].(json.Object)
	testing.expect_value(t, d["Version"].(json.String), "26.12.15b")
	testing.expect_value(t, d["IsEditor"].(json.Boolean), true)

	reply, ok := domain.publish_login_reply(transmute([]byte)string(`{"Id":76,"Session":"s","Memberships":[{"Ident":"team","Title":"Team"},{"Ident":"two","Title":null}]}`))
	testing.expect(t, ok)
	testing.expect_value(t, reply.id, 76)
	testing.expect_value(t, len(reply.teams), 2)
	testing.expect_value(t, reply.teams[1].ident, "two")
	_, refused := domain.publish_login_reply(transmute([]byte)string(`{"Id":0}`))
	testing.expect(t, !refused)

	meta := domain.publish_model_meta({primary_asset = "models/egg.vmdl", license = "CC0", has_parent = true, render_max = {1, 2, 3.5}, bones = 4})
	manifest := domain.publish_manifest_body({title = "Egg \"one\"", org = "team", ident = "egg", files = {{"models/egg.vmdl_c", 12, "a1"}}, engine_api = 36, meta = meta})
	value, err = json.parse(transmute([]byte)manifest)
	testing.expect_value(t, err, nil)
	m := value.(json.Object)
	config := m["Config"].(json.Object)
	testing.expect_value(t, config["Title"].(json.String), "Egg \"one\"")
	testing.expect_value(t, config["Type"].(json.String), "model")
	testing.expect_value(t, m["Publish"].(json.Boolean), false)
	testing.expect_value(t, m["Title"].(json.String), "")
	asset := m["Assets"].(json.Array)[0].(json.Object)
	testing.expect_value(t, asset["Name"].(json.String), "models/egg.vmdl_c")
	testing.expect_value(t, asset["Hash"].(json.String), "a1")
	inner, inner_err := json.parse(transmute([]byte)m["Meta"].(json.String))
	testing.expect_value(t, inner_err, nil)
	meta_object := inner.(json.Object)
	testing.expect_value(t, meta_object["PrimaryAsset"].(json.String), "models/egg.vmdl")
	testing.expect_value(t, meta_object["RenderMaxs"].(json.String), "1,2,3.5")
	_, parent_null := meta_object["ParentPackage"].(json.Null)
	testing.expect(t, parent_null)
	testing.expect_value(t, meta_object["AssetLicense"].(json.String), "CC0")

	published := domain.publish_manifest_body({org = "team", ident = "egg", publish = true, engine_api = 36})
	value, _ = json.parse(transmute([]byte)published)
	testing.expect_value(t, value.(json.Object)["Title"].(json.String), "Untitled Version")

	message, has := domain.publish_error_message(transmute([]byte)string(`{"Summary":"Bad","Detail":"line one"}`))
	testing.expect(t, has)
	testing.expect_value(t, message, "Bad\nline one")
}

// A made-up storage address, never the real one.
@(private = "file")
FAKE_PREFIX :: "https://example.blob.core.windows.net/fake-uploads/"
@(private = "file")
FAKE_QUERY :: "?sv=2000-01-01&sp=w&sig=not-a-real-signature"

// The smallest .NET assembly with these string literals: a PE32+ file with
// one section holding the CLI header and metadata (empty tables, an empty
// #Strings and the literals in #US).
@(private = "file")
fake_assembly :: proc(literals: []string) -> []byte {
	data := make([dynamic]byte, 0x1200, context.temp_allocator)
	put16 :: proc(d: []byte, at: int, v: int) {d[at], d[at + 1] = u8(v), u8(v >> 8)}
	put32 :: proc(d: []byte, at: int, v: int) {put16(d, at, v);put16(d, at + 2, v >> 16)}
	d := data[:]
	d[0], d[1] = 'M', 'Z'
	put32(d, 0x3C, 0x40)
	copy(d[0x40:], "PE\x00\x00")
	put16(d, 0x44, 0x8664)
	put16(d, 0x46, 1)
	put16(d, 0x54, 240)
	put16(d, 0x58, 0x20b)
	put32(d, 0x58 + 112 + 14 * 8, 0x2000)
	put32(d, 0x58 + 112 + 14 * 8 + 4, 72)
	section := 0x58 + 240
	put32(d, section + 8, 0x1000)
	put32(d, section + 12, 0x2000)
	put32(d, section + 16, 0x1000)
	put32(d, section + 20, 0x200)
	put32(d, 0x200, 72)
	root := 0x248
	put32(d, 0x208, 0x2048)
	put32(d, root, 0x424A5342)
	put32(d, root + 12, 12)
	copy(d[root + 16:], "v4.0.30319")
	put16(d, root + 30, 3)
	headers := root + 32
	// Streams after the three headers (8 + 4, 8 + 12, 8 + 4 bytes).
	tables_at := 32 + 12 + 20 + 12
	strings_at := tables_at + 24
	user_at := strings_at + 4
	user := make([dynamic]byte, context.temp_allocator)
	append(&user, 0)
	for s in literals {
		length := 2 * len(s) + 1
		if length < 0x80 {
			append(&user, u8(length))
		} else {
			append(&user, u8(0x80 | length >> 8), u8(length))
		}
		for c in transmute([]byte)s {
			append(&user, c, 0)
		}
		append(&user, 0)
	}
	put32(d, headers, tables_at)
	put32(d, headers + 4, 24)
	copy(d[headers + 8:], "#~\x00\x00")
	put32(d, headers + 12, strings_at)
	put32(d, headers + 16, 4)
	copy(d[headers + 20:], "#Strings\x00\x00\x00\x00")
	put32(d, headers + 32, user_at)
	put32(d, headers + 36, len(user))
	copy(d[headers + 40:], "#US\x00")
	d[root + tables_at + 4] = 2
	copy(d[root + user_at:], user[:])
	put32(d, 0x20C, user_at + len(user))
	return d
}

@(test)
storage_address_comes_from_the_engine_assembly :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	assembly, error := dotnet.read(fake_assembly({"hello", FAKE_PREFIX, "{0}", FAKE_QUERY}))
	testing.expect_value(t, error, "")
	literals := dotnet.user_strings(assembly)
	testing.expect_value(t, len(literals), 4)
	prefix, query, ok := domain.publish_storage_parts(literals)
	testing.expect(t, ok)
	testing.expect_value(t, prefix, FAKE_PREFIX)
	testing.expect_value(t, query, FAKE_QUERY)
	_, _, missing := domain.publish_storage_parts({"hello", FAKE_PREFIX})
	testing.expect(t, !missing)
	_, not_net := dotnet.read(transmute([]byte)string("MZ nothing"))
	testing.expect(t, not_net != "")
}

@(private = "file")
PROP_OBJ :: `v -8 -8 0
v 8 -8 0
v 8 8 0
v -8 8 0
v -8 -8 16
v 8 -8 16
v 8 8 16
v -8 8 16
f 1 4 3 2
f 5 6 7 8
f 1 2 6 5
f 2 3 7 6
f 3 4 8 7
f 4 1 5 8
`

@(private = "file")
PROP_VMDL :: `<!-- kv3 encoding:text:version{e21c7f3c-8a33-41c5-9977-a76d3a32aa0d} format:modeldoc29:version{3cec427c-1b0e-4d48-a90a-0436f33a6041} -->
{
	rootNode = 
	{
		_class = "RootNode"
		children = 
		[
			{
				_class = "RenderMeshList"
				children = 
				[
					{
						_class = "RenderMeshFile"
						name = "box"
						filename = "models/box/box.obj"
						import_translation = [ 0.0, 0.0, 0.0 ]
						import_rotation = [ 0.0, 0.0, 0.0 ]
						import_scale = 1.0
						align_origin_x_type = "None"
						align_origin_y_type = "None"
						align_origin_z_type = "None"
						parent_bone = ""
						import_filter = 
						{
							exclude_by_default = false
							exception_list = [  ]
						}
					},
				]
			},
		]
		model_archetype = ""
		primary_associated_entity = ""
		anim_graph_name = ""
		base_model_name = ""
	}
}
`

@(test)
a_prop_gets_collision_once :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	put_file(t, join(root, "Assets", "models", "box", "box.obj"), PROP_OBJ)
	model := join(root, "Assets", "models", "box", "box.vmdl")
	put_file(t, model, PROP_VMDL)
	s := adapters.os_services()

	check, error := usecases.publish_model_check(s, model, "")
	testing.expect_value(t, error, "")
	testing.expect(t, !check.has_collision && !check.has_ragdoll)
	testing.expect(t, check.can_add_collision)
	testing.expect_value(t, check.ident, "box")

	note, add_error := usecases.publish_add_collision(s, model, "")
	testing.expect_value(t, add_error, "")
	testing.expect(t, strings.has_prefix(note, "Added collision"), note)
	check, error = usecases.publish_model_check(s, model, "")
	testing.expect_value(t, error, "")
	testing.expect(t, check.has_collision)
	testing.expect(t, !check.can_add_collision)
	once := read_text(model)
	testing.expect_value(t, strings.count(once, `_class = "PhysicsShapeList"`), 1)
	// The render mesh part is kept as it was.
	testing.expect(t, strings.contains(once, `filename = "models/box/box.obj"`))

	// A second time replaces the first, it does not add to it.
	_, add_error = usecases.publish_add_collision(s, model, "")
	testing.expect_value(t, add_error, "")
	testing.expect_value(t, strings.count(read_text(model), `_class = "PhysicsShapeList"`), 1)
}

// Sway's bodies and joints are no ragdoll and no collision.
@(test)
a_model_that_only_sways_has_no_ragdoll :: proc(t: ^testing.T) {
	context.allocator = context.temp_allocator
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	put_file(t, join(root, "Assets", "models", "box", "box.obj"), PROP_OBJ)
	model := join(root, "Assets", "models", "box", "box.vmdl")
	s := adapters.os_services()
	shape := vmdl.Physics_Shape{class = .Sphere, bone = "tail_0", radius = 1}
	joint := vmdl.Physics_Joint{class = .Weld, parent = "root", child = "tail_0"}
	sway := vmdl.Sway{anchors = {{class = .Sphere, bone = "root", radius = 1}}, groups = {{name = "tail_0", shapes = {shape}, joints = {joint}}}}
	// A collision shape of its own beside Sway is no ragdoll either.
	collision, _ := vmdl.splice_physics(PROP_VMDL, {shapes = {{class = .Sphere, bone = "root", radius = 2}}}, {.Shapes})
	collision, _ = vmdl.splice_sway(collision, sway)
	put_file(t, model, collision)
	beside, _ := usecases.publish_model_check(s, model, "")
	testing.expect(t, beside.has_collision && !beside.has_ragdoll)

	for own in ([?]bool{false, true}) {
		text := string(PROP_VMDL)
		if own {
			text, _ = vmdl.splice_physics(text, {shapes = {{class = .Sphere, bone = "root", radius = 2}, {class = .Sphere, bone = "head", radius = 2}}, joints = {{class = .Conical, parent = "root", child = "head"}}}, {.Shapes, .Joints})
		}
		text, _ = vmdl.splice_sway(text, sway)
		put_file(t, model, text)
		check, error := usecases.publish_model_check(s, model, "")
		testing.expect_value(t, error, "")
		testing.expect(t, check.has_ragdoll == own && check.has_collision == own)
	}
}

// s&box writes a compiled file's name in lowercase: Hero.vmdl compiles to
// hero.vmdl_c, which is another name where case counts.
@(test)
a_compiled_model_is_found_under_its_lowercase_name :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	put_file(t, join(root, "prop.sbproj"), `{"Title":"Prop","Type":"game","Org":"local","Ident":"prop"}`)
	model := join(root, "Assets", "Models", "Hero.vmdl")
	put_file(t, model, PROP_VMDL)
	s := adapters.os_services()
	not_compiled :: proc(check: usecases.Publish_Model_Check) -> bool {
		for n in check.notes {
			if strings.contains(n, "not compiled") {
				return true
			}
		}
		return false
	}

	check, error := usecases.publish_model_check(s, model, "")
	testing.expect_value(t, error, "")
	testing.expect(t, not_compiled(check))

	put_file(t, join(root, "Assets", "Models", "hero.vmdl_c"), "compiled")
	check, error = usecases.publish_model_check(s, model, "")
	testing.expect_value(t, error, "")
	testing.expect(t, !not_compiled(check))
}

// Replay the worker's log at the process boundary. The same asset compiler
// is used by the publish planner and Asset Check on all three platforms.
@(test)
publish_worker_distinguishes_startup_warnings_from_asset_errors :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	engine := join(root, "engine")
	when ODIN_OS == .Windows {
		put_file(t, join(engine, "bin", "managed", "contentworker.exe"), "")
	} else {
		put_file(t, join(engine, "sbox"), "")
		put_file(t, join(engine, "bin", "managed", "contentworker"), "")
	}

	s := adapters.os_services()
	s.processes.list = nil
	s.processes.run = proc(command: []string, working_directory: string, on_line: usecases.Line_Handler, progress: ^usecases.Progress) -> (int, string) {
		file := command[len(command)-1]
		on_line.procedure(on_line.data, "03:51:22 engine/R Couldn't patch AMSI")
		if strings.has_suffix(file, "broken.vmdl") {
			on_line.procedure(on_line.data, "03:51:22 engine/R Couldn't load mesh at line 17")
		}
		if strings.has_suffix(file, "failed.vmdl") {return 7, ""}
		return 0, ""
	}
	files := []string{join(root, "box.vmdl"), join(root, "broken.vmdl"), join(root, "failed.vmdl"), join(root, "absent.vmdl")}
	for file, i in files {
		put_file(t, file, PROP_VMDL)
		if i < 3 {put_file(t, strings.concatenate({file, "_c"}), "existing output")}
	}
	_, out, err := usecases.asset_compile(s, engine, root, {}, nil, files, 1, nil)
	if !testing.expect_value(t, err, "") || !testing.expect_value(t, len(out), len(files)) {return}
	testing.expect(t, out[0].result.ok)
	testing.expect_value(t, out[0].result.message, "Couldn't patch AMSI")
	testing.expect(t, !out[1].result.ok)
	testing.expect_value(t, out[1].result.message, "Couldn't load mesh at line 17")
	testing.expect_value(t, out[1].result.line, 17)
	testing.expect(t, !out[2].result.ok && strings.contains(out[2].result.message, "exit code 7"))
	testing.expect(t, !out[3].result.ok && strings.contains(out[3].result.message, "no compiled file"))
}

// ---- the publish against a backend played here --------------------------------------------

@(private = "file")
Fake_Backend :: struct {
	lock:            sync.Mutex,
	missing:         []string,
	exists:          bool,
	// Turned down once with a 401, as an expired session is.
	expired:         string,
	compiling:       int,
	refuse:          bool,
	cancel_upload:   bool,
	prepares:        int,
	publishes:       int,
	logins:          int,
	login_unavailable: bool,
	puts:            int,
	inline:          int,
	blobs:           int,
	licence:         string,
	blob_name:       string,
	put_name:        string,
	// The live version's one file.
	live_path:       string,
	live_crc:        string,
	live_size:       int,
	// What the last publishing manifest said: its change title and files.
	change:          string,
	sent_names:      [dynamic]string,
	// The teams the player overview lists.
	teams:           []string,
	overviews:       int,
}

@(private = "file")
fake: Fake_Backend

@(private = "file")
fake_request :: proc(request: usecases.Http_Request, allocator: runtime.Allocator) -> usecases.Http_Reply {
	sync.mutex_lock(&fake.lock)
	defer sync.mutex_unlock(&fake.lock)
	answer :: proc(status: int, body: string, allocator: runtime.Allocator) -> usecases.Http_Reply {
		return {status = status, body = transmute([]byte)strings.clone(body, allocator)}
	}
	if usecases.progress_cancelled(request.progress) {
		return {error = "cancelled", cancelled = true}
	}
	if strings.has_prefix(request.url, FAKE_PREFIX) {
		fake.puts += 1
		blob_header := false
		for h in request.headers {
			blob_header ||= h == "x-ms-blob-type: BlockBlob"
		}
		if request.method != "PUT" || !blob_header || request.body_file == "" || !strings.has_suffix(request.url, FAKE_QUERY) {
			return answer(400, "", allocator)
		}
		fake.put_name = strings.clone(request.url[len(FAKE_PREFIX):len(request.url) - len(FAKE_QUERY)], context.allocator)
		return answer(201, "", allocator)
	}
	path := strings.trim_prefix(request.url, domain.PUBLISH_BACKEND)
	session := ""
	for h in request.headers {
		if strings.has_prefix(h, "Authorization: session ") {
			session = h[len("Authorization: session "):]
		}
	}
	if session != "" && session == fake.expired {
		return answer(401, "", allocator)
	}
	switch {
	case path == "/account/login/2":
		fake.logins += 1
		if fake.login_unavailable {
			return answer(503, "", allocator)
		}
		return answer(200, `{"Id":7,"Session":"fresh","Memberships":[{"Ident":"team","Title":"Team"}]}`, allocator)
	case strings.has_prefix(path, "/package/get/2/"):
		// As the real one answers for a package nobody released: no Public or
		// Archived member at all.
		return fake.exists ? answer(200, `{"Org":{"Ident":"team"},"Ident":"egg","Title":"Thing","TypeName":"model","Version":{"Id":5,"Title":null}}`, allocator) : answer(404, `{"Detail":"","Summary":"Package not found"}`, allocator)
	case path == "/package/manifest":
		value, _ := json.parse(request.body, allocator = context.temp_allocator)
		if value.(json.Object)["Publish"].(json.Boolean) {
			fake.publishes += 1
			fake.change = strings.clone(value.(json.Object)["Title"].(json.String), context.allocator)
			fake.sent_names = make([dynamic]string, context.allocator)
			for asset in value.(json.Object)["Assets"].(json.Array) {
				append(&fake.sent_names, strings.clone(asset.(json.Object)["Name"].(json.String), context.allocator))
			}
			switch {
			case fake.compiling > 0:
				fake.compiling -= 1
				return answer(200, `{"Status":"compiling"}`, allocator)
			case fake.refuse:
				return answer(400, `{"Summary":"The model is broken","Detail":"really"}`, allocator)
			}
			return answer(200, `{"Status":"OK","VersionId":5}`, allocator)
		}
		fake.prepares += 1
		if len(fake.missing) == 0 {
			return answer(200, `{"Status":"OK"}`, allocator)
		}
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"Status":"upload","Files":[`)
		for m, i in fake.missing {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			domain.write_json_string(&b, m)
		}
		strings.write_string(&b, `]}`)
		return answer(200, strings.to_string(b), allocator)
	case path == "/package/upload/file":
		value, _ := json.parse(request.body, allocator = context.temp_allocator)
		o := value.(json.Object)
		if blob, has := o["Blob"].(json.String); has {
			fake.blobs += 1
			fake.blob_name = strings.clone(blob, context.allocator)
		} else if _, inline := o["Contents"].(json.String); inline {
			fake.inline += 1
		}
		if fake.cancel_upload {
			usecases.progress_cancel(request.progress)
		}
		return answer(200, `{"Status":"OK"}`, allocator)
	case strings.has_prefix(path, "/package/manifest/1/"):
		if request.method != "GET" || fake.live_path == "" {
			return answer(404, "", allocator)
		}
		return answer(200, fmt.tprintf(`{{"Files":[{{"url":"x","crc":"%s","path":"%s","size":%d}}]}}`, fake.live_crc, fake.live_path, fake.live_size), allocator)
	case path == "/player/7/overview":
		fake.overviews += 1
		b := strings.builder_make(context.temp_allocator)
		strings.write_string(&b, `{"Player":{"Id":7},"Organizations":[`)
		for team, i in fake.teams {
			if i > 0 {
				strings.write_byte(&b, ',')
			}
			strings.write_string(&b, `{"Ident":`)
			domain.write_json_string(&b, team)
			strings.write_string(&b, `,"Title":"T"}`)
		}
		strings.write_string(&b, `]}`)
		return answer(200, strings.to_string(b), allocator)
	case strings.has_prefix(path, "/package/update/1/"):
		fake.licence = strings.clone(path, context.allocator)
		return answer(200, `{}`, allocator)
	}
	return answer(404, "", allocator)
}

@(test)
publishing_runs_the_whole_exchange :: proc(t: ^testing.T) {
	arena: virtual.Arena
	_ = virtual.arena_init_growing(&arena)
	defer virtual.arena_destroy(&arena)
	context.allocator = virtual.arena_allocator(&arena)
	root := temp_folder(t)
	defer os.remove_all(root)
	engine := join(root, "sbox")
	put_file(t, join(engine, "bin", "linuxsteamrt64", "libsteam_api.so"), "")
	put_file(t, join(engine, "bin", "win64", "steam_api64.dll"), "")
	_ = os.make_directory_all(join(engine, "bin", "managed"))
	testing.expect_value(t, os.write_entire_file(join(engine, "bin", "managed", "Sandbox.Engine.dll"), fake_assembly({FAKE_PREFIX, FAKE_QUERY})), nil)
	small := join(root, "egg.vmdl_c")
	put_file(t, small, "a compiled model")
	texture := join(root, "egg.vtex_c")
	put_file(t, texture, "a compiled texture")
	large := join(root, "big.vtex_c")
	big := make([]byte, domain.PUBLISH_INLINE_LIMIT + 10, context.temp_allocator)
	for &b, i in big {
		b = u8(i * 7)
	}
	testing.expect_value(t, os.write_entire_file(large, big), nil)

	s := adapters.os_services()
	s.http.request = fake_request
	s.processes.executables = proc(allocator: runtime.Allocator) -> []string {
		list := make([]string, 1, allocator)
		list[0] = "/opt/steam/steam"
		return list
	}
	s.steam.begin_login = proc(library: string, app_id: u32, identity: string, allocator: runtime.Allocator) -> (usecases.Steam_Login, usecases.Steam_Failure, string) {
		return {ticket = "abcd", steam_id = 7, name = "Someone"}, .None, ""
	}
	s.steam.end_login = proc() {}
	usecases.publish_compile_wait = 0
	usecases.publish_retry_wait = 0

	file :: proc(path, name: string) -> usecases.Publish_File {
		data, _ := os.read_entire_file(path, context.temp_allocator)
		return {name = name, path = path, size = i64(len(data)), hash = domain.publish_crc64_text(domain.publish_crc64(data), context.temp_allocator)}
	}
	make_plan :: proc(files: ..usecases.Publish_File) -> usecases.Publish_Plan {
		out := make([]usecases.Publish_File, len(files), context.temp_allocator)
		copy(out, files)
		return {files = out, engine_api = 36, meta = {primary_asset = "models/egg.vmdl"}}
	}
	request := usecases.Publish_Model_Request{org = "team", ident = "egg", title = "Egg", note = "first"}
	connected :: proc(engine: string) -> usecases.Publish_Account {
		orgs := make([]usecases.Publish_Org, 1, context.temp_allocator)
		orgs[0] = {"team", "Team"}
		return {state = .Connected, name = "Someone", steam_id = 7, orgs = orgs, session = {token = "old", engine_path = engine, launch = "launch"}}
	}

	when ODIN_OS != .Darwin {
		// A temporary outage returns control to the poller, which can
		// connect on its next attempt without restarting the publisher.
		fake = {login_unavailable = true}
		offline := usecases.publish_connect(s, engine)
		testing.expect_value(t, offline.state, usecases.Publish_Connection.Offline)
		testing.expect_value(t, fake.logins, 1)
		fake.login_unavailable = false
		online := usecases.publish_connect(s, engine)
		testing.expect_value(t, online.state, usecases.Publish_Connection.Connected)
		testing.expect_value(t, len(online.orgs), 1)
	}

	// sbox.game has everything: nothing goes up, the version is made.
	fake = {}
	account := connected(engine)
	plan := make_plan(file(small, "models/egg.vmdl_c"), file(texture, "models/egg.vtex_c"))
	result, error := usecases.publish_model(s, &account, &plan, request)
	testing.expect_value(t, error, "")
	testing.expect_value(t, result.uploaded, 0)
	testing.expect_value(t, result.skipped, 2)
	testing.expect_value(t, result.created, true)
	testing.expect_value(t, result.url, "https://sbox.game/team/egg")
	testing.expect(t, result.seconds > 0)
	testing.expect_value(t, plan.files[0].state, usecases.Publish_File_State.Already_There)
	testing.expect_value(t, fake.publishes, 1)

	// What the button said is what happens, or nothing is sent.
	for c in ([?]struct {
			told:   usecases.Publish_Told,
			exists: bool,
			sent:   int,
		}{{.Makes_New, false, 1}, {.Makes_New, true, 0}, {.Updates, true, 1}, {.Updates, false, 0}}) {
		fake = {exists = c.exists}
		account = connected(engine)
		plan = make_plan(file(small, "models/egg.vmdl_c"), file(texture, "models/egg.vtex_c"))
		bound := request
		bound.told = c.told
		_, error = usecases.publish_model(s, &account, &plan, bound)
		testing.expectf(t, fake.publishes == c.sent && fake.prepares == c.sent, "%v, exists %v: %d prepared, %d published", c.told, c.exists, fake.prepares, fake.publishes)
		testing.expectf(t, (error == "") == (c.sent == 1), "%v, exists %v: %s", c.told, c.exists, error)
	}

	// A new package, as sbox.game made it on the real first publish: the
	// first manifest wants every file (none comes from other packages), and
	// the lookup answers 404 until then.
	fake = {missing = {"models/egg.vmdl_c", "models/egg.vtex_c"}}
	plan = make_plan(file(small, "models/egg.vmdl_c"), file(texture, "models/egg.vtex_c"))
	unnoted := request
	unnoted.note = ""
	result, error = usecases.publish_model(s, &account, &plan, unnoted)
	testing.expect_value(t, error, "")
	testing.expect(t, result.created)
	testing.expect_value(t, result.uploaded, 2)
	testing.expect_value(t, result.skipped, 0)
	testing.expect_value(t, fake.prepares, 1)
	testing.expect_value(t, fake.publishes, 1)

	testing.expect_value(t, fake.change, "First version")

	// No picture given: the package keeps the one its live version has,
	// listed as it is and not sent; an empty note says "Update".
	fake = {exists = true, live_path = "team.egg/thumb.png", live_crc = "abc123", live_size = 777}
	plan = make_plan(file(small, "models/egg.vmdl_c"))
	plan.notes = {"There is no picture of the model to use as its thumbnail: choose one, or open the model in the editor once so it draws one."}
	result, error = usecases.publish_model(s, &account, &plan, unnoted)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(plan.files), 2)
	testing.expect_value(t, plan.files[1].name, "team.egg/thumb.png")
	testing.expect_value(t, plan.files[1].size, 777)
	testing.expect_value(t, plan.files[1].state, usecases.Publish_File_State.Already_There)
	testing.expect_value(t, len(fake.sent_names), 2)
	testing.expect_value(t, fake.sent_names[1], "team.egg/thumb.png")
	testing.expect_value(t, fake.change, "Update")
	testing.expect_value(t, result.uploaded, 0)
	testing.expect_value(t, plan.notes[0], "No new picture: the package keeps the one it has.")

	// A picture given replaces the live one.
	fake = {exists = true, live_path = "team.egg/thumb.png", live_crc = "abc123", live_size = 777, missing = {"team.egg/thumb.png"}}
	plan = make_plan(file(small, "models/egg.vmdl_c"), usecases.Publish_File{name = "team.egg/thumb.png", data = {1, 2, 3}, size = 3, hash = "5"})
	result, error = usecases.publish_model(s, &account, &plan, request)
	testing.expect_value(t, error, "")
	testing.expect_value(t, len(plan.files), 2)
	testing.expect_value(t, result.uploaded, 1)
	testing.expect_value(t, fake.inline, 1)
	testing.expect_value(t, fake.change, "first")

	// The kept picture asked for again cannot be sent: a clear refusal, no
	// version without a picture.
	fake = {exists = true, live_path = "team.egg/thumb.png", live_crc = "abc123", live_size = 777, missing = {"team.egg/thumb.png"}}
	plan = make_plan(file(small, "models/egg.vmdl_c"))
	_, error = usecases.publish_model(s, &account, &plan, request)
	testing.expect_value(t, error, "sbox.game no longer has the package's current picture: choose a thumbnail to publish with.")
	testing.expect_value(t, fake.publishes, 0)

	// One file missing, sent inline; the licence is set after.
	fake = {missing = {"models/egg.vtex_c"}, exists = true}
	plan = make_plan(file(small, "models/egg.vmdl_c"), file(texture, "models/egg.vtex_c"))
	licensed := request
	licensed.license = "CC0"
	progress: usecases.Progress
	result, error = usecases.publish_model(s, &account, &plan, licensed, &progress)
	testing.expect_value(t, error, "")
	testing.expect_value(t, result.created, false)
	testing.expect_value(t, result.uploaded, 1)
	testing.expect_value(t, fake.inline, 1)
	testing.expect_value(t, plan.files[1].state, usecases.Publish_File_State.Uploaded)
	testing.expect_value(t, usecases.progress_count(&progress), int(plan.files[1].size))
	testing.expect_value(t, fake.licence, "/package/update/1/team.egg?key=assetLicense&value=CC0")

	// A large file goes to the storage first, then by its name there.
	fake = {missing = {"models/big.vtex_c"}}
	plan = make_plan(file(small, "models/egg.vmdl_c"), file(large, "models/big.vtex_c"))
	result, error = usecases.publish_model(s, &account, &plan, request)
	testing.expect_value(t, error, "")
	testing.expect_value(t, fake.puts, 1)
	testing.expect_value(t, fake.blobs, 1)
	testing.expect_value(t, fake.inline, 0)
	testing.expect(t, fake.blob_name != "" && fake.blob_name == fake.put_name)
	testing.expect_value(t, result.bytes_uploaded, i64(len(big)))

	// An expired session: one login, then the request again.
	when ODIN_OS != .Darwin {
		fake = {expired = "old"}
		account = connected(engine)
		plan = make_plan(file(small, "models/egg.vmdl_c"))
		result, error = usecases.publish_model(s, &account, &plan, request)
		testing.expect_value(t, error, "")
		testing.expect_value(t, fake.logins, 1)
		testing.expect_value(t, account.session.token, "fresh")
		testing.expect_value(t, fake.publishes, 1)
	}

	// sbox.game compiles for a while, then takes the version.
	fake = {compiling = 2}
	account = connected(engine)
	plan = make_plan(file(small, "models/egg.vmdl_c"))
	result, error = usecases.publish_model(s, &account, &plan, request)
	testing.expect_value(t, error, "")
	testing.expect_value(t, fake.publishes, 3)

	// A refusal comes back in sbox.game's words.
	fake = {refuse = true}
	plan = make_plan(file(small, "models/egg.vmdl_c"))
	result, error = usecases.publish_model(s, &account, &plan, request)
	testing.expect_value(t, error, "sbox.game refused the version: The model is broken\nreally")

	// Cancelling during the uploads stops before the version is made.
	fake = {missing = {"models/egg.vmdl_c", "models/egg.vtex_c"}, cancel_upload = true}
	plan = make_plan(file(small, "models/egg.vmdl_c"), file(texture, "models/egg.vtex_c"))
	progress = {}
	result, error = usecases.publish_model(s, &account, &plan, request, &progress)
	testing.expect_value(t, error, "Cancelled.")
	testing.expect_value(t, fake.publishes, 0)

	// A dry run marks what the live version has, and changes nothing.
	plan = make_plan(file(small, "models/egg.vmdl_c"), file(texture, "models/egg.vtex_c"))
	fake = {exists = true, live_path = "models/egg.vmdl_c", live_crc = plan.files[0].hash}
	preview, preview_error := usecases.publish_model_preview(s, &account, &plan, request)
	testing.expect_value(t, preview_error, "")
	testing.expect(t, preview.live && preview.lookup.exists)
	testing.expect_value(t, preview.same, 1)
	testing.expect_value(t, preview.upload, 1)
	testing.expect_value(t, plan.files[0].state, usecases.Publish_File_State.Already_There)
	testing.expect_value(t, plan.files[1].state, usecases.Publish_File_State.Waiting)
	testing.expect_value(t, fake.prepares + fake.publishes + fake.inline + fake.puts, 0)

	// A window waiting for the first team: none, then one appears, read with
	// the session (no Steam) and a session renewed once on the way.
	fake = {}
	lonely := connected(engine)
	lonely.orgs = nil
	changed, refresh_error := usecases.publish_refresh_orgs(s, &lonely)
	testing.expect_value(t, refresh_error, "")
	testing.expect(t, !changed)
	testing.expect_value(t, len(lonely.orgs), 0)
	// A Mac cannot log in again (no Steam library loads there), so there the
	// session is not expired.
	logins := 0
	when ODIN_OS != .Darwin {
		fake = {teams = {"team"}, expired = "old"}
		logins = 1
	} else {
		fake = {teams = {"team"}}
	}
	changed, refresh_error = usecases.publish_refresh_orgs(s, &lonely)
	testing.expect_value(t, refresh_error, "")
	testing.expect(t, changed)
	if testing.expect_value(t, len(lonely.orgs), 1) {
		testing.expect_value(t, lonely.orgs[0].ident, "team")
	}
	testing.expect_value(t, fake.logins, logins)
	testing.expect_value(t, fake.overviews, 1)
	changed, _ = usecases.publish_refresh_orgs(s, &lonely)
	testing.expect(t, !changed)
	testing.expect_value(t, fake.logins, logins)

	// A team the account is not in never reaches sbox.game.
	fake = {}
	other := request
	other.org = "elsewhere"
	_, error = usecases.publish_model(s, &account, &plan, other)
	testing.expect(t, strings.contains(error, "not in the team 'elsewhere'"), error)
	testing.expect_value(t, fake.prepares, 0)
}

@(test)
the_publish_button_says_what_it_does :: proc(t: ^testing.T) {
	pkg := usecases.Publish_Package{exists = true, title = "Dude", type = "model"}
	text, told, blocked := presenters.publish_button(.Looking, {}, "Dude", "dude")
	testing.expect_value(t, blocked, "Looking whether dude is taken…")
	testing.expect_value(t, told, usecases.Publish_Told.Nothing)
	_, told, blocked = presenters.publish_button(.Failed, {}, "Dude", "dude")
	testing.expect(t, blocked != "" && told == .Nothing)
	text, told, blocked = presenters.publish_button(.Known, {}, "Dude", "dude")
	testing.expect_value(t, text, "Publish Dude")
	testing.expect(t, blocked == "" && told == .Makes_New)
	text, told, blocked = presenters.publish_button(.Known, pkg, "My dude", "dude")
	testing.expect_value(t, text, "Update Dude for everyone")
	testing.expect(t, blocked == "" && told == .Updates)
}
