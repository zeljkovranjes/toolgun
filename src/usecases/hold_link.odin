package usecases

import "base:runtime"
import "core:fmt"
import "core:hash"
import "core:path/filepath"
import "core:strings"
import "core:time"

import "../domain/hold"
import "../domain/weapon"
import "../formats/model"
import "../formats/resource"
import "../jsondoc"

// Hold item in a project: the button for Movie Maker, and the characters whose
// holds it keeps in PROJECT/.toolgun/hold, one folder each. open.txt there
// names the one that is shown, in the window and in Movie Maker alike.

HOLD_LIBRARY_FILES := #load_directory("../../library/hold_item/Editor")

// s&box compiles a project's Editor folder. It once loaded projects in
// Libraries too, where Toolgun up to 0.1.52 put the button.
@(private = "file")
HOLD_BUTTON_FOLDER :: "Editor/hold_item"
@(private = "file")
HOLD_BUTTON_FOLDER_OLD :: "Libraries/hold_item"

Hold_Button :: enum u8 {
	Missing,
	// Another version's.
	Old,
	Installed,
}

// path is a project's folder or its .sbproj; "" when it is neither.
hold_project :: proc(s: Services, path: string, allocator := context.allocator) -> string {
	folder := strings.trim_space(path)
	if folder == "" {
		return ""
	}
	if strings.has_suffix(strings.to_lower(folder, context.temp_allocator), ".sbproj") {
		return s.files.kind(folder) == .File ? strings.clone(filepath.dir(folder), allocator) : ""
	}
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return ""
	}
	for e in entries {
		if e.kind == .File && strings.has_suffix(strings.to_lower(e.name, context.temp_allocator), ".sbproj") {
			return strings.clone(folder, allocator)
		}
	}
	return ""
}

hold_button :: proc(s: Services, project: string) -> Hold_Button {
	folder := join({project, HOLD_BUTTON_FOLDER}, context.temp_allocator)
	found, same := 0, 0
	for file in HOLD_LIBRARY_FILES {
		if data, ok := s.files.read_file(join({folder, file.name}, context.temp_allocator), context.temp_allocator); ok {
			found += 1
			same += int(string(data) == string(file.data))
		}
	}
	if s.files.kind(hold_button_old_mark(project)) == .File {
		return .Old
	}
	return found == 0 ? .Missing : same == len(HOLD_LIBRARY_FILES) ? .Installed : .Old
}

// Writes the button into the project, over an older one.
hold_button_install :: proc(s: Services, project: string) -> (error: string) {
	folder := join({project, HOLD_BUTTON_FOLDER}, context.temp_allocator)
	if !s.files.make_directory(folder) {
		return fmt.tprintf("Cannot write into %s.", folder)
	}
	for file in HOLD_LIBRARY_FILES {
		if !s.files.write_file(join({folder, file.name}, context.temp_allocator), file.data) {
			return fmt.tprintf("Cannot write into %s.", folder)
		}
	}
	hold_button_remove_old(s, project)
	return hold_button(s, project) == .Installed ? "" : fmt.tprintf("Cannot remove %s.", join({project, HOLD_BUTTON_FOLDER_OLD}, context.temp_allocator))
}

// Takes the button out of the project, with nothing in its folder that is not
// Toolgun's: what someone put beside it stays.
hold_button_remove :: proc(s: Services, project: string) -> (error: string) {
	hold_button_remove_files(s, join({project, HOLD_BUTTON_FOLDER}, context.temp_allocator))
	hold_button_remove_old(s, project)
	if hold_button(s, project) != .Missing {
		return fmt.tprintf("Cannot remove %s.", join({project, HOLD_BUTTON_FOLDER}, context.temp_allocator))
	}
	return ""
}

// The old folder is Toolgun's only with this in it.
@(private = "file")
hold_button_old_mark :: proc(project: string) -> string {
	return join({project, HOLD_BUTTON_FOLDER_OLD, "hold_item.sbproj"}, context.temp_allocator)
}

