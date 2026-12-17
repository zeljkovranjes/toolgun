// Publishing a model to sbox.game without the editor: the rules sbox.game
// holds idents and titles to, the CRC64 it names files by, and the requests
// and replies of its backend, as the engine's publisher sends and reads them
// (ProjectPublisher, PackageManifest, PackageExtensions, IPackageApi, Api).
package domain

import "core:encoding/json"
import "core:fmt"
import "core:hash/xxhash"
import "core:strconv"
import "core:strings"
import "core:unicode/utf16"
import "core:unicode/utf8"

import "../formats/kv3"
import "../formats/resource"
import "../jsondoc"

// s&box's Steam app: the ticket is asked for as s&box.
PUBLISH_APP_ID :: 590830
// The identity the engine names its web ticket for (libengine2's
// RequestWebTicket passes it to ISteamUser::GetAuthTicketForWebApi).
PUBLISH_TICKET_IDENTITY :: "assetparty"
PUBLISH_BACKEND :: "https://public.facepunch.com/sbox"
PUBLISH_SITE :: "https://sbox.game"
// Files up to this go inside the upload request; larger ones go to the
// upload storage first (PackageExtensions.UploadFile).
PUBLISH_INLINE_LIMIT :: 2 * 1024 * 1024
// Uploads at once, as the engine runs them.
PUBLISH_PARALLEL_UPLOADS :: 8
PUBLISH_IDENT_MAX :: 63
PUBLISH_TITLE_MAX :: 64
// The engine's API version the backend reads replies by (X-Api-Version).
PUBLISH_API_VERSION :: "25"

@(rodata)
PUBLISH_LICENSES := [?]string{"CC0", "CC_BY", "CC_BYSA", "CC_BYNCND"}

// ---- CRC64 ------------------------------------------------------------------------------

// Sandbox.Utility.Crc64, which is the standard CRC-64/NVME (reflected
// polynomial 0x9A6C9329AC4BC9B5, all ones in and out; Azure Storage uses it
// too). The engine's tables are this one sliced.
@(private = "file")
crc64_table: [256]u64

@(init, private = "file")
make_crc64_table :: proc "contextless" () {
	for i in 0 ..< 256 {
		crc := u64(i)
		for _ in 0 ..< 8 {
			crc = crc & 1 != 0 ? crc >> 1 ~ 0x9A6C9329AC4BC9B5 : crc >> 1
		}
		crc64_table[i] = crc
	}
}

// The CRC64 of data, carried on from crc (0 to start), as Crc64.FromBytes
// chains it through a stream.
publish_crc64 :: proc(data: []byte, crc: u64 = 0) -> u64 {
	c := ~crc
	for b in data {
		c = crc64_table[(c ~ u64(b)) & 0xFF] ~ c >> 8
	}
	return ~c
}

// The hash as the manifest writes it: ToString("x"), lowercase, no padding.
publish_crc64_text :: proc(crc: u64, allocator := context.allocator) -> string {
	return fmt.aprintf("%x", crc, allocator = allocator)
}

// ---- idents and titles ------------------------------------------------------------------

// Why sbox.game refuses an ident: 2 to 63 of a-z, 0-9, _ and -.
publish_ident_problem :: proc(ident: string) -> string {
	if len(ident) < 2 || len(ident) > PUBLISH_IDENT_MAX {
		return "The ident needs 2 to 63 characters."
	}
	for c in transmute([]byte)ident {
		switch c {
		case 'a' ..= 'z', '0' ..= '9', '_', '-':
		case:
			return "The ident can only have lowercase letters, digits, _ and -."
		}
	}
	return ""
}

// Why sbox.game refuses a title: empty, longer than 64, or with line breaks,
// tabs or spaces at its ends.
publish_title_problem :: proc(title: string) -> string {
	switch {
	case strings.trim_space(title) == "":
		return "The title is empty."
	case utf8.rune_count(title) > PUBLISH_TITLE_MAX:
		return "The title is longer than 64 characters."
	case strings.contains_any(title, "\r\n\t"):
		return "The title cannot have line breaks or tabs."
	case strings.trim_space(title) != title:
		return "The title cannot start or end with a space."
	}
	return ""
}

