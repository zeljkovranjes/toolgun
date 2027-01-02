package usecases

import "core:fmt"
import "core:hash/xxhash"
import "core:path/filepath"
import "core:strings"
import "core:sync"
import "core:thread"
import "core:time"

import "../domain"
import ac "../domain/assetcheck"
import "../formats/model"
import "../formats/resource"
import "../formats/texture"

// ---- the check ----------------------------------------------------------------------------

// The compiled file beside a model, or empty when there is none. s&box
// writes its name in lowercase whatever the model's own case, which is
// another file where names are case sensitive.
@(private)
publish_compiled_beside :: proc(s: Services, model_path: string) -> string {
	exact := strings.concatenate({model_path, "_c"}, context.temp_allocator)
	if s.files.kind(exact) == .File {
		return exact
	}
	// The name starts after the last separator of either kind.
	cut := max(strings.last_index_byte(exact, '/'), strings.last_index_byte(exact, '\\')) + 1
	lower := strings.concatenate({exact[:cut], strings.to_lower(exact[cut:], context.temp_allocator)}, context.temp_allocator)
	if s.files.kind(lower) == .File {
		return lower
	}
	return ""
}

@(private)
publish_check_model :: proc(s: Services, model_path, engine_path: string, allocator := context.allocator) -> (check: Publish_Model_Check, error: string) {
	context.allocator = allocator
	if !strings.equal_fold(filepath.ext(model_path), ".vmdl") {
		return check, fmt.aprintf("%s is not a model: choose a .vmdl", filepath.base(model_path))
	}
	check.model = forward(s.files.absolute_path(model_path, context.allocator))
	if s.files.kind(check.model) != .File {
		return check, fmt.aprintf("%s does not exist", check.model)
	}
	problems := make([dynamic]string)
	notes := make([dynamic]string)
	name := strings.trim_suffix(filepath.base(check.model), filepath.ext(check.model))
	relative := ""
	if sbproj, _, found := find_project(s, filepath.dir(check.model), context.temp_allocator); !found {
		append(&problems, "The model is not in an s&box project.")
	} else if assets := child_folder(s, forward(filepath.dir(sbproj)), "Assets"); assets == "" || !strings.has_prefix(check.model, strings.concatenate({assets, "/"}, context.temp_allocator)) {
		append(&problems, "The model is not in its project's Assets folder.")
	} else {
		check.assets_root = strings.clone(assets)
		relative = check.model[len(assets) + 1:]
	}
	check.title = domain.publish_title_for(name)
	check.ident = domain.publish_ident_for(name, relative != "" ? relative : filepath.base(check.model))
	// What the editor set up for the asset before wins over the name.
	if text, ok := s.files.read_file(strings.concatenate({check.model, ".meta"}, context.temp_allocator), context.temp_allocator); ok {
		if settings, found := domain.publish_asset_settings(string(text), context.temp_allocator); found {
			if settings.title != "" && domain.publish_title_problem(settings.title) == "" {
				check.title = strings.clone(settings.title)
			}
			if domain.publish_ident_problem(settings.ident) == "" {
				check.ident = strings.clone(settings.ident)
			}
		}
	}
	if engine_path == "" {
		append(&problems, "No s&box install was found: it compiles the model and holds the Steam library.")
	}
	if publish_compiled_beside(s, check.model) == "" {
		append(&notes, "The model is not compiled yet: publishing compiles it first.")
	}
	if text, ok := s.files.read_file(check.model, context.temp_allocator); ok {
		if bodies, read_error := model_bodies(s, content_roots(s, check.model, engine_path), string(text), context.temp_allocator); read_error == "" {
			// Sway's bodies are neither.
			own := bodies.shapes - bodies.swayed_shapes
			check.has_ragdoll = own > 0 && bodies.joints > bodies.swayed_joints
			check.has_collision = own > 0
		} else {
			append(&problems, fmt.aprintf("The model could not be read: %s", read_error))
		}
	}
	// A prop's physics is its collision, a character's its ragdoll.
	skinned := false
	if !check.has_collision {
		if session, open_error := lod_open(s, check.model, engine_path, false, context.temp_allocator); open_error == "" {
			skinned = session.skinned
			check.can_add_collision = !session.skinned && lod_collision_problem(session) == ""
		}
	}
	if !check.has_ragdoll && (check.has_collision || skinned || !check.can_add_collision) {
		if session, open_error := ragdoll_open(s, check.model, engine_path, .Human, false, context.temp_allocator); open_error == "" {
			check.can_add_ragdoll = session.preset != ""
		}
	}
	switch {
	case check.has_ragdoll:
	case check.can_add_ragdoll:
		append(&notes, "The model has no ragdoll; toolgun's Ragdoll tool can fit one.")
	case check.has_collision:
	case check.can_add_collision:
		append(&notes, "The model has no collision; toolgun can fit some to its mesh.")
	case:
		append(&notes, "The model has neither a ragdoll nor collision.")
	}
	check.problems = problems[:]
	check.notes = notes[:]
	return check, ""
}