@(private = "file")
hold_button_remove_old :: proc(s: Services, project: string) {
	mark := hold_button_old_mark(project)
	if s.files.kind(mark) != .File {
		return
	}
	folder := join({project, HOLD_BUTTON_FOLDER_OLD}, context.temp_allocator)
	hold_button_remove_files(s, join({folder, "Editor"}, context.temp_allocator))
	_ = s.files.remove_all(mark)
	hold_remove_empty(s, folder)
}

@(private = "file")
hold_button_remove_files :: proc(s: Services, folder: string) {
	for file in HOLD_LIBRARY_FILES {
		if path := join({folder, file.name}, context.temp_allocator); s.files.kind(path) == .File {
			_ = s.files.remove_all(path)
		}
	}
	hold_remove_empty(s, folder)
}

@(private = "file")
hold_remove_empty :: proc(s: Services, folder: string) {
	if s.files.kind(folder) == .Missing {
		return
	}
	if entries, ok := s.files.list_directory(folder, context.temp_allocator); ok && len(entries) == 0 {
		_ = s.files.remove_all(folder)
	}
}

// Where this toolgun is, for the button in Movie Maker.
hold_location_write :: proc(s: Services) {
	config := s.env.config_directory(context.temp_allocator)
	program := s.env.executable_path(context.temp_allocator)
	if config == "" || program == "" {
		return
	}
	path := join({config, "location.txt"}, context.temp_allocator)
	folder := filepath.dir(program)
	if data, ok := s.files.read_file(path, context.temp_allocator); ok && string(data) == folder {
		return
	}
	if s.files.make_directory(config) {
		_ = s.files.write_file(path, transmute([]byte)folder)
	}
}

Hold_Entry :: struct {
	folder: string,
	title:  string,
}

hold_folder :: proc(project: string, allocator := context.allocator) -> string {
	return join({project, ".toolgun/hold"}, allocator)
}

// Where a hold is kept that is not from Movie Maker: in the project, or beside
// Toolgun's settings without one. Every clip has its own.
hold_folder_for :: proc(s: Services, project, animation, clip: string, allocator := context.allocator) -> string {
	root := project != "" ? hold_folder(project, context.temp_allocator) : join({s.env.config_directory(context.temp_allocator), "hold"}, context.temp_allocator)
	return join({root, file_word(filepath.stem(animation), s.files.absolute_path(animation, context.temp_allocator), clip)}, allocator)
}

// A name for a file, told from others of that name by what it stands for.
@(private)
file_word :: proc(name: string, of: ..string) -> string {
	b := strings.builder_make(context.temp_allocator)
	for c in strings.to_lower(name, context.temp_allocator) {
		strings.write_rune(&b, c >= 'a' && c <= 'z' || c >= '0' && c <= '9' ? c : '_')
	}
	id: u32 = 2166136261
	for text in of {
		id = hash.fnv32a(transmute([]byte)text, id)
	}
	fmt.sbprintf(&b, "_%06x", id & 0xffffff)
	return strings.to_string(b)
}

// The item's file beside the holds, prepared from any model. An item that is
// there already keeps what was set for it.
hold_item_add :: proc(s: Services, folder, model: string, engine := "", allocator := context.allocator) -> (path, error: string) {
	items := join({filepath.dir(folder), "items"}, context.temp_allocator)
	source := s.files.absolute_path(model, context.temp_allocator)
	path = join({items, strings.concatenate({file_word(filepath.stem(model), source), HOLD_ITEM_EXTENSION}, context.temp_allocator)}, allocator)
	if s.files.kind(path) == .File {
		if known, _ := hold_item_read(s, path, context.temp_allocator); known.source == source {
			return path, ""
		}
	}
	if !s.files.make_directory(items) {
		return "", fmt.aprintf("Cannot write into %s.", items, allocator = allocator)
	}
	item: Hold_Item
	if item, error = hold_item_prepare(s, source, path, nil, nil, allocator, engine); error != "" {
		return
	}
	if !s.files.write_file(path, transmute([]byte)hold_item_text(&item, context.temp_allocator)) {
		error = fmt.aprintf("Cannot write %s.", path, allocator = allocator)
	}
	return
}