// The ident the editor gives an asset (Asset.PublishSettings.FixIdentName):
// its name in lowercase ASCII words joined by _, and when that is too long
// or too short a hash of relative_path (its path in Assets) keeps it apart.
publish_ident_for :: proc(name, relative_path: string, allocator := context.allocator) -> string {
	clean := clean_ident(name, context.temp_allocator)
	if len(clean) >= 2 && len(clean) <= PUBLISH_IDENT_MAX {
		return strings.clone(clean, allocator)
	}
	hash := hash_suffix(relative_path)
	if len(clean) < 2 {
		return strings.clone(hash, allocator)
	}
	stem := trim_to_words(clean, PUBLISH_IDENT_MAX - len(hash) - 1)
	if len(stem) < 2 {
		return strings.clone(hash, allocator)
	}
	return strings.concatenate({stem, "_", hash}, allocator)
}

// Lowercase ASCII letters and digits, accents dropped from Latin letters,
// every other run of characters one _.
@(private = "file")
clean_ident :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	separator := true
	for r in name {
		c := fold_accent(r)
		switch {
		case c >= 'a' && c <= 'z', c >= '0' && c <= '9':
			strings.write_rune(&b, c)
			separator = false
		case c >= 'A' && c <= 'Z':
			strings.write_rune(&b, c + ('a' - 'A'))
			separator = false
		case !separator:
			strings.write_byte(&b, '_')
			separator = true
		}
	}
	return strings.trim(strings.to_string(b), "_")
}

// The plain letter of an accented Latin-1 letter (é -> e), as the engine's
// decomposition leaves it; anything else as it is.
@(private = "file")
fold_accent :: proc(r: rune) -> rune {
	upper := "AAAAAAACEEEEIIIIDNOOOOOxOUUUUYTs"
	lower := "aaaaaaaceeeeiiiidnooooo/ouuuuyty"
	switch r {
	case 0xC0 ..= 0xDF:
		c := rune(upper[int(r - 0xC0)])
		// Æ, Ð, ×, Ø, Þ and ß do not decompose.
		return r == 0xC6 || r == 0xD0 || r == 0xD7 || r == 0xD8 || r == 0xDE || r == 0xDF ? '_' : c
	case 0xE0 ..= 0xFF:
		c := rune(lower[int(r - 0xE0)])
		return r == 0xE6 || r == 0xF0 || r == 0xF7 || r == 0xF8 || r == 0xFE ? '_' : c
	}
	return r
}

@(private = "file")
trim_to_words :: proc(clean: string, most: int) -> string {
	if len(clean) <= most {
		return clean
	}
	cut := strings.last_index_byte(clean[:most + 1], '_')
	if cut <= 0 {
		return strings.trim(clean[:most], "_")
	}
	return clean[:cut]
}

// Five base-36 characters of the XXH3 of the path's UTF-16 (FastHash64).
@(private = "file")
hash_suffix :: proc(source: string) -> string {
	units := make([]u16, len(source) * 2, context.temp_allocator)
	n := utf16.encode_string(units, source)
	bytes := make([]byte, n * 2, context.temp_allocator)
	for u, i in units[:n] {
		bytes[2 * i], bytes[2 * i + 1] = u8(u), u8(u >> 8)
	}
	value := xxhash.XXH3_64_default(bytes) % 60466176
	alphabet := "0123456789abcdefghijklmnopqrstuvwxyz"
	out := make([]byte, 5, context.temp_allocator)
	for i := 4; i >= 0; i -= 1 {
		out[i] = alphabet[value % 36]
		value /= 36
	}
	return string(out)
}