// Convex hulls fitted to the model's render mesh (the LOD tool's collision,
// without levels), written over the model's own collision list.
@(private)
publish_fit_collision :: proc(s: Services, model_path, engine_path: string, allocator := context.allocator) -> (note: string, error: string) {
	context.allocator = allocator
	session, open_error := lod_open(s, model_path, engine_path, false, context.temp_allocator)
	if open_error != "" {
		return "", open_error
	}
	if session.skinned {
		return "", strings.clone("The model has a skeleton: its physics is a ragdoll, not collision.")
	}
	result := lod_build(session, {no_lods = true, collision = domain.COLLISION_DEFAULTS}, context.temp_allocator)
	if len(result.shapes) == 0 {
		return "", strings.clone("No collision could be fitted to the model's mesh.")
	}
	written, write_error := lod_write(s, session, result, {}, engine_path, context.temp_allocator)
	if write_error != "" {
		return "", strings.clone(write_error)
	}
	return fmt.aprintf("Added collision: %d %s fitted to the mesh%s.", len(result.shapes), len(result.shapes) == 1 ? "shape" : "shapes", written.replaced_shapes > 0 ? ", replacing the old" : ""), ""
}

// A ragdoll fitted as the Ragdoll tool does by default, the model backed up.
@(private)
publish_fit_ragdoll :: proc(s: Services, model_path, engine_path: string, allocator := context.allocator) -> (note: string, error: string) {
	context.allocator = allocator
	session, open_error := ragdoll_open(s, model_path, engine_path, .Human, false, context.temp_allocator)
	if open_error != "" {
		return "", open_error
	}
	fitted, _, fit_error := ragdoll_fit(session, {own_hitboxes = len(session.own_hitboxes) > 0}, allocator = context.temp_allocator)
	if fit_error != "" {
		return "", fit_error
	}
	if _, write_error := ragdoll_write(s, session, fitted, {}, engine_path, context.temp_allocator); write_error != "" {
		return "", strings.clone(write_error)
	}
	return fmt.aprintf("Added a ragdoll: %d bodies and %d joints.", len(fitted.bodies), len(fitted.joints)), ""
}

// ---- the plan -----------------------------------------------------------------------------

// The thumbnail's longest side: sbox.game shows none larger.
@(private = "file")
THUMBNAIL_SIZE :: 512

@(private = "file")
Plan_Walk :: struct {
	s:       Services,
	roots:   []ac.Root,
	folders: []string,
	project: string,
	files:   [dynamic]Publish_File,
	seen:    map[string]bool,
	// Sources out of date in the project, to compile.
	stale:   [dynamic]string,
	missing: [dynamic]string,
	problem: string,
}