// Gives a character that is not shown any more the item prepared for it.
hold_item_give :: proc(s: Services, folder, item: string) -> (error: string) {
	session: Hold_Session
	if session, error = hold_session_read(s, folder, context.temp_allocator); error != "" {
		return
	}
	session.item_path = item
	return hold_document_save(s, &session)
}

// The bone s&box hangs things a character holds from.
hold_carrier :: proc(session: ^Hold_Session, main: hold.Side) -> string {
	for name in (main == .Left ? [?]string{"hold_L", "hold_R"} : [?]string{"hold_R", "hold_L"}) {
		if weapon.index_of(session.motion.skeleton^, name) >= 0 {
			return name
		}
	}
	return "hold_item"
}

// Where an animation is saved in a folder, beside what is there already.
hold_save_path :: proc(s: Services, session: ^Hold_Session, folder: string, allocator := context.allocator) -> string {
	name := convert_file_name(session.title)
	for i := 1; ; i += 1 {
		path := join({folder, i == 1 ? fmt.tprintf("%s_held.fbx", name) : fmt.tprintf("%s_held_%d.fbx", name, i)}, context.temp_allocator)
		if s.files.kind(path) == .Missing {
			return strings.clone(path, allocator)
		}
	}
}

// Whether it is an animation opened here; Movie Maker's scene says what the
// item is for one of its own.
hold_from_file :: proc(session: ^Hold_Session) -> bool {
	return len(session.models) > 0 && filepath.is_abs(session.models[0])
}

// The result as an animation of its own, FBX, glTF or GLB, for a project
// without Movie Maker's button: what the character holds is where the bone of
// hold_carrier is, added when the character has none.
hold_animation_write :: proc(s: Services, session: ^Hold_Session, r: ^Hold_Result, to: string, overwrite := false) -> (error: string) {
	keep := context.allocator
	context.allocator = context.temp_allocator
	from := session.motion.skeleton.bones
	n := len(from)
	// Each item with its bone; two never share one.
	Carried :: struct {
		at:     int,
		item:   ^Hold_Item,
		result: ^hold.Result,
	}
	carried := make([dynamic]Carried)
	bones := make([dynamic]model.Bone, n)
	place :: proc(x: weapon.XForm) -> model.Transform {
		return {translation = x.pos, rotation = x.rot, scale = {1, 1, 1}}
	}
	for b, i in from {
		bones[i] = {name = b.name, parent = b.parent, rest = place(b.rest)}
	}
	for fitted, which in ([2]^hold.Result{&r.first, &r.other}) {
		if which == 1 && !r.has_other {
			break
		}
		name := hold_carrier(session, fitted.main)
		at := weapon.index_of(session.motion.skeleton^, name)
		if at < 0 || which == 1 && at == carried[0].at {
			at = len(bones)
			append(&bones, model.Bone{name = which == 0 ? name : "hold_item_2", parent = -1, rest = place(weapon.XFORM_IDENTITY)})
		}
		append(&carried, Carried{at, which == 0 ? &session.item : &session.other.item, fitted})
	}
	count := len(bones)
	frames := r.motion.frames
	clip := model.Clip{name = session.title, fps = r.motion.fps, frames = frames, bone_count = count}
	clip.translations = make([][3]f32, frames * count)
	clip.rotations = make([]quaternion128, frames * count)
	clip.scales = make([][3]f32, frames * count)
	for &scale in clip.scales {
		scale = {1, 1, 1}
	}
	for f in 0 ..< frames {
		locals := r.motion.locals[f * n:][:n]
		for x, i in locals {
			clip.translations[f * count + i], clip.rotations[f * count + i] = x.pos, x.rot
		}
		world := weapon.pose_world_alloc(session.motion.skeleton^, locals)
		for c in carried {
			x := hold_model_at(c.item, c.result.item[f])
			if parent := bones[c.at].parent; parent >= 0 {
				x = weapon.compose(weapon.inverse(world[parent]), x)
			}
			clip.translations[f * count + c.at], clip.rotations[f * count + c.at] = x.pos, x.rot
		}
	}
	conversion := Conversion {
		source = {path = strings.concatenate({session.title, ".hold"}), skeleton = {bones = bones[:], up_axis = .Z, unit_meters = .0254, unit_stated = true}},
		clips = {clip},
	}
	_, error = convert_write(s, &conversion, {to = to, animation_only = true, overwrite = overwrite})
	return strings.clone(error, keep)
}