// The title the editor gives an asset (FixTitle): its name in words, each
// capitalised, cut to 64 characters on a word.
publish_title_for :: proc(name: string, allocator := context.allocator) -> string {
	b := strings.builder_make(context.temp_allocator)
	last_space := true
	bytes := transmute([]byte)name
	for c, i in bytes {
		switch c {
		case '-':
			if i > 0 && i < len(bytes) - 1 && is_digit(bytes[i - 1]) && is_digit(bytes[i + 1]) {
				last_space = true
				strings.write_byte(&b, '-')
				continue
			}
			fallthrough
		case '_', '.', '\t', '\n', ' ':
			if !last_space {
				last_space = true
				strings.write_byte(&b, ' ')
			}
			continue
		}
		if i > 0 {
			prev := bytes[i - 1]
			if is_upper(c) && is_lower(prev) || is_digit(c) && !is_digit(prev) && !last_space {
				strings.write_byte(&b, ' ')
			}
		}
		last_space = false
		strings.write_byte(&b, c)
	}
	// TextInfo.ToTitleCase: each word's first letter up, the rest down,
	// words all in capitals kept.
	words := strings.fields(strings.to_string(b), context.temp_allocator)
	out := strings.builder_make(context.temp_allocator)
	for w, k in words {
		if k > 0 {
			strings.write_byte(&out, ' ')
		}
		all_upper := true
		for c in transmute([]byte)w {
			all_upper &&= !is_lower(c)
		}
		for c, i in transmute([]byte)w {
			switch {
			case all_upper:
				strings.write_byte(&out, c)
			case i == 0 && is_lower(c):
				strings.write_byte(&out, c - ('a' - 'A'))
			case i > 0 && is_upper(c):
				strings.write_byte(&out, c + ('a' - 'A'))
			case:
				strings.write_byte(&out, c)
			}
		}
	}
	return truncate_title(strings.to_string(out), allocator)
}

@(private = "file")
truncate_title :: proc(title: string, allocator := context.allocator) -> string {
	t, _ := strings.replace_all(title, "\r", " ", context.temp_allocator)
	t, _ = strings.replace_all(t, "\n", " ", context.temp_allocator)
	t, _ = strings.replace_all(t, "\t", " ", context.temp_allocator)
	t = strings.trim_space(t)
	if len(t) <= PUBLISH_TITLE_MAX {
		return strings.clone(t, allocator)
	}
	cut := strings.last_index_byte(t[:PUBLISH_TITLE_MAX + 1], ' ')
	if cut <= 0 {
		return strings.clone(strings.trim_right_space(t[:PUBLISH_TITLE_MAX]), allocator)
	}
	return strings.clone(strings.trim_right_space(t[:cut]), allocator)
}

publish_license_known :: proc(license: string) -> bool {
	for l in PUBLISH_LICENSES {
		if l == license {
			return true
		}
	}
	return false
}

// The package's page and the page its listing is edited on.
publish_package_url :: proc(org, ident: string, allocator := context.allocator) -> string {
	return strings.concatenate({PUBLISH_SITE, "/", org, "/", ident}, allocator)
}

publish_edit_url :: proc(org, ident: string, allocator := context.allocator) -> string {
	return strings.concatenate({PUBLISH_SITE, "/", org, "/", ident, "/edit"}, allocator)
}

// ---- the install ------------------------------------------------------------------------

// The Steam library an install ships: Linux's native one, Windows' DLL.
publish_steam_libraries :: proc(engine: string, allocator := context.allocator) -> (linux, windows: string) {
	linux = strings.concatenate({engine, "/bin/linuxsteamrt64/libsteam_api.so"}, allocator)
	windows = strings.concatenate({engine, "/bin/win64/steam_api64.dll"}, allocator)
	return
}

// What the backend is told of the engine: its API and network versions
// (Sandbox.Engine.Protocol) and its version and date (the install's .version).
Publish_Engine :: struct {
	api:          int,
	network:      int,
	version:      string,
	// ISO 8601, UTC.
	version_date: string,
}

// The version and date in an install's .version, as Application reads it;
// "0000000" and no date without one.
publish_engine_version :: proc(text: string, allocator := context.allocator) -> (version, date: string) {
	parsed, ok := parse_engine_version(text)
	if !ok {
		return "0000000", ""
	}
	lines := strings.split_lines(text, context.temp_allocator)
	d := strings.trim_space(lines[4])
	date = strings.concatenate({d[6:10], "-", d[3:5], "-", d[0:2], "T", d[11:19], "Z"}, allocator)
	return strings.clone(parsed.version, allocator), date
}