@(private)
publish_plan_model :: proc(s: Services, request: Publish_Model_Request, engine_path: string, progress: ^Progress, allocator := context.allocator) -> (plan: Publish_Plan, error: string) {
	context.allocator = allocator
	check, check_error := publish_check_model(s, request.model, engine_path, context.temp_allocator)
	if check_error != "" {
		return plan, strings.clone(check_error)
	}
	if len(check.problems) > 0 {
		return plan, strings.clone(check.problems[0])
	}
	if problem := domain.publish_ident_problem(request.ident); problem != "" {
		return plan, strings.clone(problem)
	}
	if request.org == "" {
		return plan, strings.clone("Choose a team to publish under.")
	}
	engine := publish_engine(s, engine_path, context.temp_allocator)
	if engine.api <= 0 {
		return plan, fmt.aprintf("The engine's API version could not be read from %s.", join({engine_path, PUBLISH_ENGINE_ASSEMBLY}, context.temp_allocator))
	}
	plan.engine_api = engine.api
	sbproj, _, _ := find_project(s, filepath.dir(check.model), context.temp_allocator)
	project, project_error, loaded := load_project(s, sbproj, context.temp_allocator)
	if !loaded {
		return plan, strings.clone(project_error)
	}
	settings := domain.project_settings(project, context.temp_allocator)
	roots := asset_check_roots(s, project, settings, engine_path)
	folders := make([]string, len(roots), context.temp_allocator)
	for r, i in roots {
		folders[i] = r.folder
	}
	relative := check.model[len(check.assets_root) + 1:]
	notes := make([dynamic]string)

	// Compiles what is out of date, then walks again: what a model references
	// can change when it compiles.
	walk: Plan_Walk
	// Each compile may reveal another layer of dependencies, for example
	// model -> graph -> clip -> skeleton. Stop only on lack of progress.
	compiled := make(map[string]bool, context.temp_allocator)
	for {
		walk = Plan_Walk {
			s       = s,
			roots   = roots[:],
			folders = folders,
			project = project.directory,
			files   = make([dynamic]Publish_File),
			seen    = make(map[string]bool, 64, context.temp_allocator),
			stale   = make([dynamic]string, context.temp_allocator),
			missing = make([dynamic]string, context.temp_allocator),
		}
		plan_add(&walk, relative)
		if len(walk.stale) == 0 {
			break
		}
		for file in walk.stale {
			if compiled[file] {
				return plan, fmt.aprintf("%s is still out of date after compiling.", file)
			}
			compiled[file] = true
		}
		if progress_cancelled(progress) {
			return plan, strings.clone("Cancelled.")
		}
		_, outcomes, compile_error := asset_compile(s, engine_path, project.directory, settings, roots[:], walk.stale[:], 0, progress)
		if compile_error != "" {
			return plan, fmt.aprintf("Could not compile: %s", compile_error)
		}
		for o in outcomes {
			if !o.result.ok {
				return plan, fmt.aprintf("%s did not compile: %s", filepath.base(o.file), o.result.message)
			}
			// A startup warning may recur for every asset in the package.
			if note := o.result.message; note != "" && (len(notes) == 0 || notes[len(notes)-1] != note) {
				append(&notes, note)
			}
			plan.compiled += 1
		}
	}
	if walk.problem != "" {
		return plan, walk.problem
	}
	for m in walk.missing {
		append(&notes, fmt.aprintf("%s is referenced but not found; it is left out.", m))
	}

	// The package's thumbnail: the one chosen, else the editor's picture of
	// the model, as FromAsset takes it.
	full := strings.to_lower(strings.concatenate({request.org, ".", request.ident}, context.temp_allocator))
	thumb_name := strings.concatenate({full, "/thumb.png"})
	cached := editor_thumbnail(s, project.directory, relative, check.model)
	switch {
	case request.thumbnail != "":
		png, thumb_error := publish_thumbnail(s, request.thumbnail)
		if thumb_error != "" {
			return plan, thumb_error
		}
		append(&walk.files, Publish_File{name = thumb_name, data = png})
	case cached != "":
		append(&walk.files, Publish_File{name = thumb_name, path = cached})
	case:
		append(&notes, PUBLISH_NO_PICTURE)
	}

	for &f in walk.files {
		if progress_cancelled(progress) {
			return plan, strings.clone("Cancelled.")
		}
		crc: u64
		if f.data != nil {
			f.size = i64(len(f.data))
			crc = domain.publish_crc64(f.data)
		} else {
			ok: bool
			if crc, f.size, ok = publish_hash_file(s, f.path); !ok {
				return plan, fmt.aprintf("%s could not be read.", f.path)
			}
		}
		if f.size >= 1 << 31 {
			return plan, fmt.aprintf("%s is 2 GB or more, which sbox.game does not take.", f.path)
		}
		f.hash = domain.publish_crc64_text(crc)
		plan.bytes += f.size
	}
	plan.files = walk.files[:]

	// The revision's meta, from the compiled model and the asset's settings.
	meta := domain.Publish_Model_Meta{primary_asset = strings.clone(relative), license = strings.clone(request.license)}
	if data, ok := s.files.read_file(publish_compiled_beside(s, check.model), context.temp_allocator); ok {
		if !domain.publish_model_facts(data, &meta) {
			append(&notes, "The compiled model could not be read for its size and parts.")
		}
	}
	switch settings.type {
	case "game":
		meta.has_parent = true
		own := domain.full_ident(settings, context.temp_allocator)
		if !strings.has_prefix(own, "local.") && own != full {
			meta.parent_package = strings.clone(own)
		}
	case "addon", "mount":
		meta.has_parent = true
		meta.parent_package = strings.clone(settings.parent_package)
	}
	plan.meta = meta
	if text, ok := s.files.read_file(strings.concatenate({check.model, ".meta"}, context.temp_allocator), context.temp_allocator); ok {
		if asset, found := domain.publish_asset_settings(string(text)); found {
			plan.schema = asset.schema
			plan.package_references = asset.package_references
			plan.editor_references = asset.editor_references
			if plan.meta.license == "" {
				plan.meta.license = asset.license
			}
		}
	}
	plan.notes = notes[:]
	return plan, ""
}