// The characters with a hold in a project.
hold_entries :: proc(s: Services, project: string, allocator := context.allocator) -> []Hold_Entry {
	folder := hold_folder(project, context.temp_allocator)
	entries, ok := s.files.list_directory(folder, context.temp_allocator)
	if !ok {
		return nil
	}
	out := make([dynamic]Hold_Entry, allocator)
	for e in entries {
		if e.kind != .Directory {
			continue
		}
		path := join({folder, e.name}, context.temp_allocator)
		if o, error := read_object(s, join({path, "motion.json"}, context.temp_allocator)); error == "" {
			append(&out, Hold_Entry{strings.clone(path, allocator), strings.clone(text_of(o, "Title"), allocator)})
		}
	}
	return out[:]
}

// A character of what the editor has open, as Hold item there lists it.
Hold_Live_Character :: struct {
	name:   string,
	// Its folder; "" for one that is not in the movie, with what to do.
	folder: string,
	holds:  string,
	why:    string,
	// What it is in the scene, to be added to the movie by.
	object: string,
}

Hold_Live :: struct {
	// What was asked for lately and is done, or refused in its message.
	answers:    []Hold_Live_Answer,
	message:    string,
	// A change waits in Movie Maker to be applied.
	pending:    bool,
	characters: []Hold_Live_Character,
	movies:     []Hold_Live_Movie,
}

Hold_Live_Answer :: struct {
	request, message: string,
}

// A movie of the project: one player in one scene. current is the one that
// Movie Maker shows.
Hold_Live_Movie :: struct {
	id, name, scene: string,
	current:         bool,
}

// The editor touches its list every few seconds.
@(private = "file")
HOLD_LIVE_SECONDS :: 12

// The editor's list as it is written, "" when no editor keeps one now.
hold_live_text :: proc(s: Services, project: string, allocator := context.allocator) -> string {
	path := join({hold_folder(project, context.temp_allocator), "characters.json"}, context.temp_allocator)
	if at, ok := s.files.modified(path); !ok || time.to_unix_seconds(time.now()) - at > HOLD_LIVE_SECONDS {
		return ""
	}
	data, _ := s.files.read_file(path, allocator)
	return string(data)
}