// The upload storage address the engine keeps as two string literals around
// the file's name (AccountInformation.GetUploadEndPointAsync): the part up
// to the container and the signed query. ok is false when the install does
// not have them.
publish_storage_parts :: proc(literals: []string) -> (prefix, query: string, ok: bool) {
	for s in literals {
		if prefix == "" && strings.has_prefix(s, "https://") && strings.contains(s, ".blob.core.windows.net/") && strings.has_suffix(s, "/") {
			prefix = s
		}
		if query == "" && strings.has_prefix(s, "?sv=") && strings.contains(s, "&sig=") {
			query = s
		}
	}
	return prefix, query, prefix != "" && query != ""
}

// A version 4 GUID, as Guid.NewGuid gives the storage name, from 16 random bytes.
publish_guid :: proc(random: [16]byte, allocator := context.allocator) -> string {
	b := random
	b[6] = b[6] & 0x0F | 0x40
	b[8] = b[8] & 0x3F | 0x80
	return fmt.aprintf("%02x%02x%02x%02x-%02x%02x-%02x%02x-%02x%02x-%02x%02x%02x%02x%02x%02x", b[0], b[1], b[2], b[3], b[4], b[5], b[6], b[7], b[8], b[9], b[10], b[11], b[12], b[13], b[14], b[15], allocator = allocator)
}

// ---- requests ---------------------------------------------------------------------------

// The headers the engine sends with every backend request (Api.cs), with
// toolgun named next to the engine's agent. guid stands for the launch.
publish_headers :: proc(engine: Publish_Engine, toolgun_version, launch, os_name, arch: string, allocator := context.allocator) -> []string {
	context.allocator = allocator
	headers := make([dynamic]string)
	append(&headers, "Api-Version: v3", strings.concatenate({"X-Api-Version: ", PUBLISH_API_VERSION}))
	if engine.api > 0 {
		append(&headers, fmt.aprintf("X-Engine-Version: %d", engine.api))
	}
	if engine.network > 0 {
		append(&headers, fmt.aprintf("X-Network-Version: %d", engine.network))
	}
	append(&headers, strings.concatenate({"X-Session: ", launch}))
	append(&headers, fmt.aprintf("X-Framework: toolgun %s", toolgun_version))
	append(&headers, publish_user_agent(toolgun_version, os_name, arch))
	return headers[:]
}

publish_user_agent :: proc(toolgun_version, os_name, arch: string, allocator := context.allocator) -> string {
	return fmt.aprintf("User-Agent: Sandbox/1.0 (%s, %s) toolgun/%s", os_name, arch, toolgun_version, allocator = allocator)
}