// Adds an asset (an s&box path) and what it references, as the engine's
// publisher collects them: the compiled file, or the source of a resource
// that is not compiled; core shaders never.
@(private = "file")
plan_add :: proc(w: ^Plan_Walk, reference: string) {
	path := forward(reference)
	if strings.has_prefix(path, "/") || strings.contains(path, ":") || strings.contains(path, "../") || path == ".." || strings.has_suffix(path, "/..") {
		w.problem = fmt.aprintf("Cannot publish a reference outside the asset roots: %s", path)
		return
	}
	key := strings.to_lower(path, context.temp_allocator)
	if w.seen[key] {
		return
	}
	w.seen[key] = true
	s := w.s
	source := resolve(s, w.folders, path)
	compiled := resolve(s, w.folders, strings.concatenate({path, "_c"}, context.temp_allocator))
	for file in ([]string{source, compiled}) {
		if file != "" && strings.contains(strings.to_lower(forward(file), context.temp_allocator), "/core/shaders/") {
			return
		}
	}
	ext := strings.to_lower(strings.trim_prefix(filepath.ext(path), "."), context.temp_allocator)
	info, known := ac.extension_info(ext)
	compiles := known && info.compiles
	data: []byte
	if compiled != "" {
		data, _ = s.files.read_file(compiled, context.temp_allocator)
	}
	// The project's own assets compile when out of date; the install's
	// ship compiled.
	if source != "" && compiles && info.type != .Audio && plan_owned(w, source) && plan_stale(w, source, compiled, data, ext) {
		append(&w.stale, source)
		// Don't follow obsolete references from the version being replaced.
		return
	}
	required := info.type == .Model || info.type == .Animgraph || info.type == .Animation || info.type == .Skeleton || info.type == .Material || info.type == .Texture || info.type == .Shader
	switch {
	case compiled != "":
		append(&w.files, Publish_File{name = strings.to_lower(strings.concatenate({path, "_c"}, context.temp_allocator)), path = compiled})
		if ext == "shader" {
			if archive, problem := ac.slang_archive(data); archive {
				if problem != "" {
					w.problem = fmt.aprintf("Cannot publish %s: %s", path, problem)
				}
				return
			}
		}
		r, read_error := resource.read(data, context.temp_allocator)
		if required && len(r.blocks) == 0 {
			w.problem = fmt.aprintf("Cannot read dependencies of %s: %s", path, read_error)
			return
		}
		for ref in r.references {
			plan_add(w, ref)
		}
		// A model's picture goes with it (TryAddThumbnail).
		if ext == "vmdl" {
			if thumb := editor_thumbnail(s, w.project, path, compiled); thumb != "" {
				append(&w.files, Publish_File{name = strings.to_lower(strings.concatenate({path, "_c.t.png"}, context.temp_allocator)), path = thumb})
			}
		}
	case source != "" && !compiles:
		append(&w.files, Publish_File{name = strings.to_lower(path), path = source})
	case required:
		w.problem = fmt.aprintf("Cannot publish: required resource %s is missing or not compiled.", path)
	case source == "":
		append(&w.missing, strings.clone(path))
	}
}

// Whether a file is in the project's own roots (its Assets or a library's).
@(private = "file")
plan_owned :: proc(w: ^Plan_Walk, file: string) -> bool {
	f := forward(file)
	for r in w.roots {
		if (r.kind == .Project || r.kind == .Library) && strings.has_prefix(f, strings.concatenate({r.folder, "/"}, context.temp_allocator)) {
			return true
		}
	}
	return false
}

// Whether a source needs compiling, as the asset check tells: no compiled
// file, or one of the project's files it was made from (its RED2 inputs,
// the source among them) is newer than the compiled file and no longer has
// the CRC recorded for it. A copied project keeps its compiled files current
// though the copy's times differ; the install's own files (shaders) ship
// with the install and never make a project asset stale.
@(private = "file")
plan_stale :: proc(w: ^Plan_Walk, source, compiled: string, data: []byte, ext: string) -> bool {
	if compiled == "" {
		return true
	}
	s := w.s
	compiled_time, ok := s.files.modified(compiled)
	if !ok {
		return true
	}
	changed :: proc(s: Services, file: string, crc: u32, compiled_time: i64) -> bool {
		t, found := s.files.modified(file)
		if !found || t <= compiled_time {
			return false
		}
		if crc == 0 {
			return true
		}
		bytes, read := s.files.read_file(file, context.temp_allocator)
		return !read || u32(xxhash.XXH3_64_with_seed(bytes, 0)) != crc
	}
	facts: ac.File_Facts
	ac.read_compiled(data, ext, &facts, context.temp_allocator)
	source_listed := false
	for input in facts.inputs {
		file := resolve(s, w.folders, input.path)
		if file == "" || !plan_owned(w, file) {
			continue
		}
		if s.files.same(file, source) {
			source_listed = true
		}
		if changed(s, file, input.crc, compiled_time) {
			return true
		}
	}
	return !source_listed && changed(s, source, 0, compiled_time)
}

// The editor's picture of an asset (AssetThumbnail.GetThumbnailFile):
// <project>/.sbox/thumbnails/<asset path>.png, in .cloud there for an asset
// from .sbox/cloud, "" when it has drawn none. The editor writes the path in
// lowercase whatever the asset's own case. file is where the asset is.
@(private)
editor_thumbnail :: proc(s: Services, project_dir, asset_path, file: string) -> string {
	folder := join({project_dir, ".sbox", "thumbnails"}, context.temp_allocator)
	if strings.contains(forward(file), "/.sbox/cloud/") {
		folder = join({folder, ".cloud"}, context.temp_allocator)
	}
	return resolve(s, {folder}, strings.concatenate({asset_path, ".png"}, context.temp_allocator))
}