hold_live_parse :: proc(project, text: string, allocator := context.allocator) -> (live: Hold_Live) {
	value, _, parsed := jsondoc.parse(text, context.temp_allocator)
	o, is_object := value.(jsondoc.Object)
	if !parsed || !is_object {
		return
	}
	live.message = strings.clone(text_of(o, "Message"), allocator)
	waits, _ := jsondoc.get(o, "Pending")
	live.pending = waits.(bool) or_else false
	answers := make([dynamic]Hold_Live_Answer, allocator)
	told, _ := jsondoc.get(o, "Answers")
	for v in told.(jsondoc.Array) or_else nil {
		if row, is := v.(jsondoc.Object); is {
			append(&answers, Hold_Live_Answer{strings.clone(text_of(row, "Request"), allocator), strings.clone(text_of(row, "Message"), allocator)})
		}
	}
	if request := text_of(o, "Request"); request != "" {
		// A project whose button is not updated yet names the last one only.
		append(&answers, Hold_Live_Answer{strings.clone(request, allocator), strings.clone(live.message, allocator)})
	}
	live.answers = answers[:]
	rows, _ := jsondoc.get(o, "Characters")
	list := make([dynamic]Hold_Live_Character, allocator)
	for v in rows.(jsondoc.Array) or_else nil {
		row, is := v.(jsondoc.Object)
		if !is {
			continue
		}
		c := Hold_Live_Character{name = strings.clone(text_of(row, "Name"), allocator), holds = strings.clone(text_of(row, "Holds"), allocator), why = strings.clone(text_of(row, "Why"), allocator)}
		c.object = strings.clone(text_of(row, "Object"), allocator)
		if id := text_of(row, "Id"); id != "" && !strings.contains_any(id, "/\\:") && id != ".." {
			c.folder = join({hold_folder(project, context.temp_allocator), id}, allocator)
		}
		append(&list, c)
	}
	live.characters = list[:]
	movies := make([dynamic]Hold_Live_Movie, allocator)
	found, _ := jsondoc.get(o, "Movies")
	for v in found.(jsondoc.Array) or_else nil {
		if row, is := v.(jsondoc.Object); is && text_of(row, "Id") != "" {
			current, _ := jsondoc.get(row, "Current")
			append(&movies, Hold_Live_Movie{strings.clone(text_of(row, "Id"), allocator), strings.clone(text_of(row, "Name"), allocator), strings.clone(text_of(row, "Scene"), allocator), current.(bool) or_else false})
		}
	}
	live.movies = movies[:]
	return
}

hold_live_delete :: proc(live: ^Hold_Live, allocator := context.allocator) {
	for c in live.characters {
		delete(c.name, allocator)
		delete(c.folder, allocator)
		delete(c.holds, allocator)
		delete(c.why, allocator)
		delete(c.object, allocator)
	}
	delete(live.characters, allocator)
	for m in live.movies {
		delete(m.id, allocator)
		delete(m.name, allocator)
		delete(m.scene, allocator)
	}
	delete(live.movies, allocator)
	delete(live.message, allocator)
	for a in live.answers {
		delete(a.request, allocator)
		delete(a.message, allocator)
	}
	delete(live.answers, allocator)
	live^ = {}
}

// Whether a request was answered, and why it was refused, or "".
hold_live_answer :: proc(live: ^Hold_Live, request: string) -> (message: string, answered: bool) {
	if request != "" {
		for a in live.answers {
			if a.request == request {
				return a.message, true
			}
		}
	}
	return "", false
}

// Whether a change waits in Movie Maker of the editor that has the project
// open, by what it said last: one that is busy says nothing new for a while.
@(private)
hold_pending :: proc(s: Services, project: string) -> bool {
	path := join({hold_folder(project, context.temp_allocator), "characters.json"}, context.temp_allocator)
	text, read := s.files.read_file(path, context.temp_allocator)
	// One that cannot be read is just being written.
	pending := read ? hold_live_parse(project, string(text), context.temp_allocator).pending : s.files.kind(path) == .File
	// Without the button nobody writes it any more.
	return pending && hold_button(s, project) != .Missing
}

// Asks the editor for a character: it writes its motion and shows it. The
// request comes back in its list when that is done. With send it shows the clip
// of send_clip instead.
hold_ask :: proc(s: Services, folder: string, allocator := context.allocator, send := false) -> (request: string, ok: bool) {
	return hold_ask_write(s, filepath.dir(folder), filepath.base(folder), send ? " send" : "", allocator)
}

// Asks the editor to open a movie of the project, by its id. The request comes
// back when it is open.
hold_ask_movie :: proc(s: Services, project, id: string, allocator := context.allocator) -> (request: string, ok: bool) {
	return hold_ask_write(s, hold_folder(project, context.temp_allocator), id, " movie", allocator)
}

// Asks the editor to add a character of the scene (Hold_Live_Character.object)
// to the movie that is open.
hold_ask_add :: proc(s: Services, project, object: string, allocator := context.allocator) -> (request: string, ok: bool) {
	return hold_ask_write(s, hold_folder(project, context.temp_allocator), object, " add", allocator)
}