// The login (Api.GetAccountInformation's body), without the friend list the
// engine adds: it sends none when there are no friends.
publish_login_body :: proc(ticket: string, engine: Publish_Engine, now_iso: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"fa":null,"fh":0,"st":`)
	write_json_string(&b, ticket)
	strings.write_string(&b, `,"d":{"IsEditor":true,"IsBenchmark":false,"IsVR":false,"Version":`)
	write_json_string(&b, engine.version != "" ? engine.version : "0000000")
	strings.write_string(&b, `,"VersionDate":`)
	write_json_string(&b, engine.version_date != "" ? engine.version_date : now_iso)
	strings.write_string(&b, `,"System":{}}}`)
	return strings.to_string(b)
}

// An organisation (team) the account is in.
Publish_Membership :: struct {
	ident: string,
	title: string,
}

Publish_Login :: struct {
	id:       u64,
	session:  string,
	teams:    []Publish_Membership,
}

// Reads a LoginResult. ok is false when it is no login (an Id of 0, as the
// engine treats it).
publish_login_reply :: proc(body: []byte, allocator := context.allocator) -> (login: Publish_Login, ok: bool) {
	root := parse_object(body) or_return
	login.id = u64(json_int(root["Id"]))
	login.session = strings.clone(json_text(root["Session"]), allocator)
	teams := make([dynamic]Publish_Membership, allocator)
	if list, is_array := root["Memberships"].(json.Array); is_array {
		for item in list {
			if o, is_object := item.(json.Object); is_object {
				append(&teams, Publish_Membership{strings.clone(json_text(o["Ident"]), allocator), strings.clone(json_text(o["Title"]), allocator)})
			}
		}
	}
	login.teams = teams[:]
	return login, login.id != 0 && login.session != ""
}

// The teams a player overview (GET /player/{id}/overview) lists.
publish_player_teams :: proc(body: []byte, allocator := context.allocator) -> (teams: []Publish_Membership, ok: bool) {
	root := parse_object(body) or_return
	list := make([dynamic]Publish_Membership, allocator)
	if items, is_array := root["Organizations"].(json.Array); is_array {
		for item in items {
			if o, is_object := item.(json.Object); is_object {
				append(&list, Publish_Membership{strings.clone(json_text(o["Ident"]), allocator), strings.clone(json_text(o["Title"]), allocator)})
			}
		}
	}
	return list[:], true
}

// The {Summary, Detail} the backend answers a refused request with, as one
// message: the summary, and the detail's first 20 lines when it says more.
publish_error_message :: proc(body: []byte, allocator := context.allocator) -> (message: string, ok: bool) {
	root := parse_object(body) or_return
	summary := strings.trim_space(json_text(root["Summary"]))
	if summary == "" {
		return "", false
	}
	detail := strings.trim_space(json_text(root["Detail"]))
	if detail == "" || detail == summary {
		return strings.clone(summary, allocator), true
	}
	lines := strings.split_lines(detail, context.temp_allocator)
	if len(lines) > 20 {
		detail = fmt.tprintf("%s\n... and %d more lines", strings.join(lines[:20], "\n", context.temp_allocator), len(lines) - 20)
	}
	return strings.concatenate({summary, "\n", detail}, allocator), true
}

// What sbox.game has under a full ident (PackageDto, the parts that matter).
Publish_Package_Info :: struct {
	title:    string,
	type:     string,
	archived: bool,
}

publish_package_reply :: proc(body: []byte, allocator := context.allocator) -> (info: Publish_Package_Info, ok: bool) {
	root := parse_object(body) or_return
	info.title = strings.clone(json_text(root["Title"]), allocator)
	info.type = strings.clone(json_text(root["TypeName"]), allocator)
	info.archived, _ = root["Archived"].(json.Boolean)
	return info, true
}

// A file of a package's live version (ManifestFileEntry).
Publish_Live_File :: struct {
	path: string,
	crc:  string,
	size: i64,
}

publish_live_manifest :: proc(body: []byte, allocator := context.allocator) -> (files: []Publish_Live_File, ok: bool) {
	root := parse_object(body) or_return
	list, is_array := root["Files"].(json.Array)
	if !is_array {
		return nil, false
	}
	out := make([]Publish_Live_File, len(list), allocator)
	for item, i in list {
		o, _ := item.(json.Object)
		out[i] = {strings.clone(json_text(o["path"]), allocator), strings.clone(json_text(o["crc"]), allocator), json_int(o["size"])}
	}
	return out, true
}

// A file the manifest lists: its name in the package, size and CRC64 text.
Publish_Manifest_File :: struct {
	name: string,
	size: i64,
	hash: string,
}

Publish_Manifest :: struct {
	title:      string,
	org:        string,
	ident:      string,
	schema:     int,
	package_references: []string,
	editor_references:  []string,
	files:      []Publish_Manifest_File,
	// The revision's change title and detail; both empty to prepare.
	change:     string,
	detail:     string,
	publish:    bool,
	engine_api: int,
	// The revision's meta, a JSON object as text.
	meta:       string,
}

// The PublishManifest the backend takes at POST /package/manifest.
publish_manifest_body :: proc(m: Publish_Manifest, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"Config":{"Title":`)
	write_json_string(&b, m.title)
	strings.write_string(&b, `,"Type":"model","Org":`)
	write_json_string(&b, m.org)
	strings.write_string(&b, `,"Ident":`)
	write_json_string(&b, m.ident)
	fmt.sbprintf(&b, `,"Schema":%d,"PackageReferences":`, m.schema)
	write_json_strings(&b, m.package_references)
	strings.write_string(&b, `,"EditorReferences":`)
	write_json_strings(&b, m.editor_references)
	strings.write_string(&b, `},"Assets":[`)
	for f, i in m.files {
		if i > 0 {
			strings.write_byte(&b, ',')
		}
		strings.write_string(&b, `{"Name":`)
		write_json_string(&b, f.name)
		fmt.sbprintf(&b, `,"Size":%d,"Hash":`, f.size)
		write_json_string(&b, f.hash)
		strings.write_byte(&b, '}')
	}
	strings.write_string(&b, `],"Title":`)
	if m.publish {
		write_json_string(&b, strings.trim_space(m.change) == "" ? "Untitled Version" : m.change)
		strings.write_string(&b, `,"Description":`)
		if m.detail == "" {
			strings.write_string(&b, "null")
		} else {
			write_json_string(&b, m.detail)
		}
	} else {
		strings.write_string(&b, `"","Description":""`)
	}
	fmt.sbprintf(&b, `,"Publish":%v,"EngineApi":%d,"Meta":`, m.publish, m.engine_api)
	if m.meta == "" {
		strings.write_string(&b, "null")
	} else {
		write_json_string(&b, m.meta)
	}
	strings.write_string(&b, `,"VerifyCompile":false}`)
	return strings.to_string(b)
}