// A chosen image as the package's thumbnail: its middle cut square, at most
// 512 pixels, as a PNG (ProjectPublisher.SetThumbnail).
@(private)
publish_thumbnail :: proc(s: Services, path: string) -> (png: []byte, error: string) {
	data, ok := s.files.read_file(path, context.temp_allocator)
	if !ok {
		return nil, fmt.aprintf("%s could not be read.", path)
	}
	image, decoded := texture.decode(data, filepath.base(path), THUMBNAIL_SIZE * 2, context.temp_allocator)
	if !decoded {
		return nil, fmt.aprintf("%s is not an image toolgun can read: choose a PNG or JPEG.", path)
	}
	side := min(image.width, image.height)
	x0, y0 := (image.width - side) / 2, (image.height - side) / 2
	step := 1
	for side / step > THUMBNAIL_SIZE {
		step *= 2
	}
	out := side / step
	square := model.Image{name = image.name, width = out, height = out, pixels = make([]u8, out * out * 4, context.temp_allocator)}
	for y in 0 ..< out {
		for x in 0 ..< out {
			sum: [4]u32
			for dy in 0 ..< step {
				for dx in 0 ..< step {
					at := ((y0 + y * step + dy) * image.width + x0 + x * step + dx) * 4
					for c in 0 ..< 4 {
						sum[c] += u32(image.pixels[at + c])
					}
				}
			}
			for c in 0 ..< 4 {
				square.pixels[(y * out + x) * 4 + c] = u8(sum[c] / u32(step * step))
			}
		}
	}
	return texture.encode_png(square), ""
}

// A file's CRC64 and size, read in pieces.
@(private)
publish_hash_file :: proc(s: Services, path: string) -> (crc: u64, size: i64, ok: bool) {
	PIECE :: 8 * 1024 * 1024
	offset: i64
	for {
		data, total, read := s.files.read_from(path, offset, PIECE, context.temp_allocator)
		if !read {
			return 0, 0, false
		}
		crc = domain.publish_crc64(data, crc)
		offset += i64(len(data))
		if len(data) == 0 || offset >= total {
			return crc, total, true
		}
	}
}

// ---- the preview --------------------------------------------------------------------------

@(private)
publish_preview_model :: proc(s: Services, account: ^Publish_Account, plan: ^Publish_Plan, request: Publish_Model_Request, allocator := context.allocator) -> (preview: Publish_Preview, error: string) {
	context.allocator = allocator
	problems := make([dynamic]string)
	notes := make([dynamic]string)
	if account != nil && account.state == .Connected {
		if problem := publish_team_problem(account, request.org); problem != "" {
			append(&problems, strings.clone(problem))
		}
	}
	for problem in ([]string{domain.publish_ident_problem(request.ident), domain.publish_title_problem(request.title)}) {
		if problem != "" {
			append(&problems, strings.clone(problem))
		}
	}
	lookup_error: string
	preview.lookup, lookup_error = publish_lookup(s, request.org, request.ident, account)
	if lookup_error != "" {
		return preview, lookup_error
	}
	pkg := preview.lookup
	switch {
	case !pkg.exists:
		append(&notes, fmt.aprintf("sbox.game has no package %s.%s yet: the first version makes it.", request.org, request.ident))
	case pkg.type != "model":
		append(&problems, fmt.aprintf("%s.%s on sbox.game is a %s, not a model.", request.org, request.ident, pkg.type))
	case pkg.archived:
		append(&problems, fmt.aprintf("%s.%s is archived on sbox.game.", request.org, request.ident))
	}
	live := make(map[string]string, 64, context.temp_allocator)
	publish_rename_thumbnail(plan, request)
	if pkg.exists {
		files, has_live, live_error := publish_live_files(s, account, request.org, request.ident, context.temp_allocator)
		if live_error != "" {
			append(&notes, live_error)
		}
		preview.live = has_live
		for f in files {
			live[f.path] = f.crc
		}
		publish_keep_picture(plan, request, files)
	}
	large := false
	for &f in plan.files {
		if crc, found := live[f.name]; found && crc == f.hash {
			f.state = .Already_There
			preview.same += 1
		} else {
			f.state = .Waiting
			preview.upload += 1
			preview.upload_bytes += f.size
			large ||= f.size > domain.PUBLISH_INLINE_LIMIT
		}
	}
	if large {
		if _, _, storage_error := publish_storage_url(s, account.session.engine_path, context.temp_allocator); storage_error != "" {
			append(&problems, strings.clone(storage_error))
		}
	}
	preview.problems = problems[:]
	preview.notes = notes[:]
	return preview, ""
}

@(private)
PUBLISH_NO_PICTURE :: "There is no picture of the model to use as its thumbnail: choose one, or open the model in the editor once so it draws one."
@(private)
PUBLISH_KEPT_PICTURE :: "No new picture: the package keeps the one it has."