// Asks the editor to put what it shows for a character into the movie.
hold_ask_apply :: proc(s: Services, folder: string, allocator := context.allocator) -> (request: string, ok: bool) {
	return hold_ask_write(s, filepath.dir(folder), filepath.base(folder), " apply", allocator)
}

@(private = "file")
hold_ask_write :: proc(s: Services, folder, what, kind: string, allocator := context.allocator) -> (request: string, ok: bool) {
	path := join({folder, "ask.txt"}, context.temp_allocator)
	next := strings.concatenate({path, ".toolgun"}, context.temp_allocator)
	request = fmt.aprintf("%s %d%s", what, time.to_unix_nanoseconds(time.now()), kind, allocator = allocator)
	return request, s.files.write_file(next, transmute([]byte)request) && s.files.rename(next, path)
}

// It was not answered, and is not to be later. One asked since stays.
hold_ask_back :: proc(s: Services, project, request: string) {
	path := join({hold_folder(project, context.temp_allocator), "ask.txt"}, context.temp_allocator)
	if data, ok := s.files.read_file(path, context.temp_allocator); ok && string(data) == request {
		s.files.remove_all(path)
	}
}

// The folder of the character shown last, there or here; "" for none.
hold_shown :: proc(s: Services, project: string, allocator := context.allocator) -> string {
	folder := hold_folder(project, context.temp_allocator)
	data, ok := s.files.read_file(join({folder, "open.txt"}, context.temp_allocator), context.temp_allocator)
	name := strings.trim_space(string(data))
	if !ok || name == "" || strings.contains_any(name, "/\\:") || name == ".." {
		return ""
	}
	path := join({folder, name}, allocator)
	return s.files.kind(join({path, "motion.json"}, context.temp_allocator)) == .File ? path : ""
}

// When that was, in Unix seconds; 0 for never.
hold_shown_at :: proc(s: Services, project: string) -> i64 {
	at, _ := s.files.modified(join({hold_folder(project, context.temp_allocator), "open.txt"}, context.temp_allocator))
	return at
}

hold_show :: proc(s: Services, folder: string) {
	_ = s.files.write_file(join({filepath.dir(folder), "open.txt"}, context.temp_allocator), transmute([]byte)filepath.base(folder))
}

// Raises the revision and writes hold.json whole: beside it first, so that
// Movie Maker never reads half of it.
hold_document_save :: proc(s: Services, session: ^Hold_Session) -> (error: string) {
	session.revision += 1
	path := join({session.folder, "hold.json"}, context.temp_allocator)
	next := strings.concatenate({path, ".toolgun"}, context.temp_allocator)
	if s.files.write_file(next, transmute([]byte)hold_document_text(session, context.temp_allocator)) {
		// On Windows it cannot be replaced in the moment Movie Maker reads it.
		for _ in 0 ..< 20 {
			if s.files.rename(next, path) {
				return ""
			}
			time.sleep(5 * time.Millisecond)
		}
	}
	return fmt.aprintf("Cannot write %s.", path)
}

@(private = "file")
HOLD_WORN_COLORS := [5][4]f32{{.42, .44, .47, 1}, {.10, .16, .28, 1}, {.07, .09, .16, 1}, {.30, .28, .25, 1}, {.22, .09, .08, 1}}

// s&box's characters have their pictures compiled only.
@(private = "file")
body_color :: proc(material: string) -> (color: [4]f32, ok: bool) {
	name := strings.to_lower(filepath.base(material), context.temp_allocator)
	for known in ([?]struct {word: string, color: [4]f32}{{"eye", {.75, .75, .75, 1}}, {"mouth", {.25, .07, .06, 1}}, {"body", {.36, .21, .14, 1}}, {"head", {.36, .21, .14, 1}}, {"skin", {.36, .21, .14, 1}}}) {
		if strings.contains(name, known.word) {
			return known.color, true
		}
	}
	return
}