// The backend's answer to a manifest: OK, upload (with the files it wants),
// compiling, or something else.
Publish_Manifest_Result :: struct {
	status:  string,
	files:   []string,
	version: i64,
}

publish_manifest_reply :: proc(body: []byte, allocator := context.allocator) -> (result: Publish_Manifest_Result, ok: bool) {
	root := parse_object(body) or_return
	result.status = strings.clone(json_text(root["Status"]), allocator)
	result.version = json_int(root["VersionId"])
	files := make([dynamic]string, allocator)
	if list, is_array := root["Files"].(json.Array); is_array {
		for f in list {
			append(&files, strings.clone(json_text(f), allocator))
		}
	}
	result.files = files[:]
	return result, true
}

// A FileUploadRequest: the file inline as base64, or the name it has in the
// upload storage.
publish_upload_body :: proc(full_ident, name, hash: string, size: i64, contents: []byte, blob: string, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_string(&b, `{"Package":`)
	write_json_string(&b, full_ident)
	strings.write_string(&b, `,"Contents":`)
	if blob == "" {
		strings.write_byte(&b, '"')
		write_base64(&b, contents)
		strings.write_byte(&b, '"')
		strings.write_string(&b, `,"Blob":null`)
	} else {
		strings.write_string(&b, `null,"Blob":`)
		write_json_string(&b, blob)
	}
	strings.write_string(&b, `,"Path":`)
	write_json_string(&b, name)
	strings.write_string(&b, `,"Crc":`)
	write_json_string(&b, hash)
	fmt.sbprintf(&b, `,"Size":%d}`, size)
	return strings.to_string(b)
}

// The Status of an upload's or an update's reply.
publish_status_reply :: proc(body: []byte) -> string {
	root, ok := parse_object(body)
	if !ok {
		return ""
	}
	return json_text(root["Status"])
}

// ---- the revision's meta ----------------------------------------------------------------

// What SetMetaFromAsset says of a model, with the asset's own settings
// before it (its project's ParentPackage, the licence) and the publisher's
// Resources and CodePackageReferences around it.
Publish_Model_Meta :: struct {
	primary_asset:  string,
	parent_package: string,
	has_parent:     bool,
	license:        string,
	render_min:     [3]f32,
	render_max:     [3]f32,
	physics_min:    [3]f32,
	physics_max:    [3]f32,
	bones:          int,
	meshes:         int,
	attachments:    int,
	body_parts:     int,
}