// A version without a picture would drop the package's: when the plan has
// none and the live version has one, that one goes into the new manifest as
// it is (sbox.game has it, nothing is sent), and the plan says so instead of
// saying there is none.
@(private = "file")
publish_keep_picture :: proc(plan: ^Publish_Plan, request: Publish_Model_Request, live: []domain.Publish_Live_File) {
	name := strings.to_lower(strings.concatenate({request.org, ".", request.ident, "/thumb.png"}, context.temp_allocator))
	for f in plan.files {
		if f.name == name {
			return
		}
	}
	for l in live {
		if l.path != name {
			continue
		}
		files := make([]Publish_File, len(plan.files) + 1)
		copy(files, plan.files)
		files[len(plan.files)] = {name = strings.clone(name), size = l.size, hash = strings.clone(l.crc), state = .Already_There, kept = true}
		plan.files = files
		notes := make([dynamic]string, 0, len(plan.notes))
		for n in plan.notes {
			if n != PUBLISH_NO_PICTURE {
				append(&notes, n)
			}
		}
		append(&notes, PUBLISH_KEPT_PICTURE)
		plan.notes = notes[:]
		return
	}
}

// The package's thumbnail is named for org.ident, which can change after
// the plan was made.
@(private = "file")
publish_rename_thumbnail :: proc(plan: ^Publish_Plan, request: Publish_Model_Request) {
	name := strings.to_lower(strings.concatenate({request.org, ".", request.ident, "/thumb.png"}, context.temp_allocator))
	for &f in plan.files {
		if slash := strings.index_byte(f.name, '/'); slash > 0 && f.name[slash:] == "/thumb.png" && strings.contains(f.name[:slash], ".") && f.name != name {
			f.name = strings.clone(name)
		}
	}
}

// ---- the publish --------------------------------------------------------------------------