// The body without what the clothes hide. One without pictures is drawn as it
// compiled, with the head it has; else the parts hidden there are left out.
@(private = "file")
hold_body_shown :: proc(s: Services, path: string, groups: u64, source: ^Retarget_Source, allocator: runtime.Allocator) {
	compiled, found, compiled_error := arm_compiled_model(s, path, allocator)
	if !found || compiled_error != "" {
		return
	}
	if len(source.textures) == 0 {
		compiled.default_groups = groups
		if body, error := arm_compiled_reading(compiled, allocator); error == "" && len(body.meshes) > 0 {
			source^ = body
		}
		return
	}
	parts, error := resource.read_meshes(compiled, context.temp_allocator)
	if error != "" {
		return
	}
	kept := 0
	for m in source.meshes {
		hidden := false
		for p in parts {
			hidden |= p.levels & 1 != 0 && p.groups & groups == 0 && (m.name == p.name || strings.has_suffix(m.name, strings.concatenate({"_", p.name}, context.temp_allocator)))
		}
		if !hidden {
			source.meshes[kept] = m
			kept += 1
		}
	}
	source.meshes = source.meshes[:kept]
}

// Where the models of a character's folder are: its project, that one's
// libraries and s&box itself.
@(private)
hold_model_roots :: proc(s: Services, folder, engine: string) -> []string {
	roots := make([dynamic]string, context.temp_allocator)
	// PROJECT/.toolgun/hold/CHARACTER
	project := filepath.dir(filepath.dir(filepath.dir(folder)))
	append(&roots, join({project, "Assets"}, context.temp_allocator))
	if libraries, ok := s.files.list_directory(join({project, "Libraries"}, context.temp_allocator), context.temp_allocator); ok {
		for e in libraries {
			append(&roots, join({project, "Libraries", e.name, "Assets"}, context.temp_allocator))
		}
	}
	if engine != "" {
		addon_roots(s, engine, &roots)
	}
	return roots[:]
}

// s&box's own people come without a picture that is read here.
@(private = "file")
hold_skin_color :: proc(source: ^Retarget_Source) {
	if len(source.textures) > 0 {
		return
	}
	for &m in source.materials {
		m.base_color = body_color(m.name) or_else m.base_color
	}
}

// The meshes of the character and what it wears, those that can be read here.
hold_models_read :: proc(s: Services, session: ^Hold_Session, engine: string, progress: ^Progress = nil, allocator := context.allocator) -> []Retarget_Source {
	roots := hold_model_roots(s, session.folder, engine)
	out := make([dynamic]Retarget_Source, allocator)
	for name, i in session.models {
		if progress_cancelled(progress) {
			break
		}
		if filepath.is_abs(name) {
			// The animation's own file; one without a mesh has a stand-in.
			if source, error := retarget_open(s, name, allocator, engine); error == "" {
				hold_skin_color(&source)
				append(&out, source)
			}
			continue
		}
		if path := resolve(s, roots, name); path != "" {
			if source, error := retarget_open(s, path, allocator, engine); error == "" && len(source.meshes) > 0 {
				if i == 0 && session.groups != 0 {
					hold_body_shown(s, path, session.groups, &source, allocator)
				}
				hold_skin_color(&source)
				append(&out, source)
			}
			continue
		}
		// s&box's own clothes come compiled only, without a picture that is
		// read here: each has a colour of its own.
		compiled := resolve(s, roots, strings.concatenate({name, "_c"}, context.temp_allocator))
		if compiled == "" {
			continue
		}
		if source, error := arm_model_reading(s, strings.trim_suffix(compiled, "_c"), engine, allocator); error == "" && len(source.meshes) > 0 {
			for &m in source.materials {
				if m.texture < 0 {
					m.base_color = body_color(m.name) or_else HOLD_WORN_COLORS[len(out) % len(HOLD_WORN_COLORS)]
				}
			}
			append(&out, source)
		}
	}
	return out[:]
}