publish_model_meta :: proc(m: Publish_Model_Meta, allocator := context.allocator) -> string {
	b := strings.builder_make(allocator)
	strings.write_byte(&b, '{')
	if m.has_parent {
		strings.write_string(&b, `"ParentPackage":`)
		if m.parent_package == "" {
			strings.write_string(&b, "null")
		} else {
			write_json_string(&b, m.parent_package)
		}
		strings.write_byte(&b, ',')
	}
	strings.write_string(&b, `"AssetLicense":`)
	write_json_string(&b, m.license)
	strings.write_string(&b, `,"Resources":"","PrimaryAsset":`)
	write_json_string(&b, m.primary_asset)
	strings.write_string(&b, `,"ModelMetaVersion":1`)
	vector :: proc(b: ^strings.Builder, key: string, v: [3]f32) {
		fmt.sbprintf(b, `,"%s":"`, key)
		for c, i in v {
			if i > 0 {
				strings.write_byte(b, ',')
			}
			buffer: [32]byte
			strings.write_string(b, strconv.write_float(buffer[:], f64(c), 'g', -1, 32, {}))
		}
		strings.write_byte(b, '"')
	}
	vector(&b, "RenderMins", m.render_min)
	vector(&b, "RenderMaxs", m.render_max)
	vector(&b, "PhysicsMins", m.physics_min)
	vector(&b, "PhysicsMaxs", m.physics_max)
	fmt.sbprintf(&b, `,"BoneCount":%d,"MeshCount":%d,"AttachmentCount":%d,"BodyPartCount":%d`, m.bones, m.meshes, m.attachments, m.body_parts)
	strings.write_string(&b, `,"AssetType":"Model","AssetTypeExtension":"vmdl","AssetTypeIsGameResource":false,"AssetTypeCategory":"Rendering","AssetTypeTarget":"Sandbox.Model","AssetTypeIsSimple":false,"AssetTypeHasDependencies":true,"CodePackageReferences":[]}`)
	return strings.to_string(b)
}

// The publish settings the editor keeps in an asset's .meta under "publish"
// (Asset.PublishSettings.ProjectConfig), when the asset was published or
// set up for it before.
Publish_Asset_Settings :: struct {
	title:              string,
	ident:              string,
	org:                string,
	schema:             int,
	package_references: []string,
	editor_references:  []string,
	license:            string,
}

publish_asset_settings :: proc(meta_text: string, allocator := context.allocator) -> (settings: Publish_Asset_Settings, found: bool) {
	context.allocator = allocator
	value, _, ok := jsondoc.parse(meta_text, context.temp_allocator)
	if !ok {
		return
	}
	root, is_object := value.(jsondoc.Object)
	if !is_object {
		return
	}
	publish, has := non_null_member(root, "publish")
	if !has {
		return
	}
	config := object_member(publish.(jsondoc.Object) or_else nil, "ProjectConfig")
	if len(config) == 0 {
		return
	}
	settings.title = strings.clone(string_member(config, "Title"))
	settings.ident = strings.clone(string_member(config, "Ident"))
	settings.org = strings.clone(string_member(config, "Org"))
	if n, is_number := jsondoc.get(config, "Schema"); is_number {
		if text, number := n.(jsondoc.Number); number {
			schema, _ := strconv.parse_int(string(text))
			settings.schema = schema
		}
	}
	clone_all :: proc(list: []string) -> []string {
		out := make([]string, len(list))
		for s, i in list {
			out[i] = strings.clone(s)
		}
		return out
	}
	settings.package_references = clone_all(string_list_member(config, "PackageReferences", context.temp_allocator))
	settings.editor_references = clone_all(string_list_member(config, "EditorReferences", context.temp_allocator))
	settings.license = strings.clone(string_member(object_member(config, "Metadata"), "AssetLicense"))
	return settings, true
}