@(private)
publish_send_model :: proc(s: Services, account: ^Publish_Account, plan: ^Publish_Plan, request: Publish_Model_Request, progress: ^Progress, allocator := context.allocator) -> (result: Publish_Result, error: string) {
	context.allocator = allocator
	start := time.tick_now()
	if account == nil || account.state != .Connected {
		return result, strings.clone("Not connected to sbox.game.")
	}
	if problem := publish_team_problem(account, request.org); problem != "" {
		return result, strings.clone(problem)
	}
	for problem in ([]string{domain.publish_ident_problem(request.ident), domain.publish_title_problem(request.title)}) {
		if problem != "" {
			return result, strings.clone(problem)
		}
	}
	if request.license != "" && !domain.publish_license_known(request.license) {
		return result, fmt.aprintf("%s is not a licence sbox.game knows: CC0, CC_BY, CC_BYSA or CC_BYNCND.", request.license)
	}
	if len(plan.files) == 0 {
		return result, strings.clone("There is nothing to publish.")
	}
	if plan.engine_api <= 0 {
		return result, strings.clone("The plan does not say which engine it is for: make it again.")
	}
	full := strings.concatenate({request.org, ".", request.ident}, context.temp_allocator)
	result.url = domain.publish_package_url(request.org, request.ident)
	result.edit_url = domain.publish_edit_url(request.org, request.ident)
	notes := make([dynamic]string)

	pkg, lookup_error := publish_lookup(s, request.org, request.ident, account, context.temp_allocator)
	if lookup_error == "" {
		switch {
		case pkg.exists && pkg.type != "model":
			return result, fmt.aprintf("%s on sbox.game is a %s, not a model.", full, pkg.type)
		case pkg.exists && pkg.archived:
			return result, fmt.aprintf("%s is archived on sbox.game.", full)
		}
		result.created = !pkg.exists
	}
	if request.told != .Nothing {
		switch {
		case lookup_error != "":
			return result, fmt.aprintf("Nothing was sent: %s", lookup_error)
		case request.told == .Makes_New && pkg.exists:
			return result, fmt.aprintf("Nothing was sent: %s is taken by now. Look at it again.", full)
		case request.told == .Updates && !pkg.exists:
			return result, fmt.aprintf("Nothing was sent: there is no %s to update any more. Look at it again.", full)
		}
	}
	publish_rename_thumbnail(plan, request)
	if lookup_error == "" && pkg.exists {
		live, _, live_error := publish_live_files(s, account, request.org, request.ident, context.temp_allocator)
		if live_error != "" {
			return result, fmt.aprintf("The live version's files could not be read to keep its picture: %s", live_error)
		}
		publish_keep_picture(plan, request, live)
	}
	meta := plan.meta
	meta.license = request.license != "" ? request.license : plan.meta.license
	files := make([]domain.Publish_Manifest_File, len(plan.files), context.temp_allocator)
	for f, i in plan.files {
		files[i] = {f.name, f.size, f.hash}
	}
	manifest := domain.Publish_Manifest {
		title              = request.title,
		org                = request.org,
		ident              = request.ident,
		schema             = plan.schema,
		package_references = plan.package_references,
		editor_references  = plan.editor_references,
		files              = files,
		engine_api         = plan.engine_api,
		meta               = domain.publish_model_meta(meta, context.temp_allocator),
	}

	// Ask what sbox.game lacks.
	prepared, prepare_error := publish_post_manifest(s, account, manifest, progress)
	if prepare_error != "" {
		return result, prepare_error
	}
	switch prepared.status {
	case "OK":
		for &f in plan.files {
			f.state = .Already_There
		}
	case "upload":
		wanted := make(map[string]bool, len(prepared.files), context.temp_allocator)
		for name in prepared.files {
			wanted[strings.to_lower(name, context.temp_allocator)] = true
		}
		for &f in plan.files {
			f.state = wanted[f.name] ? .Waiting : .Already_There
			if f.kept && f.state == .Waiting {
				return result, strings.clone("sbox.game no longer has the package's current picture: choose a thumbnail to publish with.")
			}
		}
	case:
		return result, fmt.aprintf("sbox.game answered the files with '%s', which toolgun does not know.", prepared.status)
	}
	for f in plan.files {
		if f.state == .Already_There {
			result.skipped += 1
		}
	}

	// Send it.
	if upload_error := publish_upload(s, account, plan, full, progress, &result); upload_error != "" {
		return result, upload_error
	}

	// Make it the new version, waiting while sbox.game compiles.
	manifest.publish = true
	// An empty note would read "Untitled Version" in the package's history.
	manifest.change = request.note
	if strings.trim_space(manifest.change) == "" {
		manifest.change = result.created ? "First version" : "Update"
	}
	for tries := 0; ; tries += 1 {
		published, publish_error := publish_post_manifest(s, account, manifest, progress)
		if publish_error != "" {
			return result, publish_error
		}
		if published.status == "compiling" && tries < 90 {
			if !publish_wait(publish_compile_wait, progress) {
				return result, strings.clone("Cancelled.")
			}
			continue
		}
		if published.status != "OK" {
			if len(published.files) > 0 {
				return result, fmt.aprintf("sbox.game still lacks %d file(s), %s first.", len(published.files), published.files[0])
			}
			return result, fmt.aprintf("sbox.game did not make the version: it answered '%s'.", published.status)
		}
		break
	}

	if request.license != "" {
		path := fmt.tprintf("/package/update/1/%s?key=assetLicense&value=%s", full, request.license)
		reply := publish_send(s, account, "POST", path, nil, true, nil, context.temp_allocator)
		if reply.error != "" || reply.status != 200 {
			why := reply.error
			if why == "" {
				why = fmt.tprintf("it answered %d", reply.status)
			}
			append(&notes, fmt.aprintf("The version is up, but the licence could not be set: %s.", why))
		}
	}
	result.notes = notes[:]
	// Set here: a deferred change to a named result is too late for a return
	// that names its values.
	result.seconds = time.duration_seconds(time.tick_since(start))
	return result, ""
}

// Waits, false when cancelled meanwhile.
@(private = "file")
publish_wait :: proc(wait: time.Duration, progress: ^Progress) -> bool {
	start := time.tick_now()
	for time.tick_since(start) < wait {
		if progress_cancelled(progress) {
			return false
		}
		time.sleep(min(100 * time.Millisecond, wait - time.tick_since(start)))
	}
	return !progress_cancelled(progress)
}

@(private = "file")
publish_post_manifest :: proc(s: Services, account: ^Publish_Account, manifest: domain.Publish_Manifest, progress: ^Progress) -> (result: domain.Publish_Manifest_Result, error: string) {
	body := domain.publish_manifest_body(manifest, context.temp_allocator)
	reply := publish_send(s, account, "POST", "/package/manifest", transmute([]byte)body, true, progress, context.temp_allocator, 600)
	if message := publish_reply_problem(reply, "the version"); message != "" {
		return result, message
	}
	parsed, ok := domain.publish_manifest_reply(reply.body, context.temp_allocator)
	if !ok || parsed.status == "" {
		return result, strings.clone("sbox.game's answer to the version could not be read.")
	}
	return parsed, ""
}

// Why a reply is no success, in a sentence; "" for a 200.
@(private = "file")
publish_reply_problem :: proc(reply: Http_Reply, what: string) -> string {
	switch {
	case reply.cancelled:
		return strings.clone("Cancelled.")
	case reply.error != "":
		return fmt.aprintf("Could not reach sbox.game: %s", reply.error)
	case reply.status == 200:
		return ""
	case reply.status == 401:
		return strings.clone("sbox.game no longer takes the login: connect again.")
	}
	if why, has := domain.publish_error_message(reply.body, context.temp_allocator); has {
		return fmt.aprintf("sbox.game refused %s: %s", what, why)
	}
	return fmt.aprintf("sbox.game answered %d to %s.", reply.status, what)
}

@(private = "file")
Upload_Run :: struct {
	s:        Services,
	account:  ^Publish_Account,
	plan:     ^Publish_Plan,
	full:     string,
	progress: ^Progress,
	prefix:   string,
	query:    string,
	next:     int,
	lock:     sync.Mutex,
	first:    string,
	failed:   int,
	uploaded: int,
	bytes:    i64,
}

// Uploads the files sbox.game wants, at most 8 at once: each up to 2 MB
// inline, a larger one to the upload storage first and then by its name
// there (PackageExtensions.UploadFile).
@(private = "file")
publish_upload :: proc(s: Services, account: ^Publish_Account, plan: ^Publish_Plan, full: string, progress: ^Progress, result: ^Publish_Result) -> (error: string) {
	run := Upload_Run{s = s, account = account, plan = plan, full = full, progress = progress}
	waiting := 0
	large := false
	for f in plan.files {
		if f.state == .Waiting {
			waiting += 1
			large ||= f.size > domain.PUBLISH_INLINE_LIMIT
		}
	}
	if waiting == 0 {
		return ""
	}
	if large {
		storage_error: string
		run.prefix, run.query, storage_error = publish_storage_url(s, account.session.engine_path, context.temp_allocator)
		if storage_error != "" {
			return storage_error
		}
	}
	work :: proc(run: ^Upload_Run) {
		for {
			i := sync.atomic_add(&run.next, 1)
			if i >= len(run.plan.files) {
				return
			}
			f := &run.plan.files[i]
			if f.state != .Waiting {
				continue
			}
			if progress_cancelled(run.progress) {
				return
			}
			f.state = .Uploading
			problem := upload_one(run, f)
			sync.mutex_lock(&run.lock)
			if problem == "" {
				f.state = .Uploaded
				run.uploaded += 1
				run.bytes += f.size
			} else {
				f.state = .Failed
				run.failed += 1
				if run.first == "" {
					run.first = problem
				}
			}
			sync.mutex_unlock(&run.lock)
			if problem == "" && run.progress != nil {
				sync.atomic_add(&run.progress.count, int(f.size))
			}
		}
	}
	count := min(domain.PUBLISH_PARALLEL_UPLOADS, waiting)
	pool := make([]^thread.Thread, count, context.temp_allocator)
	for &t in pool {
		t = thread.create_and_start_with_poly_data(&run, work, context)
	}
	for t in pool {
		thread.join(t)
		thread.destroy(t)
	}
	result.uploaded = run.uploaded
	result.bytes_uploaded = run.bytes
	switch {
	case progress_cancelled(progress):
		return strings.clone("Cancelled.")
	case run.failed > 0:
		return fmt.aprintf("%d file(s) did not upload. %s", run.failed, run.first)
	}
	return ""
}

@(private = "file")
upload_one :: proc(run: ^Upload_Run, f: ^Publish_File) -> (problem: string) {
	s := run.s
	blob := ""
	contents: []byte
	if f.size > domain.PUBLISH_INLINE_LIMIT {
		if f.path == "" {
			return fmt.aprintf("%s is too large to send from memory.", f.name)
		}
		blob = publish_launch_id(context.temp_allocator)
		url := strings.concatenate({run.prefix, blob, run.query}, context.temp_allocator)
		reply := s.http.request({method = "PUT", url = url, headers = {"x-ms-blob-type: BlockBlob"}, body_file = f.path, timeout = 3600, progress = run.progress}, context.temp_allocator)
		switch {
		case reply.cancelled:
			return strings.clone("Cancelled.")
		case reply.error != "":
			return fmt.aprintf("%s did not upload: %s", f.name, reply.error)
		case reply.status != 201:
			return fmt.aprintf("%s did not upload: the storage answered %d.", f.name, reply.status)
		}
	} else if f.data != nil {
		contents = f.data
	} else {
		ok: bool
		if contents, ok = s.files.read_file(f.path, context.temp_allocator); !ok {
			return fmt.aprintf("%s could not be read.", f.path)
		}
		if i64(len(contents)) != f.size || domain.publish_crc64_text(domain.publish_crc64(contents), context.temp_allocator) != f.hash {
			return fmt.aprintf("%s changed since the plan was made: make it again.", f.path)
		}
	}
	body := domain.publish_upload_body(run.full, f.name, f.hash, f.size, contents, blob, context.temp_allocator)
	reply := publish_send(s, run.account, "POST", "/package/upload/file", transmute([]byte)body, true, run.progress, context.temp_allocator, 600)
	if message := publish_reply_problem(reply, f.name); message != "" {
		return message
	}
	if status := domain.publish_status_reply(reply.body); status != "OK" {
		return fmt.aprintf("sbox.game did not take %s: it answered '%s'.", f.name, status)
	}
	return ""
}