// What a compiled model (.vmdl_c) says of itself for the revision's meta:
// its bounds (the meshes' scene objects; the physics bounds are taken to be
// the same), bones, meshes, attachments and body parts (its mesh groups).
publish_model_facts :: proc(data: []byte, meta: ^Publish_Model_Meta) -> (ok: bool) {
	context.allocator = context.temp_allocator
	m, error := resource.read_model(data)
	if error != "" {
		return false
	}
	meta.bones = len(m.bones)
	meta.attachments = len(m.attachments)
	meta.meshes = len(kv3.items_of(&m.data, "m_refMeshes"))
	meta.body_parts = max(1, len(kv3.items_of(&m.data, "m_meshGroups")))
	blocks := make([dynamic]int)
	for &mesh in kv3.items_of(&m.ctrl, "embedded_meshes") {
		key := kv3.member(&mesh, "data_block") != nil ? "data_block" : "m_nDataBlock"
		append(&blocks, int(kv3.integer_of(&mesh, key, -1)))
	}
	if len(blocks) == 0 {
		for b, k in m.resource.blocks {
			if b.type == "MDAT" {
				append(&blocks, k)
			}
		}
	}
	lo, hi := [3]f32{max(f32), max(f32), max(f32)}, [3]f32{min(f32), min(f32), min(f32)}
	for block in blocks {
		if block < 0 || block >= len(m.resource.blocks) {
			continue
		}
		mesh, failed := resource.decode_block(m.resource, block)
		if failed != "" {
			continue
		}
		for &object in kv3.items_of(&mesh.root, "m_sceneObjects") {
			a := resource.vector_of(kv3.member(&object, "m_vMinBounds"))
			b := resource.vector_of(kv3.member(&object, "m_vMaxBounds"))
			lo = {min(lo.x, a.x), min(lo.y, a.y), min(lo.z, a.z)}
			hi = {max(hi.x, b.x), max(hi.y, b.y), max(hi.z, b.z)}
		}
	}
	if lo.x <= hi.x {
		meta.render_min, meta.render_max = lo, hi
		meta.physics_min, meta.physics_max = lo, hi
	}
	return true
}

// ---- JSON -------------------------------------------------------------------------------

@(private = "file")
parse_object :: proc(body: []byte) -> (object: json.Object, ok: bool) {
	value, err := json.parse(body, json.DEFAULT_SPECIFICATION, true, context.temp_allocator)
	if err != nil {
		return nil, false
	}
	object, ok = value.(json.Object)
	return
}

@(private = "file")
json_text :: proc(v: json.Value) -> string {
	s, _ := v.(json.String)
	return s
}

@(private = "file")
json_int :: proc(v: json.Value) -> i64 {
	#partial switch n in v {
	case json.Integer:
		return n
	case json.Float:
		return i64(n)
	case json.String:
		value, _ := strconv.parse_i64(n)
		return value
	}
	return 0
}

write_json_string :: proc(b: ^strings.Builder, s: string) {
	strings.write_byte(b, '"')
	for c in transmute([]byte)s {
		switch c {
		case '"':
			strings.write_string(b, `\"`)
		case '\\':
			strings.write_string(b, `\\`)
		case '\n':
			strings.write_string(b, `\n`)
		case '\r':
			strings.write_string(b, `\r`)
		case '\t':
			strings.write_string(b, `\t`)
		case 0 ..< 0x20:
			fmt.sbprintf(b, `\u%04x`, c)
		case:
			strings.write_byte(b, c)
		}
	}
	strings.write_byte(b, '"')
}

@(private = "file")
write_json_strings :: proc(b: ^strings.Builder, list: []string) {
	strings.write_byte(b, '[')
	for s, i in list {
		if i > 0 {
			strings.write_byte(b, ',')
		}
		write_json_string(b, s)
	}
	strings.write_byte(b, ']')
}

@(private = "file")
write_base64 :: proc(b: ^strings.Builder, data: []byte) {
	alphabet := "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
	strings.builder_grow(b, len(b.buf) + (len(data) + 2) / 3 * 4)
	i := 0
	for ; i + 3 <= len(data); i += 3 {
		n := u32(data[i]) << 16 | u32(data[i + 1]) << 8 | u32(data[i + 2])
		strings.write_byte(b, alphabet[n >> 18 & 63])
		strings.write_byte(b, alphabet[n >> 12 & 63])
		strings.write_byte(b, alphabet[n >> 6 & 63])
		strings.write_byte(b, alphabet[n & 63])
	}
	switch len(data) - i {
	case 1:
		n := u32(data[i]) << 16
		strings.write_byte(b, alphabet[n >> 18 & 63])
		strings.write_byte(b, alphabet[n >> 12 & 63])
		strings.write_string(b, "==")
	case 2:
		n := u32(data[i]) << 16 | u32(data[i + 1]) << 8
		strings.write_byte(b, alphabet[n >> 18 & 63])
		strings.write_byte(b, alphabet[n >> 12 & 63])
		strings.write_byte(b, alphabet[n >> 6 & 63])
		strings.write_byte(b, '=')
	}
}
